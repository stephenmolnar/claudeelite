import Foundation

extension Notification.Name {
    /// The Mac's on-screen focus (which thread/pane is in view) changed and
    /// should be broadcast to connected companion devices so they follow along.
    static let focusChanged = Notification.Name("ClaudeElite.focusChanged")
}

/// Shared "what is currently on screen" state — the thread + pane the user is
/// looking at — so the iPhone companion can mirror it in real time (and vice
/// versa). Whichever device navigates last wins; identical targets are a no-op
/// so a round-trip (phone opens a thread → Mac follows → Mac reports its focus)
/// can't loop.
@MainActor
@Observable
final class FocusStore {
    static let shared = FocusStore()

    struct Focus: Equatable {
        var sessionId: UUID?
        var projectId: UUID?
        var pane: String        // NavPane rawValue
        var source: String      // "mac" | "remote" | device name
        var updatedAt: Date
    }

    private(set) var current: Focus?

    /// Record a new focus target. No-ops when the (session, pane, project) triple
    /// is unchanged, which is what breaks the cross-device echo loop. Posts
    /// `.focusChanged` so the API server broadcasts it to WebSocket clients.
    func set(sessionId: UUID?, pane: String, projectId: UUID?, source: String) {
        if let c = current, c.sessionId == sessionId, c.pane == pane,
           c.projectId == projectId {
            return
        }
        current = Focus(sessionId: sessionId, projectId: projectId, pane: pane,
                        source: source, updatedAt: Date())
        NotificationCenter.default.post(name: .focusChanged, object: nil)
    }

    /// JSON body for `GET /v1/focus`.
    var json: [String: Any] {
        ["ok": true, "focus": focusDict as Any]
    }

    /// The focus object as a plain dictionary (nil when nothing is focused yet).
    var focusDict: [String: Any]? {
        guard let c = current else { return nil }
        return [
            "sessionId": c.sessionId?.uuidString ?? "",
            "projectId": c.projectId?.uuidString ?? "",
            "pane": c.pane,
            "source": c.source,
            "updatedAt": c.updatedAt.timeIntervalSince1970
        ]
    }
}
