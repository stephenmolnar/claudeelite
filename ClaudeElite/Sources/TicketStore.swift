import Foundation
import SQLite3
import SwiftUI

/// Unified bug + feature tracker scoped to projects. Tickets carry a short
/// human id (BUG-a4f2 / FEAT-a4f2), full metadata, and a many-to-many link
/// to ChatEvents — so every user prompt or assistant reply tagged with a
/// ticket is indexed for later lookup, evidence gathering, and stats.
@MainActor
@Observable final class TicketStore {
    static let shared = TicketStore()

    private var db: OpaquePointer?

    /// All known tickets. Refreshed on every mutation.
    var tickets: [Ticket] = []
    /// Ticket ids currently "sticky" (carry over to subsequent sends) per session.
    var stickyTickets: [UUID: [UUID]] = [:]

    enum Kind: String, Codable, CaseIterable {
        case bug
        case feature
        case improvement
        case refactor
        case performance
        case security
        case docs
        case test
        case chore
        case task
        case spike
        case techDebt = "tech_debt"
        case incident
        case question

        var label: String {
            switch self {
            case .bug:         return "Bug"
            case .feature:     return "Feature"
            case .improvement: return "Improvement"
            case .refactor:    return "Refactor"
            case .performance: return "Performance"
            case .security:    return "Security"
            case .docs:        return "Docs"
            case .test:        return "Test"
            case .chore:       return "Chore"
            case .task:        return "Task"
            case .spike:       return "Spike"
            case .techDebt:    return "Tech debt"
            case .incident:    return "Incident"
            case .question:    return "Question"
            }
        }

        var symbol: String {
            switch self {
            case .bug:         return "ant.fill"
            case .feature:     return "sparkles"
            case .improvement: return "wand.and.stars"
            case .refactor:    return "arrow.triangle.2.circlepath"
            case .performance: return "speedometer"
            case .security:    return "lock.shield.fill"
            case .docs:        return "book.closed.fill"
            case .test:        return "testtube.2"
            case .chore:       return "checklist"
            case .task:        return "square.grid.2x2"
            case .spike:       return "scope"
            case .techDebt:    return "tray.full.fill"
            case .incident:    return "exclamationmark.octagon.fill"
            case .question:    return "questionmark.bubble.fill"
            }
        }

        var prefix: String {
            switch self {
            case .bug:         return "BUG"
            case .feature:     return "FEAT"
            case .improvement: return "IMP"
            case .refactor:    return "RF"
            case .performance: return "PERF"
            case .security:    return "SEC"
            case .docs:        return "DOC"
            case .test:        return "TEST"
            case .chore:       return "CHORE"
            case .task:        return "TASK"
            case .spike:       return "SPIKE"
            case .techDebt:    return "DEBT"
            case .incident:    return "INC"
            case .question:    return "Q"
            }
        }

        var tint: Color {
            switch self {
            case .bug:         return Color(hex: "E26B6B")
            case .feature:     return Color(hex: "6BA3E0")
            case .improvement: return Color(hex: "5FB56B")
            case .refactor:    return Color(hex: "9B7EDE")
            case .performance: return Color(hex: "4FC3B2")
            case .security:    return Color(hex: "C678DD")
            case .docs:        return Color(hex: "D4A574")
            case .test:        return Color(hex: "56B6C2")
            case .chore:       return Color(hex: "8FA96E")
            case .task:        return Color(hex: "8A8278")
            case .spike:       return Color(hex: "E0A84B")
            case .techDebt:    return Color(hex: "C9825A")
            case .incident:    return Color(hex: "C0392B")
            case .question:    return Color(hex: "F18CAB")
            }
        }

        /// Short blurb shown in the picker so devs know when to use which kind.
        var tagline: String {
            switch self {
            case .bug:         return "Something is broken or misbehaving"
            case .feature:     return "New user-visible capability"
            case .improvement: return "Enhancement to an existing feature"
            case .refactor:    return "Internal restructuring, no behavior change"
            case .performance: return "Speed, latency, memory, or resource usage"
            case .security:    return "Vuln, auth, data exposure, dependency CVE"
            case .docs:        return "README, code comments, help text"
            case .test:        return "Add or fix tests / flakiness"
            case .chore:       return "Maintenance — deps, tooling, config"
            case .task:        return "General engineering task"
            case .spike:       return "Time-boxed research / proof of concept"
            case .techDebt:    return "Cleanup of known debt or TODOs"
            case .incident:    return "Production incident / postmortem"
            case .question:    return "Open question for discussion"
            }
        }
    }

