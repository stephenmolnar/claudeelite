import SwiftUI
import Charts

/// Live analytics for the ticket tracker. Aggregates everything against
/// `TicketStore.shared` (and per-ticket cost rollups against `UsageStore`),
/// so it tracks live as tickets and turns land — no manual refresh needed.
struct TicketsAnalyticsPane: View {
    @Bindable var tickets = TicketStore.shared
    @Bindable var projects = ProjectStore.shared
    @Bindable var usage = UsageStore.shared

    @State private var projectFilter: UUID? = nil   // nil = all projects
    @State private var velocityDays: Int = 30
    @State private var velocityBucket: VelocityBucket = .day
    @State private var velocityGroup: VelocityGroup = .kind
    @State private var percentileDays: Int = 60

    enum VelocityBucket: String, CaseIterable, Identifiable {
        case day, week
        var id: String { rawValue }
        var seconds: TimeInterval { self == .week ? 7 * 86400 : 86400 }
        var label: String { self == .week ? "Weekly" : "Daily" }
    }
    enum VelocityGroup: String, CaseIterable, Identifiable {
        case kind, priority, status
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    private var filtered: [TicketStore.Ticket] {
        guard let pid = projectFilter else { return tickets.tickets }
        return tickets.tickets.filter { $0.projectId == pid }
    }

    typealias CostRollup = (total: Double, byModel: [String: Double], anyEstimated: Bool, turns: Int)

    var body: some View {
        ScrollView {
            // Compute the cost rollup once per render — every section that
            // needs cost reads from this single map.
            let costMap = TicketStore.shared.costBatchAll()
            VStack(alignment: .leading, spacing: 14) {
                header
                heroCards(costMap: costMap)
                velocitySection
                distributionRow
                agingSection
                percentilesSection
                expensiveSection(costMap: costMap)
                projectHealthSection(costMap: costMap)
                costByKindSection(costMap: costMap)
            }
            .padding(14)
        }
        .background(Theme.bg)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.pie.fill").foregroundColor(Theme.claudeOrange)
            Text("Tickets Analytics")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Text("\(filtered.count) tickets")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Spacer()
            projectPicker
        }
    }

