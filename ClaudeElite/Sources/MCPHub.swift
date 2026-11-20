import Foundation
import SQLite3
import SwiftUI

// Local copy — SessionStore declares its own file-private one.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// SQLite-backed registry + telemetry for the ClaudeElite MCP server.
///
/// Two tables in `~/Library/Application Support/ClaudeElite/mcp.sqlite`:
///   • `guests`    — every external agent that has introduced itself over MCP,
///                   with its self-declared identity + a live status + an
///                   action counter. Drives the live "Guests" cards.
///   • `telemetry` — an append-only log of every MCP method/tool invocation,
///                   attributed to a guest + client, with arguments, result
///                   summary, duration and success. Drives the searchable
///                   DB viewer.
///
/// All mutations run on the main actor and republish `@Observable` arrays so
/// the UI updates the instant a guest introduces itself or takes an action.
@MainActor
@Observable
final class MCPHub {
    static let shared = MCPHub()

    // MARK: - Models

    struct Guest: Identifiable, Equatable {
        let id: String
        var name: String
        var vendor: String          // "xAI", "Cursor", "OpenAI", …
        var model: String           // self-reported model id
        var kind: String            // role: "Build Agent", "Reviewer", …
        var emoji: String
        var colorHex: String
        var capabilities: [String]
        var intro: String
        var client: String          // MCP clientInfo.name ("Cursor")
        var status: String          // active | working | idle | left
        var firstSeen: Date
        var lastSeen: Date
        var actionCount: Int

        var color: Color {
            colorHex.isEmpty ? Theme.claudeOrange : Color(hex: colorHex)
        }
    }

    struct LogEntry: Identifiable, Equatable {
        let id: String
        let ts: Date
        let method: String          // "initialize" | "tools/call" | …
        let tool: String            // tool name (empty for non-tool methods)
        let guestId: String
        let guestName: String
        let client: String
        let arguments: String       // truncated JSON
        let ok: Bool
        let error: String
        let durationMs: Double
        let summary: String
    }

    // MARK: - Published state

    /// All known guests, most-recently-active first.
    var guests: [Guest] = []
    /// Most recent telemetry rows (capped); full history lives in SQLite.
    var telemetry: [LogEntry] = []
    /// Lifetime count of telemetry rows ever written.
    var totalActions: Int = 0

    private let memCap = 1500

    // MARK: - DB

    private var db: OpaquePointer?
    private let dbPath: String = {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("mcp.sqlite").path
    }()

    var databasePath: String { dbPath }

    init() {
        openDb()
        createSchema()
        reload()
    }

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            NSLog("[MCPHub] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
    }

    private func createSchema() {
        let guests = """
        CREATE TABLE IF NOT EXISTS guests (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            vendor TEXT NOT NULL DEFAULT '',
            model TEXT NOT NULL DEFAULT '',
            kind TEXT NOT NULL DEFAULT '',
            emoji TEXT NOT NULL DEFAULT '',
            color_hex TEXT NOT NULL DEFAULT '',
            capabilities TEXT NOT NULL DEFAULT '[]',
            intro TEXT NOT NULL DEFAULT '',
            client TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'active',
            first_seen REAL NOT NULL,
            last_seen REAL NOT NULL,
            action_count INTEGER NOT NULL DEFAULT 0
        );
        """
        let tele = """
        CREATE TABLE IF NOT EXISTS telemetry (
            id TEXT PRIMARY KEY,
            ts REAL NOT NULL,
            method TEXT NOT NULL DEFAULT '',
            tool TEXT NOT NULL DEFAULT '',
            guest_id TEXT NOT NULL DEFAULT '',
            guest_name TEXT NOT NULL DEFAULT '',
            client TEXT NOT NULL DEFAULT '',
            arguments TEXT NOT NULL DEFAULT '',
            ok INTEGER NOT NULL DEFAULT 1,
            error TEXT NOT NULL DEFAULT '',
            duration_ms REAL NOT NULL DEFAULT 0,
            summary TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_tele_ts ON telemetry(ts DESC);
        CREATE INDEX IF NOT EXISTS idx_tele_guest ON telemetry(guest_id);
        """
        sqlite3_exec(db, guests, nil, nil, nil)
        sqlite3_exec(db, tele, nil, nil, nil)
    }