    enum Status: String, Codable, CaseIterable {
        case open, inProgress = "in_progress", closed, wontfix
        var label: String {
            switch self {
            case .open:       return "Open"
            case .inProgress: return "In progress"
            case .closed:     return "Closed"
            case .wontfix:    return "Won't fix"
            }
        }
        var tint: Color {
            switch self {
            case .open:       return Color(hex: "E0A84B")
            case .inProgress: return Color(hex: "6BA3E0")
            case .closed:     return Color(hex: "5FB56B")
            case .wontfix:    return Color(hex: "8A8278")
            }
        }
        var symbol: String {
            switch self {
            case .open:       return "circle"
            case .inProgress: return "arrow.triangle.2.circlepath"
            case .closed:     return "checkmark.circle.fill"
            case .wontfix:    return "minus.circle"
            }
        }
    }

    enum Priority: String, Codable, CaseIterable {
        case low, med, high, critical
        var label: String { rawValue.capitalized }
        var tint: Color {
            switch self {
            case .low:      return Color(hex: "5FB56B")
            case .med:      return Color(hex: "E0A84B")
            case .high:     return Color(hex: "E26B6B")
            case .critical: return Color(hex: "C678DD")
            }
        }
    }

    struct Ticket: Identifiable, Equatable {
        let id: UUID
        let projectId: UUID
        var shortId: String
        var kind: Kind
        var title: String
        var description: String
        var status: Status
        var priority: Priority
        var createdAt: Date
        var updatedAt: Date
        var closedAt: Date?
    }

    struct LinkedEvent: Identifiable, Equatable {
        let id: UUID
        let ticketId: UUID
        let sessionId: UUID
        let eventId: UUID
        let role: String
        let attachedAt: Date
    }

    struct Stats {
        var messageCount: Int
        var userMessageCount: Int
        var assistantMessageCount: Int
        var sessionCount: Int
        var attachmentCount: Int
        var firstActivity: Date?
        var lastActivity: Date?
        var durationSeconds: TimeInterval
        /// Sum of every turn (UsageStore.Entry) that contains at least one event
        /// linked to this ticket. Counts each turn once even if multiple of its
        /// events are linked.
        var totalCostUsd: Double = 0
        /// Cost broken out by Claude model id for the model-mix chart in the
        /// ticket detail pane.
        var costByModel: [String: Double] = [:]
        /// Whether any contributing turn's cost was a list-price estimate
        /// rather than Anthropic's reported total — drives the "~" prefix.
        var costAnyEstimated: Bool = false
        /// Number of distinct turns billed against this ticket.
        var billedTurns: Int = 0
    }

    private var dbPath: String {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("sessions.sqlite").path
    }

