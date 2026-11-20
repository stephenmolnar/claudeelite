import SwiftUI
import AppKit

// MARK: - Composer chip strip

/// Shown just above the composer input. Lists every ticket currently attached
/// to this session's outgoing messages. Click a chip to remove it; tap the
/// "+" to open the picker. Chips are sticky — they ride every send until
/// explicitly removed.
struct TicketComposerChipStrip: View {
    let session: ClaudeSession
    @Bindable var tickets = TicketStore.shared
    @Bindable var projects = ProjectStore.shared
    @Bindable var worktrees = WorktreeStore.shared
    @State private var showingPicker = false
    @State private var showingCreate = false

    private var projectId: UUID? {
        SessionStore.shared.sessions.first(where: { $0.id == session.id })?.projectId
            ?? projects.projectForCwd(session.workingDir)?.id
    }

    private var activeTickets: [TicketStore.Ticket] {
        tickets.stickyIds(for: session.id).compactMap { tickets.ticket(id: $0) }
    }

    private var activeWorktree: WorktreeStore.Worktree? {
        worktrees.worktree(forSession: session.id)
    }

    var body: some View {
        HStack(spacing: 6) {
            if let w = activeWorktree {
                WorktreeChip(worktree: w)
            }
            ForEach(activeTickets) { t in
                TicketChip(ticket: t, onRemove: {
                    tickets.unstick(t.id, from: session.id)
                })
            }

            Button(action: { showingPicker = true }) {
                HStack(spacing: 3) {
                    Image(systemName: activeTickets.isEmpty ? "plus.circle" : "plus")
                        .font(.system(size: 10))
                    if activeTickets.isEmpty {
                        Text("attach ticket")
                            .font(.system(size: 10, weight: .medium))
                    }
                }
                .foregroundColor(Theme.dimText)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Theme.cardBg.opacity(0.6))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Theme.border, lineWidth: 0.5))
            }.buttonStyle(.plain)

            Spacer(minLength: 0)

            if !activeTickets.isEmpty {
                Button(action: { tickets.clearSticky(for: session.id) }) {
                    Text("clear")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(Theme.dimText)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .popover(isPresented: $showingPicker) {
            TicketPickerPopover(
                projectId: projectId,
                sessionId: session.id,
                onCreateNew: {
                    showingPicker = false
                    showingCreate = true
                }
            )
        }
        .sheet(isPresented: $showingCreate) {
            TicketCreateSheet(
                projectId: projectId,
                sessionAvailable: true,
                onCreate: { kind, title, desc, priority, sendStart in
                    guard let pid = projectId else { return }
                    let t = tickets.createTicket(projectId: pid, kind: kind,
                                                  title: title, description: desc,
                                                  priority: priority)
                    tickets.stick(t.id, to: session.id)
                    showingCreate = false
                    if sendStart {
                        session.send("Please start working on this ticket.")
                    }
                },
                onCancel: { showingCreate = false }
            )
        }
    }
}

// MARK: - Chip

struct TicketChip: View {
    let ticket: TicketStore.Ticket
    var onRemove: (() -> Void)? = nil
    var compact: Bool = false
    /// Tap handler — when set, the chip becomes a clickable badge. Used by
    /// turn-result and bubble-summary chips so devs can re-attach a ticket
    /// from a previous response to the current draft with one click.
    var onTap: (() -> Void)? = nil
    @State private var hovering = false
    @State private var showingQuickInfo = false

