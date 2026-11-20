import SwiftUI
import AppKit

/// Project-scoped worktree dashboard. Pick a project on the left, see all
/// of its persisted worktrees on the right, with live git state, ticket
/// linkage, and one-click "new chat on this worktree" / archive / remove.
struct WorktreesPanel: View {
    @Bindable var store = WorktreeStore.shared
    @Bindable var projects = ProjectStore.shared
    @Bindable var tickets = TicketStore.shared
    @State private var selectedProjectId: UUID?
    @State private var includeArchived = false
    @State private var showingBlankSheet = false
    @State private var blankBranchSuggestion = ""
    @State private var errorMessage: String?

    private var selectedProject: ProjectStore.Project? {
        if let id = selectedProjectId { return projects.project(for: id) }
        return projects.projects.first
    }

    private var visibleWorktrees: [WorktreeStore.Worktree] {
        guard let p = selectedProject else { return [] }
        return store.worktrees(in: p.id, includeArchived: includeArchived)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            HStack(spacing: 0) {
                projectColumn
                Divider().overlay(Theme.divider)
                detailColumn
            }
        }
        .background(Theme.bg)
        .onAppear {
            if selectedProjectId == nil { selectedProjectId = projects.projects.first?.id }
            refreshSelected()
        }
        .onChange(of: selectedProjectId) { _, _ in refreshSelected() }
        .sheet(isPresented: $showingBlankSheet) { blankSheet }
    }

    private var header: some View {
        HStack {
            Image(systemName: "arrow.triangle.branch").foregroundColor(Theme.claudeOrange)
            Text("Worktrees")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            if let p = selectedProject {
                Text("· \(p.name)")
                    .font(.system(size: 11))
                    .foregroundColor(Color(hex: p.colorHex))
            }
            Spacer()
            if let err = errorMessage {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundColor(Color(hex: "E26B6B"))
                    .lineLimit(1).truncationMode(.middle)
            }
            Toggle("Include archived", isOn: $includeArchived)
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
                .toggleStyle(.checkbox)
            Button {
                refreshSelected()
            } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 11))
            }.buttonStyle(.plain)
            Button {
                blankBranchSuggestion = ""
                showingBlankSheet = true
            } label: {
                Label("Blank worktree", systemImage: "plus").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .disabled(selectedProject == nil)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    // MARK: - Project list (left)

    private var projectColumn: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(projects.projects) { p in
                    let count = store.worktrees(in: p.id).count
                    Button { selectedProjectId = p.id } label: {
                        HStack(spacing: 8) {
                            ProjectIconBadge(project: p,
                                             icon: projects.iconImage(for: p),
                                             size: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Theme.text)
                                    .lineLimit(1)
                                Text("\(count) worktree\(count == 1 ? "" : "s")")
                                    .font(.system(size: 9))
                                    .foregroundColor(Theme.dimText)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(selectedProjectId == p.id
                                    ? Theme.claudeOrange.opacity(0.12)
                                    : Color.clear)
                        .overlay(alignment: .leading) {
                            if selectedProjectId == p.id {
                                Rectangle().fill(Theme.claudeOrange).frame(width: 2)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                }
            }.padding(6)
        }
        .frame(width: 220)
        .background(Theme.panelBg)
    }

    // MARK: - Detail (right)

    private var detailColumn: some View {
        Group {
            if visibleWorktrees.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(visibleWorktrees) { w in
                            WorktreeRowCard(worktree: w,
                                            ticket: w.ticketId.flatMap { tickets.ticket(id: $0) },
                                            onOpen: { NSWorkspace.shared.open(URL(fileURLWithPath: w.path)) },
                                            onTerminal: { openTerminal(at: w.path) },
                                            onNewChat: { spawnSession(on: w) },
                                            onUnarchive: { store.unarchive(w.id); refreshSelected() },
                                            onArchive: { store.archive(w.id) },
                                            onRemove: { force in
                                                errorMessage = nil
                                                do { try store.remove(w.id, force: force) }
                                                catch { errorMessage = error.localizedDescription }
                                            },
                                            onPurge: { store.purge(w.id) },
                                            onAttachTicket: { tid in
                                                store.attachTicket(tid, to: w.id)
                                            },
                                            onOpenTicket: { tid in
                                                NotificationCenter.default.post(
                                                    name: .navigateTo, object: nil,
                                                    userInfo: ["pane": "tickets"]
                                                )
                                                NotificationCenter.default.post(
                                                    name: .selectTicket, object: nil,
                                                    userInfo: ["ticketId": tid]
                                                )
                                            })
                        }
                    }.padding(8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 36))
                .foregroundColor(Theme.dimText.opacity(0.4))
            if let p = selectedProject {
                Text("No worktrees in \(p.name)")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dimText)
                if let dir = projects.primaryDirectory(for: p.id) {
                    Text("Repo: \(dir.path)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                } else {
                    Text("This project has no primary directory.")
                        .font(.system(size: 10))
                        .foregroundColor(Color(hex: "E26B6B"))
                }
                Button {
                    blankBranchSuggestion = ""
                    showingBlankSheet = true
                } label: {
                    Label("Create blank worktree", systemImage: "plus.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.claudeOrange.opacity(0.12))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(projects.primaryDirectory(for: p.id) == nil)
            } else {
                Text("Select a project").font(.system(size: 12)).foregroundColor(Theme.dimText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var blankSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New blank worktree")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.text)
            if let p = selectedProject {
                Text("in \(p.name)")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Branch name").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "scratch / experiment / task name",
                                text: $blankBranchSuggestion,
                                monospaced: true, fontSize: 12)
                    .frame(height: 24)
                    .padding(.horizontal, 6)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }
            HStack {
                Spacer()
                Button("Cancel") { showingBlankSheet = false }
                Button("Create") {
                    guard let p = selectedProject else { return }
                    showingBlankSheet = false
                    Task { @MainActor in
                        do {
                            _ = try store.createBlank(in: p.id, branchSuggestion: blankBranchSuggestion)
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.return)
                .disabled(blankBranchSuggestion.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20).frame(width: 460)
        .background(Theme.panelBg)
    }

    // MARK: - Actions

    private func refreshSelected() {
        guard let p = selectedProject else { return }
        guard let dir = projects.primaryDirectory(for: p.id) else { return }
        store.sync(repo: dir.path, projectId: p.id)
        Task { @MainActor in
            store.refreshLiveState(in: p.id)
        }
    }

    private func spawnSession(on w: WorktreeStore.Worktree) {
        let s = ClaudeSession(workingDir: w.path)
        SessionStore.shared.liveSessions[s.id] = s
        SessionStore.shared.ensureSession(s)
        WorktreeStore.shared.setSessionWorktree(s.id, to: w.id)
        WorktreeStore.shared.touch(w.id)
        if let tid = w.ticketId {
            TicketStore.shared.stick(tid, to: s.id)
        }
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
        if let s = NSAppleScript(source: script) {
            var err: NSDictionary?
            s.executeAndReturnError(&err)
        }
    }
}

// MARK: - Worktree row card

struct WorktreeRowCard: View {
    let worktree: WorktreeStore.Worktree
    let ticket: TicketStore.Ticket?
    var onOpen: () -> Void
    var onTerminal: () -> Void
    var onNewChat: () -> Void
    var onUnarchive: () -> Void
    var onArchive: () -> Void
    var onRemove: (Bool) -> Void
    var onPurge: () -> Void
    var onAttachTicket: (UUID?) -> Void
    var onOpenTicket: (UUID) -> Void

    @Bindable var tickets = TicketStore.shared
    @State private var hovering = false
    @State private var showingTicketPicker = false

    private var sessionsOnThisWorktree: Int {
        SessionStore.shared.sessions.filter {
            ProjectStore.normalize($0.workingDir) == ProjectStore.normalize(worktree.path)
        }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                // Branch + ticket row
                Text(worktree.branch)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(worktree.isArchived ? Theme.dimText : Theme.text)
                if let t = ticket {
                    Button { onOpenTicket(t.id) } label: {
                        TicketChip(ticket: t, compact: true)
                    }.buttonStyle(.plain)
                } else {
                    Button { showingTicketPicker = true } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "link.badge.plus").font(.system(size: 9))
                            Text("link ticket").font(.system(size: 9, weight: .medium))
                        }
                        .foregroundColor(Theme.dimText)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.cardBg.opacity(0.6))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Theme.border, lineWidth: 0.5))
                    }.buttonStyle(.plain)
                }
                Spacer()
                if worktree.isArchived {
                    Text("archived")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.dimText)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.dimText.opacity(0.15))
                        .clipShape(Capsule())
                }
                if !worktree.existsOnDisk {
                    Text("missing")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Color(hex: "E26B6B"))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color(hex: "E26B6B").opacity(0.18))
                        .clipShape(Capsule())
                }
                statusPill
            }

            HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: 9))
                Text(worktree.path)
                    .font(.system(size: 9, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "number").font(.system(size: 9))
                Text(worktree.headSha.prefix(7))
                    .font(.system(size: 9, design: .monospaced))
                if sessionsOnThisWorktree > 0 {
                    Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 9))
                    Text("\(sessionsOnThisWorktree) chat\(sessionsOnThisWorktree == 1 ? "" : "s")")
                        .font(.system(size: 9))
                }
                Text("· used \(relativeTime(worktree.lastUsedAt))")
                    .font(.system(size: 9))
            }
            .foregroundColor(Theme.dimText)

            if hovering || worktree.isArchived || !worktree.existsOnDisk {
                actionRow
            }
        }
        .padding(10)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(worktree.isArchived ? Theme.border : Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .opacity(worktree.isArchived ? 0.7 : 1.0)
        .onHover { hovering = $0 }
        .popover(isPresented: $showingTicketPicker) {
            inlineTicketPicker
        }
    }

    private var statusPill: some View {
        Group {
            switch worktree.dirtyState {
            case .clean:
                pill("clean", color: Color(hex: "5FB56B"))
            case .dirty:
                pill("dirty", color: Color(hex: "E0A84B"))
            case .unknown:
                EmptyView()
            }
            if worktree.ahead > 0 || worktree.behind > 0 {
                pill("\(worktree.ahead)↑/\(worktree.behind)↓", color: Color(hex: "6BA3E0"))
            }
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundColor(color)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
    }

    private var actionRow: some View {
        HStack(spacing: 6) {
            Button { onOpen() } label: {
                Label("Open", systemImage: "folder").font(.system(size: 10))
            }.buttonStyle(.plain).disabled(!worktree.existsOnDisk)

            Button { onTerminal() } label: {
                Label("Terminal", systemImage: "terminal").font(.system(size: 10))
            }.buttonStyle(.plain).disabled(!worktree.existsOnDisk)

            Button { onNewChat() } label: {
                Label("New chat", systemImage: "plus.bubble").font(.system(size: 10))
            }.buttonStyle(.plain).disabled(!worktree.existsOnDisk)

            Spacer()

            if worktree.isArchived {
                Button { onUnarchive() } label: {
                    Label("Unarchive", systemImage: "tray.and.arrow.up").font(.system(size: 10))
                }.buttonStyle(.plain)
                Button(role: .destructive) { onPurge() } label: {
                    Label("Purge row", systemImage: "trash").font(.system(size: 10))
                }.buttonStyle(.plain)
            } else {
                Menu {
                    if ticket != nil {
                        Button("Detach ticket") { onAttachTicket(nil) }
                    }
                    Button("Link ticket…") { showingTicketPicker = true }
                    Divider()
                    Button("Archive (keep folder)") { onArchive() }
                    Button("Remove worktree", role: .destructive) { onRemove(false) }
                    Button("Force remove", role: .destructive) { onRemove(true) }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 11))
                }.menuStyle(.borderlessButton).fixedSize()
            }
        }
    }

    private var inlineTicketPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Link ticket to \(worktree.branch)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.text)
            Divider().overlay(Theme.divider)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let candidates = tickets.tickets(in: worktree.projectId)
                        .filter { $0.status == .open || $0.status == .inProgress }
                    if candidates.isEmpty {
                        Text("no open tickets in this project")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dimText).padding()
                    } else {
                        ForEach(candidates) { t in
                            Button {
                                onAttachTicket(t.id)
                                showingTicketPicker = false
                            } label: {
                                TicketPickerRow(ticket: t, isSelected: false)
                            }.buttonStyle(.plain)
                        }
                    }
                }.padding(.vertical, 2)
            }.frame(height: 220)
        }
        .padding(10).frame(width: 320)
        .background(Theme.panelBg)
    }
}
