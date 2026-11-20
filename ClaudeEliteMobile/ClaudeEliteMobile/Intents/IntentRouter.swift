import Foundation
import SwiftUI

/// Bridges App Intents that open the app to the UI. An intent sets a pending
/// destination here and posts `.celIntentNavigate`; `MainTabView` consumes it
/// both on the notification (warm launch) and in `onAppear` (cold launch, where
/// the post can fire before the tab view subscribes).
@MainActor
@Observable
final class IntentRouter {
    static let shared = IntentRouter()
    private init() {}

    /// Tab index to switch to (matches MainTabView tags: 0 Voice, 1 New,
    /// 2 History, 3 More, 4 Settings).
    var pendingTab: Int?
    /// A session the UI should focus once it lands on the Voice tab.
    var pendingSessionId: String?
    /// A thread whose transcript the UI should push open (Chat tab). Set by the
    /// "start/open a session" intents so the app lands directly in the session
    /// after Siri hands off, not just on a tab.
    var pendingThread: ThreadSummary?

    func navigate(tab: Int, sessionId: String? = nil) {
        pendingTab = tab
        if let sessionId { pendingSessionId = sessionId }
        NotificationCenter.default.post(name: .celIntentNavigate, object: nil)
    }

    /// Ask the UI to open a session's transcript directly. Switches to the Chat
    /// tab and hands the thread to `HistoryView` (via `.celOpenThread`) so it
    /// pushes the detail view. Works cold (MainTabView.onAppear consumes it) and
    /// warm (the notification below).
    func openSession(thread: ThreadSummary) {
        pendingThread = thread
        pendingSessionId = thread.id
        navigate(tab: 2)
    }

    /// Read and clear the pending tab in one step.
    func consumeTab() -> Int? {
        defer { pendingTab = nil }
        return pendingTab
    }

    /// Read and clear the pending thread in one step.
    func consumeThread() -> ThreadSummary? {
        defer { pendingThread = nil }
        return pendingThread
    }
}

extension Notification.Name {
    /// Posted by IntentRouter when an App Intent wants the UI to navigate.
    static let celIntentNavigate = Notification.Name("cel.intentNavigate")
}
