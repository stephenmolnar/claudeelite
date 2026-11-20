import SwiftUI
import AppKit

/// Full tickets view: project-grouped list on the left, detail panel on
/// the right with summary, evidence, stats, and every linked message.
struct TicketsPanel: View {
    @Bindable var tickets = TicketStore.shared
    @Bindable var projects = ProjectStore.shared
    @Bindable var sessionStore = SessionStore.shared
    @State private var selectedTicketId: UUID?
    @State private var query = ""
    @State private var filterKind: TicketStore.Kind? = nil
    @State private var filterStatus: String = "open" // "open" | "closed" | "all"
    @State private var filterProjectId: UUID?
    @State private var showingCreate = false
    @State private var createProjectId: UUID?
    @State private var showAnalytics = false

    private var filtered: [TicketStore.Ticket] {
        var list = tickets.tickets
        if let pid = filterProjectId { list = list.filter { $0.projectId == pid } }
        switch filterStatus {
        case "open":
            list = list.filter { $0.status == .open || $0.status == .inProgress }
        case "closed":
            list = list.filter { $0.status == .closed || $0.status == .wontfix }
        default: break
        }
        if let k = filterKind { list = list.filter { $0.kind == k } }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            list = list.filter {
                $0.title.lowercased().contains(q)
                || $0.shortId.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
            }
        }
        return list
    }

    private var stats: (open: Int, closed: Int, bugs: Int, features: Int) {
        let all = filterProjectId.map { pid in tickets.tickets(in: pid) } ?? tickets.tickets
        let open = all.filter { $0.status == .open || $0.status == .inProgress }.count
        let closed = all.filter { $0.status == .closed || $0.status == .wontfix }.count
        return (open, closed,
                all.filter { $0.kind == .bug }.count,
                all.filter { $0.kind == .feature }.count)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebarColumn
            Divider().overlay(Theme.divider)
            if showAnalytics {
                TicketsAnalyticsPane()
            } else {
                detailColumn
            }
        }
        .background(Theme.bg)
        .onReceive(NotificationCenter.default.publisher(for: .selectTicket)) { note in
            if let id = note.userInfo?["ticketId"] as? UUID {
                selectedTicketId = id
            }
        }
        .sheet(isPresented: $showingCreate) {
            TicketCreateSheet(
                projectId: createProjectId ?? filterProjectId,
                onCreate: { kind, title, desc, priority, _ in
                    guard let pid = createProjectId ?? filterProjectId else { return }
                    let t = tickets.createTicket(projectId: pid, kind: kind,
                                                  title: title, description: desc,
                                                  priority: priority)
                    selectedTicketId = t.id
                    showingCreate = false
                },
                onCancel: { showingCreate = false }
            )
        }
    }

    // MARK: - Sidebar column (ticket list)

    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "ticket.fill")
                        .font(.system(size: 16))
                        .foregroundColor(Theme.claudeOrange)
                    Text("Tickets")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Spacer()
                    Button(action: { showAnalytics.toggle() }) {
                        Image(systemName: showAnalytics ? "list.bullet.rectangle" : "chart.pie.fill")
                            .font(.system(size: 13))
                            .foregroundColor(showAnalytics ? Theme.claudeOrange : Theme.dimText)
                    }
                    .buttonStyle(.plain)
                    .help(showAnalytics ? "Show ticket detail" : "Show analytics dashboard")
                    Button(action: {
                        createProjectId = filterProjectId ?? projects.projects.first?.id
                        showingCreate = true
                    }) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(Theme.claudeOrange)
                    }.buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                    NativeTextField(placeholder: "search bugs / features…",
                                    text: $query, monospaced: true)
                        .frame(height: 20)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

                Menu {
                    Button(action: { filterKind = nil }) {
                        Label("All kinds", systemImage: "square.grid.2x2")
                    }
                    Divider()
                    ForEach(TicketStore.Kind.allCases, id: \.rawValue) { k in
                        Button(action: { filterKind = k }) {
                            Label(k.label, systemImage: k.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: filterKind?.symbol ?? "square.grid.2x2")
                            .font(.system(size: 9))
                        Text(filterKind?.label ?? "All kinds")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 8))
                    }
                    .foregroundColor(filterKind?.tint ?? Theme.dimText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background((filterKind?.tint ?? Theme.dimText).opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .menuStyle(.borderlessButton)
                HStack(spacing: 4) {
                    SegButton(label: "Open (\(stats.open))", isActive: filterStatus == "open") { filterStatus = "open" }
                    SegButton(label: "Closed (\(stats.closed))", isActive: filterStatus == "closed") { filterStatus = "closed" }
                    SegButton(label: "All", isActive: filterStatus == "all") { filterStatus = "all" }
                }

                Menu {
                    Button("All projects") { filterProjectId = nil }
                    Divider()
                    ForEach(projects.projects) { p in
                        Button(action: { filterProjectId = p.id }) {
                            HStack {
                                Circle().fill(Color(hex: p.colorHex)).frame(width: 8, height: 8)
                                Text(p.name)
                                if filterProjectId == p.id { Spacer(); Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "folder.fill").font(.system(size: 10))
                        Text(projectLabel)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 8))
                    }
                    .foregroundColor(Theme.dimText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .menuStyle(.borderlessButton)
            }
            .padding(10)

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filtered.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "tray").font(.system(size: 28))
                                .foregroundColor(Theme.dimText.opacity(0.4))
                            Text("no tickets match")
                                .font(.system(size: 11)).foregroundColor(Theme.dimText)
                        }
                        .frame(maxWidth: .infinity).padding(30)
                    } else {
                        ForEach(filtered) { t in
                            TicketListRow(ticket: t,
                                          isSelected: selectedTicketId == t.id) {
                                selectedTicketId = t.id
                            }
                        }
                    }
                }.padding(6)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(width: 320)
        .background(Theme.panelBg)
    }

    private var projectLabel: String {
        if let pid = filterProjectId, let p = projects.project(for: pid) { return p.name }
        return "All projects"
    }

    // MARK: - Detail column

    private var detailColumn: some View {
        Group {
            if let id = selectedTicketId, let t = tickets.ticket(id: id) {
                TicketDetailView(ticket: t)
                    .id(t.id)   // force remount on selection change
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "ticket")
                        .font(.system(size: 40))
                        .foregroundColor(Theme.dimText.opacity(0.3))
                    Text("Select a ticket to view details")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dimText)
                    Button(action: {
                        createProjectId = filterProjectId ?? projects.projects.first?.id
                        showingCreate = true
                    }) {
                        HStack {
                            Image(systemName: "plus.circle.fill")
                            Text("New bug or feature")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.claudeOrange.opacity(0.12))
                        .clipShape(Capsule())
                    }.buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.bg)
            }
        }
    }
}

