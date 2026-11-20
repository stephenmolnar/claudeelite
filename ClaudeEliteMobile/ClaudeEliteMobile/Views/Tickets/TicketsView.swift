import SwiftUI

/// Ticket browser — the iOS twin of the Mac's TicketsPanel. Lists tickets with
/// an open/closed/all filter + search, drills into a detail view, and offers a
/// create sheet and an analytics ("Insights") sheet from the toolbar.
struct TicketsView: View {
    @Environment(MacLink.self) private var link

    @State private var tickets: [Ticket] = []
    @State private var filter: StatusFilter = .open
    @State private var query = ""
    @State private var loading = false
    @State private var errorText: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var showingCompose = false
    @State private var showingInsights = false

    enum StatusFilter: String, CaseIterable {
        case open, closed, all
        var label: String {
            switch self {
            case .open: return "Open"
            case .closed: return "Closed"
            case .all: return "All"
            }
        }
    }

    /// When embedded inside another NavigationStack (the More tab), skip our own.
    var embedded = false

    var body: some View {
        if embedded { inner } else { NavigationStack { inner } }
    }

    private var inner: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            content
        }
        .navigationTitle("Tickets")
        .navigationBarTitleDisplayMode(embedded ? .inline : .large)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingInsights = true } label: {
                    Image(systemName: "chart.bar.xaxis")
                }.tint(Theme.accent)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingCompose = true } label: {
                    Image(systemName: "plus")
                }.tint(Theme.accent)
            }
        }
        .safeAreaInset(edge: .top) { filterBar }
        .navigationDestination(for: Ticket.self) { t in
            TicketDetailView(ticket: t, onChange: { await load() })
        }
        .searchable(text: $query, prompt: "Search tickets")
        .onChange(of: query) { _, _ in scheduleSearch() }
        .onChange(of: filter) { _, _ in Task { await load() } }
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showingCompose) {
            TicketComposerView(onCreated: { _ in Task { await load() } })
        }
        .sheet(isPresented: $showingInsights) {
            InsightsView()
        }
    }

    private var filterBar: some View {
        Picker("Filter", selection: $filter) {
            ForEach(StatusFilter.allCases, id: \.self) { f in
                Text(f.label).tag(f)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bg)
    }

    @ViewBuilder
    private var content: some View {
        if loading && tickets.isEmpty {
            ProgressView().tint(Theme.accent)
        } else if let errorText, tickets.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(Theme.warn)
                Text(errorText).font(.callout).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Button("Retry") { Task { await load() } }.buttonStyle(SecondaryButtonStyle())
            }
        } else if tickets.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "ticket").font(.largeTitle).foregroundStyle(Theme.textMuted)
                Text("No \(filter == .all ? "" : filter.label.lowercased() + " ")tickets.")
                    .foregroundStyle(Theme.textSecondary)
                Button { showingCompose = true } label: {
                    Label("New Ticket", systemImage: "plus")
                }.buttonStyle(SecondaryButtonStyle())
            }
        } else {
            List {
                ForEach(sortedTickets) { t in
                    NavigationLink(value: t) { TicketRow(ticket: t) }
                        .listRowBackground(Theme.surface)
                        .listRowSeparatorTint(Theme.surfaceRaised)
                }
            }
            .scrollContentBackground(.hidden)
            .listStyle(.plain)
        }
    }

    /// Open tickets sort by priority then recency; closed by most-recent close.
    private var sortedTickets: [Ticket] {
        tickets.sorted { a, b in
            if a.statusEnum.isOpen != b.statusEnum.isOpen { return a.statusEnum.isOpen }
            if a.statusEnum.isOpen {
                if a.priorityEnum.rank != b.priorityEnum.rank { return a.priorityEnum.rank < b.priorityEnum.rank }
            }
            return (a.updatedAt ?? 0) > (b.updatedAt ?? 0)
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            tickets = try await link.fetchTickets(status: filter.rawValue, query: query)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct TicketRow: View {
    let ticket: Ticket
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: ticket.kindEnum.symbol)
                .font(.system(size: 15))
                .foregroundStyle(Theme.accent)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(ticket.title)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .strikethrough(!ticket.statusEnum.isOpen, color: Theme.textMuted)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(ticket.shortId)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Theme.textMuted)
                    PriorityPill(priority: ticket.priorityEnum)
                    if !ticket.statusEnum.isOpen {
                        StatusPill(status: ticket.statusEnum)
                    }
                    Spacer(minLength: 0)
                    if let d = ticket.updatedDate {
                        Text(d.relativeShort()).font(.caption2).foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct PriorityPill: View {
    let priority: TicketPriority
    var body: some View {
        Text(priority.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
    private var color: Color {
        switch priority {
        case .critical: return Theme.danger
        case .high: return Theme.warn
        case .med: return Theme.accent
        case .low: return Theme.textSecondary
        }
    }
}

struct StatusPill: View {
    let status: TicketStatus
    var body: some View {
        Text(status.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
    private var color: Color {
        switch status {
        case .open: return Theme.ok
        case .inProgress: return Theme.accentBright
        case .closed: return Theme.textSecondary
        case .wontfix: return Theme.danger
        }
    }
}
