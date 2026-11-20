import Foundation
import SwiftUI

/// Restarting a session = take its *first* user prompt exactly as it was sent
/// (the rendered form already carries `@/path` attachment lines, pasted-text
/// blocks, link previews, quoted context and the ticket banner) and replay it
/// verbatim into a brand-new session wired to the same agent, same cwd, same
/// project.
///
/// Two entry points:
///   • automatic — the claude CLI died on a signal ("claude exited with code
///     143") and `ClaudeSession.finishStream` hands the session over here;
///   • manual — the "Restart Session" row in the sidebar context menu, or the
///     button under the error bubble.
///
/// The original session is never modified beyond a breadcrumb event, so a
/// restart is always non-destructive: the dead thread stays readable and the
/// fresh one starts from a clean CLI process.
@MainActor
enum SessionRestart {

    // MARK: - Exit-code classification

    /// Exit codes that mean "the CLI was killed", not "the CLI reported a
    /// problem". 143 = 128+SIGTERM (the wrapper's own signal handler),
    /// 137 = 128+SIGKILL (OOM / forced kill). Codes like 1 are genuine CLI
    /// errors — auto-restarting those would just loop on the same failure.
    static let restartableExitCodes: Set<Int32> = [137, 143]

    static func isRestartableExit(_ code: Int32) -> Bool {
        restartableExitCodes.contains(code)
    }

    /// Pull the exit code out of an error event's text so the chat row can
    /// decide whether to offer a Restart button. Matches the string produced
    /// in `ClaudeSession.finishStream`.
    static func exitCode(inErrorText text: String) -> Int32? {
        guard let r = text.range(of: "exited with code ") else { return nil }
        let digits = text[r.upperBound...].prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int32(digits)
    }

    /// True when this error bubble should carry a Restart button.
    static func isRestartableError(_ event: ChatEvent) -> Bool {
        guard event.kind == .error, let code = exitCode(inErrorText: event.text) else { return false }
        return isRestartableExit(code) && hasFirstPrompt(event.sessionId)
    }

    // MARK: - Origin prompt

    /// The first user message of a session, verbatim. Reads the live session
    /// when it's hydrated, otherwise goes to the DB so the sidebar menu works
    /// on threads that were never opened this launch.
    static func firstPrompt(for sessionId: UUID) -> String? {
        let events = SessionStore.shared.liveSessions[sessionId]?.events
            ?? SessionStore.shared.loadEvents(for: sessionId)
        let text = events.first(where: { $0.kind == .userMessage })?.text ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    static func hasFirstPrompt(_ sessionId: UUID) -> Bool {
        firstPrompt(for: sessionId) != nil
    }

    /// Attachment paths referenced by the origin prompt (`@/abs/path` lines),
    /// split into the ones that still exist on disk and the ones that don't.
    /// Purely informational — the prompt is resubmitted verbatim either way,
    /// exactly as the user originally sent it.
    static func attachments(in prompt: String) -> (present: [String], missing: [String]) {
        var present: [String] = []
        var missing: [String] = []
        for line in prompt.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("@/") else { continue }
            let path = String(t.dropFirst())
            if FileManager.default.fileExists(atPath: path) { present.append(path) }
            else { missing.append(path) }
        }
        return (present, missing)
    }

    // MARK: - Restart chain bookkeeping

    /// Source sessions already auto-restarted this launch. A crashed thread
    /// gets exactly one free retry — after that the user decides, so a
    /// reproducible crash can't spawn sessions forever.
    private static var autoRestarted: Set<UUID> = []
    /// How deep in a restart chain each session sits (0 = original).
    private static var generation: [UUID: Int] = [:]
    private static let maxAutoGeneration = 2

    /// Maps a restarted session back to the one it was cloned from.
    private(set) static var origin: [UUID: UUID] = [:]

    // MARK: - Restart

