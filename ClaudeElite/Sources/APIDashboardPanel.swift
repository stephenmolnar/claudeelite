import SwiftUI
import AppKit

/// API server dashboard — general localhost control plane status (HTTP/SSE/WS),
/// plus per-domain sub-panels (currently: tickets). New domains slot in as
/// additional sections under the same status/throughput/endpoint-reference frame.
struct APIDashboardPanel: View {
    @Bindable var server = TicketAPIServer.shared
    @Bindable var metrics = TicketAPIMetrics.shared
    @Bindable var bus = TicketEventBus.shared
    @Bindable var tickets = TicketStore.shared

    @State private var ticker = Date()
    @State private var copiedToken = false
    @State private var showRawToken = false
    @State private var selectedAnalyticsBucket: AnalyticsBucket = .day
    @State private var selectedTimeWindow: TimeWindow = .week

    enum AnalyticsBucket: String, CaseIterable, Identifiable {
        case hour, day
        var id: String { rawValue }
    }
    enum TimeWindow: String, CaseIterable, Identifiable {
        case day = "24h", week = "7d", month = "30d"
        var id: String { rawValue }
        var buckets: Int {
            switch self { case .day: return 24; case .week: return 7; case .month: return 30 }
        }
        var bucketSeconds: TimeInterval {
            switch self { case .day: return 3600; default: return 86400 }
        }
    }