// MARK: - List row

struct TicketListRow: View {
    let ticket: TicketStore.Ticket
    let isSelected: Bool
    let onSelect: () -> Void
    @Bindable var projects = ProjectStore.shared
    @State private var hovering = false
    @State private var costLabel: String = ""
    @State private var costEstimated = false

    private var project: ProjectStore.Project? { projects.project(for: ticket.projectId) }

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: ticket.kind.symbol)
                    .font(.system(size: 12))
                    .foregroundColor(ticket.kind.tint)
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(ticket.shortId)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(ticket.kind.tint)
                        if let p = project {
                            Text("·").foregroundColor(Theme.dimText)
                            Circle().fill(Color(hex: p.colorHex)).frame(width: 5, height: 5)
                            Text(p.name)
                                .font(.system(size: 9))
                                .foregroundColor(Color(hex: p.colorHex))
                                .lineLimit(1)
                        }
                    }
                    Text(ticket.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.text)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        StatusBadge(status: ticket.status)
                        PriorityBadge(priority: ticket.priority)
                        if !costLabel.isEmpty {
                            CostBadge(label: costLabel, estimated: costEstimated)
                        }
                        Spacer()
                        Text(relativeTime(ticket.updatedAt))
                            .font(.system(size: 9)).foregroundColor(Theme.dimText)
                    }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(isSelected
                        ? Theme.claudeOrange.opacity(0.12)
                        : (hovering ? Theme.cardBg : Color.clear))
            .overlay(alignment: .leading) {
                if isSelected { Rectangle().fill(Theme.claudeOrange).frame(width: 2) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contentShape(Rectangle())
        .task(id: ticket.updatedAt) { recomputeCost() }
    }

    private func recomputeCost() {
        let c = TicketStore.shared.cost(for: ticket.id)
        guard c.total > 0 else { costLabel = ""; return }
        costEstimated = c.anyEstimated
        if c.total >= 1 {
            costLabel = String(format: "$%.2f", c.total)
        } else if c.total >= 0.01 {
            costLabel = String(format: "$%.2f", c.total)
        } else {
            costLabel = String(format: "$%.3f", c.total)
        }
    }
}

