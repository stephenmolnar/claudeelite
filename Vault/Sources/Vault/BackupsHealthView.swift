import SwiftUI
import Foundation
import Store

// "Backups Health" panel — daily verification surface for append-only
// ClickHouse archive tables. Which tables to watch is local config, read from
// ~/Library/Application Support/Vault/backup-archives.json:
//
//   [{"app": "MyApp", "db": "myapp", "table": "events_archive", "ts": "created_at"}]
//
// Queries each app's ClickHouse database directly via the read port :8123
// (NOT chproxy — that's write-only) and shows total row count, oldest row,
// last-write timestamp, plus a green/red status dot per archive.
//
// Green dot = a row was written within the last 24 hours.
// Red   dot = no write in the last 24 hours (or table missing).

struct ArchiveTableHealth: Identifiable, Hashable {
    let id: String              // "<app>.<table>"
    let app: String
    let database: String
    let table: String
    var rowCount: UInt64? = nil
    var oldestAt: Date? = nil
    var lastWriteAt: Date? = nil
    var partitionsBytes: UInt64? = nil
    var error: String? = nil
    var unreachable: Bool = false
    var tsColumn: String        // column name used for "lastWrite"

    var freshGreen: Bool {
        guard !unreachable, error == nil, let last = lastWriteAt else { return false }
        return Date().timeIntervalSince(last) <= 24 * 3600
    }
}

struct BackupsHealthView: View {
    @State private var rows: [ArchiveTableHealth] = []
    @State private var refreshing = false
    @State private var lastRefreshAt: Date?

    private struct ArchiveSpec: Decodable { let app: String; let db: String; let table: String; let ts: String }

    static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Vault/backup-archives.json")

    private static var archives: [ArchiveSpec] {
        guard !Demo.on, let data = try? Data(contentsOf: configURL),
              let list = try? JSONDecoder().decode([ArchiveSpec].self, from: data) else { return [] }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().background(Theme.border)
            tableHeader
            Divider().background(Theme.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty && !refreshing {
                        Text("No archives configured — list them in \(Self.configURL.path)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .textSelection(.enabled)
                            .padding(16)
                    }
                    ForEach(rows) { row in
                        rowView(row)
                        Divider().background(Theme.border.opacity(0.4))
                    }
                }
            }
            footer
        }
        .background(Theme.bg)
        .onAppear { if rows.isEmpty { refresh() } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.checkmark")
                .foregroundColor(Theme.accent)
            Text("BACKUPS HEALTH")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Text("· \(rows.count) archive\(rows.count == 1 ? "" : "s")")
                .font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
            Spacer()
            if let t = lastRefreshAt {
                Text("checked \(BackupsHealthView.timeAgo(t))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            Button(action: refresh) {
                HStack(spacing: 4) {
                    if refreshing { ProgressView().scaleEffect(0.5).frame(width: 10, height: 10) }
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                    Text("Refresh").font(.system(size: 11))
                }
            }
            .disabled(refreshing)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var tableHeader: some View {
        HStack(spacing: 0) {
            cell("STATUS",        width: 80,  align: .leading)
            cell("APP",           width: 160, align: .leading)
            cell("TABLE",         width: 240, align: .leading)
            cell("ROWS",          width: 100, align: .trailing)
            cell("OLDEST",        width: 180, align: .leading)
            cell("LAST WRITE",    width: 200, align: .leading)
        }
        .font(.system(size: 9, weight: .bold, design: .monospaced))
        .foregroundColor(Theme.dimText)
        .padding(.vertical, 8).padding(.horizontal, 14)
    }

    private func rowView(_ r: ArchiveTableHealth) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(r.freshGreen ? Theme.success : Theme.error)
                    .frame(width: 8, height: 8)
                Text(r.unreachable ? "unreachable"
                     : r.error != nil ? "error"
                     : r.freshGreen ? "fresh" : "stale")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(r.freshGreen ? Theme.success : Theme.error)
            }
            .frame(width: 80, alignment: .leading)
            cell(r.app, width: 160, align: .leading, color: Theme.text, weight: .semibold)
            cell("\(r.database).\(r.table)", width: 240, align: .leading, color: Theme.text)
            cell(r.rowCount.map(BackupsHealthView.formatRowCount) ?? "—", width: 100, align: .trailing, color: Theme.text)
            cell(r.oldestAt.map(BackupsHealthView.formatDate) ?? "—", width: 180, align: .leading, color: Theme.dimText)
            cell(r.lastWriteAt.map(BackupsHealthView.formatDate) ?? "—", width: 200, align: .leading, color: Theme.dimText)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .help(r.error ?? r.unreachable.description)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().background(Theme.border)
            HStack(spacing: 12) {
                legendDot(Theme.success, "fresh — write within 24h")
                legendDot(Theme.error, "stale or unreachable")
                Spacer()
                Text("queries each app's CH on :8123 directly (read-only)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Theme.panelBg)
        }
    }

    private func legendDot(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
        }
    }

