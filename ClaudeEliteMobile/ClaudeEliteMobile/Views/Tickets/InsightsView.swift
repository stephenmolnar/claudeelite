import SwiftUI

/// Read-only analytics dashboard — the iOS surface for the Mac's ticket
/// analytics. Shows headline counts, throughput, close-time, cost rollup, a
/// kind/priority breakdown, and the most-expensive tickets leaderboard.
struct InsightsView: View {
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss

    @State private var summary: AnalyticsSummary?
    @State private var costLeaders: [CostLeaderTicket] = []
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if loading && summary == nil {
                    ProgressView().tint(Theme.accent)
                } else if let errorText, summary == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "chart.bar.xaxis").font(.largeTitle).foregroundStyle(Theme.warn)
                        Text(errorText).font(.callout).foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        Button("Retry") { Task { await load() } }.buttonStyle(SecondaryButtonStyle())
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            headlineGrid
                            throughput
                            costSection
                            breakdown
                            leaderboard
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle("Insights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.tint(Theme.accent)
                }
            }
        }
        .task { await load() }
    }

    private var headlineGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            metric("Open", value: summary?.open, tint: Theme.ok, icon: "tray.full")
            metric("Closed", value: summary?.closed, tint: Theme.textSecondary, icon: "checkmark.circle")
            metric("Total", value: summary?.total, tint: Theme.accent, icon: "ticket")
            metric("Created Today", value: summary?.createdToday, tint: Theme.accentBright, icon: "sun.max")
        }
    }

    private var throughput: some View {
        sectionCard("This Week") {
            HStack {
                miniStat("Created", summary?.createdWeek)
                Divider().frame(height: 32).overlay(Theme.surfaceRaised)
                miniStat("Closed", summary?.closedWeek)
                Divider().frame(height: 32).overlay(Theme.surfaceRaised)
                miniStat("Avg Close", nil, override: durationLabel(summary?.avgCloseSeconds))
            }
        }
    }

    private var costSection: some View {
        sectionCard("Cost") {
            HStack {
                miniStat("All Time", nil, override: costLabel(summary?.totalCostUsd))
                Divider().frame(height: 32).overlay(Theme.surfaceRaised)
                miniStat("This Week", nil, override: costLabel(summary?.weekCostUsd))
                if summary?.costAnyEstimated == true {
                    Spacer()
                    Text("≈ est.").font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
        }
    }

    @ViewBuilder
    private var breakdown: some View {
        if let byKind = summary?.byKind, !byKind.isEmpty {
            sectionCard("By Kind") {
                VStack(spacing: 6) {
                    ForEach(byKind.sorted { $0.value > $1.value }, id: \.key) { key, count in
                        HStack {
                            let k = TicketKind(rawValue: key) ?? .task
                            Label(k.label, systemImage: k.symbol)
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Text("\(count)").font(.caption.monospaced()).foregroundStyle(Theme.textPrimary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var leaderboard: some View {
        if !costLeaders.isEmpty {
            sectionCard("Most Expensive") {
                VStack(spacing: 8) {
                    ForEach(costLeaders) { t in
                        HStack(spacing: 10) {
                            Image(systemName: t.kindEnum.symbol).font(.caption).foregroundStyle(Theme.accent).frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(t.title).font(.caption).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Text(t.shortId).font(.caption2.monospaced()).foregroundStyle(Theme.textMuted)
                            }
                            Spacer(minLength: 6)
                            Text(costLabel(t.totalCostUsd)).font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(Theme.accentBright)
                        }
                    }
                }
            }
        }
    }

    private func metric(_ title: String, value: Int?, tint: Color, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.system(size: 16)).foregroundStyle(tint)
            Text(value.map(String.init) ?? "—").font(.title.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            Text(title).font(.caption2).foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func miniStat(_ title: String, _ value: Int?, override: String? = nil) -> some View {
        VStack(spacing: 3) {
            Text(override ?? value.map(String.init) ?? "—")
                .font(.headline).foregroundStyle(Theme.textPrimary)
            Text(title).font(.caption2).foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func sectionCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(Theme.textMuted)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }

    private func costLabel(_ v: Double?) -> String {
        guard let v else { return "—" }
        return String(format: "$%.2f", v)
    }

    private func durationLabel(_ seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return "—" }
        let hours = seconds / 3600
        if hours < 1 { return String(format: "%.0fm", seconds / 60) }
        if hours < 48 { return String(format: "%.1fh", hours) }
        return String(format: "%.1fd", hours / 24)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            async let s = link.fetchAnalyticsSummary()
            async let leaders = try? link.fetchCostLeaderboard(limit: 8)
            summary = try await s
            costLeaders = await leaders ?? []
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }
}
