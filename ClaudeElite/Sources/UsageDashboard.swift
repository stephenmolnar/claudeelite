import SwiftUI
import Charts

struct UsageDashboard: View {
    @Bindable var usage = UsageStore.shared
    @Bindable var rate = RateLimitStore.shared
    @Bindable var importer = HistoricalImporter.shared
    @State private var rangeHours: Int = 24 * 7

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Importer header — refresh button + scan status
                HStack(spacing: 10) {
                    Image(systemName: "chart.xyaxis.line")
                        .foregroundColor(Theme.claudeOrange)
                    Text("Usage").font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    if !usage.entries.isEmpty {
                        Text("\(usage.entries.count) entries")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                    if usage.hasEstimatedEntries {
                        let split = usage.lifetimeBySource
                        Text("~ = estimated from tokens × list prices · exact live portion $\(String(format: "%.4f", split.exact))")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.warning)
                            .help("Regular CLI jsonl sessions don't record total_cost_usd — we estimate those locally. Turns run through ClaudeElite are exact.")
                    }
                    Spacer()
                    if importer.isRunning {
                        HStack(spacing: 6) {
                            ProgressView(value: importer.progress)
                                .frame(width: 120)
                                .tint(Theme.claudeOrange)
                            Text("\(importer.filesScanned)/\(importer.totalFiles)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                        }
                    } else if let last = importer.lastRun {
                        Text("scanned \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                    Button {
                        Task { await importer.importAll(force: true) }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Theme.claudeOrange.opacity(0.2))
                            .foregroundColor(Theme.claudeOrange)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                        .disabled(importer.isRunning)
                }
                .padding(.horizontal, 2)

                HStack(spacing: 10) {
                    let prefix = usage.hasEstimatedEntries ? "~" : ""
                    MetricCard(icon: "dollarsign.circle",
                               title: "Today",
                               value: String(format: "%@$%.3f", prefix, usage.totalCostLast(days: 1)),
                               tint: Theme.claudeOrange)
                    MetricCard(icon: "chart.line.uptrend.xyaxis",
                               title: "7 days",
                               value: String(format: "%@$%.2f", prefix, usage.totalCostLast(days: 7)),
                               tint: Theme.info)
                    MetricCard(icon: "calendar",
                               title: "30 days",
                               value: String(format: "%@$%.2f", prefix, usage.totalCostLast(days: 30)),
                               tint: Theme.success)
                    MetricCard(icon: "gauge.with.needle",
                               title: "7-day limit",
                               value: rate.utilization > 0 ? "\(Int(rate.utilization * 100))%" : "—",
                               tint: rateColor)
                }

                // Cost over time chart
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Cost over time").font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: $rangeHours) {
                            Text("24h").tag(24)
                            Text("7d").tag(24 * 7)
                            Text("30d").tag(24 * 30)
                            Text("90d").tag(24 * 90)
                            Text("All").tag(0)
                        }.pickerStyle(.segmented).frame(width: 280)
                    }
                    Chart(usage.buckets(hours: rangeHours == 0 ? lifetimeHours : rangeHours,
                                        binMinutes: binSize), id: \.0) { point in
                        BarMark(
                            x: .value("Time", point.0),
                            y: .value("Cost USD", point.1)
                        )
                        .foregroundStyle(Theme.claudeOrange.gradient)
                    }
                    .chartYAxis { AxisMarks(position: .leading) }
                    .frame(height: 220)
                }
                .padding(12)
                .background(Theme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                // Per-model breakdown
                VStack(alignment: .leading, spacing: 6) {
                    Text("By model").font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    ForEach(usage.byModel(), id: \.0) { (model, cost) in
                        HStack {
                            let m = ClaudeModel.all.first(where: { $0.id == model })
                            Circle().fill(m?.color ?? Theme.dimText).frame(width: 8, height: 8)
                            Text(m?.displayName ?? model)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.text)
                            Spacer()
                            Text(String(format: "$%.4f", cost))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.claudeOrange)
                        }
                    }
                    if usage.byModel().isEmpty {
                        Text("No usage yet").foregroundColor(Theme.dimText)
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
                .padding(12)
                .background(Theme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                // Rate limit status
                VStack(alignment: .leading, spacing: 6) {
                    Text("Rate limit").font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    HStack(spacing: 10) {
                        Text(rate.status.isEmpty ? "no data" : rate.status)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(rateColor)
                        Spacer()
                        if let reset = rate.humanResetIn {
                            Label(reset, systemImage: "clock.arrow.circlepath")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                        }
                    }
                    ProgressView(value: rate.utilization)
                        .tint(rateColor)
                }
                .padding(12)
                .background(Theme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                // Token totals
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tokens (lifetime)").font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    HStack {
                        tokenStat("input", total(\.inputTokens), Theme.info)
                        tokenStat("output", total(\.outputTokens), Theme.success)
                        tokenStat("cache read", total(\.cacheReadTokens), Theme.dimText)
                        tokenStat("cache write", total(\.cacheWriteTokens), Theme.warning)
                    }
                }
                .padding(12)
                .background(Theme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .padding(14)
        }
        .background(Theme.bg)
    }

    private var rateColor: Color {
        if rate.utilization > 0.9 { return Theme.error }
        if rate.utilization > 0.75 { return Theme.warning }
        return Theme.success
    }

    private func total(_ kp: KeyPath<UsageStore.Entry, Int>) -> Int {
        usage.entries.reduce(0) { $0 + $1[keyPath: kp] }
    }

    @ViewBuilder private func tokenStat(_ label: String, _ value: Int, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 9)).foregroundColor(Theme.dimText)
            Text(formatTokens(value))
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatTokens(_ n: Int) -> String {
        if n > 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n > 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    /// When "All time" is picked, compute the full history span in hours so
    /// buckets still works on a finite range.
    private var lifetimeHours: Int {
        guard let earliest = usage.entries.map(\.timestamp).min() else { return 24 }
        return max(24, Int(Date().timeIntervalSince(earliest) / 3600) + 1)
    }

    /// Pick a bin size that makes sense for the current range so we don't
    /// render 200k one-minute bars for "All time".
    private var binSize: Int {
        let hours = rangeHours == 0 ? lifetimeHours : rangeHours
        switch hours {
        case ..<48:       return 60                  // 1-hour bins
        case ..<(24*14):  return 60 * 6              // 6-hour bins
        case ..<(24*60):  return 60 * 24             // daily bins
        default:          return 60 * 24 * 7         // weekly bins for long windows
        }
    }
}

struct MetricCard: View {
    let icon: String
    let title: String
    let value: String
    let tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon).foregroundColor(tint)
                Text(title).font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Spacer()
            }
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
