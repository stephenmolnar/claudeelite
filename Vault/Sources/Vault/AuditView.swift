import SwiftUI
import VaultCore
import AppKit

struct AuditView: View {
    @StateObject private var log = AuditLog.shared
    @State private var query = ""
    @State private var actionFilter: String? = nil
    @State private var keyFilter: String? = nil
    @State private var dateRange: DateRange = .all

    enum DateRange: String, CaseIterable, Identifiable {
        case all = "All time"
        case today = "Today"
        case week = "Last 7d"
        case month = "Last 30d"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            statsBar
            filterBar
            Divider().background(Theme.border)
            Table(filtered) {
                TableColumn("When") { e in
                    Text(formatRelative(e.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .help(formatAbsolute(e.timestamp))
                }
                .width(min: 90, ideal: 110, max: 140)
                TableColumn("Action") { e in
                    HStack(spacing: 4) {
                        Image(systemName: icon(for: e.action))
                            .font(.system(size: 9)).foregroundColor(color(for: e.action))
                        Text(e.action)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(color(for: e.action))
                    }
                }
                .width(min: 80, ideal: 100, max: 130)
                TableColumn("Account") { e in
                    if e.account.isEmpty {
                        Text("—").font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.4))
                    } else {
                        Text(e.account).font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.text)
                    }
                }
                .width(min: 130, ideal: 170, max: 220)
                TableColumn("App") { e in
                    Text(e.app).font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                .width(min: 90, ideal: 110, max: 150)
                TableColumn("User") { e in
                    Text(e.deviceUser ?? "?").font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.dimText.opacity(0.7))
                }
                .width(min: 70, ideal: 90, max: 130)
                TableColumn("Note") { e in
                    Text(e.note ?? "").font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.85))
                        .help(e.note ?? "")
                }
            }
        }
        .background(Theme.bg)
    }

    // MARK: - Sub-views

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundColor(Theme.accent)
            Text("AUDIT").font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Text("· \(log.entries.count) total entries · showing \(filtered.count)")
                .font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
            Spacer()
            Button("Export CSV") { exportCSV() }
                .font(.system(size: 11))
            Button(role: .destructive) { /* hooked later */ } label: {
                Text("Clear log").font(.system(size: 11))
            }.disabled(true).help("Use About → Wipe all secrets to clear (preserves keys)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var statsBar: some View {
        HStack(spacing: 8) {
            statCard("READS",   value: "\(log.totalReads)",  icon: "eye",          color: Theme.info)
            statCard("WRITES",  value: "\(log.totalWrites)", icon: "pencil",       color: Theme.success)
            statCard("COPIES",  value: "\(log.totalCopies)", icon: "doc.on.doc",   color: Theme.warning)
            statCard("LAST", value: log.lastAccessed.map(formatRelative) ?? "—", icon: "clock", color: Theme.accent)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.bg)
    }

    private func statCard(_ label: String, value: String, icon: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14)).foregroundColor(color)
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                Text(value).font(.system(size: 13, weight: .semibold, design: .monospaced)).foregroundColor(Theme.text)
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .cornerRadius(6)
        .frame(maxWidth: .infinity)
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 11)).foregroundColor(Theme.dimText)
            TextField("filter by account, app, action, note…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(Theme.text)
            if !query.isEmpty {
                Button(action: { query = "" }) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundColor(Theme.dimText.opacity(0.6))
                }.buttonStyle(.plain)
            }
            Divider().frame(height: 14)
            Picker("", selection: $actionFilter) {
                Text("All actions").tag(String?.none)
                ForEach(distinctActions, id: \.self) { a in
                    Text(a).tag(String?.some(a))
                }
            }
            .pickerStyle(.menu)
            .frame(width: 140)
            Picker("", selection: $dateRange) {
                ForEach(DateRange.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            .frame(width: 110)
            if let kf = keyFilter {
                pillFilter(label: "key: \(kf)") { keyFilter = nil }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panelBg)
    }

    private func pillFilter(label: String, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.system(size: 10, design: .monospaced))
            Button(action: clear) {
                Image(systemName: "xmark").font(.system(size: 8))
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Theme.accent.opacity(0.18))
        .foregroundColor(Theme.accent)
        .cornerRadius(10)
    }

    // MARK: - Filtering

    private var filtered: [AuditEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let now = Date()
        return log.entries.filter { e in
            if let af = actionFilter, e.action != af { return false }
            if let kf = keyFilter, e.account != kf { return false }
            switch dateRange {
            case .all: break
            case .today: if !Calendar.current.isDateInToday(e.timestamp) { return false }
            case .week:  if e.timestamp < now.addingTimeInterval(-7 * 86400) { return false }
            case .month: if e.timestamp < now.addingTimeInterval(-30 * 86400) { return false }
            }
            if !q.isEmpty {
                let blob = "\(e.account) \(e.app) \(e.action) \(e.note ?? "") \(e.deviceUser ?? "")".lowercased()
                if !blob.contains(q) { return false }
            }
            return true
        }
    }

    private var distinctActions: [String] {
        Array(Set(log.entries.map(\.action))).sorted()
    }

    // MARK: - Helpers

    private func icon(for action: String) -> String {
        switch action {
        case "write", "rotate":     return "pencil"
        case "read":                return "eye"
        case "delete":              return "trash"
        case "import":              return "arrow.down.doc"
        case "copy":                return "doc.on.doc"
        case "reveal":              return "eye"
        case "edit-open":           return "pencil.circle"
        case "app-launch":          return "power"
        case "app-focus":           return "macwindow"
        case "tab-switch":          return "rectangle.3.group"
        case "clipboard-cleared":   return "doc.on.clipboard.fill"
        default:                    return "circle"
        }
    }

    private func color(for action: String) -> Color {
        switch action {
        case "write", "rotate":     return Theme.success
        case "read", "reveal":      return Theme.info
        case "delete":              return Theme.error
        case "import":              return Theme.warning
        case "copy":                return Theme.warning
        case "app-launch", "app-focus", "tab-switch": return Theme.dimText
        default:                    return Theme.dimText
        }
    }

    private func formatRelative(_ d: Date) -> String {
        let s = Date().timeIntervalSince(d)
        if s < 60 { return "\(Int(s))s ago" }
        if s < 3600 { return "\(Int(s/60))m ago" }
        if s < 86400 { return "\(Int(s/3600))h ago" }
        return "\(Int(s/86400))d ago"
    }

    private func formatAbsolute(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: d)
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "vault-audit-\(Int(Date().timeIntervalSince1970)).csv"
        if panel.runModal() == .OK, let url = panel.url {
            try? log.exportCSV().write(to: url, atomically: true, encoding: .utf8)
            AuditLog.shared.record("export", account: "", note: "csv → \(url.path)")
        }
    }
}