    init() {
        openDb()
        createSchema()
        loadTickets()
    }

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[TicketStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)
    }

    private func createSchema() {
        let tickets = """
        CREATE TABLE IF NOT EXISTS tickets (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            short_id TEXT NOT NULL UNIQUE,
            kind TEXT NOT NULL DEFAULT 'bug',
            title TEXT NOT NULL,
            description TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'open',
            priority TEXT NOT NULL DEFAULT 'med',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            closed_at REAL
        );
        CREATE INDEX IF NOT EXISTS idx_tickets_project ON tickets(project_id, status);
        """
        let events = """
        CREATE TABLE IF NOT EXISTS ticket_events (
            id TEXT PRIMARY KEY,
            ticket_id TEXT NOT NULL,
            session_id TEXT NOT NULL,
            event_id TEXT NOT NULL,
            role TEXT NOT NULL,
            attached_at REAL NOT NULL,
            UNIQUE(ticket_id, event_id),
            FOREIGN KEY(ticket_id) REFERENCES tickets(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_tkevt_ticket ON ticket_events(ticket_id);
        CREATE INDEX IF NOT EXISTS idx_tkevt_event ON ticket_events(event_id);
        CREATE INDEX IF NOT EXISTS idx_tkevt_session ON ticket_events(session_id);
        """
        sqlite3_exec(db, tickets, nil, nil, nil)
        sqlite3_exec(db, events, nil, nil, nil)
    }

    // MARK: - Load

    func loadTickets() {
        tickets.removeAll()
        let sql = """
        SELECT id, project_id, short_id, kind, title, description, status,
               priority, created_at, updated_at, closed_at
        FROM tickets ORDER BY
            CASE status WHEN 'open' THEN 0 WHEN 'in_progress' THEN 1
                        WHEN 'wontfix' THEN 2 WHEN 'closed' THEN 3 END,
            updated_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let pidStr = String(cString: sqlite3_column_text(stmt, 1))
            let shortId = String(cString: sqlite3_column_text(stmt, 2))
            let kindStr = String(cString: sqlite3_column_text(stmt, 3))
            let title = String(cString: sqlite3_column_text(stmt, 4))
            let desc = String(cString: sqlite3_column_text(stmt, 5))
            let statusStr = String(cString: sqlite3_column_text(stmt, 6))
            let priStr = String(cString: sqlite3_column_text(stmt, 7))
            let createdAt = sqlite3_column_double(stmt, 8)
            let updatedAt = sqlite3_column_double(stmt, 9)
            let closedAt = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10)
            guard let id = UUID(uuidString: idStr),
                  let pid = UUID(uuidString: pidStr) else { continue }
            tickets.append(Ticket(
                id: id, projectId: pid,
                shortId: shortId,
                kind: Kind(rawValue: kindStr) ?? .bug,
                title: title, description: desc,
                status: Status(rawValue: statusStr) ?? .open,
                priority: Priority(rawValue: priStr) ?? .med,
                createdAt: Date(timeIntervalSince1970: createdAt),
                updatedAt: Date(timeIntervalSince1970: updatedAt),
                closedAt: closedAt.map { Date(timeIntervalSince1970: $0) }
            ))
        }
    }

    // MARK: - Lookups

    func ticket(id: UUID) -> Ticket? { tickets.first(where: { $0.id == id }) }
    func tickets(in projectId: UUID) -> [Ticket] {
        tickets.filter { $0.projectId == projectId }
    }
    func openTickets(in projectId: UUID) -> [Ticket] {
        tickets.filter { $0.projectId == projectId && ($0.status == .open || $0.status == .inProgress) }
    }
    func openCount(in projectId: UUID) -> Int { openTickets(in: projectId).count }

    // MARK: - Mutations

    @discardableResult
    func createTicket(projectId: UUID, kind: Kind, title: String, description: String = "",
                      priority: Priority = .med) -> Ticket {
        let id = UUID()
        let shortId = generateShortId(kind: kind)
        let now = Date()
        let ticket = Ticket(
            id: id, projectId: projectId, shortId: shortId,
            kind: kind, title: title, description: description,
            status: .open, priority: priority,
            createdAt: now, updatedAt: now, closedAt: nil
        )
        exec("""
            INSERT INTO tickets(id, project_id, short_id, kind, title, description,
                                status, priority, created_at, updated_at, closed_at)
            VALUES (?, ?, ?, ?, ?, ?, 'open', ?, ?, ?, NULL);
            """, binds: [
                .text(id.uuidString), .text(projectId.uuidString), .text(shortId),
                .text(kind.rawValue), .text(title), .text(description),
                .text(priority.rawValue),
                .double(now.timeIntervalSince1970),
                .double(now.timeIntervalSince1970)
            ])
        loadTickets()
        TicketEventBus.shared.publish(
            TicketEventBus.builtForTicket(ticket, type: .ticketCreated)
        )
        return ticket
    }

    func updateTicket(_ id: UUID,
                      title: String? = nil,
                      description: String? = nil,
                      kind: Kind? = nil,
                      priority: Priority? = nil,
                      status: Status? = nil) {
        guard var t = ticket(id: id) else { return }
        var changed: [String] = []
        if let title, title != t.title { t.title = title; changed.append("title") }
        if let description, description != t.description { t.description = description; changed.append("description") }
        if let kind, kind != t.kind { t.kind = kind; changed.append("kind") }
        if let priority, priority != t.priority { t.priority = priority; changed.append("priority") }
        if let status, status != t.status {
            t.status = status
            changed.append("status")
            if status == .closed || status == .wontfix {
                t.closedAt = Date()
            } else {
                t.closedAt = nil
            }
        }
        t.updatedAt = Date()
        exec("""
            UPDATE tickets SET title=?, description=?, kind=?, priority=?, status=?,
                              updated_at=?, closed_at=?
            WHERE id=?;
            """, binds: [
                .text(t.title), .text(t.description), .text(t.kind.rawValue),
                .text(t.priority.rawValue), .text(t.status.rawValue),
                .double(t.updatedAt.timeIntervalSince1970),
                t.closedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                .text(id.uuidString)
            ])
        loadTickets()
        if !changed.isEmpty {
            TicketEventBus.shared.publish(
                TicketEventBus.builtForTicket(t, type: .ticketUpdated, changed: changed)
            )
        }
    }

    func deleteTicket(_ id: UUID) {
        let snapshot = ticket(id: id)
        exec("DELETE FROM tickets WHERE id=?;", binds: [.text(id.uuidString)])
        loadTickets()
        // Clear from sticky state
        for (sid, list) in stickyTickets {
            stickyTickets[sid] = list.filter { $0 != id }
        }
        if let t = snapshot {
            TicketEventBus.shared.publish(TicketEventBus.builtForDelete(t))
        }
    }

    // MARK: - Ticket <-> event linking

    /// Attach a set of tickets to a chat event. Safe to call repeatedly.
    func attachEvent(_ eventId: UUID, sessionId: UUID, role: String,
                     ticketIds: [UUID]) {
        attachEvents([(id: eventId, role: role)], sessionId: sessionId, ticketIds: ticketIds)
    }

    /// Batch-attach many events to a set of tickets in a single transaction.
    /// Single-event callers go through this too so there's one code path.
    /// Per-call `loadTickets()` on a 100-event attach storms @Observable
    /// which is what triggered BUG-44a3 — batching lets 116 events land as
    /// one commit and one UI refresh.
    func attachEvents(_ events: [(id: UUID, role: String)],
                      sessionId: UUID, ticketIds: [UUID]) {
        guard !ticketIds.isEmpty, !events.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
        var inserted = 0
        for (eventId, role) in events {
            for tid in ticketIds {
                exec("""
                    INSERT OR IGNORE INTO ticket_events(id, ticket_id, session_id, event_id, role, attached_at)
                    VALUES (?, ?, ?, ?, ?, ?);
                    """, binds: [
                        .text(UUID().uuidString),
                        .text(tid.uuidString),
                        .text(sessionId.uuidString),
                        .text(eventId.uuidString),
                        .text(role),
                        .double(now)
                    ])
                inserted += Int(sqlite3_changes(db))
            }
        }
        for tid in ticketIds {
            exec("UPDATE tickets SET updated_at=? WHERE id=?;",
                 binds: [.double(now), .text(tid.uuidString)])
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        NSLog("[ce.attachEvents] events=%d tickets=%d inserted=%d",
              events.count, ticketIds.count, inserted)
        loadTickets()
        for tid in ticketIds {
            for (eventId, role) in events {
                TicketEventBus.shared.publish(
                    TicketEventBus.builtForAttach(
                        ticketId: tid, sessionId: sessionId,
                        eventId: eventId, role: role
                    )
                )
            }
        }
    }

    /// Fetch every event attached to a ticket, ordered by attachment time.
    func linkedEvents(for ticketId: UUID) -> [LinkedEvent] {
        let sql = """
        SELECT id, ticket_id, session_id, event_id, role, attached_at
        FROM ticket_events WHERE ticket_id=? ORDER BY attached_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, ticketId.uuidString, -1, SQLITE_TRANSIENT)
        var out: [LinkedEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) ?? UUID()
            let tid = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 1))) ?? UUID()
            let sid = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 2))) ?? UUID()
            let eid = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 3))) ?? UUID()
            let role = String(cString: sqlite3_column_text(stmt, 4))
            let ts = sqlite3_column_double(stmt, 5)
            out.append(.init(id: id, ticketId: tid, sessionId: sid, eventId: eid,
                             role: role, attachedAt: Date(timeIntervalSince1970: ts)))
        }
        return out
    }

    /// Which tickets does this event carry?
    func tickets(forEvent eventId: UUID) -> [Ticket] {
        let sql = """
        SELECT t.id FROM tickets t
        JOIN ticket_events te ON te.ticket_id = t.id
        WHERE te.event_id = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, eventId.uuidString, -1, SQLITE_TRANSIENT)
        var ids: [UUID] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) {
                ids.append(id)
            }
        }
        return ids.compactMap { id in tickets.first(where: { $0.id == id }) }
    }

    func unlinkEvent(_ eventId: UUID, from ticketId: UUID) {
        exec("DELETE FROM ticket_events WHERE event_id=? AND ticket_id=?;",
             binds: [.text(eventId.uuidString), .text(ticketId.uuidString)])
    }

    /// Find ticket UUIDs whose shortId (e.g. "BUG-c219") appears in `text`.
    /// Used to recover ticket attachment from a user message's
    /// "[Ticket context]" banner when in-memory sticky state has been lost
    /// (app restart) or was never set (banner came from outside the app).
    func ticketIds(matchingShortIdsIn text: String) -> [UUID] {
        guard text.contains("[Ticket context]") else { return [] }
        let pattern = "\\b[A-Z]{2,8}-[A-Za-z0-9]{3,8}\\b"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out: [UUID] = []
        var seen = Set<String>()
        for m in matches {
            let s = ns.substring(with: m.range)
            if seen.insert(s).inserted, let t = tickets.first(where: { $0.shortId == s }) {
                out.append(t.id)
            }
        }
        return out
    }

    // MARK: - Stats

    func stats(for ticketId: UUID) -> Stats {
        var userCount = 0
        var assistantCount = 0
        var sessionIds: Set<UUID> = []
        var firstTs: Date?
        var lastTs: Date?
        let links = linkedEvents(for: ticketId)
        for l in links {
            if l.role == "user" { userCount += 1 } else { assistantCount += 1 }
            sessionIds.insert(l.sessionId)
            if firstTs == nil || l.attachedAt < firstTs! { firstTs = l.attachedAt }
            if lastTs == nil || l.attachedAt > lastTs! { lastTs = l.attachedAt }
        }
        // Attachment count — scan linked user events' text for "@" prefixed paths.
        var attachmentCount = 0
        for l in links where l.role == "user" {
            let paths = Self.extractAttachmentPaths(for: l.eventId)
            attachmentCount += paths.count
        }
        let durationSeconds: TimeInterval = {
            guard let t = ticket(id: ticketId) else { return 0 }
            let end = t.closedAt ?? Date()
            return end.timeIntervalSince(t.createdAt)
        }()
        let cost = costSummary(for: links)
        return Stats(
            messageCount: userCount + assistantCount,
            userMessageCount: userCount,
            assistantMessageCount: assistantCount,
            sessionCount: sessionIds.count,
            attachmentCount: attachmentCount,
            firstActivity: firstTs,
            lastActivity: lastTs,
            durationSeconds: durationSeconds,
            totalCostUsd: cost.total,
            costByModel: cost.byModel,
            costAnyEstimated: cost.anyEstimated,
            billedTurns: cost.turns
        )
    }

    /// Convenience: compute just the cost rollup without the rest of stats.
    func cost(for ticketId: UUID) -> (total: Double, byModel: [String: Double], anyEstimated: Bool, turns: Int) {
        costSummary(for: linkedEvents(for: ticketId))
    }

    /// Batch cost rollup for every ticket. Loads each session's events
    /// exactly once instead of once-per-ticket — turns the analytics pane
    /// from O(tickets × sessions × events) into O(sessions × events) total.
    /// Result is keyed by ticket UUID; tickets with no billed turns are absent.
    func costBatchAll() -> [UUID: (total: Double, byModel: [String: Double], anyEstimated: Bool, turns: Int)] {
        let allLinks = allLinkedEvents()
        guard !allLinks.isEmpty else { return [:] }
        // 1) Load every needed session's events once.
        let sessionIds = Set(allLinks.map(\.sessionId))
        var eventsBySession: [UUID: [ChatEvent]] = [:]
        for sid in sessionIds {
            eventsBySession[sid] = SessionStore.shared.loadEvents(for: sid)
        }
        // 2) For each link, find the next turnResult after the linked event in
        // its session. Build (ticketId → set of turn-result event ids).
        var turnIdsByTicket: [UUID: Set<UUID>] = [:]
        for link in allLinks {
            guard let events = eventsBySession[link.sessionId] else { continue }
            guard let idx = events.firstIndex(where: { $0.id == link.eventId }) else { continue }
            for j in idx..<events.count where events[j].kind == .turnResult {
                turnIdsByTicket[link.ticketId, default: []].insert(events[j].id)
                break
            }
        }
        // 3) Roll up cost per ticket.
        var out: [UUID: (total: Double, byModel: [String: Double], anyEstimated: Bool, turns: Int)] = [:]
        for (tid, turnIds) in turnIdsByTicket {
            out[tid] = UsageStore.shared.costByEventIds(turnIds)
        }
        return out
    }

    /// All ticket↔event links (for batch rollups).
    private func allLinkedEvents() -> [LinkedEvent] {
        let sql = """
        SELECT id, ticket_id, session_id, event_id, role, attached_at
        FROM ticket_events ORDER BY attached_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [LinkedEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) ?? UUID()
            let tid = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 1))) ?? UUID()
            let sid = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 2))) ?? UUID()
            let eid = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 3))) ?? UUID()
            let role = String(cString: sqlite3_column_text(stmt, 4))
            let ts = sqlite3_column_double(stmt, 5)
            out.append(.init(id: id, ticketId: tid, sessionId: sid, eventId: eid,
                             role: role, attachedAt: Date(timeIntervalSince1970: ts)))
        }
        return out
    }

    /// Map each linked event to the turn it belongs to (the next turnResult
    /// in its session), then sum cost across the unique turn-result event ids.
    /// A turn appears once even if multiple of its events are linked.
    private func costSummary(for links: [LinkedEvent]) -> (total: Double, byModel: [String: Double], anyEstimated: Bool, turns: Int) {
        guard !links.isEmpty else { return (0, [:], false, 0) }
        let bySession = Dictionary(grouping: links, by: { $0.sessionId })
        var turnEventIds: Set<UUID> = []
        for (sid, sessionLinks) in bySession {
            let events = SessionStore.shared.loadEvents(for: sid)
            guard !events.isEmpty else { continue }
            // Index of the first turnResult event whose timestamp >= each link's event timestamp.
            // Linked events fire before the result lands, so walk forward from the link's index.
            let linkedEventIds = Set(sessionLinks.map(\.eventId))
            // Find each linked event's position, then the next turnResult after it.
            for (idx, evt) in events.enumerated() where linkedEventIds.contains(evt.id) {
                for j in idx..<events.count where events[j].kind == .turnResult {
                    turnEventIds.insert(events[j].id)
                    break
                }
            }
        }
        return UsageStore.shared.costByEventIds(turnEventIds)
    }

    /// Pull attachment file paths out of a ChatEvent's text body. The composer
    /// renders images as leading "@/abs/path" lines, so we scan for those.
    static func extractAttachmentPaths(for eventId: UUID) -> [String] {
        // Best-effort — re-read the event text from SessionStore.
        // Keeping this static avoids having to hold a DB handle here.
        // (We're on the main actor anyway.)
        let events = SessionStore.shared.sessions
            .compactMap { row -> UUID? in
                let e = SessionStore.shared.loadEvents(for: row.id).first(where: { $0.id == eventId })
                return e == nil ? nil : row.id
            }
        guard let sid = events.first else { return [] }
        guard let evt = SessionStore.shared.loadEvents(for: sid).first(where: { $0.id == eventId })
        else { return [] }
        var out: [String] = []
        for line in evt.text.split(whereSeparator: { $0.isNewline }) {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard s.hasPrefix("@/") else { continue }
            out.append(String(s.dropFirst()))  // strip leading @
        }
        return out
    }

    // MARK: - Sticky state (per session)

    /// Currently-attached tickets for a session (empty if none).
    func stickyIds(for sessionId: UUID) -> [UUID] {
        stickyTickets[sessionId] ?? []
    }

    func stick(_ ticketId: UUID, to sessionId: UUID) {
        var list = stickyTickets[sessionId] ?? []
        if !list.contains(ticketId) { list.append(ticketId) }
        stickyTickets[sessionId] = list
    }

    func unstick(_ ticketId: UUID, from sessionId: UUID) {
        stickyTickets[sessionId] = (stickyTickets[sessionId] ?? []).filter { $0 != ticketId }
    }

    func clearSticky(for sessionId: UUID) {
        stickyTickets.removeValue(forKey: sessionId)
    }

    // MARK: - Short id

    private func generateShortId(kind: Kind) -> String {
        for _ in 0..<32 {
            let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(4)).lowercased()
            let candidate = "\(kind.prefix)-\(hex)"
            if !tickets.contains(where: { $0.shortId == candidate }) { return candidate }
        }
        return "\(kind.prefix)-\(Int.random(in: 0..<0xFFFF).formatted(.number.grouping(.never)))"
    }

    // MARK: - SQL helpers

    private enum Bind {
        case text(String)
        case int(Int32)
        case double(Double)
        case null
    }

    private func exec(_ sql: String, binds: [Bind]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let v):  sqlite3_bind_int(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        sqlite3_step(stmt)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
