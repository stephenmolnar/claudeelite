import Foundation
import AppIntents

// MARK: - Create a ticket

/// "Hey Siri, file a ClaudeElite ticket." Capture a task/bug by voice the
/// instant you think of it — no app launch.
struct CreateTicketIntent: AppIntent {
    static var title: LocalizedStringResource = "Create a Ticket"
    static var description = IntentDescription(
        "File a new ClaudeElite ticket by voice.",
        categoryName: "Tickets")
    static var openAppWhenRun = false

    @Parameter(title: "Title", requestValueDialog: "What's the ticket about?")
    var title: String

    @Parameter(title: "Kind", default: .task)
    var kind: TicketKind

    @Parameter(title: "Priority", default: .med)
    var priority: TicketPriority

    @Parameter(title: "Details", default: "")
    var details: String

    @Parameter(title: "Project")
    var project: ProjectEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Create a \(\.$kind) ticket titled \(\.$title)") {
            \.$priority
            \.$project
            \.$details
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ticket = try await IntentLink.shared.createTicket(
            title: title, kind: kind, priority: priority,
            description: details, projectId: project?.id)
        return .result(dialog: "Created ticket \(ticket.shortId): \(ticket.title).")
    }
}

// MARK: - Close a ticket

struct CloseTicketIntent: AppIntent {
    static var title: LocalizedStringResource = "Close a Ticket"
    static var description = IntentDescription(
        "Mark a ticket closed.",
        categoryName: "Tickets")
    static var openAppWhenRun = false

    @Parameter(title: "Ticket")
    var ticket: TicketEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Close \(\.$ticket)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let closed = try await IntentLink.shared.closeTicket(id: ticket.id)
        return .result(dialog: "Closed ticket \(closed.shortId).")
    }
}

// MARK: - Ticket summary

/// "Hey Siri, how many open tickets do I have?"
struct TicketSummaryIntent: AppIntent {
    static var title: LocalizedStringResource = "Ticket Summary"
    static var description = IntentDescription(
        "Hear how many tickets are open and what closed recently.",
        categoryName: "Tickets")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let a = try await IntentLink.shared.analytics()
        let open = a.open ?? 0
        let closedToday = a.closedToday ?? 0
        var line = "You have \(open) open ticket\(open == 1 ? "" : "s")."
        if closedToday > 0 { line += " \(closedToday) closed today." }
        return .result(dialog: "\(line)")
    }
}
