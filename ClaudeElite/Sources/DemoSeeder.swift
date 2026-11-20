import Foundation
import SQLite3

private let SQLITE_TRANSIENT_SEED = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Turns the authored `DemoSeedData` content into real rows and files.
///
/// Safety model: this runs only when `DemoMode.isActive`, at which point every
/// store — and the private connection opened below — already resolves to the
/// demo container. There is no code path here that names the real support
/// directory or the real `~/.claude`, so the seeder cannot reach real data
/// even if it is called by mistake.
///
/// Sessions and events are written over a private sqlite connection rather
/// than through `SessionStore.ensureSession`, because that API stamps rows
/// with `Date()` and the demo needs a believable spread of timestamps across
/// the last month.
@MainActor
enum DemoSeeder {

    static func seedIfNeeded() {
        guard DemoMode.isActive else { return }
        guard !DemoMode.isSeeded else { seedExtrasIfNeeded(); return }

        // Touch the stores first so their schemas exist in the demo database
        // before the private connection starts inserting into those tables.
        _ = SessionStore.shared
        _ = ProjectStore.shared
        _ = TicketStore.shared

        seedPersona()
        seedHomeFiles()
        var turnsByProject: [String: [LinkableTurn]] = [:]
        let projectIds = seedProjectsAndSessions(turnsByProject: &turnsByProject)
        seedTickets(projectIds: projectIds, turnsByProject: turnsByProject)
        DemoSeedData.seedMisc()
        seedExtrasIfNeeded()

        ProjectStore.shared.loadAll()
        SessionStore.shared.loadSessions()
        TicketStore.shared.loadTickets()

        DemoMode.markSeeded()
    }

    // MARK: - Persona

    /// The account/profile panes read AuthManager, whose profile file also
    /// lives under the demo container — so this only ever overwrites the
    /// demo copy, never the real one.
    private static func seedPersona() {
        let auth = AuthManager.shared
        auth.displayName = "Avery Lindqvist"
        auth.preferredName = "Avery"
        auth.email = "avery.lindqvist@meridianvale.com"
        auth.workFunction = "Software engineering"
        auth.plan = .team
        auth.saveLocalProfile()
    }

    // MARK: - Claude home