    /// Clone `sessionId` into a fresh session and replay its first prompt.
    /// Returns the new session id, or nil when there's nothing to replay.
    @discardableResult
    static func restart(sessionId: UUID, auto: Bool = false) -> UUID? {
        guard let prompt = firstPrompt(for: sessionId) else { return nil }

        let store = SessionStore.shared
        let row = store.sessions.first(where: { $0.id == sessionId })
        let live = store.liveSessions[sessionId]
        let cwd = live?.workingDir ?? row?.workingDir ?? NSHomeDirectory()
        let cfg = live?.config ?? store.loadConfig(for: sessionId) ?? SessionConfig()
        let sourceTitle = live?.title ?? row?.title ?? "Session"

        let gen = (generation[sessionId] ?? 0) + 1
        let fresh = ClaudeSession(workingDir: cwd)
        fresh.config = cfg                       // same agent: model / guest / effort / tools
        fresh.title = restartTitle(from: sourceTitle, generation: gen)
        generation[fresh.id] = gen
        origin[fresh.id] = sessionId

        store.liveSessions[fresh.id] = fresh
        store.ensureSession(fresh)
        // ensureSession auto-groups by cwd; if the source had been moved to a
        // different project by hand, follow it there instead.
        if let pid = row?.projectId {
            store.setSessionProject(fresh.id, to: pid)
        }
        store.loadSessions()
        AchievementTracker.shared.noteNewSession()

        // Re-attach whatever tickets the original prompt was filed against, so
        // the replayed turn links its events to the same tickets. The banner is
        // already inside the verbatim text, so send() won't re-inject one.
        for tid in TicketStore.shared.ticketIds(matchingShortIdsIn: prompt) {
            TicketStore.shared.stick(tid, to: fresh.id)
        }

        // Breadcrumbs both ways. The model field carries a colon so
        // recomputeRunFlags() doesn't mistake these for a real CLI init and
        // try to `--resume` a session id the CLI never created.
        let att = attachments(in: prompt)
        var note = auto
            ? "↻ Auto-restarted from \"\(sourceTitle)\" — original prompt resubmitted verbatim."
            : "↻ Restarted from \"\(sourceTitle)\" — original prompt resubmitted verbatim."
        if !att.present.isEmpty || !att.missing.isEmpty {
            note += " \(att.present.count) attachment\(att.present.count == 1 ? "" : "s") carried over."
        }
        if !att.missing.isEmpty {
            note += " Missing on disk: \(att.missing.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))."
        }
        appendNotice(note, to: fresh)
        appendNotice("↻ Restarted as \"\(fresh.title)\".", toSessionId: sessionId)

        NotificationCenter.default.post(name: .selectSession, object: nil,
                                        userInfo: ["sessionId": fresh.id])
        // Let ChatView mount for the freshly-selected session before the first
        // message is pushed into it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            store.liveSessions[fresh.id]?.send(prompt)
        }
        return fresh.id
    }

    /// Called from `ClaudeSession.finishStream` when the CLI died on a signal.
    /// Only fires once a first prompt exists — there's nothing to replay
    /// otherwise — and only once per source session per launch.
    static func handleCrash(sessionId: UUID, exitCode: Int32) {
        guard AppPrefs.shared.autoRestartOnCrash else { return }
        guard isRestartableExit(exitCode) else { return }
        guard hasFirstPrompt(sessionId) else { return }
        guard !autoRestarted.contains(sessionId) else { return }
        guard (generation[sessionId] ?? 0) < maxAutoGeneration else { return }
        autoRestarted.insert(sessionId)
        restart(sessionId: sessionId, auto: true)
    }

    // MARK: - Helpers

    /// "Foo" → "↻ Foo" → "↻2 Foo" → "↻3 Foo" so a restart chain reads at a
    /// glance in the sidebar without the title growing arrows forever.
    private static func restartTitle(from source: String, generation gen: Int) -> String {
        var base = source
        if base.hasPrefix("↻") {
            base = String(base.dropFirst())
            base = base.drop(while: { $0.isNumber }).trimmingCharacters(in: .whitespaces)
        }
        let prefix = gen <= 1 ? "↻" : "↻\(gen)"
        let out = "\(prefix) \(base)"
        return out.count > 60 ? String(out.prefix(59)) + "…" : out
    }

    private static func appendNotice(_ text: String, to session: ClaudeSession) {
        let e = ChatEvent(sessionId: session.id, kind: .systemInit,
                          text: text, model: "restart:link")
        if SessionStore.shared.appendEvent(e) { session.events.append(e) }
    }

    private static func appendNotice(_ text: String, toSessionId sid: UUID) {
        if let live = SessionStore.shared.liveSessions[sid] {
            appendNotice(text, to: live)
            return
        }
        let e = ChatEvent(sessionId: sid, kind: .systemInit,
                          text: text, model: "restart:link")
        _ = SessionStore.shared.appendEvent(e)
    }
}
