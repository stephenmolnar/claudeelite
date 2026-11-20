import Foundation
import AppIntents

// ⚠️ When you change intents or phrases here, update ../../SIRI_COMMANDS.md
// (the human-facing command reference) in the same change.

/// Pre-baked Siri phrases. Every phrase must contain `\(.applicationName)`;
/// the app answers to "ClaudeElite" (its display name) plus the bundle name.
/// Apple caps a provider at 10 App Shortcuts — the other intents
/// (Send to a Session, Search Sessions, Open ClaudeElite) are still available
/// in the Shortcuts app, they just don't ship a canned phrase here.
struct ClaudeEliteAppShortcuts: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .orange }

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartSessionIntent(),
            phrases: [
                "Start a session in \(.applicationName)",
                "Start a \(.applicationName) session",
                "New \(.applicationName) session in \(\.$project)",
                "Start a \(.applicationName) session in \(\.$project)",
            ],
            shortTitle: "Start Session",
            systemImageName: "plus.bubble.fill")

        AppShortcut(
            intent: StartNewProjectSessionIntent(),
            phrases: [
                "Start a new \(.applicationName) project",
                "Create a new \(.applicationName) project",
                "Create a \(.applicationName) project folder",
                "Start a new project in \(.applicationName)",
            ],
            shortTitle: "New Project",
            systemImageName: "folder.badge.plus")

        AppShortcut(
            intent: AskClaudeIntent(),
            phrases: [
                "Tell \(.applicationName) something",
                "Send a message with \(.applicationName)",
                "Message Claude in \(.applicationName)",
            ],
            shortTitle: "Message Claude",
            systemImageName: "paperplane.fill")

        AppShortcut(
            intent: SessionStatusIntent(),
            phrases: [
                "Is \(.applicationName) done",
                "Check my \(.applicationName) session",
                "Is Claude still working in \(.applicationName)",
            ],
            shortTitle: "Session Status",
            systemImageName: "waveform")

        AppShortcut(
            intent: ReadLatestReplyIntent(),
            phrases: [
                "What did Claude say in \(.applicationName)",
                "Read Claude's reply in \(.applicationName)",
                "Read my \(.applicationName) reply",
            ],
            shortTitle: "Read Last Reply",
            systemImageName: "text.bubble.fill")

        AppShortcut(
            intent: OpenSessionIntent(),
            phrases: [
                "Open \(\.$session) in \(.applicationName)",
                "Open a \(.applicationName) session",
            ],
            shortTitle: "Open Session",
            systemImageName: "bubble.left.and.bubble.right.fill")

        AppShortcut(
            intent: CreateTicketIntent(),
            phrases: [
                "Create a \(.applicationName) ticket",
                "File a \(.applicationName) ticket",
                "Add a ticket in \(.applicationName)",
            ],
            shortTitle: "Create Ticket",
            systemImageName: "ticket.fill")

        AppShortcut(
            intent: CloseTicketIntent(),
            phrases: [
                "Close a \(.applicationName) ticket",
                "Close \(\.$ticket) in \(.applicationName)",
            ],
            shortTitle: "Close Ticket",
            systemImageName: "checkmark.circle.fill")

        AppShortcut(
            intent: TicketSummaryIntent(),
            phrases: [
                "How many open tickets in \(.applicationName)",
                "\(.applicationName) ticket summary",
            ],
            shortTitle: "Ticket Summary",
            systemImageName: "chart.bar.fill")

        AppShortcut(
            intent: UnreadUpdatesIntent(),
            phrases: [
                "Any \(.applicationName) updates",
                "Check \(.applicationName) updates",
            ],
            shortTitle: "Check Updates",
            systemImageName: "bell.fill")
    }
}
