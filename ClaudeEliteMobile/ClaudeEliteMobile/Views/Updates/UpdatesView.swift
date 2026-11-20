import SwiftUI

/// The iOS twin of the Mac's Updates panel — the changelog feed of new Claude
/// models, Claude Code releases, and API notes served from the Mac. Rows expand
/// to show the full markdown body and link out to the source. Opening the tab
/// marks the feed read (clearing the unread badge on both devices).
struct UpdatesView: View {
    @Environment(MacLink.self) private var link

    @State private var updates: [UpdateEntry] = []
    @State private var filter: SourceFilter = .all
    @State private var loading = false
    @State private var errorText: String?
    @State private var lastChecked: Date?
    @State private var unreadCount = 0
    @State private var unreadBySource: [String: Int] = [:]
    @State private var query = ""

    enum SourceFilter: String, CaseIterable {
        case all = "", model = "model", api = "api", code = "claudeCode"
        var label: String {
            switch self {
            case .all: return "All"
            case .model: return "Models"
            case .api: return "Platform"
            case .code: return "Code"
            }
        }
        var icon: String {
            switch self {
            case .all: return "square.grid.2x2"
            case .model: return "sparkles"
            case .api: return "cpu"
            case .code: return "terminal"
            }
        }
    }

    /// When embedded inside another NavigationStack (the More tab), skip our own.
    var embedded = false

