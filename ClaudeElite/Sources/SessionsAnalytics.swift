import SwiftUI
import AppKit
import Charts

// MARK: - Top-level pane

/// A drilldown analyzer over every session's costs, tokens, and timing.
/// Left pane: searchable, sortable table of all 1.3K sessions.
/// Right pane: everything about the selected session — per-turn rows,
/// per-token-type cost breakdown, cache efficiency, timeline sparkline.
struct SessionsAnalyticsPane: View {
    @Bindable var usage = UsageStore.shared
    @State private var summaries: [UsageStore.SessionCostSummary] = []
    @State private var rows: [UsageStore.SessionCostSummary] = []
    @State private var isComputing: Bool = false
    @State private var selection: UUID?
    @State private var filter: String = ""
    @State private var sortKey: SortKey = .cost
    @State private var sortAscending: Bool = false
    @State private var windowDays: Int = 30
    @State private var minCost: Double = 0

    enum SortKey: String, CaseIterable, Identifiable {
        case cost, tokens, turns, lastSeen, duration, cacheHit
        var id: String { rawValue }
        var label: String {
            switch self {
            case .cost:     return "Cost"
            case .tokens:   return "Tokens"
            case .turns:    return "Turns"
            case .lastSeen: return "Last seen"
            case .duration: return "Duration"
            case .cacheHit: return "Cache hit %"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            leftPane
            Divider().overlay(Theme.divider)
            rightPane
        }
        .background(Theme.bg)
        .task {
            if summaries.isEmpty { await recompute() }
        }
        .onChange(of: usage.entries.count) { _, _ in
            Task { await recompute() }
        }
        .onChange(of: filter) { _, _ in recomputeRows() }
        .onChange(of: sortKey) { _, _ in recomputeRows() }
        .onChange(of: sortAscending) { _, _ in recomputeRows() }
        .onChange(of: windowDays) { _, _ in recomputeRows() }
        .onChange(of: minCost) { _, _ in recomputeRows() }
    }

    // MARK: - Left

    private var leftPane: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            filterRow
            Divider().overlay(Theme.divider)