struct CostBadge: View {
    let label: String
    let estimated: Bool
    var body: some View {
        Text(estimated ? "~\(label)" : label)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundColor(Theme.claudeOrange)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Theme.claudeOrange.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(estimated ? "Estimated from token counts × list prices" : "Exact cost from Anthropic")
    }
}

// MARK: - Segmented button used in filters

struct SegButton: View {
    let label: String
    let isActive: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10, weight: isActive ? .semibold : .regular))
                .foregroundColor(isActive ? Theme.claudeOrange : Theme.dimText)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(isActive ? Theme.claudeOrange.opacity(0.15) : Theme.cardBg.opacity(0.6))
                .clipShape(Capsule())
        }.buttonStyle(.plain)
    }
}

// MARK: - Detail view

struct TicketDetailView: View {
    let ticket: TicketStore.Ticket
    @Bindable var tickets = TicketStore.shared
    @Bindable var projects = ProjectStore.shared
    @Bindable var worktrees = WorktreeStore.shared
    @State private var editTitle = false
    @State private var titleDraft = ""
    @State private var descDraft = ""
    @State private var editDesc = false
    @State private var selectedEventId: UUID?
    @State private var creatingWorktree = false
    @State private var worktreeError: String?
    @State private var showingNameEditor = false
    @State private var customBranchName: String = ""
    @State private var customWorktreePath: String = ""

    private var stats: TicketStore.Stats { tickets.stats(for: ticket.id) }
    private var linked: [TicketStore.LinkedEvent] { tickets.linkedEvents(for: ticket.id) }
    private var project: ProjectStore.Project? { projects.project(for: ticket.projectId) }

