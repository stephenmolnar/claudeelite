import Foundation
import AppIntents

// MARK: - Unread updates

/// "Hey Siri, any Claude updates?" Reports new-model / Claude Code / API news.
struct UnreadUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "Check for Updates"
    static var description = IntentDescription(
        "Hear how many new Claude updates are waiting.",
        categoryName: "Info")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (count, headline) = try await IntentLink.shared.unreadUpdates()
        if count == 0 {
            return .result(dialog: "No new updates.")
        }
        if let headline {
            return .result(dialog: "You have \(count) new update\(count == 1 ? "" : "s"). The latest: \(headline).")
        }
        return .result(dialog: "You have \(count) new update\(count == 1 ? "" : "s").")
    }
}

// MARK: - Search sessions

/// "Hey Siri, search ClaudeElite for jupiter swap." Returns matching sessions
/// (chainable in Shortcuts) and speaks a count.
struct SearchSessionsIntent: AppIntent {
    static var title: LocalizedStringResource = "Search Sessions"
    static var description = IntentDescription(
        "Search across all your sessions by content.",
        categoryName: "Info")
    static var openAppWhenRun = false

    @Parameter(title: "Search Text", requestValueDialog: "What should I search for?")
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Search sessions for \(\.$query)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<[SessionEntity]> {
        let hits = try await IntentLink.shared.search(query: query, limit: 25)
        // Collapse to unique sessions, preserving order.
        var seen = Set<String>()
        let sessions = hits.compactMap { hit -> SessionEntity? in
            guard seen.insert(hit.sessionId).inserted else { return nil }
            return SessionEntity(id: hit.sessionId, title: hit.displayTitle,
                                 folder: nil)
        }
        let n = sessions.count
        let dialog: IntentDialog = n == 0
            ? "No sessions matched \"\(query)\"."
            : "Found \(n) session\(n == 1 ? "" : "s") mentioning \"\(query)\"."
        return .result(value: sessions, dialog: dialog)
    }
}

// MARK: - Open the app

/// A plain launcher so "Open ClaudeElite" is a first-class Siri phrase.
struct OpenClaudeEliteIntent: AppIntent {
    static var title: LocalizedStringResource = "Open ClaudeElite"
    static var description = IntentDescription(
        "Open the ClaudeElite app.",
        categoryName: "Info")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentRouter.shared.navigate(tab: 0)
        return .result()
    }
}