    private var projectPicker: some View {
        Menu {
            Button("All projects") { projectFilter = nil }
            Divider()
            ForEach(projects.projects, id: \.id) { p in
                Button(p.name) { projectFilter = p.id }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(projectFilter.flatMap { projects.project(for: $0)?.name } ?? "All projects")
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9))
            }
            .font(.system(size: 11))
            .foregroundColor(Theme.text)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Theme.panelBg)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 200)
    }

    // MARK: - Hero metric cards

    private func heroCards(costMap: [UUID: CostRollup]) -> some View {
        let now = Date()
        let weekAgo = now.addingTimeInterval(-7 * 86400)
        let priorWeek = now.addingTimeInterval(-14 * 86400)
        let openCount = filtered.filter { $0.status == .open || $0.status == .inProgress }.count
        let createdThisWeek = filtered.filter { $0.createdAt >= weekAgo }.count
        let createdPriorWeek = filtered.filter { $0.createdAt >= priorWeek && $0.createdAt < weekAgo }.count
        let closedThisWeek = filtered.filter { ($0.closedAt ?? .distantPast) >= weekAgo }.count
        let weekCost: (Double, Bool) = {
            var sum = 0.0
            var est = false
            for t in filtered where t.updatedAt >= weekAgo {
                guard let c = costMap[t.id] else { continue }
                sum += c.total
                if c.anyEstimated { est = true }
            }
            return (sum, est)
        }()
        let createdDelta = createdThisWeek - createdPriorWeek
        return HStack(spacing: 10) {
            MetricCard(icon: "tray.full",
                       title: "Open",
                       value: "\(openCount)",
                       tint: Theme.warning)
            MetricCard(icon: "plus.circle",
                       title: "Created (7d)",
                       value: "\(createdThisWeek)" + (createdDelta == 0 ? "" : (createdDelta > 0 ? " ↑\(createdDelta)" : " ↓\(-createdDelta)")),
                       tint: Theme.info)
            MetricCard(icon: "checkmark.seal",
                       title: "Closed (7d)",
                       value: "\(closedThisWeek)",
                       tint: Theme.success)
            MetricCard(icon: "dollarsign.circle",
                       title: "Cost (7d)",
                       value: weekCost.1
                            ? String(format: "~$%.2f", weekCost.0)
                            : String(format: "$%.2f", weekCost.0),
                       tint: Theme.claudeOrange)
        }
    }

    // MARK: - Velocity

    private var velocitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Velocity")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                Spacer()
                Picker("", selection: $velocityGroup) {
                    ForEach(VelocityGroup.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).frame(width: 240)
                Picker("", selection: $velocityBucket) {
                    ForEach(VelocityBucket.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).frame(width: 140)
                Picker("", selection: $velocityDays) {
                    Text("14d").tag(14)
                    Text("30d").tag(30)
                    Text("60d").tag(60)
                    Text("90d").tag(90)
                }.pickerStyle(.segmented).frame(width: 200)
            }
            velocityChart
                .frame(height: 220)
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private struct VelocityPoint: Identifiable {
        let id = UUID()
        let date: Date
        let group: String
        let count: Int
        let tint: Color
    }

    private var velocityPoints: [VelocityPoint] {
        let now = Date()
        let bucketSec = velocityBucket.seconds
        let count = max(1, velocityDays)
        // Snap velocity to bucket boundaries from the current moment back.
        let firstStart = now.addingTimeInterval(-Double(count - 1) * bucketSec)
        // Pre-bucket each ticket by group + bucket index.
        var grid: [String: [Int]] = [:]
        var groupTint: [String: Color] = [:]
        for t in filtered where t.createdAt >= firstStart {
            let idx = Int(t.createdAt.timeIntervalSince(firstStart) / bucketSec)
            guard idx >= 0 && idx < count else { continue }
            let key: String
            let tint: Color
            switch velocityGroup {
            case .kind:     key = t.kind.label;     tint = t.kind.tint
            case .priority: key = t.priority.label; tint = t.priority.tint
            case .status:   key = t.status.label;   tint = t.status.tint
            }
            if grid[key] == nil { grid[key] = [Int](repeating: 0, count: count) }
            grid[key]?[idx] += 1
            groupTint[key] = tint
        }
        var out: [VelocityPoint] = []
        for (key, arr) in grid {
            let tint = groupTint[key] ?? Theme.dimText
            for (i, c) in arr.enumerated() where c > 0 {
                let bucketStart = now.addingTimeInterval(-Double(count - 1 - i) * bucketSec)
                out.append(.init(date: bucketStart, group: key, count: c, tint: tint))
            }
        }
        return out
    }

    private var velocityChart: some View {
        Chart(velocityPoints) { p in
            BarMark(
                x: .value("Date", p.date, unit: velocityBucket == .week ? .weekOfYear : .day),
                y: .value("Tickets", p.count)
            )
            .foregroundStyle(by: .value("Group", p.group))
        }
        .chartForegroundStyleScale(domain: groupOrder, range: groupOrder.map(tintForGroup))
        .chartYAxis { AxisMarks(position: .leading) }
        .chartLegend(position: .bottom, alignment: .leading)
    }

    private var groupOrder: [String] {
        Array(Set(velocityPoints.map(\.group))).sorted()
    }
    private func tintForGroup(_ g: String) -> Color {
        velocityPoints.first(where: { $0.group == g })?.tint ?? Theme.dimText
    }

    // MARK: - Distribution row

    private var distributionRow: some View {
        HStack(alignment: .top, spacing: 10) {
            kindDonut.frame(maxWidth: .infinity)
            priorityBars.frame(maxWidth: .infinity)
            statusBars.frame(maxWidth: .infinity)
        }
    }

    private var kindDonut: some View {
        let counts = Dictionary(grouping: filtered, by: { $0.kind })
            .mapValues { $0.count }
            .sorted { $0.value > $1.value }
        return VStack(alignment: .leading, spacing: 8) {
            Text("By kind")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Chart(counts, id: \.key) { (kind, count) in
                SectorMark(
                    angle: .value("Count", count),
                    innerRadius: .ratio(0.62),
                    angularInset: 1.5
                )
                .foregroundStyle(kind.tint)
                .annotation(position: .overlay) {
                    if count >= 3 {
                        Text("\(count)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                }
            }
            .frame(height: 160)
            // Mini legend
            VStack(alignment: .leading, spacing: 3) {
                ForEach(counts.prefix(5), id: \.key) { (kind, count) in
                    HStack(spacing: 6) {
                        Circle().fill(kind.tint).frame(width: 7, height: 7)
                        Text(kind.label)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.text)
                        Spacer()
                        Text("\(count)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var priorityBars: some View {
        let order: [TicketStore.Priority] = [.critical, .high, .med, .low]
        let openOnly = filtered.filter { $0.status == .open || $0.status == .inProgress }
        let counts = Dictionary(grouping: openOnly, by: { $0.priority }).mapValues { $0.count }
        let maxC = max(1, counts.values.max() ?? 1)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Open by priority")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            VStack(spacing: 5) {
                ForEach(order, id: \.self) { pri in
                    let c = counts[pri] ?? 0
                    HStack(spacing: 6) {
                        Text(pri.label)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(pri.tint)
                            .frame(width: 60, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3).fill(Theme.cardBg)
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(pri.tint.opacity(0.85))
                                    .frame(width: geo.size.width * CGFloat(c) / CGFloat(maxC))
                            }
                        }.frame(height: 16)
                        Text("\(c)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .frame(width: 24, alignment: .trailing)
                    }
                }
            }
            .frame(height: 130)
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var statusBars: some View {
        let order: [TicketStore.Status] = [.open, .inProgress, .closed, .wontfix]
        let counts = Dictionary(grouping: filtered, by: { $0.status }).mapValues { $0.count }
        let total = max(1, filtered.count)
        return VStack(alignment: .leading, spacing: 8) {
            Text("By status")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            // Stacked single bar
            GeometryReader { geo in
                HStack(spacing: 1) {
                    ForEach(order, id: \.self) { s in
                        let c = counts[s] ?? 0
                        Rectangle()
                            .fill(s.tint)
                            .frame(width: geo.size.width * CGFloat(c) / CGFloat(total))
                    }
                }
            }.frame(height: 14).clipShape(RoundedRectangle(cornerRadius: 3))
            VStack(alignment: .leading, spacing: 3) {
                ForEach(order, id: \.self) { s in
                    let c = counts[s] ?? 0
                    HStack(spacing: 6) {
                        Circle().fill(s.tint).frame(width: 7, height: 7)
                        Text(s.label)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.text)
                        Spacer()
                        Text("\(c)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Aging

    private var agingSection: some View {
        let open = filtered.filter { $0.status == .open || $0.status == .inProgress }
        let now = Date()
        var buckets = [0, 0, 0, 0, 0]
        for t in open {
            let days = now.timeIntervalSince(t.createdAt) / 86400
            switch days {
            case ..<1:   buckets[0] += 1
            case 1..<3:  buckets[1] += 1
            case 3..<7:  buckets[2] += 1
            case 7..<30: buckets[3] += 1
            default:     buckets[4] += 1
            }
        }
        let labels = ["<1d", "1–3d", "3–7d", "7–30d", "30d+"]
        let tints: [Color] = [Theme.success, Theme.info, Theme.warning, Theme.claudeOrange, Theme.error]
        let maxC = max(1, buckets.max() ?? 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Aging (open tickets)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                Spacer()
                Text("\(open.count) open")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            HStack(spacing: 8) {
                ForEach(0..<5, id: \.self) { i in
                    VStack(spacing: 4) {
                        Text("\(buckets[i])")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundColor(Theme.text)
                        GeometryReader { geo in
                            VStack {
                                Spacer(minLength: 0)
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(tints[i])
                                    .frame(height: max(2, geo.size.height * CGFloat(buckets[i]) / CGFloat(maxC)))
                            }
                        }.frame(height: 60)
                        Text(labels[i])
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(tints[i])
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Percentiles

    private var percentilesSection: some View {
        let cutoff = Date().addingTimeInterval(-Double(percentileDays) * 86400)
        let closed = filtered.filter { ($0.closedAt ?? .distantPast) >= cutoff && $0.closedAt != nil }
        let byKind = Dictionary(grouping: closed, by: { $0.kind })
        struct Row: Identifiable { let id: String; let kind: TicketStore.Kind; let count: Int; let p50: Double; let p75: Double; let p95: Double }
        var rows: [Row] = []
        for (k, items) in byKind {
            let durs = items.compactMap { t in t.closedAt.map { $0.timeIntervalSince(t.createdAt) } }.sorted()
            guard !durs.isEmpty else { continue }
            func pct(_ p: Double) -> Double {
                let idx = min(durs.count - 1, Int((p / 100) * Double(durs.count)))
                return durs[idx]
            }
            rows.append(.init(id: k.rawValue, kind: k, count: durs.count,
                              p50: pct(50), p75: pct(75), p95: pct(95)))
        }
        rows.sort { $0.p50 > $1.p50 }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Time-to-close percentiles")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                Spacer()
                Picker("", selection: $percentileDays) {
                    Text("30d").tag(30)
                    Text("60d").tag(60)
                    Text("90d").tag(90)
                    Text("All").tag(36500)
                }.pickerStyle(.segmented).frame(width: 240)
            }
            if rows.isEmpty {
                Text("No closed tickets in this window.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                // Header
                HStack(spacing: 8) {
                    Text("Kind").font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.dimText).frame(width: 110, alignment: .leading)
                    Text("n").font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.dimText).frame(width: 30, alignment: .trailing)
                    Text("p50").font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.dimText).frame(width: 70, alignment: .trailing)
                    Text("p75").font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.dimText).frame(width: 70, alignment: .trailing)
                    Text("p95").font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.dimText).frame(width: 70, alignment: .trailing)
                    GeometryReader { _ in EmptyView() }
                }
                ForEach(rows) { r in
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Image(systemName: r.kind.symbol).foregroundColor(r.kind.tint).font(.system(size: 10))
                            Text(r.kind.label).font(.system(size: 11)).foregroundColor(Theme.text)
                        }.frame(width: 110, alignment: .leading)
                        Text("\(r.count)").font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText).frame(width: 30, alignment: .trailing)
                        Text(formatDur(r.p50)).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.text).frame(width: 70, alignment: .trailing)
                        Text(formatDur(r.p75)).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.warning).frame(width: 70, alignment: .trailing)
                        Text(formatDur(r.p95)).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.error).frame(width: 70, alignment: .trailing)
                        // Visual bar normalizing to global p95
                        GeometryReader { geo in
                            let globalMax = max(1.0, rows.map(\.p95).max() ?? 1)
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2).fill(Theme.cardBg).frame(height: 6)
                                RoundedRectangle(cornerRadius: 2).fill(r.kind.tint.opacity(0.85))
                                    .frame(width: geo.size.width * CGFloat(r.p50 / globalMax), height: 6)
                            }
                            .frame(height: geo.size.height, alignment: .center)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Most expensive

    private func expensiveSection(costMap: [UUID: CostRollup]) -> some View {
        struct Row: Identifiable {
            let id: UUID; let t: TicketStore.Ticket; let cost: Double
            let turns: Int; let est: Bool
        }
        let rows: [Row] = filtered.compactMap { t in
            guard let c = costMap[t.id], c.total > 0 else { return nil }
            return Row(id: t.id, t: t, cost: c.total, turns: c.turns, est: c.anyEstimated)
        }.sorted { $0.cost > $1.cost }.prefix(10).map { $0 }
        let maxCost = rows.first?.cost ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            Text("Most expensive tickets")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            if rows.isEmpty {
                Text("No tickets have billed turns yet.")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(rows) { r in
                    HStack(spacing: 8) {
                        Image(systemName: r.t.kind.symbol).foregroundColor(r.t.kind.tint)
                            .font(.system(size: 11)).frame(width: 16)
                        Text(r.t.shortId)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(r.t.kind.tint)
                            .frame(width: 80, alignment: .leading)
                        Text(r.t.title)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.text)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(r.turns)t")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .frame(width: 36, alignment: .trailing)
                        // Bar
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2).fill(Theme.cardBg)
                                RoundedRectangle(cornerRadius: 2).fill(Theme.claudeOrange.opacity(0.7))
                                    .frame(width: geo.size.width * CGFloat(maxCost > 0 ? r.cost / maxCost : 0))
                            }
                        }.frame(width: 100, height: 8)
                        Text((r.est ? "~$" : "$") + formatCost(r.cost))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(Theme.claudeOrange)
                            .frame(width: 80, alignment: .trailing)
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Project health

    private func projectHealthSection(costMap: [UUID: CostRollup]) -> some View {
        struct Row: Identifiable {
            let id: UUID
            let name: String; let colorHex: String
            let openCount: Int; let avgAgeDays: Double
            let medianCloseSec: TimeInterval
            let totalCost: Double; let costEst: Bool
        }
        let now = Date()
        let grouped = Dictionary(grouping: filtered, by: { $0.projectId })
        var rows: [Row] = []
        for (pid, list) in grouped {
            guard let p = projects.project(for: pid) else { continue }
            let open = list.filter { $0.status == .open || $0.status == .inProgress }
            let avgAge = open.isEmpty ? 0 :
                open.map { now.timeIntervalSince($0.createdAt) }.reduce(0, +) / Double(open.count) / 86400
            let durs = list.compactMap { t in t.closedAt.map { $0.timeIntervalSince(t.createdAt) } }.sorted()
            let median = durs.isEmpty ? 0 : durs[durs.count / 2]
            var cost = 0.0
            var est = false
            for t in list {
                guard let c = costMap[t.id] else { continue }
                cost += c.total
                if c.anyEstimated { est = true }
            }
            rows.append(.init(id: pid, name: p.name, colorHex: p.colorHex,
                              openCount: open.count, avgAgeDays: avgAge,
                              medianCloseSec: median, totalCost: cost, costEst: est))
        }
        rows.sort { $0.openCount > $1.openCount }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Per-project health")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            HStack(spacing: 8) {
                Text("Project").font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Theme.dimText).frame(maxWidth: .infinity, alignment: .leading)
                Text("Open").font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Theme.dimText).frame(width: 60, alignment: .trailing)
                Text("Avg age").font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Theme.dimText).frame(width: 80, alignment: .trailing)
                Text("Median close").font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Theme.dimText).frame(width: 100, alignment: .trailing)
                Text("Cost").font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Theme.dimText).frame(width: 80, alignment: .trailing)
            }
            ForEach(rows) { r in
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Circle().fill(Color(hex: r.colorHex)).frame(width: 7, height: 7)
                        Text(r.name).font(.system(size: 11)).foregroundColor(Theme.text).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(r.openCount)").font(.system(size: 11, design: .monospaced))
                        .foregroundColor(r.openCount > 5 ? Theme.warning : Theme.text)
                        .frame(width: 60, alignment: .trailing)
                    Text(r.avgAgeDays > 0 ? String(format: "%.1fd", r.avgAgeDays) : "—")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(r.avgAgeDays > 7 ? Theme.error : Theme.dimText)
                        .frame(width: 80, alignment: .trailing)
                    Text(r.medianCloseSec > 0 ? formatDur(r.medianCloseSec) : "—")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.dimText).frame(width: 100, alignment: .trailing)
                    Text(r.totalCost > 0
                            ? (r.costEst ? "~$" : "$") + formatCost(r.totalCost)
                            : "—")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                        .frame(width: 80, alignment: .trailing)
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Cost-by-kind heatmap (avg cost per ticket by kind)

    private func costByKindSection(costMap: [UUID: CostRollup]) -> some View {
        struct Cell: Identifiable {
            let id: String
            let kind: TicketStore.Kind
            let count: Int
            let totalCost: Double
            let avgCost: Double
            let est: Bool
        }
        let grouped = Dictionary(grouping: filtered, by: { $0.kind })
        var cells: [Cell] = []
        var globalMax: Double = 0
        for (k, items) in grouped {
            var sum = 0.0
            var billed = 0
            var est = false
            for t in items {
                guard let c = costMap[t.id] else { continue }
                if c.total > 0 { billed += 1 }
                sum += c.total
                if c.anyEstimated { est = true }
            }
            let avg = billed > 0 ? sum / Double(billed) : 0
            globalMax = max(globalMax, avg)
            cells.append(.init(id: k.rawValue, kind: k, count: items.count,
                               totalCost: sum, avgCost: avg, est: est))
        }
        cells.sort { $0.avgCost > $1.avgCost }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Avg cost-per-ticket by kind")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            if cells.isEmpty || globalMax == 0 {
                Text("No billed turns yet — costs will populate as ticket-tagged turns run.")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 12)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                    ForEach(cells) { cell in
                        let intensity = globalMax > 0 ? cell.avgCost / globalMax : 0
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Image(systemName: cell.kind.symbol)
                                    .foregroundColor(cell.kind.tint).font(.system(size: 10))
                                Text(cell.kind.label)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundColor(Theme.text)
                            }
                            Text((cell.est ? "~$" : "$") + formatCost(cell.avgCost))
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .foregroundColor(Theme.claudeOrange)
                            Text("\(cell.count) ticket\(cell.count == 1 ? "" : "s") · \(formatCost(cell.totalCost)) total")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                                .lineLimit(1)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(cell.kind.tint.opacity(0.1 + 0.4 * intensity))
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .stroke(cell.kind.tint.opacity(0.3 + 0.5 * intensity), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Helpers

    private func formatDur(_ s: TimeInterval) -> String {
        if s < 60 { return String(format: "%.0fs", s) }
        if s < 3600 { return String(format: "%.0fm", s / 60) }
        if s < 86400 { return String(format: "%.1fh", s / 3600) }
        return String(format: "%.1fd", s / 86400)
    }

    private func formatCost(_ c: Double) -> String {
        if c < 0.01 { return String(format: "%.4f", c) }
        if c < 1    { return String(format: "%.3f", c) }
        return String(format: "%.2f", c)
    }
}