    private let tickTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                statusRow
                sectionLabel("iPhone companion",
                             subtitle: "Pair ClaudeEliteMobile over the LAN for voice dictation into the focused thread.")
                CompanionPairingCard()
                sectionLabel("Server activity",
                             subtitle: "HTTP throughput, WebSocket connections, recent requests across every domain.")
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 14),
                              GridItem(.flexible(), spacing: 14)],
                    alignment: .leading, spacing: 14
                ) {
                    requestThroughputCard
                    eventThroughputCard
                    wsConnectionsCard
                    recentRequestsCard
                }
                sectionLabel("Tickets domain",
                             subtitle: "Per-domain telemetry. New domains (e.g. memory, agents) will appear as sibling sections.")
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 14),
                              GridItem(.flexible(), spacing: 14)],
                    alignment: .leading, spacing: 14
                ) {
                    recentEventsCard
                    analyticsSummaryCard
                    kindBreakdownCard
                    agingCard
                }
                sectionLabel("API reference",
                             subtitle: "Endpoints grouped by domain. Bookmark /v1/spec for the machine-readable version.")
                endpointReferenceCard
                integrationsCard
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .onReceive(tickTimer) { _ in ticker = Date() }
    }

    private func sectionLabel(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .heavy, design: .monospaced))
                .foregroundStyle(Theme.claudeOrange)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(Theme.dimText)
        }
        .padding(.top, 6)
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(
                        colors: [Theme.claudeOrange.opacity(0.7), Theme.claudeOrangeDeep],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                    .frame(width: 48, height: 48)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude Elite API")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.text)
                Text("Localhost JSON · SSE · WebSocket · agent control plane for every domain")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.dimText)
            }
            Spacer()
            actionButtons
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.open(URL(string: "http://127.0.0.1:\(server.port)/v1/help")!)
            } label: {
                Label("Help", systemImage: "questionmark.circle")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(PillButtonStyle(tint: Theme.info))
            Button {
                copyToken()
            } label: {
                Label(copiedToken ? "Copied!" : "Copy token",
                      systemImage: copiedToken ? "checkmark.circle.fill" : "key.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(PillButtonStyle(tint: copiedToken ? Theme.success : Theme.claudeOrange))
            Button {
                showRawToken.toggle()
            } label: {
                Label(showRawToken ? "Hide" : "Reveal",
                      systemImage: showRawToken ? "eye.slash.fill" : "eye.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(PillButtonStyle(tint: Theme.dimText))
        }
    }

    private func copyToken() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(server.token, forType: .string)
        copiedToken = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedToken = false }
    }

    // MARK: - Status row

    private var statusRow: some View {
        HStack(spacing: 12) {
            StatusPill(
                label: server.port == 0 ? "Offline" : "Listening",
                systemImage: server.port == 0 ? "circle" : "circle.fill",
                tint: server.port == 0 ? Theme.dimText : Theme.success
            )
            metricPill(label: "Port",      value: "\(server.port)",    icon: "network")
            metricPill(label: "Uptime",    value: formatUptime(metrics.uptimeSeconds),
                       icon: "clock")
            metricPill(label: "HTTP",      value: "\(metrics.totalHTTP)",
                       icon: "arrow.left.arrow.right")
            metricPill(label: "Events",    value: "\(bus.totalCount)",
                       icon: "bolt.fill")
            metricPill(label: "WS",        value: "\(metrics.wsConnections.count)",
                       icon: "dot.radiowaves.left.and.right")
            metricPill(label: "Tickets",   value: "\(tickets.tickets.count)",
                       icon: "ticket.fill")
            Spacer()
            if showRawToken {
                Text(server.token)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.dimText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Theme.panelBg)
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .stroke(Theme.border, lineWidth: 1))
        )
    }

    private func metricPill(label: String, value: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 0) {
                Text(label.uppercased())
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.dimText)
                Text(value)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.text)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Throughput cards

    private var requestThroughputCard: some View {
        DashCard(title: "HTTP requests / min (all domains)",
                 systemImage: "arrow.left.arrow.right.circle.fill",
                 tint: Theme.info) {
            VStack(alignment: .leading, spacing: 8) {
                Sparkline(values: metrics.httpPerMinute, tint: Theme.info)
                    .frame(height: 60)
                HStack {
                    Text("Last 60 min · peak \(metrics.httpPerMinute.max() ?? 0)")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.dimText)
                    Spacer()
                    Text("Σ \(metrics.totalHTTP)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.dimText)
                }
            }
        }
    }

    private var eventThroughputCard: some View {
        DashCard(title: "Tickets · events / min",
                 systemImage: "bolt.fill",
                 tint: Theme.warning) {
            VStack(alignment: .leading, spacing: 8) {
                Sparkline(values: bus.perMinute, tint: Theme.warning)
                    .frame(height: 60)
                HStack {
                    Text("Last 60 min · peak \(bus.perMinute.max() ?? 0)")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.dimText)
                    Spacer()
                    Text("Σ \(bus.totalCount)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.dimText)
                }
            }
        }
    }

    // MARK: - WebSocket connections

    private var wsConnectionsCard: some View {
        DashCard(title: "WebSocket connections (all domains)",
                 systemImage: "dot.radiowaves.left.and.right",
                 tint: Theme.claudeOrange) {
            VStack(alignment: .leading, spacing: 8) {
                if metrics.wsConnections.isEmpty {
                    EmptyHint(text: "No agents connected. Try `wscat -c ws://127.0.0.1:\(server.port)/v1/ws?token=…`")
                } else {
                    ForEach(metrics.wsConnections) { c in
                        wsRow(c)
                    }
                }
            }
        }
    }

    private func wsRow(_ c: TicketAPIMetrics.WSConnection) -> some View {
        HStack(spacing: 10) {
            Circle().fill(Theme.success).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.id.uuidString.prefix(8))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.text)
                let filt = filterDescription(c)
                Text(filt.isEmpty ? "all events" : filt)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.dimText)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("↓\(c.msgsIn) ↑\(c.msgsOut)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.text)
                Text(formatDuration(Date().timeIntervalSince(c.connectedAt)))
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.dimText)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func filterDescription(_ c: TicketAPIMetrics.WSConnection) -> String {
        var parts: [String] = []
        if let k = c.kinds, !k.isEmpty { parts.append("kinds=\(k.sorted().joined(separator: ","))") }
        if let s = c.statuses, !s.isEmpty { parts.append("statuses=\(s.sorted().joined(separator: ","))") }
        if let p = c.priorities, !p.isEmpty { parts.append("pri=\(p.sorted().joined(separator: ","))") }
        if let p = c.projectId { parts.append("project=\(p.uuidString.prefix(8))") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Recent requests

    private var recentRequestsCard: some View {
        DashCard(title: "Recent HTTP requests (all domains)",
                 systemImage: "list.bullet.rectangle",
                 tint: Theme.info) {
            VStack(alignment: .leading, spacing: 4) {
                if metrics.requests.isEmpty {
                    EmptyHint(text: "No requests yet.")
                } else {
                    ForEach(metrics.requests.suffix(8).reversed()) { r in
                        requestRow(r)
                    }
                }
            }
        }
    }

    private func requestRow(_ r: TicketAPIMetrics.RequestLog) -> some View {
        HStack(spacing: 8) {
            Text(r.method)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(methodColor(r.method))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .frame(width: 50, alignment: .leading)
            Text(r.path)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.text)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\(r.status)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(statusColor(r.status))
            Text(String(format: "%.0fms", r.durationMs))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Theme.dimText)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.vertical, 2).padding(.horizontal, 6)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func methodColor(_ m: String) -> Color {
        switch m {
        case "GET":    return Theme.info
        case "POST":   return Theme.success
        case "PATCH":  return Theme.warning
        case "DELETE": return Theme.error
        default:       return Theme.dimText
        }
    }
    private func statusColor(_ s: Int) -> Color {
        if s < 300 { return Theme.success }
        if s < 400 { return Theme.info }
        if s < 500 { return Theme.warning }
        return Theme.error
    }

    // MARK: - Recent ticket events feed

    private var recentEventsCard: some View {
        DashCard(title: "Tickets · live event feed",
                 systemImage: "waveform.path.ecg",
                 tint: Theme.success) {
            VStack(alignment: .leading, spacing: 4) {
                if bus.recent.isEmpty {
                    EmptyHint(text: "Streaming. Open a ticket to see it appear here.")
                } else {
                    ForEach(bus.recent.suffix(10).reversed()) { e in
                        eventRow(e)
                    }
                }
            }
        }
    }

    private func eventRow(_ e: TicketEventBus.Event) -> some View {
        HStack(spacing: 8) {
            Image(systemName: eventIcon(e))
                .font(.system(size: 11))
                .foregroundStyle(eventColor(e))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(e.shortId ?? "—")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.text)
                    Text(e.type.rawValue)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(eventColor(e))
                    if let changed = e.changed, !changed.isEmpty {
                        Text("(\(changed.joined(separator: ",")))")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.dimText)
                    }
                }
                Text(e.title ?? "")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.dimText)
                    .lineLimit(1)
            }
            Spacer()
            Text(formatRelative(e.at))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Theme.dimText)
        }
        .padding(.vertical, 2).padding(.horizontal, 6)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func eventIcon(_ e: TicketEventBus.Event) -> String {
        switch e.type {
        case .ticketCreated: return "plus.circle.fill"
        case .ticketUpdated: return "pencil.circle.fill"
        case .ticketDeleted: return "minus.circle.fill"
        case .eventAttached: return "link.circle.fill"
        }
    }
    private func eventColor(_ e: TicketEventBus.Event) -> Color {
        switch e.type {
        case .ticketCreated: return Theme.success
        case .ticketUpdated: return Theme.info
        case .ticketDeleted: return Theme.error
        case .eventAttached: return Theme.warning
        }
    }

    // MARK: - Analytics summary

    private var analyticsSummaryCard: some View {
        let totals = computeTotals()
        return DashCard(title: "Tickets · at a glance",
                        systemImage: "chart.bar.fill",
                        tint: Theme.claudeOrange) {
            HStack(spacing: 16) {
                bigMetric(label: "Open", value: "\(totals.open)", tint: Theme.warning)
                bigMetric(label: "Closed", value: "\(totals.closed)", tint: Theme.success)
                bigMetric(label: "Critical", value: "\(totals.critical)", tint: Theme.error)
                Divider().frame(height: 40).background(Theme.divider)
                bigMetric(label: "Today + ", value: "\(totals.createdToday)", tint: Theme.success)
                bigMetric(label: "Today − ", value: "\(totals.closedToday)", tint: Theme.info)
                bigMetric(label: "Avg close", value: formatDuration(totals.avgClose), tint: Theme.dimText)
            }
            .padding(.vertical, 4)
        }
    }

    private func bigMetric(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Theme.dimText)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
        }
        .frame(minWidth: 60, alignment: .leading)
    }

    private struct Totals {
        var open: Int; var closed: Int; var critical: Int
        var createdToday: Int; var closedToday: Int
        var avgClose: TimeInterval
    }

    private func computeTotals() -> Totals {
        let list = tickets.tickets
        let now = Date()
        let dayAgo = now.addingTimeInterval(-86400)
        let open = list.filter { $0.status == .open || $0.status == .inProgress }.count
        let closed = list.filter { $0.status == .closed || $0.status == .wontfix }
        let critical = list.filter { $0.priority == .critical
            && ($0.status == .open || $0.status == .inProgress) }.count
        let createdToday = list.filter { $0.createdAt >= dayAgo }.count
        let closedToday = list.filter { ($0.closedAt ?? .distantPast) >= dayAgo }.count
        let durations: [TimeInterval] = closed.compactMap {
            guard let c = $0.closedAt else { return nil }
            return c.timeIntervalSince($0.createdAt)
        }
        let avg = durations.isEmpty ? 0 : durations.reduce(0,+) / Double(durations.count)
        return Totals(open: open, closed: closed.count, critical: critical,
                      createdToday: createdToday, closedToday: closedToday, avgClose: avg)
    }

    // MARK: - Kind donut

    private var kindBreakdownCard: some View {
        let counts = kindCounts()
        let total = counts.values.reduce(0, +)
        return DashCard(title: "Tickets · by kind",
                        systemImage: "circle.hexagongrid.fill",
                        tint: Theme.info) {
            HStack(spacing: 14) {
                DonutChart(slices: counts.map { (kind, count) in
                    DonutChart.Slice(
                        value: Double(count),
                        color: TicketStore.Kind(rawValue: kind)?.tint ?? Theme.dimText
                    )
                }, hole: 0.62)
                .frame(width: 110, height: 110)
                .overlay(
                    VStack(spacing: 0) {
                        Text("\(total)").font(.system(size: 18, weight: .bold))
                            .foregroundStyle(Theme.text)
                        Text("total").font(.system(size: 9))
                            .foregroundStyle(Theme.dimText)
                    }
                )
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(counts.sorted(by: { $0.value > $1.value }).prefix(6), id: \.key) { kind, count in
                        HStack(spacing: 6) {
                            Circle().fill(TicketStore.Kind(rawValue: kind)?.tint ?? Theme.dimText)
                                .frame(width: 7, height: 7)
                            Text(TicketStore.Kind(rawValue: kind)?.label ?? kind)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.text)
                            Spacer()
                            Text("\(count)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Theme.dimText)
                        }
                    }
                }
                Spacer()
            }
        }
    }

    private func kindCounts() -> [String: Int] {
        var d: [String: Int] = [:]
        for t in tickets.tickets { d[t.kind.rawValue, default: 0] += 1 }
        return d
    }

    // MARK: - Aging buckets

    private var agingCard: some View {
        let buckets = agingBuckets()
        let labels = ["<1d", "1-3d", "3-7d", "7-30d", "30+d"]
        let max = buckets.max() ?? 1
        return DashCard(title: "Tickets · open aging",
                        systemImage: "hourglass",
                        tint: Theme.warning) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(0..<5, id: \.self) { i in
                    HStack(spacing: 8) {
                        Text(labels[i])
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.dimText)
                            .frame(width: 38, alignment: .leading)
                        GeometryReader { geo in
                            HStack(spacing: 0) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(LinearGradient(
                                        colors: [Theme.warning.opacity(0.6), Theme.error],
                                        startPoint: .leading, endPoint: .trailing
                                    ))
                                    .frame(width: max == 0 ? 0
                                           : CGFloat(buckets[i]) / CGFloat(max) * geo.size.width)
                            }
                        }.frame(height: 10)
                        Text("\(buckets[i])")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.text)
                            .frame(width: 26, alignment: .trailing)
                    }
                }
            }
        }
    }

    private func agingBuckets() -> [Int] {
        var b = [0,0,0,0,0]
        let now = Date()
        for t in tickets.tickets where t.status == .open || t.status == .inProgress {
            let days = now.timeIntervalSince(t.createdAt) / 86400
            switch days {
            case ..<1:   b[0] += 1
            case 1..<3:  b[1] += 1
            case 3..<7:  b[2] += 1
            case 7..<30: b[3] += 1
            default:     b[4] += 1
            }
        }
        return b
    }

    // MARK: - Endpoint reference

    private struct EndpointGroup: Identifiable {
        let id: String
        let title: String
        let rows: [(String, String, String)]
    }

    private var endpointGroups: [EndpointGroup] {
        [
            EndpointGroup(id: "core", title: "Core", rows: [
                ("GET",    "/v1/health", "Server health (no auth)"),
                ("GET",    "/v1/spec",   "Machine-readable API spec"),
                ("GET",    "/v1/help",   "Markdown agent guide"),
                ("GET",    "/v1/kinds",  "Enum catalog (kinds, priorities, statuses)")
            ]),
            EndpointGroup(id: "projects", title: "Projects", rows: [
                ("GET", "/v1/projects",         "List all projects"),
                ("GET", "/v1/projects/resolve", "Get-or-create by cwd")
            ]),
            EndpointGroup(id: "tickets", title: "Tickets", rows: [
                ("GET",    "/v1/tickets",                     "List with filters"),
                ("POST",   "/v1/tickets",                     "Open a new ticket"),
                ("POST",   "/v1/tickets/bulk",                "Bulk create"),
                ("GET",    "/v1/tickets/{id}",                "Single ticket + stats + cost"),
                ("PATCH",  "/v1/tickets/{id}",                "Edit any field"),
                ("POST",   "/v1/tickets/{id}/close",          "Close (status=closed)"),
                ("POST",   "/v1/tickets/{id}/reopen",         "Reopen (status=open)"),
                ("POST",   "/v1/tickets/{id}/events",         "Attach a chat event"),
                ("GET",    "/v1/tickets/{id}/cost",           "Cost-per-ticket rollup"),
                ("DELETE", "/v1/tickets/{id}",                "Delete")
            ]),
            EndpointGroup(id: "analytics", title: "Tickets analytics", rows: [
                ("GET", "/v1/analytics/summary",                  "Counts / aging / cost"),
                ("GET", "/v1/analytics/timeseries",               "Created+closed over time"),
                ("GET", "/v1/analytics/leaderboard",              "Top projects by ticket count"),
                ("GET", "/v1/analytics/tickets/velocity",         "Stacked velocity by kind/priority/status"),
                ("GET", "/v1/analytics/tickets/percentiles",      "Time-to-close p50/p75/p95"),
                ("GET", "/v1/analytics/tickets/cost-leaderboard", "Most expensive tickets")
            ]),
            EndpointGroup(id: "voice", title: "Voice / companion", rows: [
                ("GET",  "/v1/pair",          "Pairing payload (host+port+token)"),
                ("GET",  "/v1/voice/active",  "Which thread is focused"),
                ("POST", "/v1/voice/begin",   "Begin dictation (snapshot composer)"),
                ("POST", "/v1/voice/partial", "Live cumulative transcript"),
                ("POST", "/v1/voice/final",   "Commit dictation"),
                ("POST", "/v1/voice/cancel",  "Revert dictation"),
                ("POST", "/v1/voice/send",    "Submit composer (send message)"),
                ("GET",  "/v1/threads",       "List chat threads"),
                ("GET",  "/v1/threads/{id}/messages", "Messages in a thread")
            ]),
            EndpointGroup(id: "streaming", title: "Streaming", rows: [
                ("GET", "/v1/events", "SSE — push channel for event subscribers"),
                ("GET", "/v1/ws",     "WebSocket — full-duplex agent control")
            ])
        ]
    }

    private var endpointReferenceCard: some View {
        DashCard(title: "Endpoint reference",
                 systemImage: "doc.text.fill",
                 tint: Theme.dimText) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(endpointGroups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title.uppercased())
                            .font(.system(size: 9, weight: .heavy, design: .monospaced))
                            .foregroundStyle(Theme.claudeOrange)
                        ForEach(0..<group.rows.count, id: \.self) { i in
                            let r = group.rows[i]
                            HStack(spacing: 8) {
                                Text(r.0).font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(methodColor(r.0))
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .frame(width: 56, alignment: .leading)
                                Text(r.1).font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Theme.text)
                                Text(r.2).font(.system(size: 10))
                                    .foregroundStyle(Theme.dimText)
                                Spacer()
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Integrations card

    private var integrationsCard: some View {
        DashCard(title: "Integrations & samples",
                 systemImage: "puzzlepiece.extension.fill",
                 tint: Theme.claudeOrange) {
            VStack(alignment: .leading, spacing: 8) {
                integrationRow(
                    icon: "terminal.fill",
                    title: "claude-elite-ticket CLI",
                    subtitle: "/Applications/ClaudeElite.app/Contents/Resources/cli/claude-elite-ticket"
                )
                integrationRow(
                    icon: "arrow.triangle.branch",
                    title: "Git post-commit auto-close",
                    subtitle: "scans commit messages for shortIds, hits /close"
                )
                integrationRow(
                    icon: "checkmark.seal.fill",
                    title: "GitHub Actions bot",
                    subtitle: "posts test failures as bug tickets"
                )
                integrationRow(
                    icon: "person.2.wave.2.fill",
                    title: "Multi-agent coordination",
                    subtitle: "two agents share a project via WebSocket"
                )
            }
        }
    }

    private func integrationRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(Theme.claudeOrange)
                .font(.system(size: 14))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(subtitle).font(.system(size: 10))
                    .foregroundStyle(Theme.dimText)
            }
            Spacer()
        }
        .padding(8)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Formatters

    private func formatUptime(_ s: TimeInterval) -> String {
        if s < 60 { return "\(Int(s))s" }
        if s < 3600 { return "\(Int(s/60))m" }
        if s < 86400 { return "\(Int(s/3600))h \(Int((s.truncatingRemainder(dividingBy: 3600))/60))m" }
        return "\(Int(s/86400))d \(Int((s.truncatingRemainder(dividingBy: 86400))/3600))h"
    }
    private func formatDuration(_ s: TimeInterval) -> String {
        if s == 0 { return "—" }
        if s < 60 { return "\(Int(s))s" }
        if s < 3600 { return "\(Int(s/60))m" }
        if s < 86400 { return String(format: "%.1fh", s/3600) }
        return String(format: "%.1fd", s/86400)
    }
    private func formatRelative(_ d: Date) -> String {
        let s = -d.timeIntervalSinceNow
        if s < 5 { return "now" }
        if s < 60 { return "\(Int(s))s ago" }
        if s < 3600 { return "\(Int(s/60))m ago" }
        return "\(Int(s/3600))h ago"
    }
}

