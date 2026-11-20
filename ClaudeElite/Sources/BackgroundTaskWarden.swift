import Foundation
import SwiftUI

// MARK: - Background task warden
//
// The ledger in BackgroundTaskStore records what an agent *said* it started.
// The warden's job is to make that record true, and — when it goes stale — to
// make somebody answer for it.
//
// Three loops:
//
//   OBSERVE   Adopt the real OS process behind each task (the PostToolUse hook
//             can't see a pid the harness spawned, so we walk the session's
//             process tree), then watch it with kqueue NOTE_EXIT via
//             DispatchSourceProcess. The kernel tells us the instant it dies;
//             a 15s poll is only the backstop for anything the event missed.
//
//   ESCALATE  A status display changes nothing on its own — the agent that
//             started the task has moved on and will never re-check unless
//             something re-invokes it. Past its deadline, the warden injects a
//             follow-up prompt straight into the owning thread and demands a
//             receipt (POST /v1/bg/ack). No receipt → push → kill.
//
//   VERIFY    An invariant check that watches the watchman: no live task may
//             sit past its deadline without a recent escalation on record. A
//             violation is a bug in the warden, not in the task, and it says so.
//
// Everything here is defence-in-depth with the LaunchAgent dead-man's switch
// (scripts/bg-warden-dms.py), which enforces the same invariant from outside
// the app so a ClaudeElite crash can't take the safety net with it.

extension Notification.Name {
    /// Deep-link: open the Background pane focused on a specific task.
    static let openBackgroundTask = Notification.Name("openBackgroundTask")
}

@Observable
@MainActor
final class BackgroundTaskWarden {
    static let shared = BackgroundTaskWarden()

    /// How often the backstop poll runs. Exit detection is event-driven; this
    /// catches wedged tasks, deadlines, and anything whose pid we never adopted.
    private let tickInterval: TimeInterval = 15

    /// Minimum gap between escalations for the same task, so a stuck build
    /// nags at a human pace rather than every tick.
    private let nagThrottle: TimeInterval = 5 * 60

    /// No output for this long, with the process still alive, means wedged.
    private func idleLimit(kind: String) -> TimeInterval { kind == "monitor" ? 600 : 1200 }

    private var timer: Timer?
    private var exitSources: [String: DispatchSourceProcess] = [:]
    /// Tasks whose escalation prompt is in flight, so a slow send can't double-fire.
    private var escalating: Set<String> = []

    private var store: BackgroundTaskStore { BackgroundTaskStore.shared }

