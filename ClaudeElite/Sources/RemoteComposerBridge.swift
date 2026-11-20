import Foundation
import Darwin

extension Notification.Name {
    /// Remote (iPhone) voice dictation event. userInfo: sessionId:UUID,
    /// phase:String ("begin"|"partial"|"final"|"cancel"), text:String.
    static let remoteVoiceDictation = Notification.Name("ClaudeElite.remoteVoiceDictation")
    /// Remote request to submit the active composer (send the message).
    /// userInfo: sessionId:UUID.
    static let remoteComposerSubmit = Notification.Name("ClaudeElite.remoteComposerSubmit")
}

/// Result of a remote (iPhone) send/submit, so the phone can tell the user
/// whether the message went out now, was parked in the queue because Claude
/// was mid-turn, or interrupted the current turn.
enum RemoteSendOutcome {
    case sent
    case queued(position: Int)
    case interrupted
    case failed

    var status: String {
        switch self {
        case .sent: return "sent"
        case .queued: return "queued"
        case .interrupted: return "interrupted"
        case .failed: return "failed"
        }
    }
    var queuePosition: Int? {
        if case let .queued(p) = self { return p }
        return nil
    }
}

/// Bridges the LAN API server (iPhone companion) to whatever chat thread is
/// currently focused on screen. The mounted `ChatView` registers itself as the
/// active session on appear; the server posts dictation / submit notifications
/// which only the matching active `ChatView` reacts to. This keeps the iPhone
/// "type into the thread I'm looking at" without the server needing any handle
/// on the SwiftUI view hierarchy.
@MainActor
@Observable
final class RemoteComposerBridge {
    static let shared = RemoteComposerBridge()

    /// The default target for a NEW dictation / submit — repointed as the user
    /// (Mac or phone) navigates. `setActive` moves this freely.
    private(set) var activeSessionId: UUID?

    /// The thread an IN-FLIGHT dictation stream is bound to. Pinned on `begin`
    /// and held — immune to focus changes — until the stream is consumed (send)
    /// or canceled. This is the fix for the draft-duplication / misroute bug:
    /// once you start dictating into a thread, clicking a different thread on the
    /// Mac (or the phone's focus drifting without "follow") can no longer hijack
    /// the live stream into the wrong session, so a draft can't land in two
    /// threads at once.
    private var pinnedTarget: UUID?

    /// Where a dictation phase / submit should actually go right now: the pinned
    /// in-flight target if a stream is live, else the freely-moving active target.
    var dictationTargetId: UUID? { pinnedTarget ?? activeSessionId }

    func setActive(_ id: UUID) { activeSessionId = id }
    func clearActive(_ id: UUID) { if activeSessionId == id { activeSessionId = nil } }

    /// Post a dictation phase to the pinned composer. Returns false if no thread
    /// is available to type into. `begin` pins the target for the whole stream so
    /// later phases can't be rerouted by an intervening focus change.
    @discardableResult
    func dictation(phase: String, text: String) -> Bool {
        if phase == "begin" { pinnedTarget = activeSessionId }
        guard let sid = dictationTargetId else { return false }
        DictationStore.shared.record(phase: phase, text: text, sessionId: sid, source: "remote")
        NotificationCenter.default.post(
            name: .remoteVoiceDictation, object: nil,
            userInfo: ["sessionId": sid, "phase": phase, "text": text]
        )
        // A canceled stream releases its pin; a "final" does NOT — continuous
        // dictation fires "final" at every speech pause, and the pin must survive
        // until the message is actually sent (submit) so the send lands in the
        // same thread the words were dictated into.
        if phase == "cancel" { pinnedTarget = nil }
        return true
    }

    /// Submit the focused composer (send the message to Claude).
    ///
    /// If the target session is mid-turn (streaming) the message is NOT sent
    /// immediately — by default it is parked in the session's composer queue so
    /// it doesn't interrupt Claude's current flow, and ships automatically when
    /// the turn finishes. Pass `interrupt: true` to instead stop the current
    /// turn and send right away. The actual enqueue/send happens in the mounted
    /// `ChatView` (it owns the live composer text); this returns the outcome so
    /// the HTTP caller can report it to the phone.
    @discardableResult
    func submit(interrupt: Bool = false) -> RemoteSendOutcome {
        // Send into the SAME thread the words were dictated into (the pinned
        // target), not wherever focus has since wandered.
        guard let sid = dictationTargetId else { return .failed }
        // The stream is now consumed — release the pin so the next dictation
        // re-pins to the then-current active thread.
        pinnedTarget = nil
        let streaming = SessionStore.shared.liveSessions[sid]?.isStreaming ?? false
        NotificationCenter.default.post(
            name: .remoteComposerSubmit, object: nil,
            userInfo: ["sessionId": sid, "interrupt": interrupt]
        )
        if streaming && !interrupt {
            return .queued(position: ComposerStore.shared.queueCount(for: sid) + 1)
        }
        return (streaming && interrupt) ? .interrupted : .sent
    }