// MARK: - Reusable card chrome

private struct DashCard<Content: View>: View {
    let title: String
    let systemImage: String
    let tint: Color
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.dimText)
                Spacer()
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Theme.panelBg)
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .stroke(Theme.border, lineWidth: 1))
        )
    }
}

// MARK: - Status pill

private struct StatusPill: View {
    let label: String
    let systemImage: String
    let tint: Color
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .font(.system(size: 10))
            Text(label.uppercased())
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(tint.opacity(0.15))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.4)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Pill button

private struct PillButtonStyle: ButtonStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(tint.opacity(configuration.isPressed ? 0.4 : 0.18))
            .foregroundStyle(tint)
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(tint.opacity(0.4), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Empty state

private struct EmptyHint: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.dimText)
            .padding(.vertical, 8)
    }
}

// MARK: - Sparkline

struct Sparkline: View {
    let values: [Int]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(1, values.max() ?? 1)
            let stepX = geo.size.width / CGFloat(max(1, values.count - 1))
            ZStack(alignment: .bottom) {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: geo.size.height))
                    for (i, v) in values.enumerated() {
                        let x = CGFloat(i) * stepX
                        let y = geo.size.height - (CGFloat(v) / CGFloat(maxVal)) * (geo.size.height - 4)
                        p.addLine(to: CGPoint(x: x, y: y))
                    }
                    p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                    p.closeSubpath()
                }
                .fill(LinearGradient(
                    colors: [tint.opacity(0.5), tint.opacity(0.0)],
                    startPoint: .top, endPoint: .bottom
                ))
                Path { p in
                    for (i, v) in values.enumerated() {
                        let x = CGFloat(i) * stepX
                        let y = geo.size.height - (CGFloat(v) / CGFloat(maxVal)) * (geo.size.height - 4)
                        if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                        else { p.addLine(to: CGPoint(x: x, y: y)) }
                    }
                }
                .stroke(tint, lineWidth: 1.5)
            }
        }
    }
}