    // MARK: Lifecycle

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 3
        tick()
    }

    // MARK: Hooks from the store

    func taskDidStart(id: String) {
        // Give the harness a beat to actually fork before we go looking for it.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            self.adoptIfNeeded(id: id)
            if let t = self.store.task(id: id) {
                self.watchExit(t)
                BGPush.started(t)
            }
        }
    }

    func taskDidChangeState(_ task: BGTask, from: TaskState) {
        if task.state.isTerminal {
            exitSources.removeValue(forKey: task.id)?.cancel()
        }
        BGPush.stateChanged(task, from: from)
    }

    // MARK: OBSERVE — adoption

    /// Find the real process behind a task by walking the owning session's
    /// process tree. The claude CLI is a child of ClaudeElite and every
    /// `run_in_background` shell is a child of the CLI, so the candidate set is
    /// small and the match can be exact rather than a guess across the machine.
    private func adoptIfNeeded(id: String) {
        guard let task = store.task(id: id), task.pid == nil, !task.state.isTerminal else { return }
        guard task.kind == "bash" || task.kind == "monitor" else { return }
        guard let sid = UUID(uuidString: task.sessionId),
              let cli = SessionBridge.readPid(for: sid) else { return }

        let snap = BGProbe.snapshot()
        let claimed = Set(store.liveTasks.compactMap(\.pid))
        let candidates = BGProbe.children(of: cli, in: snap).filter { !claimed.contains($0.pid) }
        guard !candidates.isEmpty else { return }

        let needle = Self.anchor(for: task.detail)
        if !needle.isEmpty {
            for c in candidates {
                let cmd = Self.collapse(BGProbe.commandLine(c.pid))
                if cmd.contains(needle) {
                    store.adopt(id: id, pid: c.pid, startToken: BGProbe.startToken(c.pid),
                                how: "command match")
                    return
                }
            }
        }
        // No textual match (the hook truncates `detail` at 300 chars, so a long
        // heredoc can lose its anchor). Fall back to the newest unclaimed child
        // of this session that started around the same time as the task.
        if let newest = candidates.first {
            let delta = abs(Double(newest.started.tv_sec) - task.startedAt.timeIntervalSince1970)
            if delta < 15 {
                store.adopt(id: id, pid: newest.pid, startToken: BGProbe.startToken(newest.pid),
                            how: "newest unclaimed child (±\(Int(delta))s)")
            }
        }
    }

    /// The longest distinctive run of characters we can look for inside a
    /// candidate's argv. Prefers a long token (a path, a script name) over the
    /// command's opening words, which are usually just `cd` or `bash`.
    static func anchor(for detail: String) -> String {
        let collapsed = collapse(detail)
        guard !collapsed.isEmpty else { return "" }
        let longest = collapsed.split(separator: " ")
            .filter { $0.count >= 12 }
            .max(by: { $0.count < $1.count })
        if let longest { return String(longest) }
        return String(collapsed.prefix(40))
    }

    static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
    }

    // MARK: OBSERVE — kernel exit notification

    private func watchExit(_ task: BGTask) {
        guard let pid = task.pid, exitSources[task.id] == nil, !task.state.isTerminal else { return }
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.exitSources.removeValue(forKey: task.id)?.cancel()
                self?.processExited(taskId: task.id)
            }
        }
        exitSources[task.id] = src
        src.resume()
    }

    private func processExited(taskId: String, attempt: Int = 0) {
        guard let task = store.task(id: taskId), !task.state.isTerminal else { return }
        // Record the final output size before terminating. The harness can flush
        // its output file at exit, in which case the task leaves the live set
        // before the next tick ever measures it — which showed up in the UI as
        // "output: none captured" sitting directly above a visible output tail.
        if let n = outputSize(task) { store.noteProgress(id: taskId, bytes: n) }

        let outcome = resolveOutcome(store.task(id: taskId) ?? task)

        // kqueue wakes us the instant the process dies, which is *before* the
        // harness has finished writing its completion record. An `orphaned`
        // verdict at that moment usually means "too early", not "unknowable" —
        // so when a harness verdict is still possible, wait for it rather than
        // stamping a permanent unknown a few hundred milliseconds too soon.
        if outcome.state == .orphaned, task.harnessId != nil, attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.processExited(taskId: taskId, attempt: attempt + 1)
            }
            return
        }

        store.finish(id: taskId, status: outcome.state.rawValue, exitCode: outcome.exitCode,
                     actor: "kernel", note: outcome.reason)
    }

    /// Decide what actually happened, from evidence only.
    ///
    /// `.succeeded` requires a positive signal — an observed exit code of 0.
    /// Without one we will say `.orphaned` ("it ended; we could not see how")
    /// rather than paint a green check we can't justify. Enabling the exit-code
    /// wrapper (scripts/bg-exit-wrapper.py) turns those into real exit codes.
    func resolveOutcome(_ task: BGTask) -> (state: TaskState, exitCode: Int32?, reason: String) {
        // Best evidence first: the harness waited on the process itself and
        // recorded the real exit code in its session transcript. That beats
        // anything we can infer, and unlike a PreToolUse command rewrite it is
        // always written — nothing has to fire for it to exist.
        if let h = harnessOutcome(task) { return h }

        let tail = outputTail(task, bytes: 8192)

        // Pipeline status beats the plain exit code. `deploy.sh … | tail -6` exits
        // with *tail's* status, which is 0 no matter how badly the deploy failed,
        // so trusting `$?` alone would report a broken build as a clean success.
        // The wrapper emits every stage's status; any non-zero stage is a failure.
        if let stages = Self.parsePipeStatus(tail) {
            if let bad = stages.first(where: { $0 != 0 }) {
                return (.failed, bad, "pipeline stage failed (statuses \(stages.map(String.init).joined(separator: ",")))")
            }
            return (.succeeded, 0, "observed clean pipeline (\(stages.count) stage\(stages.count == 1 ? "" : "s"))")
        }
        if let code = Self.parseExitCode(tail) {
            return (code == 0 ? .succeeded : .failed, code, "observed exit=\(code)")
        }
        if !tail.isEmpty, Self.looksFailed(tail) {
            return (.failed, nil, "error markers in output")
        }
        return (.orphaned, nil, tail.isEmpty
                ? "process gone, no output captured"
                : "process gone, exit status unobserved")
    }

    /// The harness's own verdict for a background task, read from the Claude
    /// Code session transcript.
    ///
    /// When a `run_in_background` Bash task ends, the harness appends a record
    /// containing `<task-id>…</task-id>`, a `<status>` and a summary ending in
    /// `(exit code N)`. Because the harness is the process's actual parent, that
    /// N is a real `waitpid` status rather than something scraped out of stdout
    /// — which is why this is consulted before every other signal.
    ///
    /// The transcript path is derived from `outputPath`, whose shape is
    /// `…/claude-<uid>/<project-slug>/<harness-session>/tasks/<id>.output`;
    /// the transcript is `~/.claude/projects/<project-slug>/<harness-session>.jsonl`.
    func harnessOutcome(_ task: BGTask) -> (state: TaskState, exitCode: Int32?, reason: String)? {
        guard let hid = task.harnessId, let outPath = task.outputPath else { return nil }
        let tasksDir = URL(fileURLWithPath: outPath).deletingLastPathComponent()
        let sessionDir = tasksDir.deletingLastPathComponent()
        let harnessSession = sessionDir.lastPathComponent
        let slug = sessionDir.deletingLastPathComponent().lastPathComponent
        guard !harnessSession.isEmpty, !slug.isEmpty else { return nil }

        let jsonl = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects/\(slug)/\(harnessSession).jsonl")
        guard let fh = try? FileHandle(forReadingFrom: jsonl) else { return nil }
        defer { try? fh.close() }

        // Transcripts grow without bound; the completion record we want is
        // always near the end, so only the tail is read.
        let size = ((try? FileManager.default.attributesOfItem(atPath: jsonl.path))?[.size] as? NSNumber)?.int64Value ?? 0
        try? fh.seek(toOffset: UInt64(max(0, size - 1_048_576)))
        guard let data = try? fh.readToEnd() else { return nil }
        let text = String(decoding: data, as: UTF8.self)

        guard let marker = text.range(of: "<task-id>\(hid)</task-id>", options: .backwards) else { return nil }
        let window = String(text[marker.upperBound...].prefix(1200))
        // A record that only announces the task exists (no status yet) is not a
        // verdict — bail rather than guessing.
        guard window.contains("<status>") else { return nil }

        if let code = Self.firstCapture(in: window, pattern: "exit code (\\d{1,3})").flatMap(Int32.init) {
            return (code == 0 ? .succeeded : .failed, code, "harness reported exit code \(code)")
        }
        if window.contains("<status>killed</status>") || window.contains("<status>cancelled</status>") {
            return (.cancelled, nil, "harness reported the task was stopped")
        }
        if window.contains("<status>failed</status>") {
            return (.failed, nil, "harness reported failure")
        }
        return nil
    }

    static func firstCapture(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    /// Parses the wrapper's `CE_PIPE=0 0 1` marker into per-stage statuses.
    static func parsePipeStatus(_ text: String) -> [Int32]? {
        guard let re = try? NSRegularExpression(pattern: "CE_PIPE=([0-9 ]+)") else { return nil }
        let ns = text as NSString
        guard let last = re.matches(in: text, range: NSRange(location: 0, length: ns.length)).last,
              last.numberOfRanges > 1 else { return nil }
        let stages = ns.substring(with: last.range(at: 1))
            .split(separator: " ").compactMap { Int32($0) }
        return stages.isEmpty ? nil : stages
    }

    static func parseExitCode(_ text: String) -> Int32? {
        // Matches EXIT=0, exit=127, exit_code: 1, SIGN_AND_DEPLOY_EXIT=2 …
        let pattern = "(?:^|[\\s_A-Za-z])(?:exit|EXIT|exit_code|EXITCODE|exitcode)\\s*[=:]\\s*(\\d{1,3})"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last, last.numberOfRanges > 1 else { return nil }
        return Int32(ns.substring(with: last.range(at: 1)))
    }

    static func looksFailed(_ text: String) -> Bool {
        let markers = ["error:", "fatal:", "traceback", "command not found",
                       "no such file", "build failed", "** BUILD FAILED", "permission denied"]
        let low = text.lowercased()
        return markers.contains { low.contains($0.lowercased()) }
    }

    /// Last `bytes` of the task's harness output file — the live log the detail
    /// view renders and the outcome resolver reasons over.
    func outputTail(_ task: BGTask, bytes: Int = 8192) -> String {
        guard let path = task.outputPath,
              let fh = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? fh.close() }
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        let start = max(0, size - Int64(bytes))
        try? fh.seek(toOffset: UInt64(start))
        guard let data = try? fh.readToEnd() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func outputSize(_ task: BGTask) -> Int64? {
        guard let path = task.outputPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let n = attrs[.size] as? NSNumber else { return nil }
        return n.int64Value
    }

    // MARK: The tick

    func tick() {
        for task in store.liveTasks {
            // 1. Adopt anything we still have no process for.
            if task.pid == nil { adoptIfNeeded(id: task.id) }
            let current = store.task(id: task.id) ?? task
            if current.pid != nil { watchExit(current) }

            // 2. Progress: growth in the output file is the only proof a live
            //    process is doing anything.
            if let n = outputSize(current) { store.noteProgress(id: current.id, bytes: n) }

            // 3. Liveness backstop, in case the kqueue event never landed.
            if let pid = current.pid, !BGProbe.alive(pid: pid, startToken: current.pidStarted) {
                processExited(taskId: current.id)
                continue
            }

            let t = store.task(id: current.id) ?? current

            // 4. A task we could never adopt a process for, with no output file
            //    to watch either, has no evidence trail at all. Close it as
            //    unprovable rather than let it masquerade as running forever.
            //
            //    This is checked BEFORE the hard TTL on purpose. `.timedOut`
            //    asserts the task really ran that long and we stopped it —
            //    a claim we cannot make about a process we never found. Getting
            //    this order wrong relabels "we never saw it" as "it ran for two
            //    hours", which is exactly the kind of confident lie the ledger
            //    exists to prevent.
            if t.pid == nil, t.age > 300, t.outputPath == nil {
                store.finish(id: t.id, status: TaskState.unknown.rawValue, actor: "warden",
                             note: "no process adopted and no output file; liveness unprovable")
                continue
            }

            // 5. Hard TTL — the backstop that doesn't depend on anyone noticing.
            if t.age > BackgroundTaskStore.hardTTL {
                terminate(id: t.id, as: .timedOut,
                          reason: "hard TTL \(Int(BackgroundTaskStore.hardTTL / 60))m exceeded")
                continue
            }

            // 6. Escalate: overdue, or alive-but-wedged.
            if t.isOverdue {
                escalate(t, reason: "past its \(Self.relative(t.deadline ?? t.startedAt)) deadline")
            } else if t.isWedged(idleAfter: idleLimit(kind: t.kind)) {
                escalate(t, reason: "alive but has produced no output for \(Int(idleLimit(kind: t.kind) / 60))m")
            }
        }

        backfillOrphans()
        verifyInvariant()
    }

    /// Retroactively resolve tasks that were closed as `orphaned` before their
    /// harness verdict was available — or before this app knew how to read one.
    ///
    /// `orphaned` means "it ended and we could not see how", which is a claim
    /// about our own knowledge, not about the task. When the evidence turns up
    /// later the honest thing is to correct the record rather than leave a
    /// permanent shrug next to a build that demonstrably succeeded. Bounded per
    /// tick and to recent history so this never becomes a background file scan.
    private func backfillOrphans() {
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        let candidates = store.tasks.filter {
            $0.state == .orphaned && $0.harnessId != nil && $0.updatedAt > cutoff
        }.prefix(20)
        for t in candidates {
            guard let out = harnessOutcome(t) else { continue }
            store.finish(id: t.id, status: out.state.rawValue, exitCode: out.exitCode,
                         actor: "warden", note: "retroactively resolved — \(out.reason)")
        }
    }

    // MARK: ESCALATE

    private func escalate(_ task: BGTask, reason: String) {
        if let last = task.lastNagAt, Date().timeIntervalSince(last) < nagThrottle { return }
        guard !escalating.contains(task.id) else { return }

        // Third strike: stop asking and stop the task.
        if task.nagCount >= 2 {
            terminate(id: task.id, as: .timedOut,
                      reason: "no acknowledgement after \(task.nagCount) escalations")
            return
        }

        escalating.insert(task.id)
        store.noteEscalation(id: task.id, message: reason)
        BGPush.overdue(task, reason: reason, attempt: task.nagCount + 1)

        // The part that actually breaks the abandonment cycle: put the task
        // back in front of the agent that started it. An unacked nag escalates;
        // a nag nobody is there to read gets adopted by the warden thread.
        let tail = outputTail(task, bytes: 1200)
        let prompt = Self.followUpPrompt(task: task, reason: reason, tail: tail)
        let outcome: RemoteSendOutcome = UUID(uuidString: task.sessionId)
            .map { RemoteComposerBridge.shared.sendToThread($0, text: prompt) } ?? .failed
        switch outcome {
        case .failed:
            // The owning thread is gone or unresolvable. The push still went
            // out, and the task keeps its deadline — an unreachable owner is
            // not a reason to stop enforcing the TTL.
            store.journal(taskId: task.id, kind: "escalation", from: nil, to: nil, actor: "warden",
                          message: "owning thread unreachable — escalation delivered by push only")
        case .queued(let position):
            store.journal(taskId: task.id, kind: "escalation", from: nil, to: nil, actor: "warden",
                          message: "follow-up queued behind the live turn (position \(position))")
        default:
            store.journal(taskId: task.id, kind: "escalation", from: nil, to: nil, actor: "warden",
                          message: "follow-up injected into owning thread")
        }
        escalating.remove(task.id)
    }

    static func followUpPrompt(task: BGTask, reason: String, tail: String) -> String {
        var s = """
        ⏱ BACKGROUND TASK FOLLOW-UP — this is an automated check from ClaudeElite's task warden.

        Task:    \(task.title)
        Id:      \(task.id)
        Kind:    \(task.kind)
        Started: \(relative(task.startedAt)) ago
        State:   \(task.state.display)\(task.pid.map { " (pid \($0))" } ?? " (no process adopted)")
        Problem: \(reason)

        Command:
        \(task.detail)
        """
        if !tail.isEmpty {
            s += "\n\nLast output:\n```\n\(tail.suffix(1200))\n```"
        }
        s += """


        Check whether this is still doing useful work, then close the loop — you MUST record a receipt or the warden will escalate again and eventually kill it:

          • Still working:  curl -sS -XPOST "$CLAUDEELITE_API_URL/v1/bg/ack" -H "Authorization: Bearer $CLAUDEELITE_API_TOKEN" -H 'Content-Type: application/json' -d '{"id":"\(task.id)","note":"<why it still needs time>"}'
          • Finished:       curl -sS -XPOST "$CLAUDEELITE_API_URL/v1/bg/done" -H "Authorization: Bearer $CLAUDEELITE_API_TOKEN" -H 'Content-Type: application/json' -d '{"id":"\(task.id)","status":"done"}'
          • Abandon it:     curl -sS -XPOST "$CLAUDEELITE_API_URL/v1/bg/kill" -H "Authorization: Bearer $CLAUDEELITE_API_TOKEN" -H 'Content-Type: application/json' -d '{"id":"\(task.id)"}'

        Then tell me in one or two sentences what the task's actual status is and what remains incomplete.
        """
        return s
    }

    // MARK: Killing

    func terminate(id: String, as final: TaskState = .cancelled, reason: String) {
        guard let task = store.task(id: id) else { return }
        store.journal(taskId: id, kind: "kill", from: task.state, to: final,
                      actor: "warden", message: reason)
        if let pid = task.pid {
            BGProbe.terminateTree(pid: pid, startToken: task.pidStarted) { [weak self] killed in
                Task { @MainActor in
                    self?.store.finish(id: id, status: final.rawValue, actor: "warden",
                                       note: killed ? reason : "\(reason) (process already gone)")
                    if let t = self?.store.task(id: id) { BGPush.killed(t, reason: reason) }
                }
            }
        } else {
            store.finish(id: id, status: final.rawValue, actor: "warden", note: reason)
            if let t = store.task(id: id) { BGPush.killed(t, reason: reason) }
        }
    }

    // MARK: VERIFY — watch the watchman

    /// A live task that is well past its deadline with no escalation on record
    /// means the escalation path itself is broken. Surfacing that is the whole
    /// point — a silent watchdog is indistinguishable from no watchdog.
    private(set) var invariantViolations: [String] = []

    private func verifyInvariant() {
        var bad: [String] = []
        for t in store.liveTasks where t.isOverdue {
            let slack = Date().timeIntervalSince(t.deadline ?? t.startedAt)
            if slack > nagThrottle * 3, t.nagCount == 0 {
                bad.append("\(t.title) — \(Int(slack / 60))m overdue with no escalation recorded")
            }
        }
        if bad != invariantViolations {
            invariantViolations = bad
            for msg in bad {
                print("[BGWarden] INVARIANT VIOLATION: \(msg)")
            }
        }
    }

    // MARK: Helpers

    static func relative(_ date: Date) -> String {
        let s = abs(Int(Date().timeIntervalSince(date)))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return String(format: "%.1fh", Double(s) / 3600) }
        return "\(s / 86400)d"
    }
}