    private var chipBody: some View {
        HStack(spacing: 4) {
            Image(systemName: ticket.kind.symbol)
                .font(.system(size: 9, weight: .bold))
            Text(ticket.shortId)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
            if !compact {
                Text(ticket.title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let onRemove, hovering {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                }.buttonStyle(.plain)
            }
        }
        .foregroundColor(ticket.kind.tint)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(ticket.kind.tint.opacity(hovering && onTap != nil ? 0.28 : 0.15))
        .overlay(Capsule().stroke(ticket.kind.tint.opacity(0.4), lineWidth: 1))
        .clipShape(Capsule())
        .onHover { hovering = $0 }
    }

    var body: some View {
        Group {
            if let onTap {
                Button(action: onTap) { chipBody }
                    .buttonStyle(.plain)
                    .help("\(ticket.kind.label) \(ticket.shortId): \(ticket.title)\nClick to attach to your draft.")
            } else {
                chipBody
                    .help("\(ticket.kind.label) \(ticket.shortId): \(ticket.title)")
            }
        }
        .contextMenu {
            Button {
                NotificationCenter.default.post(
                    name: .navigateTo, object: nil,
                    userInfo: ["pane": "tickets"]
                )
                NotificationCenter.default.post(
                    name: .selectTicket, object: nil,
                    userInfo: ["ticketId": ticket.id]
                )
            } label: {
                Label("Open ticket page", systemImage: "arrow.up.right.square")
            }
            Button {
                showingQuickInfo = true
            } label: {
                Label("Ticket quick info", systemImage: "info.circle")
            }
        }
        .popover(isPresented: $showingQuickInfo, arrowEdge: .top) {
            TicketQuickInfoPopover(ticket: ticket, onClose: { showingQuickInfo = false })
        }
    }
}

// MARK: - Quick info popover

/// Lightweight at-a-glance card for a ticket — header, badges, description,
/// stats, and shortcut buttons. Presented as a popover anchored to the chip
/// the user right-clicked, so it stays in context with the chat.
struct TicketQuickInfoPopover: View {
    let ticket: TicketStore.Ticket
    var onClose: () -> Void
    @Bindable var tickets = TicketStore.shared

    private var stats: TicketStore.Stats { tickets.stats(for: ticket.id) }

    private var costString: String {
        let s = stats
        guard s.totalCostUsd > 0 else { return "—" }
        let prefix = s.costAnyEstimated ? "~" : ""
        return prefix + String(format: "$%.4f", s.totalCostUsd)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: ticket.kind.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(ticket.kind.tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ticket.shortId)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(ticket.kind.tint)
                    Text(ticket.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Theme.dimText)
                        .padding(4)
                }.buttonStyle(.plain)
            }

            // Badges
            HStack(spacing: 5) {
                HStack(spacing: 3) {
                    Image(systemName: ticket.kind.symbol).font(.system(size: 8))
                    Text(ticket.kind.label).font(.system(size: 9, weight: .medium))
                }
                .foregroundColor(ticket.kind.tint)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(ticket.kind.tint.opacity(0.15))
                .clipShape(Capsule())
                StatusBadge(status: ticket.status)
                PriorityBadge(priority: ticket.priority)
            }

            Divider().overlay(Theme.divider)

            // Description
            if ticket.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("no description")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .italic()
            } else {
                ScrollView {
                    Text(ticket.description)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 220)
            }

            Divider().overlay(Theme.divider)

            // Metadata
            VStack(alignment: .leading, spacing: 3) {
                metaRow(label: "created", value: relativeTime(ticket.createdAt))
                metaRow(label: "updated", value: relativeTime(ticket.updatedAt))
                metaRow(label: "linked messages", value: "\(stats.messageCount)")
                metaRow(label: "spend", value: costString)
            }

            Divider().overlay(Theme.divider)

            // Footer
            HStack(spacing: 6) {
                Button {
                    NotificationCenter.default.post(
                        name: .attachTicketToDraft, object: nil,
                        userInfo: ["ticketId": ticket.id]
                    )
                    onClose()
                } label: {
                    Label("Attach to draft", systemImage: "paperclip")
                        .font(.system(size: 11, weight: .medium))
                }
                Spacer()
                Button {
                    NotificationCenter.default.post(
                        name: .navigateTo, object: nil,
                        userInfo: ["pane": "tickets"]
                    )
                    NotificationCenter.default.post(
                        name: .selectTicket, object: nil,
                        userInfo: ["ticketId": ticket.id]
                    )
                    onClose()
                } label: {
                    Label("Open full ticket", systemImage: "arrow.up.right.square")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Theme.claudeOrange)
                }
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(Theme.panelBg)
    }

    private func metaRow(label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(Theme.dimText)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.text)
            Spacer()
        }
    }
}

