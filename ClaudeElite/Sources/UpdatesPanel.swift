import SwiftUI
import AppKit

// MARK: - Updates tab

struct UpdatesPanel: View {
    @Bindable var store = ChangelogStore.shared
    @Bindable var daemon = DaemonWatcher.shared
    @State private var filter: Filter = .all
    @State private var query: String = ""

    /// IDs that were unread when this panel was opened. Captured once (before
    /// markAllRead clears the rail badge) so we can keep flashing/badging the
    /// new items while the user browses, even after they're marked read.
    @State private var sessionNewIDs: Set<String> = []
    /// The entry currently flashing its border (cleared after the pulse).
    @State private var flashID: String?
    @State private var didCapture = false

    enum Filter: String, CaseIterable, Identifiable {
        case all, models, platform, code, local
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: return "All"
            case .models: return "New Models"
            case .platform: return "Claude Platform"
            case .code: return "Claude Code"
            case .local: return "Local"
            }
        }
        func matches(_ e: ChangelogEntry) -> Bool {
            switch self {
            case .all: return true
            case .models: return e.source == .model
            case .platform: return e.source == .api
            case .code: return e.source == .claudeCode
            case .local: return e.source == .localModel
            }
        }
    }

    /// A flat list of month separators interleaved with entry cards, so the feed
    /// reads as a vertical timeline grouped by month.
    private enum Row: Identifiable {
        case month(String)
        case entry(ChangelogEntry)
        var id: String {
            switch self {
            case .month(let m): return "month:\(m)"
            case .entry(let e): return e.id
            }
        }
    }

    private var visible: [ChangelogEntry] {
        let base = store.entries.filter { filter.matches($0) }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q) ||
            $0.body.lowercased().contains(q) ||
            $0.dateText.lowercased().contains(q)
        }
    }

    private var rows: [Row] {
        var out: [Row] = []
        var lastMonth: String?
        for e in visible {
            let m = Self.monthLabel(for: e)
            if m != lastMonth { out.append(.month(m)); lastMonth = m }
            out.append(.entry(e))
        }
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            filters
            Divider().overlay(Theme.divider)
            if visible.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(rows) { row in
                                switch row {
                                case .month(let label):
                                    monthHeader(label)
                                case .entry(let entry):
                                    EntryCard(
                                        entry: entry,
                                        isUnread: sessionNewIDs.contains(entry.id),
                                        flashing: flashID == entry.id
                                    )
                                    .id(entry.id)
                                }
                            }
                        }
                        .padding(16)
                    }
                    .onAppear { captureAndNavigate(proxy) }
                    .onChange(of: store.entries.count) { _, _ in captureAndNavigate(proxy) }
                    .onChange(of: filter) { _, _ in navigateToFirstNew(proxy) }
                }
            }
        }
        .background(Theme.bg)
        .onAppear {
            if store.entries.isEmpty { Task { await store.refresh() } }
        }
    }

    // MARK: navigation + flash

    /// Snapshot the unread set, clear the rail badge, then auto-jump to the
    /// first new item and flash its border.
    private func captureAndNavigate(_ proxy: ScrollViewProxy) {
        guard !didCapture, !store.entries.isEmpty else { return }
        didCapture = true
        sessionNewIDs = Set(
            store.entries.filter { $0.firstSeen > store.lastReadAt }.map { $0.id }
        )
        // Clear the rail badge now that the feed is open; sessionNewIDs keeps
        // the in-panel badges/flash alive for this viewing.
        store.markAllRead()
        navigateToFirstNew(proxy)
    }

    /// Scroll to the first new entry within the current filter and flash it.
    private func navigateToFirstNew(_ proxy: ScrollViewProxy) {
        guard let target = visible.first(where: { sessionNewIDs.contains($0.id) }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo(target.id, anchor: .top)
            }
            flash(target.id)
        }
    }

    private func flash(_ id: String) {
        flashID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if flashID == id { flashID = nil }
        }
    }

    private func newCount(for f: Filter) -> Int {
        store.entries.filter { f.matches($0) && sessionNewIDs.contains($0.id) }.count
    }

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMMM yyyy"
        return f
    }()

    private static func monthLabel(for e: ChangelogEntry) -> String {
        monthFormatter.string(from: Date(timeIntervalSince1970: e.sortKey))
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Updates")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(checkedText)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
            }
            Spacer()
            // Background watcher toggle — keeps polling even when the app is closed.
            Toggle(isOn: Binding(
                get: { daemon.isInstalled },
                set: { on in if on { daemon.install() } else { daemon.uninstall() } }
            )) {
                Label("Background watcher", systemImage: "bolt.badge.clock")
                    .font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.switch)
            .tint(Theme.claudeOrange)
            .help("Runs a tiny LaunchAgent that alerts you to new models even while Claude Elite is closed.")

            Button {
                Task { await store.refresh() }
            } label: {
                HStack(spacing: 5) {
                    if store.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text("Refresh")
                }
                .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.cardBg))
            .disabled(store.isRefreshing)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var checkedText: String {
        if let d = store.lastChecked {
            let rel = RelativeDateTimeFormatter()
            rel.unitsStyle = .full
            return "Synced \(rel.localizedString(for: d, relativeTo: Date())) · Claude Code · Platform · Models"
        }
        return "Syncing to the Claude changelog…"
    }

    private var filters: some View {
        HStack(spacing: 8) {
            ForEach(Filter.allCases) { f in
                let count = f == .all ? store.entries.count : store.entries.filter { f.matches($0) }.count
                let news = newCount(for: f)
                Button { filter = f } label: {
                    HStack(spacing: 6) {
                        Text("\(f.label)\(count > 0 ? "  \(count)" : "")")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(filter == f ? .white : Theme.dimText)
                        if news > 0 {
                            Text("\(news)")
                                .font(.system(size: 9, weight: .heavy, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.red))
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(
                        Capsule().fill(filter == f ? Theme.claudeOrange : Theme.cardBg)
                    )
                }
                .buttonStyle(.plain)
            }
            Spacer()
            searchField
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
            TextField("Search updates", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(Theme.text)
                .frame(width: 150)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Capsule().fill(Theme.cardBg))
    }

    private func monthHeader(_ label: String) -> some View {
        HStack(spacing: 10) {
            Text(label.uppercased())
                .font(.system(size: 10, weight: .heavy))
                .foregroundColor(Theme.dimText)
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
        .padding(.top, 6)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: query.isEmpty ? "antenna.radiowaves.left.and.right" : "magnifyingglass")
                .font(.system(size: 34))
                .foregroundColor(Theme.dimText)
            Text(searchEmptyTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.text)
            if let err = store.lastError, query.isEmpty {
                Text(err).font(.system(size: 11)).foregroundColor(Theme.dimText)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searchEmptyTitle: String {
        if !query.isEmpty { return "No updates match “\(query)”" }
        return store.isRefreshing ? "Fetching the latest…" : "Nothing here yet"
    }
}

// MARK: - Entry card

private struct EntryCard: View {
    let entry: ChangelogEntry
    let isUnread: Bool
    var flashing: Bool = false
    @State private var expanded = false
    @State private var flashPhase = false
    @State private var copied = false

    private var tint: Color {
        switch entry.source {
        case .model: return Theme.claudeOrange
        case .api: return Color(hex: "9C7DEB")
        case .claudeCode: return Color(hex: "5EC9D3")
        case .localModel: return Color(hex: "4ECB71")   // local/on-device green
        }
    }

    /// Version lifted out of a Claude Code title so it can render as a scannable
    /// pill instead of being buried in the heading.
    private var versionBadge: String? {
        guard entry.source == .claudeCode else { return nil }
        let v = entry.title.replacingOccurrences(of: "Claude Code ", with: "")
            .trimmingCharacters(in: .whitespaces)
        return v.isEmpty || v == entry.title ? nil : v
    }

    private var titleText: String {
        entry.source == .claudeCode && versionBadge != nil ? "Claude Code" : entry.title
    }

    /// Rough reading time, only surfaced for longer changelogs.
    private var readMinutes: Int? {
        let words = entry.body.split { $0 == " " || $0 == "\n" }.count
        guard words >= 60 else { return nil }
        return max(1, Int((Double(words) / 200.0).rounded()))
    }

    private var linkLabel: String {
        switch entry.source {
        case .claudeCode: return "View Source"
        case .api: return "Release notes"
        case .model: return "Documentation"
        case .localModel: return "Learn more"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: entry.source.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(tint)
                Text(entry.source.label.uppercased())
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundColor(tint)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(tint.opacity(0.15)))
                if let v = versionBadge {
                    Text(v)
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(tint)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(tint.opacity(0.15)))
                }
                if isUnread {
                    Text("NEW")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.red))
                }
                Spacer()
                if let m = readMinutes {
                    Text("\(m) min read")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Theme.dimText)
                }
                if isUnread {
                    Circle().fill(Theme.claudeOrange).frame(width: 7, height: 7)
                }
                Text(entry.dateText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(Theme.dimText)
            }

            Text(titleText)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(Theme.text)

            let lines = bodyLines
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array((expanded ? lines : Array(lines.prefix(4))).enumerated()), id: \.offset) { _, line in
                    bullet(line)
                }
            }

            HStack(spacing: 12) {
                if lines.count > 4 {
                    Button(expanded ? "Show less" : "Show \(lines.count - 4) more") {
                        withAnimation { expanded.toggle() }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.claudeOrange)
                }
                Spacer()
                if entry.source == .model {
                    Button {
                        let modelId = String(entry.id.dropFirst("model:".count))
                        NotificationCenter.default.post(
                            name: .tryModelInNewSession, object: nil,
                            userInfo: ["modelId": modelId])
                    } label: {
                        Label("Try it", systemImage: "play.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Theme.claudeOrange))
                    .help("Open a new session using this model")
                }
                if let url = entry.url {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                    } label: {
                        Label(copied ? "Copied" : "Copy link",
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.dimText)
                    .help("Copy this release-notes link to share")
                }
                if let url = entry.url, let u = URL(string: url) {
                    Link(destination: u) {
                        Label(linkLabel, systemImage: "arrow.up.right.square")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(Theme.dimText)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Theme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(borderColor, lineWidth: flashPhase ? 3 : 1.5)
                )
        )
        .onChange(of: flashing) { _, on in
            guard on else { return }
            flashPhase = true
            withAnimation(.easeInOut(duration: 0.4).repeatCount(5, autoreverses: true)) {
                flashPhase = false
            }
        }
    }

    private var borderColor: Color {
        if flashPhase { return Theme.claudeOrange }
        return entry.source == .model ? tint.opacity(0.5) : Color.clear
    }

    private var bodyLines: [String] {
        entry.body
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func bullet(_ raw: String) -> some View {
        let cleaned = raw.hasPrefix("- ") ? String(raw.dropFirst(2)) : raw
        var attr = (try? AttributedString(
            markdown: cleaned,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(cleaned)
        // Give inline `code` spans a faint chip background so identifiers pop.
        for run in attr.runs where run.inlinePresentationIntent?.contains(.code) == true {
            attr[run.range].backgroundColor = Theme.divider.opacity(0.7)
            attr[run.range].foregroundColor = Theme.claudeOrange
        }
        return HStack(alignment: .top, spacing: 6) {
            Text("•").foregroundColor(Theme.dimText)
            Text(attr)
                .font(.system(size: 12))
                .foregroundColor(Theme.text.opacity(0.9))
                .tint(Theme.claudeOrange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
