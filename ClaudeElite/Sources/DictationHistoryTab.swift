import SwiftUI

// Searchable / sortable / filterable browser over every recorded dictation —
// the voice_dictations table surfaced right inside the Voice tab. Reads
// DictationStore, filters and sorts in memory for instant response, and reloads
// automatically whenever a new dictation lands.

struct DictationHistoryTab: View {
    @State private var store = DictationStore.shared

    @State private var allRows: [DictationStore.Row] = []
    @State private var search = ""
    @State private var source: SourceFilter = .all
    @State private var status: StatusFilter = .all
    @State private var sort: Sort = .newest
    @State private var expanded: Set<String> = []

    enum SourceFilter: String, CaseIterable, Identifiable {
        case all, native, remote
        var id: String { rawValue }
        var label: String { self == .all ? "All sources" : (self == .native ? "Mac" : "iPhone") }
    }
    enum StatusFilter: String, CaseIterable, Identifiable {
        case all, sent, unsent, canceled
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }
    enum Sort: String, CaseIterable, Identifiable {
        case newest, oldest, longest, mostText
        var id: String { rawValue }
        var label: String {
            switch self {
            case .newest: return "Newest first"
            case .oldest: return "Oldest first"
            case .longest: return "Longest"
            case .mostText: return "Most text"
            }
        }
    }