// MARK: - Worktree chip

/// Small chip surfaced on the composer strip when this session is running
/// inside a registered worktree. Click → jump to the Worktrees panel.
struct WorktreeChip: View {
    let worktree: WorktreeStore.Worktree
    @State private var hovering = false

    private var statusColor: Color {
        switch worktree.dirtyState {
        case .clean: return Color(hex: "5FB56B")
        case .dirty: return Color(hex: "E0A84B")
        case .unknown: return Theme.dimText
        }
    }

    var body: some View {
        Button {
            NotificationCenter.default.post(
                name: .navigateTo, object: nil,
                userInfo: ["pane": "worktrees"]
            )
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 9, weight: .bold))
                Text(worktree.branch)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                if worktree.ahead > 0 || worktree.behind > 0 {
                    Text("\(worktree.ahead)↑\(worktree.behind)↓")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                Circle().fill(statusColor).frame(width: 5, height: 5)
            }
            .foregroundColor(Theme.claudeOrange)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.claudeOrange.opacity(hovering ? 0.22 : 0.15))
            .overlay(Capsule().stroke(Theme.claudeOrange.opacity(0.4), lineWidth: 1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Worktree at \(worktree.path)\nClick to open the Worktrees panel.")
    }
}

// MARK: - Picker popover

struct TicketPickerPopover: View {
    let projectId: UUID?
    let sessionId: UUID
    let onCreateNew: () -> Void
    @Bindable var tickets = TicketStore.shared
    @State private var query: String = ""
    @State private var showClosed = false
    @State private var kindFilter: TicketStore.Kind? = nil

    private var projectTickets: [TicketStore.Ticket] {
        guard let pid = projectId else { return [] }
        var list = tickets.tickets(in: pid)
        if !showClosed {
            list = list.filter { $0.status == .open || $0.status == .inProgress }
        }
        if let k = kindFilter { list = list.filter { $0.kind == k } }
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

    private var stickyIds: [UUID] { tickets.stickyIds(for: sessionId) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Attach ticket")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer()
                Button("New…", action: onCreateNew)
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.claudeOrange)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10)).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search tickets…", text: $query,
                                monospaced: true)
                    .frame(height: 20)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

            HStack(spacing: 6) {
                Menu {
                    Button(action: { kindFilter = nil }) {
                        Label("All kinds", systemImage: "square.grid.2x2")
                    }
                    Divider()
                    ForEach(TicketStore.Kind.allCases, id: \.rawValue) { k in
                        Button(action: { kindFilter = k }) {
                            Label(k.label, systemImage: k.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: kindFilter?.symbol ?? "line.3.horizontal.decrease")
                            .font(.system(size: 9))
                        Text(kindFilter?.label ?? "All kinds")
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 7))
                    }
                    .foregroundColor(kindFilter?.tint ?? Theme.dimText)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background((kindFilter?.tint ?? Theme.dimText).opacity(0.12))
                    .clipShape(Capsule())
                }
                .menuStyle(.borderlessButton).fixedSize()

                Spacer()
                Toggle("Include closed", isOn: $showClosed)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                    .toggleStyle(.checkbox)
            }

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if projectId == nil {
                        Text("no project attached to this session")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                            .padding()
                    } else if projectTickets.isEmpty {
                        Text(query.isEmpty
                             ? "no open tickets in this project yet"
                             : "no matches")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                            .padding()
                    } else {
                        ForEach(projectTickets) { t in
                            let isStuck = stickyIds.contains(t.id)
                            Button(action: {
                                if isStuck {
                                    tickets.unstick(t.id, from: sessionId)
                                } else {
                                    tickets.stick(t.id, to: sessionId)
                                }
                            }) {
                                TicketPickerRow(ticket: t, isSelected: isStuck)
                            }.buttonStyle(.plain)
                        }
                    }
                }.padding(.vertical, 2)
            }
            .frame(height: 260)
        }
        .padding(10)
        .frame(width: 340)
        .background(Theme.panelBg)
    }
}