// MARK: - Donut chart

struct DonutChart: View {
    struct Slice: Identifiable {
        let id = UUID()
        let value: Double
        let color: Color
    }
    let slices: [Slice]
    var hole: CGFloat = 0.6

    var body: some View {
        GeometryReader { geo in
            let total = slices.map(\.value).reduce(0, +)
            ZStack {
                if total == 0 {
                    Circle().stroke(Theme.divider, lineWidth: geo.size.width * (1 - hole) / 2)
                        .padding(geo.size.width * (1 - hole) / 4)
                } else {
                    ForEach(0..<slices.count, id: \.self) { i in
                        let start = slices.prefix(i).map(\.value).reduce(0,+) / total
                        let end = slices.prefix(i + 1).map(\.value).reduce(0,+) / total
                        Path { p in
                            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                            let r = min(geo.size.width, geo.size.height) / 2
                            p.move(to: center)
                            p.addArc(center: center, radius: r,
                                     startAngle: .degrees(-90 + 360 * start),
                                     endAngle: .degrees(-90 + 360 * end),
                                     clockwise: false)
                            p.closeSubpath()
                        }
                        .fill(slices[i].color)
                    }
                    Circle().fill(Theme.panelBg)
                        .frame(width: geo.size.width * hole,
                               height: geo.size.height * hole)
                }
            }
        }
    }
}