// MARK: - Push notifications for background work
//
// Every meaningful transition can reach the phone. Defaults are chosen so the
// signal stays useful: successes are only announced for work that ran long
// enough to be worth waiting on, failures and abandonment always are.

enum BGPush {
    private static func on(_ key: String, default def: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? def
    }

    static var notifyStarted: Bool { on("bgPush.started", default: true) }
    static var notifySucceeded: Bool { on("bgPush.succeeded", default: true) }
    static var notifyFailed: Bool { on("bgPush.failed", default: true) }
    static var notifyOverdue: Bool { on("bgPush.overdue", default: true) }
    static var notifyKilled: Bool { on("bgPush.killed", default: true) }
    /// Successes shorter than this never push — a 3-second `ls` is not news.
    static var minSuccessSeconds: Double {
        UserDefaults.standard.object(forKey: "bgPush.minSeconds") as? Double ?? 20
    }

    @MainActor
    static func started(_ t: BGTask) {
        guard notifyStarted else { return }
        PushNotifier.shared.notifyBackgroundTask(
            event: "started", emoji: "▶️",
            title: "Background task started",
            body: "\(t.title) — \(t.kind), due in \(BackgroundTaskWarden.relative(t.deadline ?? Date()))",
            task: t)
    }

    @MainActor
    static func stateChanged(_ t: BGTask, from: TaskState) {
        switch t.state {
        case .succeeded:
            guard notifySucceeded, t.age >= minSuccessSeconds else { return }
            PushNotifier.shared.notifyBackgroundTask(
                event: "succeeded", emoji: "✅",
                title: "Background task finished",
                body: "\(t.title) — succeeded after \(BackgroundTaskWarden.relative(t.startedAt))",
                task: t)
        case .failed:
            guard notifyFailed else { return }
            PushNotifier.shared.notifyBackgroundTask(
                event: "failed", emoji: "❌",
                title: "Background task FAILED",
                body: "\(t.title)\(t.exitCode.map { " — exit \($0)" } ?? "") after \(BackgroundTaskWarden.relative(t.startedAt))",
                task: t, sound: true)
        case .orphaned:
            guard notifyFailed else { return }
            PushNotifier.shared.notifyBackgroundTask(
                event: "orphaned", emoji: "⚠️",
                title: "Background task ended — status unknown",
                body: "\(t.title) — process gone, exit status unobserved. Needs a look.",
                task: t)
        case .timedOut:
            guard notifyOverdue else { return }
            PushNotifier.shared.notifyBackgroundTask(
                event: "timedOut", emoji: "⏱",
                title: "Background task timed out",
                body: "\(t.title) — killed after \(BackgroundTaskWarden.relative(t.startedAt)) with no acknowledgement.",
                task: t, sound: true)
        case .unknown:
            PushNotifier.shared.notifyBackgroundTask(
                event: "unknown", emoji: "❓",
                title: "Background task unprovable",
                body: "\(t.title) — no process could be adopted; can't prove it ran.",
                task: t)
        default:
            break
        }
        _ = from
    }

    @MainActor
    static func overdue(_ t: BGTask, reason: String, attempt: Int) {
        guard notifyOverdue else { return }
        PushNotifier.shared.notifyBackgroundTask(
            event: "overdue", emoji: "⏱",
            title: "Background task needs follow-up (\(attempt)/3)",
            body: "\(t.title) — \(reason). Asked the thread to check it.",
            task: t, sound: attempt > 1)
    }

    @MainActor
    static func killed(_ t: BGTask, reason: String) {
        guard notifyKilled else { return }
        PushNotifier.shared.notifyBackgroundTask(
            event: "killed", emoji: "🛑",
            title: "Background task stopped",
            body: "\(t.title) — \(reason)",
            task: t)
    }
}