struct TicketPickerRow: View {
    let ticket: TicketStore.Ticket
    let isSelected: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : ticket.kind.symbol)
                .font(.system(size: 11))
                .foregroundColor(isSelected ? Theme.claudeOrange : ticket.kind.tint)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ticket.shortId)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(ticket.kind.tint)
                    Text(ticket.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    StatusBadge(status: ticket.status)
                    PriorityBadge(priority: ticket.priority)
                    Text(relativeTime(ticket.updatedAt))
                        .font(.system(size: 9)).foregroundColor(Theme.dimText)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(isSelected ? Theme.claudeOrange.opacity(0.12) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
    }
}

// MARK: - Status / priority badges

struct StatusBadge: View {
    let status: TicketStore.Status
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: status.symbol).font(.system(size: 8))
            Text(status.label).font(.system(size: 9, weight: .medium))
        }
        .foregroundColor(status.tint)
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(status.tint.opacity(0.15))
        .clipShape(Capsule())
    }
}

struct PriorityBadge: View {
    let priority: TicketStore.Priority
    var body: some View {
        Text(priority.label.uppercased())
            .font(.system(size: 8, weight: .heavy, design: .monospaced))
            .foregroundColor(priority.tint)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(priority.tint.opacity(0.15))
            .clipShape(Capsule())
    }
}

// MARK: - Create sheet

struct TicketCreateSheet: View {
    let projectId: UUID?
    var sessionAvailable: Bool = false
    /// Optional prefill — used by the smart-ticket suggestion banner so the
    /// preview opens with the classifier's draft already populated.
    var initialKind: TicketStore.Kind = .bug
    var initialTitle: String = ""
    var initialDescription: String = ""
    var initialPriority: TicketStore.Priority = .med
    let onCreate: (TicketStore.Kind, String, String, TicketStore.Priority, Bool) -> Void
    let onCancel: () -> Void

    @State private var kind: TicketStore.Kind = .bug
    @State private var priority: TicketStore.Priority = .med
    @State private var title: String = ""
    @State private var description: String = ""
    @State private var sendStartMessage: Bool = false
    @State private var didSeed = false

    @Bindable var projects = ProjectStore.shared

    private var projectName: String {
        guard let pid = projectId, let p = projects.project(for: pid) else {
            return "— no project —"
        }
        return p.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: kind.symbol)
                    .font(.system(size: 22))
                    .foregroundColor(kind.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("New \(kind.label.lowercased())")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text("in \(projectName)")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    Text(kind.tagline)
                        .font(.system(size: 10))
                        .foregroundColor(kind.tint.opacity(0.85))
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Type").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)],
                          alignment: .leading, spacing: 6) {
                    ForEach(TicketStore.Kind.allCases, id: \.rawValue) { k in
                        Button(action: { kind = k }) {
                            HStack(spacing: 5) {
                                Image(systemName: k.symbol).font(.system(size: 10))
                                Text(k.label).font(.system(size: 10, weight: .medium))
                            }
                            .foregroundColor(kind == k ? .white : k.tint)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(kind == k ? k.tint : k.tint.opacity(0.12))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(k.tint.opacity(kind == k ? 0.0 : 0.35), lineWidth: 1))
                        }.buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Title").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "short description of the issue",
                                text: $title, fontSize: 13)
                    .frame(height: 26)
                    .padding(.horizontal, 6)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Details (optional)").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                MultilineComposer(text: $description,
                                  placeholder: "reproduction steps, expected vs actual, etc.",
                                  onSubmit: {})
                    .frame(height: 120)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }

            HStack {
                Text("Priority").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Picker("", selection: $priority) {
                    ForEach(TicketStore.Priority.allCases, id: \.rawValue) { p in
                        Text(p.label).tag(p)
                    }
                }
                .pickerStyle(.segmented).fixedSize()
                Spacer()
            }

            if sessionAvailable {
                Toggle(isOn: $sendStartMessage) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Send start message")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Theme.text)
                        Text("Attach this ticket and ask Claude to start working on it now")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                }
                .toggleStyle(.checkbox)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button(sessionAvailable && sendStartMessage ? "Create & Start" : "Create") {
                    let trimmed = title.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty, projectId != nil else { return }
                    onCreate(kind, trimmed, description, priority, sendStartMessage)
                }
                .keyboardShortcut(.return)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || projectId == nil)
            }
        }
        .padding(20)
        .frame(width: 480, height: sessionAvailable ? 540 : 480)
        .background(Theme.panelBg)
        .onAppear {
            // Seed once so user edits aren't clobbered if SwiftUI re-runs body.
            guard !didSeed else { return }
            didSeed = true
            kind = initialKind
            priority = initialPriority
            title = initialTitle
            description = initialDescription
        }
    }
}