    private static func seedHomeFiles() {
        let root = DemoMode.claudeHome
        let fm = FileManager.default
        for file in DemoSeedData.homeFiles {
            let dest = (root as NSString).appendingPathComponent(file.relativePath)
            try? fm.createDirectory(atPath: (dest as NSString).deletingLastPathComponent,
                                    withIntermediateDirectories: true)
            try? file.contents.write(toFile: dest, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Projects, sessions, events

    /// Returns the created project ids keyed by the authored project name, so
    /// the ticket pass can attach to the same projects.
    /// One conversational exchange, in the shape TicketStore links against.
    struct LinkableTurn {
        let sessionId: UUID
        let userEventId: UUID
        let assistantEventId: UUID
        let at: Date
    }

    private static func seedProjectsAndSessions(
        turnsByProject: inout [String: [LinkableTurn]]
    ) -> [String: UUID] {
        var db: OpaquePointer?
        let path = DemoMode.supportRoot.appendingPathComponent("sessions.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { return [:] }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)

        var ids: [String: UUID] = [:]

        for spec in DemoSeedData.projects {
            let project = ProjectStore.shared.createProject(
                name: spec.name, colorHex: spec.colorHex, isImplicit: false)
            ProjectStore.shared.addDirectory(spec.path, to: project.id, isPrimary: true)
            ids[spec.name] = project.id

            for session in spec.sessions {
                let sid = UUID()
                let start = Date().addingTimeInterval(-86_400 * session.daysAgo)
                let cost = session.turns.reduce(0) { $0 + $1.costUsd }

                // Each turn advances the clock by a couple of minutes so the
                // transcript reads as a real conversation rather than a batch.
                var clock = start
                var events: [(kind: String, text: String, tool: String?, input: String?,
                              useId: String?, model: String?, stats: String?, at: Date)] = []

                for turn in session.turns {
                    events.append((kind: "userMessage", text: turn.user, tool: nil, input: nil,
                                   useId: nil, model: nil, stats: nil, at: clock))
                    clock.addTimeInterval(Double.random(in: 6...40))

                    for tool in turn.tools {
                        let useId = "toolu_" + UUID().uuidString.prefix(16).lowercased()
                        events.append((kind: "toolUse", text: "", tool: tool.name, input: tool.input,
                                       useId: useId, model: nil, stats: nil, at: clock))
                        clock.addTimeInterval(Double.random(in: 1...9))
                        if !tool.output.isEmpty {
                            events.append((kind: "toolResult", text: tool.output, tool: tool.name,
                                           input: nil, useId: useId, model: nil, stats: nil, at: clock))
                            clock.addTimeInterval(Double.random(in: 1...5))
                        }
                    }

                    events.append((kind: "assistantText", text: turn.assistant, tool: nil, input: nil,
                                   useId: nil, model: turn.model, stats: nil, at: clock))
                    clock.addTimeInterval(Double.random(in: 2...8))

                    let stats: [String: Any] = [
                        "p": turn.inputTokens,
                        "r": turn.outputTokens,
                        "c": Int(Double(turn.inputTokens) * Double.random(in: 0.4...3.1)),
                        "t": turn.tools.count,
                        "w": Double.random(in: 4...52),
                        "n": 1
                    ]
                    let statsJson = (try? JSONSerialization.data(withJSONObject: stats))
                        .flatMap { String(data: $0, encoding: .utf8) }
                    events.append((kind: "turnResult", text: String(format: "$%.4f", turn.costUsd),
                                   tool: nil, input: nil,
                                   useId: nil, model: turn.model, stats: statsJson, at: clock))
                    clock.addTimeInterval(Double.random(in: 40...900))
                }

                let lastAt = events.last?.at ?? start
                insertSession(db, id: sid, title: session.title, workingDir: spec.path,
                              projectId: project.id, createdAt: start, updatedAt: lastAt, cost: cost)
                var pendingUser: (id: UUID, at: Date)?
                for e in events {
                    let eid = insertEvent(db, sessionId: sid, kind: e.kind, text: e.text,
                                          tool: e.tool, input: e.input, useId: e.useId,
                                          model: e.model, stats: e.stats, at: e.at)
                    guard let eid else { continue }
                    // Pair each user message with the assistant reply that
                    // closes it; tool traffic in between is not linkable.
                    if e.kind == "userMessage" {
                        pendingUser = (eid, e.at)
                    } else if e.kind == "assistantText", let u = pendingUser {
                        turnsByProject[spec.name, default: []].append(
                            LinkableTurn(sessionId: sid, userEventId: u.id,
                                         assistantEventId: eid, at: u.at))
                        pendingUser = nil
                    }
                }
            }
        }
        return ids
    }

    private static func insertSession(_ db: OpaquePointer?, id: UUID, title: String,
                                      workingDir: String, projectId: UUID,
                                      createdAt: Date, updatedAt: Date, cost: Double) {
        let sql = """
        INSERT OR REPLACE INTO sessions(id, title, working_dir, created_at, updated_at,
                                        total_cost, config_json, project_id)
        VALUES (?, ?, ?, ?, ?, ?, '', ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_bind_text(stmt, 2, title, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_bind_text(stmt, 3, workingDir, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_bind_double(stmt, 4, createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 5, updatedAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 6, cost)
        sqlite3_bind_text(stmt, 7, projectId.uuidString, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_step(stmt)
    }

    @discardableResult
    private static func insertEvent(_ db: OpaquePointer?, sessionId: UUID, kind: String,
                                    text: String, tool: String?, input: String?, useId: String?,
                                    model: String?, stats: String?, at: Date) -> UUID? {
        let sql = """
        INSERT INTO events(id, session_id, kind, timestamp, text, tool_name, tool_input,
                           tool_use_id, is_error, model, raw, stream_uuid, stats)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, NULL, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let eventId = UUID()
        sqlite3_bind_text(stmt, 1, eventId.uuidString, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_bind_text(stmt, 2, sessionId.uuidString, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_bind_text(stmt, 3, kind, -1, SQLITE_TRANSIENT_SEED)
        sqlite3_bind_double(stmt, 4, at.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, text, -1, SQLITE_TRANSIENT_SEED)
        bindOptional(stmt, 6, tool)
        bindOptional(stmt, 7, input)
        bindOptional(stmt, 8, useId)
        bindOptional(stmt, 9, model)
        // stream_uuid must be unique per session; a fresh UUID keeps the
        // dedup index happy without pretending these came off a real stream.
        sqlite3_bind_text(stmt, 10, UUID().uuidString, -1, SQLITE_TRANSIENT_SEED)
        bindOptional(stmt, 11, stats)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return nil }
        return eventId
    }

    private static func bindOptional(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT_SEED)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    // MARK: - Tickets

    /// The two content files were authored independently: projects use repo
    /// names, tickets use the human-facing project names. Same nine things.
    private static let ticketProjectAliases: [String: String] = [
        "Aurora Campaign Site": "halcyon-microsite",
        "Vale Design System": "vale-design-system",
        "Asset Pipeline": "asset-forge",
        "Client Insights Dashboard": "northwind-analytics",
        "Contentful Bridge": "stellar-cms-bridge",
        "Pitch Deck Generator": "pitchsmith",
        "Email Template Builder": "envelope-studio",
        "Media Mix Model": "mediamix",
        "Accessibility Audit Kit": "axe-sweep"
    ]

    private static func seedTickets(projectIds: [String: UUID],
                                    turnsByProject: [String: [LinkableTurn]]) {
        guard !projectIds.isEmpty else { return }
        // Deterministic fallback order for any authored ticket whose
        // projectName doesn't match a seeded project.
        let fallback = projectIds.keys.sorted().compactMap { projectIds[$0] }
        var cursor = 0

        var db: OpaquePointer?
        let path = DemoMode.supportRoot.appendingPathComponent("sessions.sqlite").path
        sqlite3_open(path, &db)
        defer { sqlite3_close(db) }

        var turnCursor: [String: Int] = [:]

        for spec in DemoSeedData.tickets {
            let pid: UUID
            let resolved = ticketProjectAliases[spec.projectName] ?? spec.projectName
            if let matched = projectIds[resolved] {
                pid = matched
            } else {
                pid = fallback[cursor % fallback.count]
                cursor += 1
            }

            // Unknown raw values degrade to a sane default rather than
            // dropping the ticket — the authored content and the enums can
            // drift independently.
            let kind = TicketStore.Kind(rawValue: spec.kind) ?? .task
            let priority = TicketStore.Priority(rawValue: spec.priority) ?? .med
            let status = TicketStore.Status(rawValue: spec.status) ?? .open

            let ticket = TicketStore.shared.createTicket(
                projectId: pid, kind: kind, title: spec.title,
                description: spec.description, priority: priority)

            // createTicket always stamps `now` and status `open`; rewrite both
            // so the backlog has history and a realistic status mix.
            let created = Date().addingTimeInterval(-86_400 * spec.createdDaysAgo)
            let updated = created.addingTimeInterval(
                Double.random(in: 0...(86_400 * spec.createdDaysAgo * 0.8 + 3600)))
            let closed: Double? = (status == .closed || status == .wontfix)
                ? updated.timeIntervalSince1970 : nil

            var stmt: OpaquePointer?
            let sql = """
            UPDATE tickets SET status=?, created_at=?, updated_at=?, closed_at=? WHERE id=?;
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, status.rawValue, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_bind_double(stmt, 2, created.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 3, updated.timeIntervalSince1970)
                if let closed { sqlite3_bind_double(stmt, 4, closed) } else { sqlite3_bind_null(stmt, 4) }
                sqlite3_bind_text(stmt, 5, ticket.id.uuidString, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)

            linkTurns(db, ticket: ticket, projectName: resolved,
                      turnsByProject: turnsByProject, cursor: &turnCursor)
        }
    }

    /// Attach a few real exchanges to each ticket so the detail pane shows
    /// message counts, session counts, activity dates and a cost rollup
    /// instead of zeroes. `attached_at` is written as the turn's own timestamp
    /// rather than now, so "first/last activity" reads as history.
    private static func linkTurns(_ db: OpaquePointer?,
                                  ticket: TicketStore.Ticket,
                                  projectName: String,
                                  turnsByProject: [String: [LinkableTurn]],
                                  cursor: inout [String: Int]) {
        guard let pool = turnsByProject[projectName], !pool.isEmpty else { return }

        // 2-5 consecutive exchanges, walking the project's transcripts so
        // sibling tickets cite different conversations.
        let count = min(Int.random(in: 2...5), pool.count)
        let start = (cursor[projectName] ?? 0) % pool.count
        cursor[projectName] = start + count

        let sql = """
        INSERT OR IGNORE INTO ticket_events(id, ticket_id, session_id, event_id, role, attached_at)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        for offset in 0..<count {
            let turn = pool[(start + offset) % pool.count]
            for (eventId, role) in [(turn.userEventId, "user"),
                                    (turn.assistantEventId, "assistant")] {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
                sqlite3_bind_text(stmt, 1, UUID().uuidString, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_bind_text(stmt, 2, ticket.id.uuidString, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_bind_text(stmt, 3, turn.sessionId.uuidString, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_bind_text(stmt, 4, eventId.uuidString, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_bind_text(stmt, 5, role, -1, SQLITE_TRANSIENT_SEED)
                sqlite3_bind_double(stmt, 6, turn.at.timeIntervalSince1970)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }
}