    private func cell(_ text: String, width: CGFloat, align: HorizontalAlignment, color: Color = Theme.dimText, weight: Font.Weight = .regular) -> some View {
        Text(text)
            .font(.system(size: 11, weight: weight, design: .monospaced))
            .foregroundColor(color)
            .frame(width: width, alignment: align == .leading ? .leading : (align == .trailing ? .trailing : .center))
            .lineLimit(1)
    }

    // MARK: - Refresh

    private func refresh() {
        refreshing = true
        Task.detached {
            let result = await BackupsHealthView.queryAll()
            await MainActor.run {
                self.rows = result
                self.lastRefreshAt = Date()
                self.refreshing = false
            }
        }
    }

    private static func queryAll() async -> [ArchiveTableHealth] {
        var out: [ArchiveTableHealth] = []
        for spec in archives {
            var r = ArchiveTableHealth(
                id: "\(spec.app).\(spec.table)",
                app: spec.app, database: spec.db, table: spec.table,
                tsColumn: spec.ts
            )
            let client = ClickHouseClient(config: ClickHouseConfig(
                host: "127.0.0.1", readPort: 8123, writePort: 8123, database: spec.db
            ))
            // Quick reachability ping first. If CH is down/unreachable for
            // this DB, mark unreachable instead of error so the dot reflects
            // "infra problem" vs "logic problem".
            let alive = await client.ping()
            if !alive {
                r.unreachable = true
                out.append(r)
                continue
            }
            do {
                struct StatRow: Decodable {
                    let c: UInt64
                    let mn: String?
                    let mx: String?
                }
                let sql = """
                SELECT count() AS c,
                       toString(min(\(spec.ts))) AS mn,
                       toString(max(\(spec.ts))) AS mx
                FROM \(spec.db).\(spec.table)
                """
                let rows = try await client.query(sql, as: StatRow.self)
                if let s = rows.first {
                    r.rowCount = s.c
                    r.oldestAt = s.mn.flatMap(BackupsHealthView.parseCH)
                    r.lastWriteAt = s.mx.flatMap(BackupsHealthView.parseCH)
                }
            } catch {
                r.error = String(describing: error)
            }
            out.append(r)
        }
        return out
    }

    private static func parseCH(_ s: String) -> Date? {
        if s.isEmpty || s == "1970-01-01 00:00:00" || s == "1970-01-01 00:00:00.000" {
            return nil
        }
        return ClickHouseClient.chDateTime64Formatter.date(from: s)
            ?? Self.fallbackFmt.date(from: s)
    }

    private static let fallbackFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let displayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func formatDate(_ d: Date) -> String { displayFmt.string(from: d) }

    static func formatRowCount(_ n: UInt64) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }

    static func timeAgo(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s/60)m ago" }
        if s < 86400 { return "\(s/3600)h ago" }
        return "\(s/86400)d ago"
    }
}