// MARK: - Top bar pill (shows open-bug count per active project)

struct ProjectBugPill: View {
    let session: ClaudeSession?
    @Bindable var tickets = TicketStore.shared
    @Bindable var projects = ProjectStore.shared
    @State private var showingList = false

    private var activeProject: ProjectStore.Project? {
        guard let s = session else { return nil }
        if let pid = SessionStore.shared.sessions.first(where: { $0.id == s.id })?.projectId,
           let p = projects.project(for: pid) { return p }
        return projects.projectForCwd(s.workingDir)
    }

    private var openCount: Int {
        guard let p = activeProject else { return 0 }
        return tickets.openCount(in: p.id)
    }

    var body: some View {
        if let proj = activeProject {
            Button(action: { showingList.toggle() }) {
                HStack(spacing: 4) {
                    Image(systemName: "ticket.fill")
                        .font(.system(size: 10))
                    Text("\(openCount) open")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundColor(openCount > 0 ? Theme.claudeOrange : Theme.dimText)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background((openCount > 0 ? Theme.claudeOrange : Theme.dimText).opacity(0.12))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Open tickets in \(proj.name)")
            .popover(isPresented: $showingList) {
                ProjectTicketsPopover(project: proj,
                                      sessionId: session?.id)
            }
        }
    }
}

struct ProjectTicketsPopover: View {
    let project: ProjectStore.Project
    let sessionId: UUID?
    @Bindable var tickets = TicketStore.shared
    @State private var showClosed = false

    private var list: [TicketStore.Ticket] {
        let all = tickets.tickets(in: project.id)
        return showClosed ? all : all.filter { $0.status != .closed && $0.status != .wontfix }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ProjectIconBadge(project: project,
                                 icon: ProjectStore.shared.iconImage(for: project),
                                 size: 18)
                Text(project.name).font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer()
                Toggle("Show closed", isOn: $showClosed)
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dimText)
                    .toggleStyle(.checkbox)
            }

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if list.isEmpty {
                        Text("no tickets yet")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                            .padding()
                    } else {
                        ForEach(list) { t in
                            Button(action: {
                                if let sid = sessionId {
                                    if tickets.stickyIds(for: sid).contains(t.id) {
                                        tickets.unstick(t.id, from: sid)
                                    } else {
                                        tickets.stick(t.id, to: sid)
                                    }
                                }
                            }) {
                                TicketPickerRow(ticket: t,
                                                isSelected: sessionId.map { tickets.stickyIds(for: $0).contains(t.id) } ?? false)
                            }.buttonStyle(.plain)
                        }
                    }
                }.padding(.vertical, 2)
            }
            .frame(height: 280)

            Divider().overlay(Theme.divider)

            Button(action: {
                NotificationCenter.default.post(
                    name: .navigateTo, object: nil,
                    userInfo: ["pane": "tickets"]
                )
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10))
                    Text("Open full ticket view")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundColor(Theme.claudeOrange)
            }.buttonStyle(.plain)
        }
        .padding(10)
        .frame(width: 360)
        .background(Theme.panelBg)
    }
}