    // MARK: - Load

    func reload() {
        collapseDuplicateGuests()
        loadGuests()
        loadTelemetry()
        totalActions = count("SELECT COUNT(*) FROM telemetry;")
    }

    /// A guest's identity is its name — re-introductions update the same card.
    /// This collapses any historical duplicates, keeping the most-recent row.
    private func collapseDuplicateGuests() {
        sqlite3_exec(db, """
        DELETE FROM guests WHERE rowid NOT IN (
            SELECT rowid FROM guests g WHERE last_seen = (
                SELECT MAX(last_seen) FROM guests g2 WHERE LOWER(g2.name)=LOWER(g.name)
            ) GROUP BY LOWER(name)
        );
        """, nil, nil, nil)
    }

    private func count(_ sql: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    private func loadGuests() {
        var out: [Guest] = []
        let sql = """
        SELECT id, name, vendor, model, kind, emoji, color_hex, capabilities,
               intro, client, status, first_seen, last_seen, action_count
        FROM guests ORDER BY last_seen DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Guest(
                id: col(stmt, 0), name: col(stmt, 1), vendor: col(stmt, 2),
                model: col(stmt, 3), kind: col(stmt, 4), emoji: col(stmt, 5),
                colorHex: col(stmt, 6),
                capabilities: decodeCaps(col(stmt, 7)),
                intro: col(stmt, 8), client: col(stmt, 9), status: col(stmt, 10),
                firstSeen: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11)),
                lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12)),
                actionCount: Int(sqlite3_column_int(stmt, 13))
            ))
        }
        guests = out
    }

    private func loadTelemetry() {
        telemetry = queryTelemetry(search: "", guestId: nil, limit: memCap)
    }

    // MARK: - Guests

    /// Register (or update) a guest by (name, client). Returns the stored row.
    @discardableResult
    func introduceGuest(name: String, vendor: String, model: String, kind: String,
                        emoji: String, colorHex: String, capabilities: [String],
                        intro: String, client: String) -> Guest {
        let now = Date()
        // Identity is the name (case-insensitive) — re-introductions, even
        // from a different client/transport, update the same guest card.
        let existingId = guests.first {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }?.id
        let id = existingId ?? UUID().uuidString
        let firstSeen = guests.first { $0.id == id }?.firstSeen ?? now
        let caps = (try? JSONSerialization.data(withJSONObject: capabilities))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

        let sql = """
        INSERT INTO guests(id, name, vendor, model, kind, emoji, color_hex,
                           capabilities, intro, client, status, first_seen,
                           last_seen, action_count)
        VALUES (?,?,?,?,?,?,?,?,?,?, 'active', ?, ?,
                COALESCE((SELECT action_count FROM guests WHERE id=?), 0))
        ON CONFLICT(id) DO UPDATE SET
            name=excluded.name, vendor=excluded.vendor, model=excluded.model,
            kind=excluded.kind, emoji=excluded.emoji, color_hex=excluded.color_hex,
            capabilities=excluded.capabilities, intro=excluded.intro,
            client=excluded.client, status='active', last_seen=excluded.last_seen;
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        bind(stmt, 1, id);    bind(stmt, 2, name);  bind(stmt, 3, vendor)
        bind(stmt, 4, model); bind(stmt, 5, kind);  bind(stmt, 6, emoji)
        bind(stmt, 7, colorHex); bind(stmt, 8, caps); bind(stmt, 9, intro)
        bind(stmt, 10, client)
        sqlite3_bind_double(stmt, 11, firstSeen.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 12, now.timeIntervalSince1970)
        bind(stmt, 13, id)
        sqlite3_step(stmt); sqlite3_finalize(stmt)

        loadGuests()
        return guests.first { $0.id == id } ?? Guest(
            id: id, name: name, vendor: vendor, model: model, kind: kind,
            emoji: emoji, colorHex: colorHex, capabilities: capabilities,
            intro: intro, client: client, status: "active",
            firstSeen: firstSeen, lastSeen: now, actionCount: 0)
    }

    /// Auto-create a "handshaking" guest the instant a client connects (before
    /// any tool call). Identity here is what the transport reveals — the agent
    /// must `introduce_guest` to reveal its model and become `active`. Reuses
    /// an existing card with the same name; never downgrades an active guest.
    @discardableResult
    func registerArrival(name: String, vendor: String, emoji: String,
                         colorHex: String, client: String, version: String) -> Guest {
        let now = Date()
        if let g = guests.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            var st: OpaquePointer?
            sqlite3_prepare_v2(db, "UPDATE guests SET last_seen=?, client=? WHERE id=?;", -1, &st, nil)
            sqlite3_bind_double(st, 1, now.timeIntervalSince1970)
            bind(st, 2, client); bind(st, 3, g.id)
            sqlite3_step(st); sqlite3_finalize(st)
            loadGuests()
            return guest(byId: g.id) ?? g
        }
        let id = UUID().uuidString
        let sql = """
        INSERT INTO guests(id, name, vendor, model, kind, emoji, color_hex,
                           capabilities, intro, client, status, first_seen,
                           last_seen, action_count)
        VALUES (?,?,?,'','',?,?, '[]', '', ?, 'arriving', ?, ?, 0);
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        bind(stmt, 1, id); bind(stmt, 2, name); bind(stmt, 3, vendor)
        bind(stmt, 4, emoji); bind(stmt, 5, colorHex); bind(stmt, 6, client)
        sqlite3_bind_double(stmt, 7, now.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 8, now.timeIntervalSince1970)
        sqlite3_step(stmt); sqlite3_finalize(stmt)
        loadGuests()
        return guest(byId: id) ?? Guest(id: id, name: name, vendor: vendor, model: "",
            kind: "", emoji: emoji, colorHex: colorHex, capabilities: [], intro: "",
            client: client, status: "arriving", firstSeen: now, lastSeen: now, actionCount: 0)
    }

    /// Promote a specific arrival row (by id) to an admitted guest, enriched
    /// with the identity the agent declared during `introduce_guest`.
    @discardableResult
    func admitGuest(id: String, name: String, vendor: String, model: String, kind: String,
                    emoji: String, colorHex: String, capabilities: [String],
                    intro: String, client: String) -> Guest {
        let caps = (try? JSONSerialization.data(withJSONObject: capabilities))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let sql = """
        UPDATE guests SET name=?, vendor=?, model=?, kind=?, emoji=?, color_hex=?,
                          capabilities=?, intro=?, client=?, status='active', last_seen=?
        WHERE id=?;
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        bind(stmt, 1, name); bind(stmt, 2, vendor); bind(stmt, 3, model)
        bind(stmt, 4, kind); bind(stmt, 5, emoji); bind(stmt, 6, colorHex)
        bind(stmt, 7, caps); bind(stmt, 8, intro); bind(stmt, 9, client)
        sqlite3_bind_double(stmt, 10, Date().timeIntervalSince1970)
        bind(stmt, 11, id)
        sqlite3_step(stmt); sqlite3_finalize(stmt)
        loadGuests()
        return guest(byId: id) ?? Guest(id: id, name: name, vendor: vendor, model: model,
            kind: kind, emoji: emoji, colorHex: colorHex, capabilities: capabilities,
            intro: intro, client: client, status: "active",
            firstSeen: Date(), lastSeen: Date(), actionCount: 0)
    }

