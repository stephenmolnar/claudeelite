import SwiftUI
import SQLite3
import Foundation

private let SQLITE_TRANSIENT_DBV = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Read-only introspection over every SQLite database the app keeps in
/// ~/Library/Application Support/ClaudeElite. Powers both the in-app Database
/// pane and the /v1/db/* endpoints the iOS companion reads. Opens a fresh
/// read-only connection per call (the writer stores hold their own WAL
/// connections; a second reader is safe and cheap for a browser).
enum DatabaseInspector {
    struct DBFile: Identifiable, Hashable { let name: String; let path: String; let bytes: Int
        var id: String { path } }
    struct TableInfo: Identifiable, Hashable { let name: String; let rowCount: Int
        var id: String { name } }
    struct QueryResult { var columns: [String]; var rows: [[String]]; var total: Int }

    static var supportDir: URL {
        DemoMode.supportRoot
    }

    /// Every *.sqlite file in the support dir (skips -wal/-shm sidecars and the
    /// dated .bak snapshots so the picker stays clean), sorted by name.
    static func databases() -> [DBFile] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: supportDir, includingPropertiesForKeys: [.fileSizeKey]) else { return [] }
        return items.compactMap { url -> DBFile? in
            let n = url.lastPathComponent
            guard n.hasSuffix(".sqlite") else { return nil }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return DBFile(name: n, path: url.path, bytes: size)
        }.sorted { $0.name < $1.name }
    }

    private static func open(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK { return nil }
        return db
    }

    static func tables(in path: String) -> [TableInfo] {
        guard let db = open(path) else { return [] }
        defer { sqlite3_close(db) }
        var names: [String] = []
        var stmt: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { names.append(String(cString: c)) }
            }
        }
        sqlite3_finalize(stmt)
        return names.map { TableInfo(name: $0, rowCount: count(db, table: $0)) }
    }

    private static func count(_ db: OpaquePointer?, table: String) -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \"\(table)\";", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    static func columns(path: String, table: String) -> [String] {
        guard let db = open(path) else { return [] }
        defer { sqlite3_close(db) }
        return columns(db, table: table)
    }

    private static func columns(_ db: OpaquePointer?, table: String) -> [String] {
        var cols: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\"\(table)\");", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 1) { cols.append(String(cString: c)) }
            }
        }
        sqlite3_finalize(stmt)
        return cols
    }

    /// Rows of `table`, newest-first by rowid, optionally filtered by a
    /// case-insensitive substring across every column. `total` is the count
    /// matching the search (for the "N rows" header + paging).
    static func rows(path: String, table: String, search: String = "",
                     limit: Int = 200, offset: Int = 0) -> QueryResult {
        guard let db = open(path) else { return QueryResult(columns: [], rows: [], total: 0) }
        defer { sqlite3_close(db) }
        let cols = columns(db, table: table)
        guard !cols.isEmpty else { return QueryResult(columns: [], rows: [], total: 0) }

        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var whereSQL = ""
        if !q.isEmpty {
            // CAST every column to text and LIKE it — works across types.
            let clauses = cols.map { "CAST(\"\($0)\" AS TEXT) LIKE ?1" }
            whereSQL = " WHERE " + clauses.joined(separator: " OR ")
        }

        // total
        var total = 0
        var cstmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \"\(table)\"\(whereSQL);", -1, &cstmt, nil) == SQLITE_OK {
            if !q.isEmpty { sqlite3_bind_text(cstmt, 1, "%\(q)%", -1, SQLITE_TRANSIENT_DBV) }
            if sqlite3_step(cstmt) == SQLITE_ROW { total = Int(sqlite3_column_int(cstmt, 0)) }
        }
        sqlite3_finalize(cstmt)

        let colList = cols.map { "\"\($0)\"" }.joined(separator: ", ")
        let sql = "SELECT \(colList) FROM \"\(table)\"\(whereSQL) ORDER BY rowid DESC LIMIT \(max(1, limit)) OFFSET \(max(0, offset));"
        var stmt: OpaquePointer?
        var rows: [[String]] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if !q.isEmpty { sqlite3_bind_text(stmt, 1, "%\(q)%", -1, SQLITE_TRANSIENT_DBV) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                var row: [String] = []
                for i in 0..<Int32(cols.count) { row.append(cell(stmt, i)) }
                rows.append(row)
            }
        }
        sqlite3_finalize(stmt)
        return QueryResult(columns: cols, rows: rows, total: total)
    }

    /// Format one column value as display text, type-aware.
    private static func cell(_ stmt: OpaquePointer?, _ i: Int32) -> String {
        switch sqlite3_column_type(stmt, i) {
        case SQLITE_NULL: return ""
        case SQLITE_INTEGER: return String(sqlite3_column_int64(stmt, i))
        case SQLITE_FLOAT: return String(sqlite3_column_double(stmt, i))
        case SQLITE_BLOB: return "<\(sqlite3_column_bytes(stmt, i)) bytes>"
        default:
            guard let c = sqlite3_column_text(stmt, i) else { return "" }
            return String(cString: c)
        }
    }
}

