import Foundation
import AppIntents

// MARK: - Project

/// A ClaudeElite project folder, exposed to Siri/Shortcuts so a phrase like
/// "start a session in coin listings" resolves the right project.
struct ProjectEntity: AppEntity, Identifiable {
    let id: String
    let name: String
    let path: String?
    /// Finder folder/app-bundle icon PNG, so the Siri picker shows the same
    /// glyph as the Mac sidebar. Only populated for list/picker queries.
    var iconData: Data?
    /// Newest chat activity timestamp — used to sort the picker.
    var lastActivity: Double?

    init(id: String, name: String, path: String?,
         iconData: Data? = nil, lastActivity: Double? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.iconData = iconData
        self.lastActivity = lastActivity
    }

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Project"
    static var defaultQuery = ProjectQuery()

    var displayRepresentation: DisplayRepresentation {
        let image: DisplayRepresentation.Image = iconData.map { .init(data: $0) }
            ?? .init(systemName: "folder.fill")
        return DisplayRepresentation(title: "\(name)",
                                     subtitle: path.map { "\($0)" },
                                     image: image)
    }
}

struct ProjectQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ProjectEntity] {
        try await IntentLink.shared.projectEntities(ids: identifiers)
    }

    func entities(matching string: String) async throws -> [ProjectEntity] {
        try await IntentLink.shared.projectEntitiesForPicker(matching: string)
    }

    func suggestedEntities() async throws -> [ProjectEntity] {
        try await IntentLink.shared.projectEntitiesForPicker()
    }
}

// MARK: - Session

/// A chat session (thread) on the Mac.
struct SessionEntity: AppEntity, Identifiable {
    let id: String
    let title: String
    let folder: String?

    init(id: String, title: String, folder: String?) {
        self.id = id
        self.title = title
        self.folder = folder
    }

    init(from t: ThreadSummary) {
        self.id = t.id
        self.title = t.displayTitle
        self.folder = t.workingDir.map { ($0 as NSString).lastPathComponent }
    }

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Session"
    static var defaultQuery = SessionQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)",
                              subtitle: folder.map { "\($0)" })
    }
}

struct SessionQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [SessionEntity] {
        try await IntentLink.shared.sessionEntities(ids: identifiers)
    }

    func entities(matching string: String) async throws -> [SessionEntity] {
        try await IntentLink.shared.sessionEntities(limit: 40, query: string)
    }

    func suggestedEntities() async throws -> [SessionEntity] {
        try await IntentLink.shared.sessionEntities(limit: 15)
    }
}

// MARK: - Ticket

struct TicketEntity: AppEntity, Identifiable {
    let id: String
    let shortId: String
    let title: String
    let statusLabel: String?

    init(id: String, shortId: String, title: String, statusLabel: String?) {
        self.id = id
        self.shortId = shortId
        self.title = title
        self.statusLabel = statusLabel
    }

    init(from t: Ticket) {
        self.id = t.id
        self.shortId = t.shortId
        self.title = t.title
        self.statusLabel = t.statusLabel
    }

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Ticket"
    static var defaultQuery = TicketQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)",
                              subtitle: statusLabel.map { "\($0)" })
    }
}

struct TicketQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [TicketEntity] {
        try await IntentLink.shared.ticketEntities(ids: identifiers)
    }

    func entities(matching string: String) async throws -> [TicketEntity] {
        try await IntentLink.shared.ticketEntities(status: "open", query: string)
    }

    func suggestedEntities() async throws -> [TicketEntity] {
        try await IntentLink.shared.ticketEntities(status: "open")
    }
}

// MARK: - AppEnum conformance for ticket kind / priority

extension TicketKind: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Ticket Kind"
    static var caseDisplayRepresentations: [TicketKind: DisplayRepresentation] {
        [.task: "Task", .bug: "Bug", .feature: "Feature",
         .improvement: "Improvement", .chore: "Chore", .security: "Security"]
    }
}

extension TicketPriority: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Priority"
    static var caseDisplayRepresentations: [TicketPriority: DisplayRepresentation] {
        [.critical: "Critical", .high: "High", .med: "Medium", .low: "Low"]
    }
}
