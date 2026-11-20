import Foundation
import SQLite3
import SwiftUI

/// SQLite-backed store for every event across every session. Full-text searchable.
/// Stored at ~/Library/Application Support/ClaudeElite/sessions.sqlite
@MainActor
@Observable final class SessionStore {
    static let shared = SessionStore()

    private var db: OpaquePointer?
    private let dbPath: String = {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("sessions.sqlite").path
    }()

    /// All known sessions, most-recently-updated first.
    var sessions: [SessionRow] = []
    /// Currently loaded live sessions keyed by id.
    var liveSessions: [UUID: ClaudeSession] = [:]

    struct SessionRow: Identifiable, Equatable {
        let id: UUID
        var title: String
        var workingDir: String
        var createdAt: Date
        var updatedAt: Date
        /// Most recent assistantText timestamp, or nil if the session has
        /// never received a reply.
        var lastReplyAt: Date?
        var totalCost: Double
        var projectId: UUID?
        /// Set when the most recent assistant message in the session was an
        /// `API Error: …` payload. Drives the red badge in the sidebar.
        var lastApiError: ApiErrorInfo?
    }

    /// Parsed shape of a `claude-cli` "API Error: {json}" assistant message.
    /// Surfaces in the sidebar so an at-a-glance scan reveals which sessions
    /// got an overload / rate-limit / 5xx on their last turn.
    struct ApiErrorInfo: Equatable, Hashable {
        let typeKey: String   // e.g. "overloaded_error"
        let httpCode: String  // e.g. "529"
        let label: String     // human-readable, e.g. "Overloaded"