// MARK: - Database pane (Mac)

struct DatabaseViewerPane: View {
    @State private var dbs: [DatabaseInspector.DBFile] = []
    @State private var selectedDB: String = ""
    @State private var tables: [DatabaseInspector.TableInfo] = []
    @State private var selectedTable: String = ""
    @State private var result = DatabaseInspector.QueryResult(columns: [], rows: [], total: 0)
    @State private var search: String = ""
    @State private var page: Int = 0
    private let pageSize = 200

    var body: some View {
        HStack(spacing: 0) {
            // Left: databases + tables
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider().overlay(Theme.divider)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(dbs) { db in
                            dbSection(db)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .frame(width: 260)
            .background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            // Right: rows
            VStack(spacing: 0) {
                tableToolbar
                Divider().overlay(Theme.divider)
                if result.columns.isEmpty {
                    Spacer()
                    Text(selectedTable.isEmpty ? "Select a table" : "No rows")
                        .foregroundColor(Theme.dimText)
                    Spacer()
                } else {
                    rowsGrid
                    pager
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bg)
        }
        .background(Theme.bg)
        .onAppear(perform: reloadDatabases)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "cylinder.split.1x2.fill").foregroundColor(Theme.claudeOrange)
            Text("Databases").font(.headline).foregroundColor(Theme.text)
            Spacer()
            Button { reloadDatabases() } label: {
                Image(systemName: "arrow.clockwise").foregroundColor(Theme.dimText)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    private func dbSection(_ db: DatabaseInspector.DBFile) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive.fill").font(.caption2).foregroundColor(Theme.dimText)
                Text(db.name).font(.caption.monospaced()).foregroundColor(Theme.text)
                Spacer()
                Text(byteLabel(db.bytes)).font(.caption2).foregroundColor(Theme.dimText)
            }
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)

            if selectedDB == db.path {
                ForEach(tables) { t in tableRow(t, in: db) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { select(db) }
    }

    private func tableRow(_ t: DatabaseInspector.TableInfo, in db: DatabaseInspector.DBFile) -> some View {
        Button { selectTable(t.name) } label: {
            HStack(spacing: 6) {
                Image(systemName: "tablecells").font(.caption2)
                    .foregroundColor(t.name == "voice_dictations" ? Theme.claudeOrange : Theme.dimText)
                Text(t.name).font(.caption.monospaced())
                    .foregroundColor(selectedTable == t.name ? Theme.claudeOrange : Theme.text)
                Spacer()
                Text("\(t.rowCount)").font(.caption2).foregroundColor(Theme.dimText)
            }
            .padding(.leading, 24).padding(.trailing, 10).padding(.vertical, 3)
            .background(selectedTable == t.name ? Theme.claudeOrange.opacity(0.12) : .clear)
        }
        .buttonStyle(.plain)
    }

    private var tableToolbar: some View {
        HStack(spacing: 8) {
            if !selectedTable.isEmpty {
                Text(selectedTable).font(.headline.monospaced()).foregroundColor(Theme.text)
                Text("\(result.total) rows").font(.caption).foregroundColor(Theme.dimText)
            }
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundColor(Theme.dimText)
                TextField("search this table", text: $search)
                    .textFieldStyle(.plain)
                    .frame(width: 220)
                    .foregroundColor(Theme.text)
                    .onSubmit { page = 0; reloadRows() }
                if !search.isEmpty {
                    Button { search = ""; page = 0; reloadRows() } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundColor(Theme.dimText)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Theme.cardBg).cornerRadius(6)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var rowsGrid: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 0) {
                // Header
                HStack(spacing: 0) {
                    ForEach(result.columns, id: \.self) { c in
                        Text(c).font(.caption2.bold().monospaced()).foregroundColor(Theme.claudeOrange)
                            .frame(width: colWidth(c), alignment: .leading)
                            .padding(.horizontal, 8).padding(.vertical, 6)
                    }
                }
                .background(Theme.panelBg)
                Divider().overlay(Theme.divider)
                // Rows
                ForEach(Array(result.rows.enumerated()), id: \.offset) { idx, row in
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { ci, val in
                            Text(val).font(.caption2.monospaced()).foregroundColor(Theme.text)
                                .lineLimit(4).truncationMode(.tail)
                                .frame(width: colWidth(result.columns[safe: ci] ?? ""), alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .textSelection(.enabled)
                        }
                    }
                    .background(idx % 2 == 0 ? Color.clear : Theme.cardBg.opacity(0.4))
                    Divider().overlay(Theme.divider.opacity(0.4))
                }
            }
        }
    }

    private var pager: some View {
        HStack {
            Button { if page > 0 { page -= 1; reloadRows() } } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.plain).disabled(page == 0).foregroundColor(page == 0 ? Theme.dimText : Theme.text)
            let shown = min(result.total, (page + 1) * pageSize)
            Text("\(page * pageSize + (result.rows.isEmpty ? 0 : 1))–\(shown) of \(result.total)")
                .font(.caption).foregroundColor(Theme.dimText)
            Button { if (page + 1) * pageSize < result.total { page += 1; reloadRows() } } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.plain)
                .disabled((page + 1) * pageSize >= result.total)
                .foregroundColor((page + 1) * pageSize >= result.total ? Theme.dimText : Theme.text)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panelBg)
    }

    // MARK: actions

    private func reloadDatabases() {
        dbs = DatabaseInspector.databases()
        if selectedDB.isEmpty, let first = dbs.first(where: { $0.name == "sessions.sqlite" }) ?? dbs.first {
            select(first)
        } else if let cur = dbs.first(where: { $0.path == selectedDB }) {
            select(cur)
        }
    }

    private func select(_ db: DatabaseInspector.DBFile) {
        selectedDB = db.path
        tables = DatabaseInspector.tables(in: db.path)
        if !tables.contains(where: { $0.name == selectedTable }) {
            selectedTable = ""
            result = .init(columns: [], rows: [], total: 0)
        }
    }

    private func selectTable(_ name: String) {
        selectedTable = name
        search = ""
        page = 0
        reloadRows()
    }

    private func reloadRows() {
        guard !selectedDB.isEmpty, !selectedTable.isEmpty else { return }
        result = DatabaseInspector.rows(path: selectedDB, table: selectedTable,
                                        search: search, limit: pageSize, offset: page * pageSize)
    }

    private func colWidth(_ name: String) -> CGFloat {
        switch name {
        case "id", "session_id", "tool_use_id", "stream_uuid", "guest_id": return 150
        case "text", "final_text", "raw", "tool_input", "arguments", "summary", "body": return 380
        case "timestamp", "ts", "started_at", "ended_at", "sent_at", "created_at", "updated_at", "copied_at_ms": return 170
        default: return 120
        }
    }

    private func byteLabel(_ b: Int) -> String {
        if b > 1_048_576 { return String(format: "%.1f MB", Double(b) / 1_048_576) }
        if b > 1024 { return "\(b / 1024) KB" }
        return "\(b) B"
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
