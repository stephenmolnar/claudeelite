import SwiftUI

/// Full ticket view — badges, description, cost/activity stats, and the chat
/// events linked to it. A toolbar menu changes status/priority/kind, closes /
/// reopens, deletes, or opens an edit sheet. Mirrors the Mac ticket inspector.
struct TicketDetailView: View {
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss

    @State private var ticket: Ticket
    @State private var events: [TicketEvent] = []
    @State private var loading = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var showingEdit = false
    @State private var confirmDelete = false

    /// Called after any mutation so the parent list refreshes.
    let onChange: () async -> Void

    init(ticket: Ticket, onChange: @escaping () async -> Void) {
        _ticket = State(initialValue: ticket)
        self.onChange = onChange
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let desc = ticket.description, !desc.isEmpty {
                        section("Description") {
                            Text(desc)
                                .font(.callout)
                                .foregroundStyle(Theme.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    statsGrid
                    if !events.isEmpty {
                        section("Linked Activity (\(events.count))") {
                            VStack(spacing: 8) {
                                ForEach(events) { ev in TicketEventRow(event: ev) }
                            }
                        }
                    }
                    if let errorText {
                        Text(errorText).font(.caption).foregroundStyle(Theme.danger)
                    }
                }
                .padding(16)
            }
            if busy {
                Color.black.opacity(0.2).ignoresSafeArea()
                ProgressView().tint(Theme.accent)
            }
        }
        .navigationTitle(ticket.shortId)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { menu }
        }
        .task { await load() }
        .sheet(isPresented: $showingEdit) {
            TicketComposerView(editing: ticket, onCreated: { updated in
                if let updated { ticket = updated }
                Task { await load(); await onChange() }
            })
        }
        .confirmationDialog("Delete this ticket?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await performDelete() } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ticket.title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .strikethrough(!ticket.statusEnum.isOpen, color: Theme.textMuted)
            HStack(spacing: 8) {
                Label(ticket.kindEnum.label, systemImage: ticket.kindEnum.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.accent.opacity(0.15), in: Capsule())
                PriorityPill(priority: ticket.priorityEnum)
                StatusPill(status: ticket.statusEnum)
            }
            if let d = ticket.createdDate {
                Text("Created \(d.relativeShort())")
                    .font(.caption2).foregroundStyle(Theme.textMuted)
            }
        }
    }

    private var statsGrid: some View {
        let s = ticket.stats
        return section("Stats") {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                statCard("Messages", value: s?.messageCount.map(String.init) ?? "—", icon: "bubble.left.and.bubble.right")
                statCard("Sessions", value: s?.sessionCount.map(String.init) ?? "—", icon: "square.stack.3d.up")
                statCard("Turns", value: s?.billedTurns.map(String.init) ?? "—", icon: "arrow.triangle.2.circlepath")
                statCard("Cost", value: s?.totalCostUsd.map { String(format: "$%.3f", $0) } ?? "—", icon: "dollarsign.circle")
            }
        }
    }

    private func statCard(_ title: String, value: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 16)).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).font(.headline).foregroundStyle(Theme.textPrimary)
                Text(title).font(.caption2).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private var menu: some View {
        Menu {
            Button { showingEdit = true } label: { Label("Edit", systemImage: "pencil") }
            if ticket.statusEnum.isOpen {
                Button { Task { await setStatus(.closed) } } label: { Label("Close", systemImage: "checkmark.circle") }
                if ticket.statusEnum != .inProgress {
                    Button { Task { await setStatus(.inProgress) } } label: { Label("Mark In Progress", systemImage: "play.circle") }
                }
            } else {
                Button { Task { await setStatus(.open) } } label: { Label("Reopen", systemImage: "arrow.uturn.backward.circle") }
            }
            Menu("Priority") {
                ForEach(TicketPriority.allCases, id: \.self) { p in
                    Button { Task { await setPriority(p) } } label: {
                        if p == ticket.priorityEnum { Label(p.label, systemImage: "checkmark") } else { Text(p.label) }
                    }
                }
            }
            Menu("Kind") {
                ForEach(TicketKind.allCases, id: \.self) { k in
                    Button { Task { await setKind(k) } } label: {
                        if k == ticket.kindEnum { Label(k.label, systemImage: "checkmark") } else { Label(k.label, systemImage: k.symbol) }
                    }
                }
            }
            Divider()
            Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis.circle").tint(Theme.accent)
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .foregroundStyle(Theme.textMuted)
            content()
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            async let full = link.fetchTicket(id: ticket.id)
            async let evs = try? link.fetchTicketEvents(id: ticket.id)
            ticket = try await full
            events = await evs ?? []
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func setStatus(_ s: TicketStatus) async { await mutate { try await link.patchTicket(id: ticket.id, status: s) } }
    private func setPriority(_ p: TicketPriority) async { await mutate { try await link.patchTicket(id: ticket.id, priority: p) } }
    private func setKind(_ k: TicketKind) async { await mutate { try await link.patchTicket(id: ticket.id, kind: k) } }

    private func mutate(_ op: @escaping () async throws -> Ticket) async {
        busy = true
        defer { busy = false }
        do {
            ticket = try await op()
            errorText = nil
            await onChange()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func performDelete() async {
        busy = true
        defer { busy = false }
        do {
            try await link.deleteTicket(id: ticket.id)
            await onChange()
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct TicketEventRow: View {
    let event: TicketEvent
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: roleIcon).font(.caption2).foregroundStyle(Theme.textMuted)
                Text(event.role?.capitalized ?? "Event")
                    .font(.caption2.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                if let tn = event.toolName {
                    Text(tn).font(.caption2.monospaced()).foregroundStyle(Theme.accent)
                }
                Spacer(minLength: 0)
                if let d = event.date {
                    Text(d.relativeShort()).font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
            if let s = event.snippet, !s.isEmpty {
                Text(s).font(.caption).foregroundStyle(Theme.textPrimary).lineLimit(4)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
    }
    private var roleIcon: String {
        switch event.role {
        case "user": return "person.fill"
        case "assistant": return "sparkle"
        case "tool": return "wrench.fill"
        default: return "circle.fill"
        }
    }
}