    private var filtered: [DictationStore.Row] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        var rows = allRows.filter { r in
            if source != .all && r.source != source.rawValue { return false }
            switch status {
            case .all: break
            case .sent: if !r.wasSent { return false }
            case .unsent: if r.wasSent || r.canceled { return false }
            case .canceled: if !r.canceled { return false }
            }
            if !q.isEmpty {
                return r.finalText.lowercased().contains(q)
                    || r.device.lowercased().contains(q)
                    || r.source.lowercased().contains(q)
            }
            return true
        }
        switch sort {
        case .newest:   rows.sort { $0.startedAt > $1.startedAt }
        case .oldest:   rows.sort { $0.startedAt < $1.startedAt }
        case .longest:  rows.sort { $0.durationMs > $1.durationMs }
        case .mostText: rows.sort { $0.charCount > $1.charCount }
        }
        return rows
    }

    private var todayCount: Int {
        let start = Calendar.current.startOfDay(for: Date())
        return allRows.filter { $0.startedAt >= start }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            statsRow
            toolbar
            Divider().overlay(Theme.divider)
            header
            Divider().overlay(Theme.divider)
            if filtered.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { i, row in
                            DictationRowView(
                                row: row,
                                zebra: i % 2 == 1,
                                isExpanded: expanded.contains(row.id),
                                onToggle: {
                                    if expanded.contains(row.id) { expanded.remove(row.id) }
                                    else { expanded.insert(row.id) }
                                })
                        }
                    }
                }
            }
        }
        .background(Theme.bg)
        .onAppear(perform: reload)
        .onChange(of: store.totalCount) { _, _ in reload() }
    }

    private func reload() { allRows = store.recent(limit: 3000) }

    // MARK: Stats

    private var statsRow: some View {
        HStack(spacing: 10) {
            stat("\(store.totalCount)", "TOTAL")
            stat("\(todayCount)", "TODAY")
            stat("\(filtered.count)", "SHOWING")
            stat(avgDuration, "AVG LENGTH")
            stat("\(store.duplicatesSuppressed)", "DE-DUPED")
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var avgDuration: String {
        let secs = filtered.map { $0.durationMs }.reduce(0, +) / 1000
        guard !filtered.isEmpty else { return "—" }
        return String(format: "%.1fs", secs / Double(filtered.count))
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 18, weight: .bold, design: .rounded)).foregroundStyle(Theme.text)
            Text(label).font(Font2.label).foregroundStyle(Theme.dimText)
        }
        .frame(minWidth: 64, alignment: .leading)
        .padding(.vertical, 6).padding(.horizontal, 10)
        .background(Theme.cardBg, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.dimText)
                TextField("search transcripts", text: $search)
                    .textFieldStyle(.plain).font(Font2.mono12).foregroundStyle(Theme.text)
                    .frame(width: 200)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Theme.dimText)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg, in: Capsule())
            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))

            picker("Source", SourceFilter.allCases, $source) { $0.label }
            picker("Status", StatusFilter.allCases, $status) { $0.label }
            picker("Sort", Sort.allCases, $sort) { $0.label }

            Spacer()
            Button(action: reload) {
                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.dimText)
            }.buttonStyle(.plain).help("Reload")
        }
        .padding(.horizontal, 14).padding(.bottom, 8)
    }

    private func picker<T: Hashable & Identifiable>(_ title: String, _ options: [T],
                                                    _ binding: Binding<T>,
                                                    _ label: @escaping (T) -> String) -> some View {
        Menu {
            ForEach(options) { o in Button(label(o)) { binding.wrappedValue = o } }
        } label: {
            HStack(spacing: 4) {
                Text(label(binding.wrappedValue)).font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg, in: Capsule())
            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(title)
    }

    // MARK: Column header

    private var header: some View {
        HStack(spacing: 10) {
            Text("WHEN").frame(width: 116, alignment: .leading)
            Text("SRC").frame(width: 46, alignment: .leading)
            Text("LENGTH").frame(width: 56, alignment: .trailing)
            Text("CHARS").frame(width: 48, alignment: .trailing)
            Text("TRANSCRIPT").frame(maxWidth: .infinity, alignment: .leading)
            Text("FLAGS").frame(width: 84, alignment: .trailing)
        }
        .font(Font2.label).foregroundStyle(Theme.dimText)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(Theme.panelBg)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "mic.slash").font(.system(size: 30)).foregroundStyle(Theme.dimText.opacity(0.5))
            Text(allRows.isEmpty ? "No dictations recorded yet" : "Nothing matches these filters")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.dimText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Row

private struct DictationRowView: View {
    let row: DictationStore.Row
    let zebra: Bool
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.time.string(from: row.startedAt))
                        .font(Font2.mono11).foregroundStyle(Theme.text)
                    Text(Self.rel.localizedString(for: row.startedAt, relativeTo: Date()))
                        .font(.system(size: 9)).foregroundStyle(Theme.dimText)
                }
                .frame(width: 116, alignment: .leading)

                Text(row.source == "remote" ? "iPhone" : "Mac")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(row.source == "remote" ? Color(hex: "8B5CF6") : Theme.claudeOrange)
                    .frame(width: 46, alignment: .leading)

                Text(String(format: "%.1fs", row.durationMs / 1000))
                    .font(Font2.mono11).foregroundStyle(Theme.dimText)
                    .frame(width: 56, alignment: .trailing)

                Text("\(row.charCount)")
                    .font(Font2.mono11).foregroundStyle(Theme.dimText)
                    .frame(width: 48, alignment: .trailing)

                Text(row.finalText.isEmpty ? "—" : row.finalText)
                    .font(Font2.mono12).foregroundStyle(row.finalText.isEmpty ? Theme.dimText : Theme.text)
                    .lineLimit(isExpanded ? nil : 1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                HStack(spacing: 4) {
                    if row.canceled {
                        flag("xmark", Theme.error, "Canceled")
                    } else if row.wasSent {
                        flag("paperplane.fill", Theme.success, "Sent to Claude")
                    }
                    if row.dupSuppressed > 0 {
                        flag("doc.on.doc", Theme.warning, "\(row.dupSuppressed) duplicate tails suppressed")
                    }
                }
                .frame(width: 84, alignment: .trailing)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.finalText).font(Font2.mono12).foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 12) {
                        meta("device", row.device.isEmpty ? "—" : row.device)
                        meta("partials", "\(row.partialCount)")
                        meta("id", String(row.id.prefix(8)))
                    }
                }
                .padding(.horizontal, 14).padding(.bottom, 10)
            }
        }
        .background(zebra ? Theme.cardBg.opacity(0.35) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
    }

    private func flag(_ icon: String, _ tint: Color, _ help: String) -> some View {
        Image(systemName: icon).font(.system(size: 9, weight: .bold)).foregroundStyle(tint).help(help)
    }
    private func meta(_ k: String, _ v: String) -> some View {
        HStack(spacing: 3) {
            Text(k).font(Font2.label).foregroundStyle(Theme.dimText)
            Text(v).font(Font2.mono11).foregroundStyle(Theme.dimText)
        }
    }

    static let time: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d, HH:mm"; return f
    }()
    static let rel = RelativeDateTimeFormatter()
}