            if isComputing {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Aggregating \(usage.entries.count) entries…")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { s in
                            SessionRow(summary: s, selected: selection == s.id)
                                .onTapGesture { selection = s.id }
                            Divider().overlay(Theme.divider.opacity(0.5))
                        }
                    }
                }
            }
        }
        .frame(width: 480)
        .background(Theme.panelBg)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "list.bullet.rectangle.portrait.fill")
                .foregroundColor(Theme.claudeOrange)
            Text("Sessions").font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Text("\(rows.count) / \(summaries.count)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Spacer()
            Button { Task { await recompute() } } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 11))
            }.buttonStyle(.plain).help("Recompute from UsageStore")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var filterRow: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "filter by project or model",
                                text: $filter, monospaced: true).frame(height: 20)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Theme.surfaceBg)

            HStack(spacing: 4) {
                Picker("", selection: $windowDays) {
                    Text("7d").tag(7)
                    Text("30d").tag(30)
                    Text("90d").tag(90)
                    Text("All").tag(0)
                }.pickerStyle(.segmented).frame(width: 180)
                Spacer()
                Menu {
                    ForEach(SortKey.allCases) { k in
                        Button {
                            if sortKey == k { sortAscending.toggle() }
                            else { sortKey = k; sortAscending = false }
                        } label: {
                            HStack {
                                Text(k.label)
                                if sortKey == k {
                                    Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text("Sort: \(sortKey.label)")
                            .font(.system(size: 10, design: .monospaced))
                    }
                    .foregroundColor(Theme.dimText)
                }.menuStyle(.borderlessButton).fixedSize()
            }
            .padding(.horizontal, 10).padding(.vertical, 3)
        }
    }

    private func filteredSorted() -> [UsageStore.SessionCostSummary] {
        let cutoff = windowDays > 0 ? Date().addingTimeInterval(-Double(windowDays) * 86400) : Date.distantPast
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        var out = summaries.filter { s in
            if s.lastSeen < cutoff { return false }
            if s.costUsd < minCost { return false }
            if q.isEmpty { return true }
            if s.projectPath?.lowercased().contains(q) == true { return true }
            if s.dominantModel.lowercased().contains(q) { return true }
            if s.id.uuidString.lowercased().hasPrefix(q) { return true }
            return false
        }
        out.sort { a, b in
            switch sortKey {
            case .cost:     return sortAscending ? a.costUsd < b.costUsd : a.costUsd > b.costUsd
            case .tokens:   return sortAscending ? a.totalTokens < b.totalTokens : a.totalTokens > b.totalTokens
            case .turns:    return sortAscending ? a.turns < b.turns : a.turns > b.turns
            case .lastSeen: return sortAscending ? a.lastSeen < b.lastSeen : a.lastSeen > b.lastSeen
            case .duration: return sortAscending ? a.durationSeconds < b.durationSeconds : a.durationSeconds > b.durationSeconds
            case .cacheHit: return sortAscending ? a.cacheHitRatio < b.cacheHitRatio : a.cacheHitRatio > b.cacheHitRatio
            }
        }
        return out
    }

    /// Memoize the filter+sort once per input change so `body` never recomputes
    /// it (it was being run 3× per render over ~1.3K sessions, which is what
    /// stalled the view on entry and on every keystroke).
    private func recomputeRows() {
        rows = filteredSorted()
    }

    // MARK: - Right

    @ViewBuilder private var rightPane: some View {
        if let sid = selection ?? rows.first?.id,
           let s = summaries.first(where: { $0.id == sid }) {
            SessionDetailView(summary: s)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "cursorarrow.click")
                    .font(.system(size: 28))
                    .foregroundColor(Theme.dimText)
                Text("Pick a session to analyze")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Compute

    @MainActor private func recompute() async {
        isComputing = true
        await Task.yield()
        summaries = usage.sessionSummaries()
        recomputeRows()
        isComputing = false
    }
}

// MARK: - Left-pane row

struct SessionRow: View {
    let summary: UsageStore.SessionCostSummary
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Dominant model dot
            Circle()
                .fill(familyColor(for: summary.dominantModel))
                .frame(width: 8, height: 8)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(projectName)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(selected ? Theme.claudeOrange : Theme.text)
                        .lineLimit(1)
                    if summary.anyEstimated {
                        Text("~")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.warning)
                            .help("Estimated from list prices")
                    }
                }
                Text(summary.id.uuidString.prefix(8) + " · " + shortModel(summary.dominantModel))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1)
                HStack(spacing: 10) {
                    Label("\(summary.turns)", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                    Label(formatK(summary.totalTokens),
                          systemImage: "text.alignleft")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                    if summary.cacheHitRatio > 0 {
                        Label("\(Int(summary.cacheHitRatio * 100))%",
                              systemImage: "cylinder.split.1x2.fill")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.info)
                            .help("Cache hit ratio")
                    }
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "%@$%.4f",
                            summary.anyEstimated ? "~" : "",
                            summary.costUsd))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                Text(relativeShort(summary.lastSeen))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(selected ? Theme.claudeOrange.opacity(0.1) : Color.clear)
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Theme.claudeOrange).frame(width: 2) }
        }
        .contentShape(Rectangle())
    }

    private var projectName: String {
        guard let p = summary.projectPath, !p.isEmpty else { return "(no project)" }
        return (p as NSString).lastPathComponent
    }
}

// MARK: - Detail pane

struct SessionDetailView: View {
    let summary: UsageStore.SessionCostSummary
    @Bindable var usage = UsageStore.shared
    @State private var turns: [UsageStore.Entry] = []
    @State private var runningTotals: [Double] = []
    @State private var tab: DetailTab = .summary
    @State private var timelineEventCount: Int = 0