    private var evidenceImages: [String] {
        var out: [String] = []
        for l in linked where l.role == "user" {
            let paths = TicketStore.extractAttachmentPaths(for: l.eventId)
            for p in paths {
                let lc = p.lowercased()
                if lc.hasSuffix(".png") || lc.hasSuffix(".jpg") || lc.hasSuffix(".jpeg")
                    || lc.hasSuffix(".gif") || lc.hasSuffix(".webp") || lc.hasSuffix(".heic") {
                    out.append(p)
                }
            }
        }
        return out
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerSection
                Divider().overlay(Theme.divider)
                worktreeSection
                Divider().overlay(Theme.divider)
                statsSection
                Divider().overlay(Theme.divider)
                if !evidenceImages.isEmpty {
                    evidenceSection
                    Divider().overlay(Theme.divider)
                }
                descriptionSection
                Divider().overlay(Theme.divider)
                messagesSection
            }
            .padding(18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: ticket.kind.symbol)
                    .font(.system(size: 22))
                    .foregroundColor(ticket.kind.tint)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(ticket.shortId)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(ticket.kind.tint)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(ticket.kind.tint.opacity(0.18))
                            .clipShape(Capsule())
                        if let p = project {
                            HStack(spacing: 4) {
                                ProjectIconBadge(project: p,
                                                 icon: projects.iconImage(for: p),
                                                 size: 14)
                                Text(p.name)
                                    .font(.system(size: 10))
                                    .foregroundColor(Color(hex: p.colorHex))
                            }
                        }
                    }
                    if editTitle {
                        NativeTextField(placeholder: "title", text: $titleDraft,
                                        onSubmit: { commitTitle() },
                                        fontSize: 16)
                            .frame(height: 24)
                            .padding(.horizontal, 4)
                            .background(Theme.surfaceBg)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ticket.kind.tint, lineWidth: 1))
                    } else {
                        Text(ticket.title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Theme.text)
                            .onTapGesture(count: 2) {
                                titleDraft = ticket.title
                                editTitle = true
                            }
                    }
                }
                Spacer()
            }

            HStack(spacing: 6) {
                Menu {
                    ForEach(TicketStore.Status.allCases, id: \.rawValue) { s in
                        Button(action: {
                            tickets.updateTicket(ticket.id, status: s)
                        }) {
                            Label(s.label, systemImage: s.symbol)
                        }
                    }
                } label: { StatusBadge(status: ticket.status) }
                    .menuStyle(.borderlessButton).fixedSize()

                Menu {
                    ForEach(TicketStore.Priority.allCases, id: \.rawValue) { p in
                        Button(p.label) { tickets.updateTicket(ticket.id, priority: p) }
                    }
                } label: { PriorityBadge(priority: ticket.priority) }
                    .menuStyle(.borderlessButton).fixedSize()

                Menu {
                    ForEach(TicketStore.Kind.allCases, id: \.rawValue) { k in
                        Button(action: { tickets.updateTicket(ticket.id, kind: k) }) {
                            Label(k.label, systemImage: k.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: ticket.kind.symbol)
                        Text(ticket.kind.label)
                    }
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(ticket.kind.tint)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(ticket.kind.tint.opacity(0.15))
                    .clipShape(Capsule())
                }.menuStyle(.borderlessButton).fixedSize()

                Spacer()

                Button(role: .destructive, action: {
                    tickets.deleteTicket(ticket.id)
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: "trash").font(.system(size: 10))
                        Text("Delete").font(.system(size: 10))
                    }
                    .foregroundColor(Theme.dimText)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Theme.cardBg.opacity(0.6))
                    .clipShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
    }

    private func commitTitle() {
        let t = titleDraft.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { tickets.updateTicket(ticket.id, title: t) }
        editTitle = false
    }

    // MARK: - Worktree

    private var existingWorktree: WorktreeStore.Worktree? {
        worktrees.worktree(forTicket: ticket.id)
    }

    private var canCreateWorktree: Bool {
        ProjectStore.shared.primaryDirectory(for: ticket.projectId) != nil
    }

    private var worktreeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Worktree")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Spacer()
                if let err = worktreeError {
                    Text(err)
                        .font(.system(size: 9))
                        .foregroundColor(Color(hex: "E26B6B"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if let w = existingWorktree {
                worktreeRow(w)
            } else if canCreateWorktree {
                worktreeCreateRow
            } else {
                Text("This project has no primary repo directory — add one to create worktrees")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
            }
        }
        .sheet(isPresented: $showingNameEditor) {
            worktreeNameSheet
        }
    }

    private func worktreeRow(_ w: WorktreeStore.Worktree) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(w.branch)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    if !w.existsOnDisk {
                        Text("missing on disk")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Color(hex: "E26B6B"))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color(hex: "E26B6B").opacity(0.18))
                            .clipShape(Capsule())
                    }
                }
                Text(w.path)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: w.path))
            } label: {
                Label("Open", systemImage: "folder").font(.system(size: 10))
            }.buttonStyle(.plain).disabled(!w.existsOnDisk)

            Button {
                openTerminal(at: w.path)
            } label: {
                Label("Terminal", systemImage: "terminal").font(.system(size: 10))
            }.buttonStyle(.plain).disabled(!w.existsOnDisk)

            Button {
                spawnSessionOnWorktree(w)
            } label: {
                Label("New chat", systemImage: "plus.bubble").font(.system(size: 10))
            }.buttonStyle(.plain).disabled(!w.existsOnDisk)

            Menu {
                Button("Detach from ticket") {
                    worktrees.attachTicket(nil, to: w.id)
                }
                Divider()
                Button("Archive (keep folder)") {
                    worktrees.archive(w.id)
                }
                Button("Remove worktree", role: .destructive) {
                    worktreeError = nil
                    do { try worktrees.remove(w.id) }
                    catch { worktreeError = error.localizedDescription }
                }
                Button("Force remove", role: .destructive) {
                    worktreeError = nil
                    do { try worktrees.remove(w.id, force: true) }
                    catch { worktreeError = error.localizedDescription }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 11))
            }.menuStyle(.borderlessButton).fixedSize()
        }
        .padding(8)
        .background(Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var worktreeCreateRow: some View {
        let proposedBranch = BranchNamer.branchName(for: ticket)
        let proposedPath = ProjectStore.shared.primaryDirectory(for: ticket.projectId)
            .map { BranchNamer.worktreePath(repoPath: $0.path, ticket: ticket) } ?? ""
        return HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12))
                .foregroundColor(Theme.dimText)
            VStack(alignment: .leading, spacing: 2) {
                Text("No worktree yet")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.text)
                Text("would use \(proposedBranch)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button {
                createWorktree(branch: nil, path: nil)
            } label: {
                HStack(spacing: 4) {
                    if creatingWorktree {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 11))
                    }
                    Text(creatingWorktree ? "Creating…" : "Create worktree")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(Theme.claudeOrange)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Theme.claudeOrange.opacity(0.15))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(creatingWorktree)
            .help("Adds a git worktree at \(proposedPath) on a new branch")

            Button {
                customBranchName = proposedBranch
                customWorktreePath = proposedPath
                showingNameEditor = true
            } label: {
                Text("Edit name…")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
            }.buttonStyle(.plain).disabled(creatingWorktree)
        }
        .padding(8)
        .background(Theme.cardBg.opacity(0.5))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var worktreeNameSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create worktree")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.text)
            VStack(alignment: .leading, spacing: 4) {
                Text("Branch name").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "feat/foo-bar",
                                text: $customBranchName,
                                monospaced: true, fontSize: 12)
                    .frame(height: 24)
                    .padding(.horizontal, 6)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Worktree path").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "/path/to/checkout",
                                text: $customWorktreePath,
                                monospaced: true, fontSize: 12)
                    .frame(height: 24)
                    .padding(.horizontal, 6)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }
            HStack {
                Spacer()
                Button("Cancel") { showingNameEditor = false }
                Button("Create") {
                    showingNameEditor = false
                    createWorktree(branch: customBranchName, path: customWorktreePath)
                }
                .keyboardShortcut(.return)
                .disabled(customBranchName.trimmingCharacters(in: .whitespaces).isEmpty
                          || customWorktreePath.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20).frame(width: 460)
        .background(Theme.panelBg)
    }

    private func createWorktree(branch: String?, path: String?) {
        worktreeError = nil
        creatingWorktree = true
        let branchOverride = branch?.trimmingCharacters(in: .whitespaces)
        let pathOverride = path?.trimmingCharacters(in: .whitespaces)
        Task { @MainActor in
            defer { creatingWorktree = false }
            do {
                _ = try worktrees.createForTicket(
                    ticket, in: ticket.projectId,
                    overrideBranch: (branchOverride?.isEmpty ?? true) ? nil : branchOverride,
                    overridePath: (pathOverride?.isEmpty ?? true) ? nil : pathOverride
                )
            } catch {
                worktreeError = error.localizedDescription
            }
        }
    }

    private func spawnSessionOnWorktree(_ w: WorktreeStore.Worktree) {
        let s = ClaudeSession(workingDir: w.path)
        SessionStore.shared.liveSessions[s.id] = s
        SessionStore.shared.ensureSession(s)
        WorktreeStore.shared.setSessionWorktree(s.id, to: w.id)
        WorktreeStore.shared.touch(w.id)
        TicketStore.shared.stick(ticket.id, to: s.id)
        SessionStore.shared.loadSessions()
        NotificationCenter.default.post(
            name: .navigateTo, object: nil,
            userInfo: ["pane": "chat"]
        )
        NotificationCenter.default.post(
            name: .selectSession, object: nil,
            userInfo: ["sessionId": s.id]
        )
    }

    private func openTerminal(at path: String) {
        let script = """
        tell application "Terminal"
            activate
            do script "cd \(path.replacingOccurrences(of: "\"", with: "\\\""))"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var err: NSDictionary?
            appleScript.executeAndReturnError(&err)
        }
    }

    // MARK: - Stats

    private var statsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stats")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dimText)

            HStack(spacing: 10) {
                StatCard(label: "Messages", value: "\(stats.messageCount)",
                         sub: "\(stats.userMessageCount)↑ / \(stats.assistantMessageCount)↓",
                         tint: Theme.claudeOrange)
                StatCard(label: "Sessions", value: "\(stats.sessionCount)",
                         sub: "tracked", tint: Color(hex: "6BA3E0"))
                StatCard(label: "Evidence", value: "\(stats.attachmentCount)",
                         sub: "attachments", tint: Color(hex: "5FB56B"))
                StatCard(label: ticket.status == .closed ? "Resolved in" : "Open for",
                         value: formatDuration(stats.durationSeconds),
                         sub: "since \(shortDate(ticket.createdAt))",
                         tint: Color(hex: "E0A84B"))
                StatCard(label: "Cost",
                         value: formatTicketCost(stats.totalCostUsd, estimated: stats.costAnyEstimated),
                         sub: stats.billedTurns > 0
                            ? "\(stats.billedTurns) turn\(stats.billedTurns == 1 ? "" : "s")"
                            : "no billed turns",
                         tint: Color(hex: "C678DD"))
            }
        }
    }

    private func formatTicketCost(_ cost: Double, estimated: Bool) -> String {
        let prefix = estimated ? "~" : ""
        if cost <= 0 { return "$0.00" }
        if cost < 0.01 { return "\(prefix)$\(String(format: "%.4f", cost))" }
        if cost < 1    { return "\(prefix)$\(String(format: "%.3f", cost))" }
        return "\(prefix)$\(String(format: "%.2f", cost))"
    }

    // MARK: - Evidence

    private var evidenceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Evidence")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Text("\(evidenceImages.count) image\(evidenceImages.count == 1 ? "" : "s")")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(evidenceImages, id: \.self) { p in
                        EvidenceThumb(path: p)
                    }
                }.padding(.vertical, 2)
            }
        }
    }

    // MARK: - Description

    private var descriptionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Description")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Spacer()
                Button(action: {
                    if editDesc {
                        tickets.updateTicket(ticket.id, description: descDraft)
                    }
                    descDraft = ticket.description
                    editDesc.toggle()
                }) {
                    Text(editDesc ? "Save" : "Edit")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                }.buttonStyle(.plain)
            }
            if editDesc {
                MultilineComposer(text: $descDraft,
                                  placeholder: "repro steps, expected vs actual, hypotheses",
                                  onSubmit: {})
                    .frame(minHeight: 120)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            } else {
                // Pull from the live store so external writes (HTTP API
                // patches) show up without needing to navigate away and
                // back. The `ticket` param is a value snapshot captured at
                // parent-render time and goes stale on out-of-band updates.
                let liveDesc = tickets.ticket(id: ticket.id)?.description ?? ticket.description
                if liveDesc.isEmpty {
                    Text("no description yet — click Edit to add one")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                        .padding(.vertical, 4)
                } else {
                    Text(liveDesc)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Messages

    private var messagesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Messages")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Text("\(linked.count)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            if linked.isEmpty {
                Text("no messages attached yet — attach this ticket in a chat composer to start tracking")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 4) {
                    ForEach(linked) { l in
                        LinkedMessageRow(link: l,
                                         isSelected: selectedEventId == l.eventId,
                                         onOpen: {
                            NotificationCenter.default.post(
                                name: .navigateTo, object: nil,
                                userInfo: ["pane": "chat"]
                            )
                            NotificationCenter.default.post(
                                name: .selectSession, object: nil,
                                userInfo: ["sessionId": l.sessionId,
                                           "eventId": l.eventId]
                            )
                        },
                                         onUnlink: {
                            tickets.unlinkEvent(l.eventId, from: ticket.id)
                        })
                    }
                }
            }
        }
    }
}

// MARK: - Linked message row

struct LinkedMessageRow: View {
    let link: TicketStore.LinkedEvent
    let isSelected: Bool
    let onOpen: () -> Void
    let onUnlink: () -> Void
    @State private var hovering = false

    private var preview: String {
        let events = SessionStore.shared.loadEvents(for: link.sessionId)
        guard let e = events.first(where: { $0.id == link.eventId }) else { return "…" }
        let text = e.text.replacingOccurrences(of: "\n", with: " ")
        return String(text.prefix(200))
    }

    private var sessionTitle: String {
        SessionStore.shared.sessions.first(where: { $0.id == link.sessionId })?.title ?? "session"
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: link.role == "user"
                      ? "person.crop.circle.fill"
                      : "sparkles.rectangle.stack.fill")
                    .font(.system(size: 12))
                    .foregroundColor(link.role == "user" ? Color(hex: "6BA3E0") : Theme.claudeOrange)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(link.role == "user" ? "You" : "Claude")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(link.role == "user" ? Color(hex: "6BA3E0") : Theme.claudeOrange)
                        Text("in \(sessionTitle)")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1)
                        Spacer()
                        Text(relativeTime(link.attachedAt))
                            .font(.system(size: 9)).foregroundColor(Theme.dimText)
                    }
                    Text(preview)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.text)
                        .lineLimit(3)
                }
                if hovering {
                    Button(action: onUnlink) {
                        Image(systemName: "link.badge.minus")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                    }
                    .buttonStyle(.plain)
                    .help("Detach this message from the ticket")
                }
            }
            .padding(8)
            .background(hovering ? Theme.cardBg : Theme.surfaceBg.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Open in chat", action: onOpen)
            Divider()
            Button("Detach from ticket", role: .destructive, action: onUnlink)
        }
    }
}

// MARK: - Stat card

struct StatCard: View {
    let label: String
    let value: String
    let sub: String
    let tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .heavy, design: .monospaced))
                .foregroundColor(tint)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundColor(Theme.text)
            Text(sub)
                .font(.system(size: 9))
                .foregroundColor(Theme.dimText)
        }
        .padding(10)
        .frame(minWidth: 120, alignment: .leading)
        .background(Theme.cardBg)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(tint.opacity(0.4), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Evidence thumb

struct EvidenceThumb: View {
    let path: String
    var body: some View {
        Group {
            if FileManager.default.fileExists(atPath: path),
               let img = NSImage(contentsOfFile: path) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 120, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .help(path)
                    .onTapGesture {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    }
            } else {
                VStack {
                    Image(systemName: "photo")
                        .font(.system(size: 20))
                        .foregroundColor(Theme.dimText)
                    Text(((path as NSString).lastPathComponent as NSString).pathExtension.uppercased())
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                .frame(width: 120, height: 80)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
        }
    }
}

// MARK: - Formatters

private func formatDuration(_ seconds: TimeInterval) -> String {
    let s = Int(seconds)
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    let days = s / 86400
    return "\(days)d"
}


// MARK: - Notifications

extension Notification.Name {
    /// Payload: ["sessionId": UUID, "eventId": UUID]
    static let selectSession = Notification.Name("ClaudeElite.selectSession")
}