    /// Feed narrowed by the search field (title / body / date, case-insensitive).
    private var filtered: [UpdateEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return updates }
        return updates.filter {
            $0.title.lowercased().contains(q)
                || ($0.body?.lowercased().contains(q) ?? false)
                || ($0.dateText?.lowercased().contains(q) ?? false)
        }
    }

    /// Month separators interleaved with cards, so the feed reads as a timeline.
    private enum Row: Identifiable {
        case month(String)
        case entry(UpdateEntry)
        var id: String {
            switch self {
            case .month(let m): return "month:\(m)"
            case .entry(let e): return e.id
            }
        }
    }

    private var rows: [Row] {
        var out: [Row] = []
        var lastMonth: String?
        for e in filtered {
            if let m = Self.monthLabel(for: e), m != lastMonth {
                out.append(.month(m)); lastMonth = m
            }
            out.append(.entry(e))
        }
        return out
    }

    var body: some View {
        if embedded { inner } else { NavigationStack { inner } }
    }

    private var inner: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            content
        }
        .navigationTitle("Updates")
        .navigationBarTitleDisplayMode(embedded ? .inline : .large)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbarBackground(Theme.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .searchable(text: $query,
                    placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Search updates")
        .safeAreaInset(edge: .top, spacing: 0) { filterBar }
        .onChange(of: filter) { _, _ in Task { await load() } }
        .task { await load(markRead: true) }
        .refreshable { await load() }
    }

    // MARK: - Filter bar

    private var filterBar: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SourceFilter.allCases, id: \.self) { f in
                        FilterChip(
                            title: f.label,
                            icon: f.icon,
                            selected: filter == f,
                            badge: f == .all ? unreadCount : (unreadBySource[f.rawValue] ?? 0)
                        ) {
                            withAnimation(.easeOut(duration: 0.18)) { filter = f }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            Divider().overlay(Theme.surfaceRaised)
        }
        .background(Theme.bg)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if loading && updates.isEmpty {
            VStack(spacing: 14) {
                ProgressView().tint(Theme.accent)
                Text("Loading updates…")
                    .font(.footnote).foregroundStyle(Theme.textMuted)
            }
        } else if let errorText, updates.isEmpty {
            emptyState(icon: "wifi.exclamationmark", tint: Theme.warn,
                       title: "Can’t reach the Mac", message: errorText, showRetry: true)
        } else if !query.isEmpty && filtered.isEmpty {
            emptyState(icon: "magnifyingglass", tint: Theme.textMuted,
                       title: "No matches", message: "Nothing matches “\(query)”.",
                       showRetry: false)
        } else if updates.isEmpty {
            emptyState(icon: "sparkles", tint: Theme.textMuted,
                       title: "All caught up", message: "No updates in this view yet.",
                       showRetry: false)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    summaryHeader
                    ForEach(rows) { row in
                        switch row {
                        case .month(let label):
                            monthHeader(label)
                        case .entry(let u):
                            UpdateCard(update: u)
                        }
                    }
                    if let lastChecked {
                        Label("Checked \(lastChecked.relativeShort())", systemImage: "clock.arrow.circlepath")
                            .font(.caption2)
                            .foregroundStyle(Theme.textMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 6)
                            .padding(.bottom, 24)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
        }
    }

    private func monthHeader(_ label: String) -> some View {
        HStack(spacing: 10) {
            Text(label.uppercased())
                .font(.caption2.weight(.heavy))
                .foregroundStyle(Theme.textMuted)
            Rectangle().fill(Theme.surfaceRaised).frame(height: 1)
        }
        .padding(.top, 4)
    }

    private var summaryHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(filter == .all ? "What’s new" : filter.label)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("\(updates.count) update\(updates.count == 1 ? "" : "s")"
                     + (unreadCount > 0 ? " · \(unreadCount) new" : ""))
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            if unreadCount > 0 {
                Text("\(unreadCount) NEW")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Theme.accent, in: Capsule())
            }
        }
        .padding(.bottom, 2)
    }

    private func emptyState(icon: String, tint: Color, title: String,
                            message: String, showRetry: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 42, weight: .regular))
                .foregroundStyle(tint)
            Text(title).font(.headline).foregroundStyle(Theme.textPrimary)
            Text(message).font(.callout).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            if showRetry {
                Button("Retry") { Task { await load() } }
                    .buttonStyle(SecondaryButtonStyle())
                    .padding(.top, 2)
            }
        }
    }

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMMM yyyy"
        return f
    }()

    private static func monthLabel(for e: UpdateEntry) -> String? {
        guard let epoch = e.sortKey ?? e.firstSeen, epoch > 0 else { return nil }
        return monthFormatter.string(from: Date(timeIntervalSince1970: epoch))
    }

    private func load(markRead: Bool = false) async {
        loading = true
        defer { loading = false }
        do {
            let resp = try await link.fetchUpdates(source: filter.rawValue)
            updates = resp.updates
            unreadCount = resp.unreadCount ?? updates.filter { $0.isNew == true }.count
            unreadBySource = resp.unreadBySource ?? [:]
            lastChecked = resp.lastChecked.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            errorText = nil
            if markRead {
                try? await link.markUpdatesRead()
                NotificationCenter.default.post(name: .celUpdatesRead, object: nil)
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Filter chip

private struct FilterChip: View {
    let title: String
    let icon: String
    let selected: Bool
    var badge: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption2.weight(.semibold))
                Text(title).font(.subheadline.weight(.semibold))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(selected ? Theme.accent : .white)
                        .frame(minWidth: 17)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(selected ? Color.white : Theme.accent, in: Capsule())
                }
            }
            .foregroundStyle(selected ? .white : Theme.textSecondary)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background {
                Capsule()
                    .fill(selected ? Theme.accent : Theme.surface)
                    .overlay(
                        Capsule().stroke(selected ? .clear : Theme.surfaceRaised, lineWidth: 1)
                    )
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Update card

struct UpdateCard: View {
    @Environment(MacLink.self) private var link
    let update: UpdateEntry
    @State private var expanded = false
    @State private var trying = false

    /// Per-source accent so the feed reads at a glance (all in-palette).
    private var tint: Color {
        switch update.source {
        case "model": return Theme.accentBright
        case "api": return Theme.synNumber
        case "claudeCode": return Theme.ok
        default: return Theme.accent
        }
    }

    /// Version lifted out of a Claude Code title so it renders as a scannable
    /// pill instead of being buried in the heading.
    private var versionBadge: String? {
        guard update.source == "claudeCode" else { return nil }
        let v = update.title.replacingOccurrences(of: "Claude Code ", with: "")
            .trimmingCharacters(in: .whitespaces)
        return v.isEmpty || v == update.title ? nil : v
    }

    private var titleText: String {
        update.source == "claudeCode" && versionBadge != nil ? "Claude Code" : update.title
    }

    /// Rough reading time, only surfaced for longer changelogs.
    private var readMinutes: Int? {
        guard let body = update.body else { return nil }
        let words = body.split { $0 == " " || $0 == "\n" }.count
        guard words >= 60 else { return nil }
        return max(1, Int((Double(words) / 200.0).rounded()))
    }

    private var linkLabel: String {
        switch update.source {
        case "claudeCode": return "View Source"
        case "api": return "Release notes"
        case "model": return "Docs"
        default: return "Learn more"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) { expanded.toggle() }
            } label: {
                header
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    Divider().overlay(Theme.surfaceRaised)
                    if let body = update.body, !body.isEmpty {
                        ChatMarkdownText(text: body, font: .footnote, color: Theme.textSecondary)
                    }
                    actionRow
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(update.isNew == true ? tint.opacity(0.5) : Theme.surfaceRaised, lineWidth: 1)
        )
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            if update.source == "model" {
                Button(action: tryModel) {
                    HStack(spacing: 6) {
                        if trying {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "play.circle.fill")
                        }
                        Text("Try it")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(trying || link.status != .connected)
            }
            if let url = update.linkURL {
                ShareLink(item: url) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                        Text("Share")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Theme.surfaceRaised.opacity(0.6), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            if let url = update.linkURL {
                Link(destination: url) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right")
                        Text(linkLabel)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(tint.opacity(0.14), in: Capsule())
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Spin up a fresh session on the Mac pinned to this model, then jump into
    /// its transcript (History pushes the detail off `.celOpenThread`).
    private func tryModel() {
        guard !trying, update.id.hasPrefix("model:") else { return }
        let modelId = String(update.id.dropFirst("model:".count))
        trying = true
        Task {
            defer { trying = false }
            do {
                let resp = try await link.createSession()
                _ = try? await link.setThreadModel(sessionId: resp.sessionId, model: modelId)
                let thread = ThreadSummary(
                    id: resp.sessionId,
                    title: update.title,
                    workingDir: resp.workingDir,
                    updatedAt: Date().timeIntervalSince1970,
                    totalCost: nil,
                    projectId: nil
                )
                NotificationCenter.default.post(name: .celOpenThread, object: nil,
                                                userInfo: ["thread": thread])
            } catch {
                // Surface nothing intrusive; the feed stays put on failure.
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: update.symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(update.label.uppercased())
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(tint)
                    if let v = versionBadge {
                        Text(v)
                            .font(.system(size: 10, weight: .heavy, design: .monospaced))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(tint.opacity(0.14), in: Capsule())
                    }
                    if update.isNew == true {
                        Text("NEW")
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Theme.accent, in: Capsule())
                    }
                    Spacer(minLength: 0)
                    if let m = readMinutes {
                        Text("\(m) min")
                            .font(.caption2).foregroundStyle(Theme.textMuted)
                    }
                    if let d = update.dateText, !d.isEmpty {
                        Text(d).font(.caption2).foregroundStyle(Theme.textMuted).lineLimit(1)
                    }
                }
                Text(titleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textMuted)
                .rotationEffect(.degrees(expanded ? 180 : 0))
                .padding(.top, 2)
        }
        .padding(14)
        .contentShape(Rectangle())
    }
}