        static func parse(from text: String) -> ApiErrorInfo? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("API Error") else { return nil }
            // Slice from the first '{' to the matching '}' so trailing junk
            // (occasionally appended by the CLI) doesn't break JSON parse.
            var typeKey = "unknown"
            if let braceStart = trimmed.firstIndex(of: "{"),
               let braceEnd = trimmed.lastIndex(of: "}"), braceEnd >= braceStart {
                let payload = String(trimmed[braceStart...braceEnd])
                if let data = payload.data(using: .utf8),
                   let any = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let inner = any["error"] as? [String: Any],
                       let t = inner["type"] as? String {
                        typeKey = t
                    } else if let t = any["type"] as? String, t != "error" {
                        typeKey = t
                    }
                }
            }
            return mapped(typeKey)
        }

        private static func mapped(_ typeKey: String) -> ApiErrorInfo {
            switch typeKey {
            case "overloaded_error":      return .init(typeKey: typeKey, httpCode: "529", label: "Overloaded")
            case "rate_limit_error":      return .init(typeKey: typeKey, httpCode: "429", label: "Rate limit")
            case "api_error":             return .init(typeKey: typeKey, httpCode: "500", label: "API error")
            case "invalid_request_error": return .init(typeKey: typeKey, httpCode: "400", label: "Bad request")
            case "authentication_error":  return .init(typeKey: typeKey, httpCode: "401", label: "Auth")
            case "permission_error":      return .init(typeKey: typeKey, httpCode: "403", label: "Forbidden")
            case "not_found_error":       return .init(typeKey: typeKey, httpCode: "404", label: "Not found")
            case "request_too_large":     return .init(typeKey: typeKey, httpCode: "413", label: "Too large")
            case "timeout_error":         return .init(typeKey: typeKey, httpCode: "408", label: "Timeout")
            default:                      return .init(typeKey: typeKey, httpCode: "ERR", label: typeKey)
            }
        }
    }

    init() {
        openDb()
        createSchema()
        loadSessions()
    }

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[SessionStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
    }

    private func createSchema() {
        let sessions = """
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            working_dir TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            total_cost REAL NOT NULL DEFAULT 0
        );
        """
        let events = """
        CREATE TABLE IF NOT EXISTS events (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            timestamp REAL NOT NULL,
            text TEXT NOT NULL,
            tool_name TEXT,
            tool_input TEXT,
            tool_use_id TEXT,
            is_error INTEGER NOT NULL DEFAULT 0,
            model TEXT,
            raw TEXT,
            FOREIGN KEY(session_id) REFERENCES sessions(id)
        );
        CREATE INDEX IF NOT EXISTS idx_events_session ON events(session_id, timestamp);
        CREATE INDEX IF NOT EXISTS idx_events_session_kind ON events(session_id, kind, timestamp);
        """
        let fts = """
        CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(
            text, tool_name, tool_input,
            content='events', content_rowid='rowid'
        );
        CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN
            INSERT INTO events_fts(rowid, text, tool_name, tool_input)
            VALUES (new.rowid, new.text, coalesce(new.tool_name,''), coalesce(new.tool_input,''));
        END;
        CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN
            INSERT INTO events_fts(events_fts, rowid, text, tool_name, tool_input)
            VALUES ('delete', old.rowid, old.text, coalesce(old.tool_name,''), coalesce(old.tool_input,''));
        END;
        """
        sqlite3_exec(db, sessions, nil, nil, nil)
        sqlite3_exec(db, events, nil, nil, nil)
        sqlite3_exec(db, fts, nil, nil, nil)
        // Additive migration: per-session config json (ignored error if column exists).
        sqlite3_exec(db, "ALTER TABLE sessions ADD COLUMN config_json TEXT NOT NULL DEFAULT '';", nil, nil, nil)
        // Additive migration: project grouping (mirrored in ProjectStore for redundancy).
        sqlite3_exec(db, "ALTER TABLE sessions ADD COLUMN project_id TEXT;", nil, nil, nil)
        // Cross-run dedup: every claude-cli stream line carries a top-level
        // `uuid`. We pin that on each row so a reattach-replay (saved tail
        // offset stale after a kill) can't re-append the same assistant
        // text / turnResult and double the bottom-of-response row.
        sqlite3_exec(db, "ALTER TABLE events ADD COLUMN stream_uuid TEXT;", nil, nil, nil)
        sqlite3_exec(db,
            "UPDATE events SET stream_uuid = json_extract(raw, '$.uuid') WHERE stream_uuid IS NULL AND raw IS NOT NULL;",
            nil, nil, nil)
        // Additive migration: per-turn signature stats (prompt/response/cache
        // tokens, tool calls, throughput, wall time) as a compact JSON blob so
        // the enriched signature survives reloads for both Claude and local
        // (guest) turns — the latter has no raw usage frame to re-parse.
        sqlite3_exec(db, "ALTER TABLE events ADD COLUMN stats TEXT;", nil, nil, nil)
        // Drop pre-existing duplicates so the unique index can be built.
        sqlite3_exec(db, """
            DELETE FROM events WHERE stream_uuid IS NOT NULL AND rowid NOT IN (
                SELECT MIN(rowid) FROM events
                WHERE stream_uuid IS NOT NULL
                GROUP BY session_id, stream_uuid
            );
        """, nil, nil, nil)
        sqlite3_exec(db, "DELETE FROM ticket_events WHERE event_id NOT IN (SELECT id FROM events);", nil, nil, nil)
        sqlite3_exec(db,
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_events_stream_uuid ON events(session_id, stream_uuid) WHERE stream_uuid IS NOT NULL;",
            nil, nil, nil)
    }

    // MARK: - Sessions

    func loadSessions() {
        var rows: [SessionRow] = []
        defer { sessions = rows }
        let sql = """
        SELECT s.id, s.title, s.working_dir, s.created_at, s.updated_at, s.total_cost, s.project_id,
               (SELECT MAX(e.timestamp) FROM events e
                WHERE e.session_id = s.id AND e.kind = 'assistantText') AS last_reply_at,
               (SELECT CASE WHEN e.text LIKE 'API Error%' THEN e.text END FROM events e
                WHERE e.session_id = s.id AND e.kind = 'assistantText'
                ORDER BY e.timestamp DESC LIMIT 1) AS last_reply_error
        FROM sessions s
        ORDER BY s.updated_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let wd = String(cString: sqlite3_column_text(stmt, 2))
            let createdTs = sqlite3_column_double(stmt, 3)
            let ts = sqlite3_column_double(stmt, 4)
            let cost = sqlite3_column_double(stmt, 5)
            let pidStr = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
            let pid = pidStr.flatMap(UUID.init(uuidString:))
            // last_reply_at is NULL for sessions with no assistant replies yet.
            let replyAt: Date? = {
                if sqlite3_column_type(stmt, 7) == SQLITE_NULL { return nil }
                return Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
            }()
            // Latest assistant reply's text, only when it's an "API Error: …"
            // line — drives the sidebar's red badge.
            let apiError = sqlite3_column_text(stmt, 8).flatMap { ApiErrorInfo.parse(from: String(cString: $0)) }
            if let uuid = UUID(uuidString: idStr) {
                rows.append(.init(id: uuid, title: title, workingDir: wd,
                                  createdAt: Date(timeIntervalSince1970: createdTs),
                                  updatedAt: Date(timeIntervalSince1970: ts),
                                  lastReplyAt: replyAt,
                                  totalCost: cost, projectId: pid,
                                  lastApiError: apiError))
            }
        }
    }

    /// Assign a session to a project (or clear by passing nil) and refresh sessions list.
    func setSessionProject(_ sessionId: UUID, to projectId: UUID?) {
        ProjectStore.shared.assignSession(sessionId, to: projectId)
        if let idx = sessions.firstIndex(where: { $0.id == sessionId }) {
            sessions[idx].projectId = projectId
        }
    }

    /// Backfill project assignments for any session with a NULL project_id.
    /// Idempotent — safe to call on every launch.
    func backfillProjectAssignments() {
        var needsBackfill: [(id: UUID, cwd: String)] = []
        for row in sessions where row.projectId == nil {
            needsBackfill.append((row.id, row.workingDir))
        }
        guard !needsBackfill.isEmpty else { return }
        for (id, cwd) in needsBackfill {
            let pid = ProjectStore.shared.ensureProjectForCwd(cwd)
            assignProjectNoReload(id, to: pid)
        }
    }

    /// Rewrite any session whose title is a `[Ticket context]` banner with
    /// the parsed `<shortId> · <title>` form. Idempotent — only touches rows
    /// whose current title still starts with the banner prefix.
    func backfillTicketSessionTitles() {
        var targets: [(id: String, firstUserText: String)] = []
        let listSql = """
        SELECT s.id, (
            SELECT e.text FROM events e
            WHERE e.session_id = s.id AND e.kind = 'userMessage'
            ORDER BY e.timestamp ASC LIMIT 1
        ) AS first_user
        FROM sessions s
        WHERE s.title LIKE '[Ticket context]%';
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, listSql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let sidC = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let txtC = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                if !sidC.isEmpty, !txtC.isEmpty { targets.append((sidC, txtC)) }
            }
        }
        sqlite3_finalize(stmt)
        guard !targets.isEmpty else { return }
        var changed = 0
        for (sid, text) in targets {
            guard let newTitle = ClaudeSession.titleFromTicketBanner(text) else { continue }
            var up: OpaquePointer?
            sqlite3_prepare_v2(db, "UPDATE sessions SET title=? WHERE id=?;", -1, &up, nil)
            sqlite3_bind_text(up, 1, newTitle, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(up, 2, sid, -1, SQLITE_TRANSIENT)
            if sqlite3_step(up) == SQLITE_DONE { changed += 1 }
            sqlite3_finalize(up)
            if let uuid = UUID(uuidString: sid),
               let idx = sessions.firstIndex(where: { $0.id == uuid }) {
                sessions[idx].title = newTitle
            }
        }
        if changed > 0 {
            print("[SessionStore] backfilled \(changed) ticket-context session titles")
        }
    }

    /// Re-derive titles for sessions whose stored title is uninformative —
    /// the literal "New Session" placeholder, the "[ClaudeElite: Generate
    /// Ticket From Prompt]" wrapper, a leading `> _context from …_`
    /// quoted-snippet header, OR an earlier-buggy fallback (e.g. every
    /// ticket-gen session collapsing to "🎫 tags below and produce a
    /// ticket…"). Filter is anchored on first-user-message content so any
    /// row whose first message is a known wrapper gets re-evaluated, not
    /// just rows whose current title still looks raw.
    func backfillUninformativeTitles() {
        var targets: [(id: String, firstUserId: String, firstUserText: String, currentTitle: String)] = []
        let listSql = """
        SELECT s.id, s.title,
               first_user.id, first_user.text
        FROM sessions s
        JOIN (
            SELECT e.session_id, e.id, e.text,
                   ROW_NUMBER() OVER (PARTITION BY e.session_id ORDER BY e.timestamp ASC) AS rn
            FROM events e WHERE e.kind = 'userMessage'
        ) AS first_user ON first_user.session_id = s.id AND first_user.rn = 1
        WHERE s.title = 'New Session'
           OR s.title LIKE '[ClaudeElite: Generate Ticket From%'
           OR s.title LIKE '> _context from%'
           OR s.title LIKE '_context from%'
           OR s.title LIKE '> **from %'
           OR first_user.text LIKE '[ClaudeElite: Generate Ticket From%'
           OR first_user.text LIKE '> _context from%'
           OR first_user.text LIKE '_context from%';
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, listSql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let sidC = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let titleC = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let evtIdC = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let txtC = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                if !sidC.isEmpty, !txtC.isEmpty {
                    targets.append((sidC, evtIdC, txtC, titleC))
                }
            }
        }
        sqlite3_finalize(stmt)
        guard !targets.isEmpty else { return }
        var changed = 0
        for (sid, evtIdStr, text, currentTitle) in targets {
            // Strongest signal: a ticket was actually created and linked to
            // the first user message. Use its short id + title — same shape
            // `deriveInitialTitle` would have produced if the ticket had
            // existed at first-send time.
            var newTitle = ""
            if let evtId = UUID(uuidString: evtIdStr) {
                let linked = TicketStore.shared.tickets(forEvent: evtId)
                if let first = linked.first {
                    let raw: String
                    if linked.count == 1 {
                        raw = "\(first.shortId) · \(first.title)"
                    } else {
                        raw = "\(linked.count) tickets · \(first.title)"
                    }
                    newTitle = raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
                }
            }
            if newTitle.isEmpty {
                newTitle = ClaudeSession.deriveDescriptiveTitle(from: text)
            }
            guard !newTitle.isEmpty,
                  newTitle != currentTitle,
                  newTitle != "New Session",
                  !newTitle.hasPrefix("[ClaudeElite: Generate Ticket From") else { continue }
            var up: OpaquePointer?
            sqlite3_prepare_v2(db, "UPDATE sessions SET title=? WHERE id=?;", -1, &up, nil)
            sqlite3_bind_text(up, 1, newTitle, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(up, 2, sid, -1, SQLITE_TRANSIENT)
            if sqlite3_step(up) == SQLITE_DONE { changed += 1 }
            sqlite3_finalize(up)
            if let uuid = UUID(uuidString: sid),
               let idx = sessions.firstIndex(where: { $0.id == uuid }) {
                sessions[idx].title = newTitle
            }
        }
        if changed > 0 {
            print("[SessionStore] backfilled \(changed) uninformative session titles")
        }
    }

    func ensureSession(_ s: ClaudeSession) {
        let sql = """
        INSERT INTO sessions(id, title, working_dir, created_at, updated_at, total_cost, config_json)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET title=excluded.title, working_dir=excluded.working_dir, updated_at=excluded.updated_at, config_json=excluded.config_json;
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        let now = Date().timeIntervalSince1970
        let cfgJson = (try? String(data: JSONEncoder().encode(s.config), encoding: .utf8)) ?? ""
        sqlite3_bind_text(stmt, 1, s.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, s.title, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, s.workingDir, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_bind_double(stmt, 5, now)
        sqlite3_bind_double(stmt, 6, s.totalCostUsd)
        sqlite3_bind_text(stmt, 7, cfgJson, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)

        // Auto-group by working directory. If the session already has a
        // project assignment, leave it alone. Otherwise ensure an implicit
        // project exists for this cwd and attach.
        if currentProjectId(for: s.id) == nil {
            let pid = ProjectStore.shared.ensureProjectForCwd(s.workingDir)
            assignProjectNoReload(s.id, to: pid)
        }
    }

    /// Read the currently-persisted project_id for a session without hitting the in-memory cache.
    private func currentProjectId(for id: UUID) -> UUID? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT project_id FROM sessions WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let cstr = sqlite3_column_text(stmt, 0) else { return nil }
        return UUID(uuidString: String(cString: cstr))
    }

    private func assignProjectNoReload(_ sessionId: UUID, to projectId: UUID?) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE sessions SET project_id=? WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        if let p = projectId {
            sqlite3_bind_text(stmt, 1, p.uuidString, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_text(stmt, 2, sessionId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
        if let idx = sessions.firstIndex(where: { $0.id == sessionId }) {
            sessions[idx].projectId = projectId
        }
    }

    /// Persist just the config for a stored session (e.g. a model switch from
    /// the phone on a thread that isn't hydrated). Unlike `ensureSession` this
    /// doesn't bump updated_at, so it never reorders the sidebar.
    func updateConfig(_ config: SessionConfig, for id: UUID) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE sessions SET config_json=? WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        let cfgJson = (try? String(data: JSONEncoder().encode(config), encoding: .utf8)) ?? ""
        sqlite3_bind_text(stmt, 1, cfgJson, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    func loadConfig(for id: UUID) -> SessionConfig? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT config_json FROM sessions WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let cstr = sqlite3_column_text(stmt, 0) else { return nil }
        let json = String(cString: cstr)
        guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SessionConfig.self, from: data)
    }

    func deleteSession(_ id: UUID) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM events WHERE session_id=?;", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt); sqlite3_finalize(stmt)

        var s2: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM sessions WHERE id=?;", -1, &s2, nil)
        sqlite3_bind_text(s2, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(s2); sqlite3_finalize(s2)

        liveSessions.removeValue(forKey: id)
        SessionBridge.nuke(for: id)
        loadSessions()
    }

    // MARK: - Events

    /// Returns `true` if the event was actually inserted; `false` if it was
    /// dropped as a stream-uuid duplicate of a row already in the table.
    /// Callers use the return value to decide whether to mirror into their
    /// own in-memory `events` array.
    @discardableResult
    func appendEvent(_ e: ChatEvent) -> Bool {
        let inserted = appendEventRaw(e)
        guard inserted else { return false }
        // Auto-link the event to whichever tickets belong to the current
        // turn. Sources, merged:
        //   1. session.currentTurnTicketIds (in-memory snapshot from send())
        //   2. TicketStore.stickyIds (in-memory; lost on app restart)
        //   3. user messages: ticket short ids parsed out of the
        //      "[Ticket context]" banner in the message text — survives any
        //      restart and works retroactively for old messages
        //   4. non-user events: tickets attached to the turn's user message
        //      (which by now has source 3 applied) — carries the chip onto
        //      the assistant text + turnResult cost row
        var merged = Set<UUID>()
        merged.formUnion(liveSessions[e.sessionId]?.currentTurnTicketIds ?? [])
        merged.formUnion(TicketStore.shared.stickyIds(for: e.sessionId))
        if e.kind == .userMessage {
            merged.formUnion(TicketStore.shared.ticketIds(matchingShortIdsIn: e.text))
        } else if let userId = lastUserMessageId(forSession: e.sessionId) {
            merged.formUnion(TicketStore.shared.tickets(forEvent: userId).map(\.id))
        }
        if !merged.isEmpty {
            let role: String = (e.kind == .userMessage) ? "user" : "assistant"
            TicketStore.shared.attachEvent(
                e.id, sessionId: e.sessionId, role: role,
                ticketIds: Array(merged)
            )
        }
        // Keep the sidebar's API-error badge live: any new assistantText
        // either turns the badge on (if it's an "API Error: …" payload) or
        // clears it (a successful turn after an error). Same row also tracks
        // the last reply timestamp so the sidebar's two-timestamp display
        // stays current without a full reload.
        if e.kind == .assistantText, let idx = sessions.firstIndex(where: { $0.id == e.sessionId }) {
            sessions[idx].lastApiError = ApiErrorInfo.parse(from: e.text)
            sessions[idx].lastReplyAt = e.timestamp
        }
        if let idx = sessions.firstIndex(where: { $0.id == e.sessionId }) {
            sessions[idx].updatedAt = Date()
        }
        return true
    }

    /// Most recent userMessage event id for a session, or nil if none.
    /// Used by appendEvent to inherit ticket attachments onto the rest of
    /// the current turn even after an app restart wiped sticky state.
    private func lastUserMessageId(forSession sid: UUID) -> UUID? {
        let sql = """
        SELECT id FROM events
        WHERE session_id=? AND kind=?
        ORDER BY timestamp DESC LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sid.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, ChatEventKind.userMessage.rawValue, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cstr = sqlite3_column_text(stmt, 0) else { return nil }
        return UUID(uuidString: String(cString: cstr))
    }

    private func appendEventRaw(_ e: ChatEvent) -> Bool {
        let streamUuid = Self.extractStreamUuid(from: e.raw)
        // INSERT OR IGNORE so a stream-uuid collision (replay after a kill,
        // late tail-offset write) silently no-ops instead of double-rendering.
        let statsJson = Self.encodeStats(e)
        let sql = """
        INSERT OR IGNORE INTO events(id, session_id, kind, timestamp, text, tool_name, tool_input, tool_use_id, is_error, model, raw, stream_uuid, stats)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, e.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, e.sessionId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, e.kind.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, e.timestamp.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, e.text, -1, SQLITE_TRANSIENT)
        if let t = e.toolName { sqlite3_bind_text(stmt, 6, t, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 6) }
        if let t = e.toolInput { sqlite3_bind_text(stmt, 7, t, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 7) }
        if let t = e.toolUseId { sqlite3_bind_text(stmt, 8, t, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 8) }
        sqlite3_bind_int(stmt, 9, e.isError ? 1 : 0)
        if let t = e.model { sqlite3_bind_text(stmt, 10, t, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 10) }
        if let t = e.raw { sqlite3_bind_text(stmt, 11, t, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 11) }
        if let u = streamUuid { sqlite3_bind_text(stmt, 12, u, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 12) }
        if let s = statsJson { sqlite3_bind_text(stmt, 13, s, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 13) }
        sqlite3_step(stmt)
        let inserted = sqlite3_changes(db) > 0
        guard inserted else { return false }

        // Bump session updated_at
        var up: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE sessions SET updated_at=? WHERE id=?;", -1, &up, nil)
        sqlite3_bind_double(up, 1, Date().timeIntervalSince1970)
        sqlite3_bind_text(up, 2, e.sessionId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(up); sqlite3_finalize(up)
        return true
    }

    /// Serialize the per-turn signature stats to a compact JSON object, or nil
    /// when the event carries none (keeps the column NULL for ordinary events).
    private static func encodeStats(_ e: ChatEvent) -> String? {
        var d: [String: Any] = [:]
        if let v = e.statPromptTokens { d["p"] = v }
        if let v = e.statResponseTokens { d["r"] = v }
        if let v = e.statCacheTokens { d["c"] = v }
        if let v = e.statToolCalls { d["t"] = v }
        if let v = e.statTokensPerSec { d["s"] = v }
        if let v = e.statWallSeconds { d["w"] = v }
        if let v = e.statToolErrors { d["e"] = v }
        if let v = e.statTurns { d["n"] = v }
        guard !d.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: d),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str
    }

    private static func decodeStats(_ json: String?) ->
        (p: Int?, r: Int?, c: Int?, t: Int?, s: Double?, w: Double?, e: Int?, n: Int?) {
        guard let json, let data = json.data(using: .utf8),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (nil, nil, nil, nil, nil, nil, nil, nil) }
        return (d["p"] as? Int, d["r"] as? Int, d["c"] as? Int,
                d["t"] as? Int, d["s"] as? Double, d["w"] as? Double,
                d["e"] as? Int, d["n"] as? Int)
    }

    private static func extractStreamUuid(from raw: String?) -> String? {
        guard let raw, let data = raw.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let u = any["uuid"] as? String, !u.isEmpty else { return nil }
        return u
    }

    /// One filtered, paged window of a session's events — the whole filter +
    /// slice pushed into SQL instead of materialising the session and throwing
    /// most of it away. The `raw` column is deliberately NOT selected: it holds
    /// the full claude-cli stream frame for every event (hundreds of MB on a
    /// long thread) and no paged consumer reads it.
    ///
    /// `offset` pages BACKWARDS from the newest event, matching the transcript
    /// API: offset 0 is the latest window. Returns the window in ascending
    /// timestamp order plus `total` (rows matching every filter) and
    /// `sessionTotal` (rows matching everything except since/until, so an
    /// incremental `since` poll can still report how much history exists).
    func eventsPage(sessionId: UUID, role: String? = nil, kind: ChatEventKind? = nil,
                    q: String? = nil, since: Date? = nil, until: Date? = nil,
                    limit: Int, offset: Int) -> (events: [ChatEvent], total: Int, sessionTotal: Int) {
        var clauses = ["session_id=?"]
        var textBinds: [String] = [sessionId.uuidString]   // index = position + 1
        var rangeBinds: [Double] = []

        if let role, !role.isEmpty {
            let want = role.lowercased()
            let kinds = ChatEventKind.allCases.filter { Self.roleForKind($0) == want }
            // An unknown role matches nothing, mirroring the old in-memory filter.
            guard !kinds.isEmpty else { return ([], 0, 0) }
            clauses.append("kind IN (\(kinds.map { _ in "?" }.joined(separator: ",")))")
            textBinds.append(contentsOf: kinds.map(\.rawValue))
        }
        if let kind {
            clauses.append("kind=?")
            textBinds.append(kind.rawValue)
        }
        if let q, !q.isEmpty {
            // LIKE is bound three times rather than once-with-alias so the
            // parameter indices stay positional and easy to reason about.
            clauses.append("(LOWER(text) LIKE ? ESCAPE '\\' OR LOWER(COALESCE(tool_name,'')) LIKE ? ESCAPE '\\' OR LOWER(COALESCE(tool_input,'')) LIKE ? ESCAPE '\\')")
            let pattern = "%" + q.lowercased()
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            textBinds.append(contentsOf: [pattern, pattern, pattern])
        }

        // since/until go last so `sessionTotal` can reuse the same WHERE without
        // them and their binds simply aren't applied.
        let whereSQL = clauses.joined(separator: " AND ")
        var windowSQL = whereSQL
        if let since {
            windowSQL += " AND timestamp>=?"
            rangeBinds.append(since.timeIntervalSince1970)
        }
        if let until {
            windowSQL += " AND timestamp<=?"
            rangeBinds.append(until.timeIntervalSince1970)
        }

        func bind(_ stmt: OpaquePointer?, includeRanges: Bool) {
            for (i, v) in textBinds.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), v, -1, SQLITE_TRANSIENT)
            }
            guard includeRanges else { return }
            for (i, v) in rangeBinds.enumerated() {
                sqlite3_bind_double(stmt, Int32(textBinds.count + i + 1), v)
            }
        }

        func count(_ sql: String, includeRanges: Bool) -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            bind(stmt, includeRanges: includeRanges)
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }

        let total = count("SELECT COUNT(*) FROM events WHERE \(windowSQL);", includeRanges: true)
        let sessionTotal = (since == nil && until == nil)
            ? total
            : count("SELECT COUNT(*) FROM events WHERE \(whereSQL);", includeRanges: false)

        guard limit > 0, offset < total else { return ([], total, sessionTotal) }

        // Newest-first with an offset from the tail, then reversed back into
        // ascending order — the same window the old tail-slice produced.
        let sql = """
        SELECT id, kind, timestamp, text, tool_name, tool_input, tool_use_id, is_error, model, stats
        FROM events WHERE \(windowSQL) ORDER BY timestamp DESC LIMIT \(limit) OFFSET \(max(0, offset));
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return ([], total, sessionTotal)
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, includeRanges: true)

        var result: [ChatEvent] = []
        result.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let kindStr = String(cString: sqlite3_column_text(stmt, 1))
            guard let id = UUID(uuidString: idStr),
                  let k = ChatEventKind(rawValue: kindStr) else { continue }
            let st = Self.decodeStats(sqlite3_column_text(stmt, 9).map { String(cString: $0) })
            result.append(ChatEvent(
                id: id, sessionId: sessionId, kind: k,
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                text: String(cString: sqlite3_column_text(stmt, 3)),
                toolName: sqlite3_column_text(stmt, 4).map { String(cString: $0) },
                toolInput: sqlite3_column_text(stmt, 5).map { String(cString: $0) },
                toolUseId: sqlite3_column_text(stmt, 6).map { String(cString: $0) },
                isError: sqlite3_column_int(stmt, 7) != 0,
                model: sqlite3_column_text(stmt, 8).map { String(cString: $0) },
                raw: nil,
                statPromptTokens: st.p, statResponseTokens: st.r,
                statCacheTokens: st.c, statToolCalls: st.t,
                statTokensPerSec: st.s, statWallSeconds: st.w,
                statToolErrors: st.e, statTurns: st.n
            ))
        }
        return (result.reversed(), total, sessionTotal)
    }

    /// Role bucket for an event kind, mirroring the transcript API's `role` filter.
    static func roleForKind(_ kind: ChatEventKind) -> String {
        switch kind {
        case .userMessage: return "user"
        case .assistantText, .assistantThinking, .guestText: return "assistant"
        case .toolUse, .toolResult: return "tool"
        case .systemInit, .rateLimit, .turnResult, .error: return "system"
        }
    }

    func loadEvents(for sessionId: UUID) -> [ChatEvent] {
        let sql = """
        SELECT id, kind, timestamp, text, tool_name, tool_input, tool_use_id, is_error, model, raw, stats
        FROM events WHERE session_id=? ORDER BY timestamp ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT)

        var result: [ChatEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let kindStr = String(cString: sqlite3_column_text(stmt, 1))
            let ts = sqlite3_column_double(stmt, 2)
            let text = String(cString: sqlite3_column_text(stmt, 3))
            let tname = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            let tinput = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
            let tuid = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
            let isErr = sqlite3_column_int(stmt, 7) != 0
            let model = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let raw = sqlite3_column_text(stmt, 9).map { String(cString: $0) }
            let statsJson = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
            guard let id = UUID(uuidString: idStr),
                  let kind = ChatEventKind(rawValue: kindStr) else { continue }
            let st = Self.decodeStats(statsJson)
            result.append(ChatEvent(
                id: id, sessionId: sessionId, kind: kind,
                timestamp: Date(timeIntervalSince1970: ts),
                text: text, toolName: tname, toolInput: tinput,
                toolUseId: tuid, isError: isErr, model: model, raw: raw,
                statPromptTokens: st.p, statResponseTokens: st.r,
                statCacheTokens: st.c, statToolCalls: st.t,
                statTokensPerSec: st.s, statWallSeconds: st.w,
                statToolErrors: st.e, statTurns: st.n
            ))
        }
        return result
    }

    // MARK: - Search

    struct SearchHit: Identifiable {
        let id: UUID
        let sessionId: UUID
        let sessionTitle: String
        let kind: ChatEventKind
        let snippet: String
        /// Which column the match came from: "text", "tool_name", "tool_input",
        /// or "" when no marked snippet was produced.
        let matchedColumn: String
        /// Tool name for toolUse / toolResult events, so the UI can render
        /// `tool: bash · [[matched]]…` even when the match is on tool_input.
        let toolName: String?
        let timestamp: Date
    }

    /// Optional narrowing applied on top of the FTS query.
    enum SearchScope: String, CaseIterable, Identifiable {
        /// Every indexed event (default).
        case all
        /// Only the first user message in each session.
        case initialPrompt
        /// All user-authored messages.
        case sent
        /// All assistant/guest text (including thinking).
        case received

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all:           return "All"
            case .initialPrompt: return "Initial prompt"
            case .sent:          return "Sent"
            case .received:      return "Received"
            }
        }

        /// Extra SQL appended after the FTS MATCH clause. Returns "" for `.all`.
        fileprivate var sqlFilter: String {
            switch self {
            case .all:
                return ""
            case .sent:
                return " AND e.kind = 'userMessage'"
            case .received:
                return " AND e.kind IN ('assistantText','assistantThinking','guestText')"
            case .initialPrompt:
                // The very first user message per session.
                return """
                 AND e.kind = 'userMessage'
                 AND e.id = (
                     SELECT id FROM events
                     WHERE session_id = e.session_id AND kind = 'userMessage'
                     ORDER BY timestamp ASC LIMIT 1
                 )
                """
            }
        }
    }

    func search(_ query: String, scope: SearchScope = .all) -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        AchievementTracker.shared.noteSearch()
        // fts5 MATCH with wildcard, escaped
        let ftsQuery = q.replacingOccurrences(of: "\"", with: "\"\"") + "*"
        // Pull a snippet for each indexed column. For non-matching columns
        // FTS5 returns an excerpt with no [[ ]] markers, so we can detect
        // which column actually matched and pick that snippet.
        let sql = """
        SELECT e.id, e.session_id, s.title, e.kind,
               snippet(events_fts, 0, '[[', ']]', '…', 16),
               snippet(events_fts, 1, '[[', ']]', '…', 16),
               snippet(events_fts, 2, '[[', ']]', '…', 16),
               e.tool_name,
               e.timestamp
        FROM events_fts
        JOIN events e ON e.rowid = events_fts.rowid
        JOIN sessions s ON s.id = e.session_id
        WHERE events_fts MATCH ?\(scope.sqlFilter)
        ORDER BY e.timestamp DESC
        LIMIT 200;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, "\"\(ftsQuery)\"", -1, SQLITE_TRANSIENT)
        var hits: [SearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let sidStr = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let kindStr = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let snipText = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            let snipName = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let snipInput = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
            let toolName = sqlite3_column_text(stmt, 7).map { String(cString: $0) }
            let ts = sqlite3_column_double(stmt, 8)
            guard let id = UUID(uuidString: idStr),
                  let sid = UUID(uuidString: sidStr),
                  let kind = ChatEventKind(rawValue: kindStr) else { continue }
            // Pick the snippet that contains the FTS marker. Prefer text >
            // tool_input > tool_name so the most readable match wins.
            let pick: (String, String)
            if snipText.contains("[[") {
                pick = (snipText, "text")
            } else if snipInput.contains("[[") {
                pick = (snipInput, "tool_input")
            } else if snipName.contains("[[") {
                pick = (snipName, "tool_name")
            } else {
                // Fall back to whichever has visible content (rare — usually
                // means the event row text was empty).
                let firstNonEmpty = [snipText, snipInput, snipName]
                    .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                pick = (firstNonEmpty ?? "", "")
            }
            let cleanName = (toolName?.isEmpty ?? true) ? nil : toolName
            hits.append(.init(id: id, sessionId: sid, sessionTitle: title,
                              kind: kind, snippet: pick.0,
                              matchedColumn: pick.1, toolName: cleanName,
                              timestamp: Date(timeIntervalSince1970: ts)))
        }
        return hits
    }
}

// SQLite static binding helper
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