    enum DetailTab: String, CaseIterable, Identifiable {
        case summary, timeline
        var id: String { rawValue }
        var label: String {
            switch self {
            case .summary: return "Summary"
            case .timeline: return "Timeline"
            }
        }
        var icon: String {
            switch self {
            case .summary: return "chart.pie.fill"
            case .timeline: return "waveform.path.ecg"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider().overlay(Theme.divider)
            switch tab {
            case .summary:
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        headerCard
                        costBreakdownCard
                        cacheCard
                        byModelCard
                        turnsTable
                    }
                    .padding(18)
                }
            case .timeline:
                TimelineView(sessionId: summary.id)
            }
        }
        .onAppear { loadTurns(); refreshEventCount() }
        .onChange(of: summary.id) { _, _ in loadTurns(); refreshEventCount() }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(DetailTab.allCases) { t in
                Button { tab = t } label: {
                    HStack(spacing: 5) {
                        Image(systemName: t.icon)
                        Text(t.label)
                        if t == .timeline, timelineEventCount > 0 {
                            Text("\(timelineEventCount)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Theme.claudeOrange.opacity(0.2))
                                .foregroundColor(Theme.claudeOrange)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(tab == t ? Theme.claudeOrange.opacity(0.15) : Color.clear)
                    .foregroundColor(tab == t ? Theme.claudeOrange : Theme.dimText)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panelBg)
    }

    private func refreshEventCount() {
        timelineEventCount = TimelineStore.shared.eventCount(for: summary.id)
    }

    // ------ Header card ------

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(projectTitle)
                            .font(.system(size: 18, weight: .heavy, design: .monospaced))
                            .foregroundColor(Theme.text)
                        if summary.allExact {
                            Label("EXACT", systemImage: "checkmark.seal.fill")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.success)
                        } else {
                            Label("ESTIMATED", systemImage: "scale.3d")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.warning)
                        }
                    }
                    Text(summary.id.uuidString)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .textSelection(.enabled)
                    if let p = summary.projectPath {
                        Text(p)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%@$%.4f",
                                summary.anyEstimated ? "~" : "",
                                summary.costUsd))
                        .font(.system(size: 22, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                    Text("session cost")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
            }

            // Inline stat pills
            HStack(spacing: 6) {
                StatPill(label: "Turns", value: "\(summary.turns)")
                StatPill(label: "Avg / turn",
                         value: String(format: "%@$%.4f",
                                       summary.anyEstimated ? "~" : "",
                                       summary.avgCostPerTurn))
                StatPill(label: "Started", value: shortDate(summary.firstSeen))
                StatPill(label: "Ended", value: shortDate(summary.lastSeen))
                StatPill(label: "Duration", value: prettyDuration(summary.durationSeconds))
            }
        }
        .padding(16)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var projectTitle: String {
        guard let p = summary.projectPath, !p.isEmpty else { return "Session" }
        return (p as NSString).lastPathComponent
    }

    // ------ Cost breakdown ------

    private var costBreakdownCard: some View {
        let b = summary.costBreakdown()
        let total = max(0.0001, b.input + b.output + b.cacheR + b.cacheW)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Cost breakdown by token type")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)

            Text("Split of this session's \(summary.anyEstimated ? "estimated" : "exact") cost using the dominant-model price table (\(summary.dominantModel)).")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)

            StackedBar(segments: [
                .init(label: "Output", color: Theme.success, value: b.output, tokens: summary.outputTokens),
                .init(label: "Input",  color: Theme.info,    value: b.input,  tokens: summary.inputTokens),
                .init(label: "CacheW", color: Theme.warning, value: b.cacheW, tokens: summary.cacheWriteTokens),
                .init(label: "CacheR", color: Theme.dimText, value: b.cacheR, tokens: summary.cacheReadTokens),
            ])

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow2(label: "Output tokens",  tokens: summary.outputTokens,    cost: b.output, pct: b.output/total,  tint: Theme.success)
                GridRow2(label: "Input tokens",   tokens: summary.inputTokens,     cost: b.input,  pct: b.input/total,   tint: Theme.info)
                GridRow2(label: "Cache writes",   tokens: summary.cacheWriteTokens, cost: b.cacheW, pct: b.cacheW/total,  tint: Theme.warning)
                GridRow2(label: "Cache reads",    tokens: summary.cacheReadTokens,  cost: b.cacheR, pct: b.cacheR/total,  tint: Theme.dimText)
            }
        }
        .padding(16)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // ------ Cache efficiency ------

    private var cacheCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Cache efficiency")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Int(summary.cacheHitRatio * 100))%")
                        .font(.system(size: 22, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.info)
                    Text("of input served from cache")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                }
                Divider().frame(height: 40).overlay(Theme.divider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "$%.4f", summary.cacheSavings()))
                        .font(.system(size: 22, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.success)
                    Text("saved vs full-rate input")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
            }
            Text("Cache reads are billed at 10% of the input rate. A session that re-uses context across many turns pays a fraction of what it would cost if every turn re-sent the whole history as fresh input.")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
        }
        .padding(16)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // ------ By model ------

    private var byModelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Models used (\(summary.byModel.count))")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            VStack(spacing: 4) {
                ForEach(summary.byModel.sorted(by: { $0.value > $1.value }), id: \.key) { model, turns in
                    HStack {
                        Circle().fill(familyColor(for: model)).frame(width: 8, height: 8)
                        Text(model).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.text)
                        Spacer()
                        Text("\(turns) turn\(turns == 1 ? "" : "s")")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
            }
        }
        .padding(16)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // ------ Per-turn table ------

    private var turnsTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Per-turn breakdown")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                Spacer()
                Text("\(turns.count) turns · chronological")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }

            LazyVStack(spacing: 0) {
                HStack(spacing: 8) {
                    colHeader("#", width: 32)
                    colHeader("Time", width: 120)
                    colHeader("Model", width: 150)
                    colHeader("Input",   width: 70, alignment: .trailing)
                    colHeader("Output",  width: 70, alignment: .trailing)
                    colHeader("CacheR",  width: 80, alignment: .trailing)
                    colHeader("CacheW",  width: 70, alignment: .trailing)
                    colHeader("Cost",    width: 90, alignment: .trailing)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .background(Theme.surfaceBg)
                Divider().overlay(Theme.divider)

                // Running total column is useful at-a-glance (precomputed in O(n))
                ForEach(Array(turns.enumerated()), id: \.element.id) { idx, e in
                    let running = idx < runningTotals.count ? runningTotals[idx] : 0
                    HStack(spacing: 8) {
                        Text("\(idx + 1)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText).frame(width: 32, alignment: .leading)
                        Text(shortDateTime(e.timestamp))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText).frame(width: 120, alignment: .leading)
                        HStack(spacing: 4) {
                            Circle().fill(familyColor(for: e.model)).frame(width: 6, height: 6)
                            Text(shortModel(e.model))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.text).lineLimit(1)
                        }.frame(width: 150, alignment: .leading)
                        Text(formatK(e.inputTokens)).monoCol(width: 70, color: Theme.info)
                        Text(formatK(e.outputTokens)).monoCol(width: 70, color: Theme.success)
                        Text(formatK(e.cacheReadTokens)).monoCol(width: 80, color: Theme.dimText)
                        Text(formatK(e.cacheWriteTokens)).monoCol(width: 70, color: Theme.warning)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(String(format: "%@$%.4f",
                                        e.costIsExact ? "" : "~",
                                        e.costUsd))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.claudeOrange)
                            Text(String(format: "Σ $%.4f", running))
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                        }
                        .frame(width: 90, alignment: .trailing)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                    .background(idx % 2 == 0 ? Color.clear : Theme.surfaceBg.opacity(0.4))
                }
            }
            .background(Theme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func colHeader(_ s: String, width: CGFloat, alignment: Alignment = .leading) -> some View {
        Text(s)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(Theme.dimText)
            .frame(width: width, alignment: alignment)
            .padding(.horizontal, 4)
    }

    private func loadTurns() {
        let loaded = usage.entriesForSession(summary.id)
        var acc = 0.0
        runningTotals = loaded.map { acc += $0.costUsd; return acc }
        turns = loaded
    }
}