    /// Flush the next queued composer draft for `id` once its turn has ended.
    /// Unlike ChatView's own drainQueue this runs whether or not a ChatView for
    /// the session is mounted, so a message queued from the phone still ships
    /// when the Mac is on another screen entirely. The small delay lets the
    /// "turn finished" state settle; dequeue is atomic so it coexists safely
    /// with ChatView's drain (only one send wins).
    func drainQueue(for id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let s = SessionStore.shared.liveSessions[id], !s.isStreaming else { return }
            guard let next = ComposerStore.shared.dequeue(for: id) else { return }
            s.send(next.rendered())
        }
    }

    /// Send a typed message from the phone into an existing thread. Revives the
    /// stored session to a live `ClaudeSession` if it isn't already running (the
    /// same hydration `ContentView.activeSession()` does), focuses it on the Mac
    /// so streaming output is captured, then submits the text. Returns false if
    /// the thread id doesn't resolve to a stored session.
    @discardableResult
    func sendToThread(_ id: UUID, text: String, interrupt: Bool = false) -> RemoteSendOutcome {
        let store = SessionStore.shared
        let session: ClaudeSession
        if let live = store.liveSessions[id] {
            session = live
        } else {
            guard let row = store.sessions.first(where: { $0.id == id }) else { return .failed }
            let s = ClaudeSession(id: id, title: row.title, workingDir: row.workingDir)
            if let cfg = store.loadConfig(for: id) { s.config = cfg }
            s.events = store.loadEvents(for: id)
            s.recomputeRunFlags()
            s.totalCostUsd = row.totalCost
            s.primeStreamUuidsFromEvents()
            store.liveSessions[id] = s
            s.reattachIfRunning()
            session = s
        }
        setActive(id)
        // Focus the thread on the Mac: required both so the streaming reply is
        // rendered live AND so the mounted ChatView drains the composer queue
        // when the current turn ends.
        NotificationCenter.default.post(name: .selectSession, object: nil,
                                        userInfo: ["sessionId": id])

        // Mid-turn: park the message in the queue rather than talking over
        // Claude. On the default path it ships on the next streaming
        // falling-edge; on interrupt we additionally stop the current turn, and
        // the SAME drain fires once the process has actually exited — which
        // avoids racing a still-terminating process against a fresh spawn.
        if session.isStreaming {
            var draft = ComposerDraft()
            draft.text = text
            ComposerStore.shared.enqueue(draft, for: id)
            if interrupt {
                session.cancel()
                return .interrupted
            }
            return .queued(position: ComposerStore.shared.queueCount(for: id))
        }

        // Idle: send immediately. The small delay lets the freshly-focused
        // ChatView mount so the streaming reply renders live on the Mac.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            session.send(text)
        }
        return .sent
    }

    /// Emergency stop: cancel the current turn for `id` — the phone's stop /
    /// escape button. Works whether or not a ChatView is mounted for the session:
    /// if it's a live handle we call `cancel()` (terminates the process, records
    /// the interrupt); if the Mac hasn't hydrated it but a `claude` from a prior
    /// launch is still running, we signal that pid directly. Returns true if the
    /// session was actually mid-turn (i.e. there was something to stop).
    @discardableResult
    func stopThread(_ id: UUID) -> Bool {
        if let live = SessionStore.shared.liveSessions[id] {
            let wasStreaming = live.isStreaming
            live.cancel()
            return wasStreaming
        }
        if let pid = SessionBridge.readPid(for: id) {
            _ = kill(pid, SIGTERM)
            return true
        }
        return false
    }

    /// Switch the model driving a thread — the phone's twin of the Mac chat
    /// header's quick model picker. Picking a Claude model clears any guest
    /// override; picking a guest sets it, so the next turn is answered by that
    /// agent (each `send` reads the config live). Works whether or not the
    /// session is hydrated; the change is persisted either way. Returns the
    /// resulting config, or nil if the thread id doesn't resolve.
    func setThreadModel(_ id: UUID, model: String?, guestKey: String?) -> SessionConfig? {
        let store = SessionStore.shared
        if let live = store.liveSessions[id] {
            if let m = model { live.config.model = m; live.config.guestModelKey = "" }
            if let g = guestKey { live.config.guestModelKey = g }
            store.ensureSession(live)
            return live.config
        }
        guard store.sessions.contains(where: { $0.id == id }) else { return nil }
        var cfg = store.loadConfig(for: id) ?? SessionConfig()
        if let m = model { cfg.model = m; cfg.guestModelKey = "" }
        if let g = guestKey { cfg.guestModelKey = g }
        store.updateConfig(cfg, for: id)
        return cfg
    }

    /// Create a brand-new chat session bound to `cwd`, bring it on-screen on the
    /// Mac, make it the active dictation target, and optionally send an initial
    /// prompt. Returns the new session id. Mirrors `ContentView.newSession(in:)`
    /// so a session started from the phone is indistinguishable from one started
    /// on the Mac.
    @discardableResult
    func createSession(cwd: String, prompt: String?) -> UUID {
        let store = SessionStore.shared
        let s = ClaudeSession(workingDir: cwd)
        store.liveSessions[s.id] = s
        store.ensureSession(s)
        store.loadSessions()
        AchievementTracker.shared.noteNewSession()
        setActive(s.id)
        NotificationCenter.default.post(name: .selectSession, object: nil,
                                        userInfo: ["sessionId": s.id])
        if let p = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            // Let ChatView mount for the freshly-selected session before we push
            // the first message into it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                store.liveSessions[s.id]?.send(p)
            }
        }
        return s.id
    }
}