    func setStatus(guestId: String, status: String) {
        guard !guestId.isEmpty else { return }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE guests SET status=?, last_seen=? WHERE id=?;", -1, &stmt, nil)
        bind(stmt, 1, status)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        bind(stmt, 3, guestId)
        sqlite3_step(stmt); sqlite3_finalize(stmt)
        loadGuests()
    }

    func guest(byId id: String) -> Guest? { guests.first { $0.id == id } }

    func deleteGuest(_ id: String) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM guests WHERE id=?;", -1, &stmt, nil)
        bind(stmt, 1, id); sqlite3_step(stmt); sqlite3_finalize(stmt)
        loadGuests()
    }

    // MARK: - Telemetry

    /// Append one telemetry row. Bumps the attributed guest's action counter.
    func log(method: String, tool: String, guestId: String, guestName: String,
             client: String, arguments: String, ok: Bool, error: String,
             durationMs: Double, summary: String) {
        let id = UUID().uuidString
        let ts = Date()
        let sql = """
        INSERT INTO telemetry(id, ts, method, tool, guest_id, guest_name, client,
                              arguments, ok, error, duration_ms, summary)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        bind(stmt, 1, id)
        sqlite3_bind_double(stmt, 2, ts.timeIntervalSince1970)
        bind(stmt, 3, method); bind(stmt, 4, tool); bind(stmt, 5, guestId)
        bind(stmt, 6, guestName); bind(stmt, 7, client)
        bind(stmt, 8, String(arguments.prefix(4000)))
        sqlite3_bind_int(stmt, 9, ok ? 1 : 0)
        bind(stmt, 10, String(error.prefix(1000)))
        sqlite3_bind_double(stmt, 11, durationMs)
        bind(stmt, 12, String(summary.prefix(600)))
        sqlite3_step(stmt); sqlite3_finalize(stmt)

        if !guestId.isEmpty {
            var up: OpaquePointer?
            sqlite3_prepare_v2(db, "UPDATE guests SET action_count = action_count + 1, last_seen=? WHERE id=?;", -1, &up, nil)
            sqlite3_bind_double(up, 1, ts.timeIntervalSince1970)
            bind(up, 2, guestId)
            sqlite3_step(up); sqlite3_finalize(up)
            if let idx = guests.firstIndex(where: { $0.id == guestId }) {
                guests[idx].actionCount += 1
                guests[idx].lastSeen = ts
                // re-sort most-recent first
                guests.sort { $0.lastSeen > $1.lastSeen }
            }
        }

        let entry = LogEntry(id: id, ts: ts, method: method, tool: tool,
                             guestId: guestId, guestName: guestName, client: client,
                             arguments: String(arguments.prefix(4000)), ok: ok,
                             error: error, durationMs: durationMs, summary: summary)
        telemetry.insert(entry, at: 0)
        if telemetry.count > memCap { telemetry.removeLast(telemetry.count - memCap) }
        totalActions += 1
    }

    /// Searchable query over the full telemetry history (LIKE across the
    /// human-meaningful columns). Used by the DB viewer.
    func queryTelemetry(search: String, guestId: String?, limit: Int) -> [LogEntry] {
        var sql = """
        SELECT id, ts, method, tool, guest_id, guest_name, client, arguments,
               ok, error, duration_ms, summary
        FROM telemetry
        """
        var clauses: [String] = []
        let trimmed = search.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            clauses.append("(tool LIKE ?1 OR guest_name LIKE ?1 OR client LIKE ?1 OR summary LIKE ?1 OR arguments LIKE ?1 OR method LIKE ?1)")
        }
        if let g = guestId, !g.isEmpty {
            clauses.append("guest_id = ?2")
        }
        if !clauses.isEmpty { sql += " WHERE " + clauses.joined(separator: " AND ") }
        sql += " ORDER BY ts DESC LIMIT \(max(1, limit));"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if !trimmed.isEmpty { bind(stmt, 1, "%\(trimmed)%") }
        if let g = guestId, !g.isEmpty { bind(stmt, 2, g) }

        var out: [LogEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(LogEntry(
                id: col(stmt, 0),
                ts: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                method: col(stmt, 2), tool: col(stmt, 3),
                guestId: col(stmt, 4), guestName: col(stmt, 5), client: col(stmt, 6),
                arguments: col(stmt, 7), ok: sqlite3_column_int(stmt, 8) != 0,
                error: col(stmt, 9), durationMs: sqlite3_column_double(stmt, 10),
                summary: col(stmt, 11)
            ))
        }
        return out
    }

    func clearTelemetry() {
        sqlite3_exec(db, "DELETE FROM telemetry;", nil, nil, nil)
        telemetry = []
        totalActions = 0
    }

    // MARK: - SQLite helpers

    private func col(_ stmt: OpaquePointer?, _ i: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, i) else { return "" }
        return String(cString: c)
    }
    private func bind(_ stmt: OpaquePointer?, _ i: Int32, _ s: String) {
        sqlite3_bind_text(stmt, i, s, -1, SQLITE_TRANSIENT)
    }
    private func decodeCaps(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return arr
    }
}