// MARK: - Widgets

struct StatPill: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 8, weight: .semibold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Text(value).font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

struct StackedBar: View {
    struct Segment: Identifiable {
        var id = UUID()
        let label: String
        let color: Color
        let value: Double
        let tokens: Int
    }
    let segments: [Segment]

    private var total: Double { max(0.0001, segments.reduce(0) { $0 + $1.value }) }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(segments) { s in
                    Rectangle().fill(s.color)
                        .frame(width: max(0, geo.size.width * CGFloat(s.value / total)))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .frame(height: 10)
    }
}

struct GridRow2: View {
    let label: String
    let tokens: Int
    let cost: Double
    let pct: Double
    let tint: Color
    var body: some View {
        GridRow {
            HStack(spacing: 6) {
                Rectangle().fill(tint).frame(width: 10, height: 10).cornerRadius(2)
                Text(label).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.text)
            }
            Text(formatK(tokens)).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText)
                .gridColumnAlignment(.trailing)
            Text(String(format: "$%.4f", cost)).font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(Theme.claudeOrange)
                .gridColumnAlignment(.trailing)
            Text("\(Int(pct * 100))%").font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText).gridColumnAlignment(.trailing)
        }
    }
}

// MARK: - helpers

private extension View {
    func monoCol(width: CGFloat, color: Color) -> some View {
        self.font(.system(size: 10, design: .monospaced))
            .foregroundColor(color)
            .frame(width: width, alignment: .trailing)
    }
}

func familyColor(for model: String) -> Color {
    let l = model.lowercased()
    if l.contains("opus")   { return Theme.claudeOrange }
    if l.contains("sonnet") { return Color(hex: "9C7DEB") }
    if l.contains("haiku")  { return Color(hex: "5EC9D3") }
    return Theme.dimText
}

func shortModel(_ m: String) -> String {
    m.replacingOccurrences(of: "claude-", with: "")
     .replacingOccurrences(of: "-20251001", with: "")
}

func formatK(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n)/1_000_000) }
    if n >= 1_000 { return String(format: "%.1fK", Double(n)/1_000) }
    return "\(n)"
}

func shortDateTime(_ d: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "MMM d HH:mm:ss"
    return f.string(from: d)
}
func shortDate(_ d: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "MMM d, yyyy · HH:mm"
    return f.string(from: d)
}
func relativeShort(_ d: Date) -> String {
    let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated
    return f.localizedString(for: d, relativeTo: Date())
}
func prettyDuration(_ s: TimeInterval) -> String {
    if s < 60 { return "\(Int(s))s" }
    if s < 3600 { return String(format: "%dm %ds", Int(s)/60, Int(s) % 60) }
    if s < 86400 { return String(format: "%dh %dm", Int(s)/3600, (Int(s) % 3600) / 60) }
    return String(format: "%dd %dh", Int(s)/86400, (Int(s) % 86400) / 3600)
}
