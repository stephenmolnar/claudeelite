import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Grouped sidebar (replaces the flat list)

/// Project-aware sidebar: sessions are grouped by Project (which owns one or
/// more working directories). When `groupSessionsByProject` is off, renders
/// a flat list identical to the legacy layout.
struct SessionSidebar: View {
    @Bindable var store = SessionStore.shared
    @Bindable var projects = ProjectStore.shared
    @Bindable var prefs = AppPrefs.shared
    @Bindable var composer = ComposerStore.shared

    @Binding var currentSessionId: UUID?
    @Binding var searchQuery: String
    @Binding var searchHits: [SessionStore.SearchHit]
    let onNew: () -> Void
    let onNewInDir: (String) -> Void
    let onSelect: (UUID) -> Void
    let onSelectHit: (SessionStore.SearchHit) -> Void
    let onPopOut: (UUID) -> Void
    let onPasteSendNewInDir: (String) -> Void
    let onPasteSendInSession: (UUID) -> Void

    @State private var isDropTargeted = false
    @State private var showingNewProject = false
    @State private var newProjectName = ""
    @State private var editingProjectId: UUID?
    @State private var editingProjectName: String = ""
    @State private var searchScope: SessionStore.SearchScope = .all

    // Transient project filter — narrows the visible project groups by name
    // or directory path. Opened via ⌥⌘P, the filter menu, or right-click on
    // the sidebar background. Closed with Esc.
    @State private var projectFilterActive: Bool = false
    @State private var projectFilterText: String = ""

    // Debounce for the search field so we don't fire a synchronous FTS query
    // on every keystroke (that was freezing the sidebar while typing).
    @State private var searchTask: Task<Void, Never>?

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL? = {
                if let data = item as? Data {
                    return URL(dataRepresentation: data, relativeTo: nil)
                }
                return item as? URL
            }()
            guard let url else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                  isDir.boolValue else { return }
            DispatchQueue.main.async { onNewInDir(url.path) }
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            // Search + filter header
            searchHeader

            if projectFilterActive {
                projectFilterStrip
            }

            ScrollView {
                if !searchQuery.isEmpty {
                    searchResults
                } else if prefs.groupSessionsByProject {
                    groupedList
                } else {
                    flatList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .background(isDropTargeted ? Theme.claudeOrange.opacity(0.10) : Color.clear)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Theme.claudeOrange, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    .padding(4)
                    .opacity(isDropTargeted ? 1 : 0)
            )
            .overlay(alignment: .center) {
                if isDropTargeted {
                    Text("Drop folder to open new session")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Theme.panelBg.opacity(0.9))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.claudeOrange, lineWidth: 1))
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }
            .contextMenu {
                Button("Find project…") { openProjectFilter() }
                    .keyboardShortcut("p", modifiers: [.option, .command])
            }
            .background(
                // Hidden button gives ⌥⌘P a place to live in the responder
                // chain whenever the sidebar is visible.
                Button("") { openProjectFilter() }
                    .keyboardShortcut("p", modifiers: [.option, .command])
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            )

            Divider().overlay(Theme.divider)

            Button(action: onNew) {
                HStack {
                    Image(systemName: "plus.bubble")
                    Text("New session").font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text("⌘N").font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Theme.claudeOrange.opacity(0.12))
                .foregroundColor(Theme.claudeOrange)
            }.buttonStyle(.plain)
        }
        .frame(width: 260)
        .background(Theme.panelBg)
        .sheet(isPresented: $showingNewProject) {
            newProjectSheet
        }
    }

    // MARK: - Header with search + filter menu

    private var searchHeader: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search all sessions",
                                text: $searchQuery, monospaced: true)
                    .frame(height: 22)
                    .onChange(of: searchQuery) { _, q in
                        searchTask?.cancel()
                        let query = q
                        let scope = searchScope
                        // Empty query clears instantly; otherwise wait ~220ms
                        // after the last keystroke before hitting the DB.
                        if query.isEmpty { searchHits = []; return }
                        searchTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 220_000_000)
                            if Task.isCancelled { return }
                            searchHits = store.search(query, scope: scope)
                        }
                    }
                if !searchQuery.isEmpty {
                    Button(action: { searchQuery = ""; searchHits = [] }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(Theme.dimText).font(.system(size: 11))
                    }.buttonStyle(.plain)
                    // Keep the clear button out from under the collapse chevron
                    // that floats at the sidebar's top-right corner.
                    .padding(.trailing, 16)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))

            searchScopePicker

            HStack(spacing: 6) {
                Button(action: { prefs.groupSessionsByProject.toggle() }) {
                    HStack(spacing: 4) {
                        Image(systemName: prefs.groupSessionsByProject
                              ? "rectangle.3.group.fill"
                              : "list.bullet")
                            .font(.system(size: 10))
                        Text(prefs.groupSessionsByProject ? "Grouped" : "Flat")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundColor(prefs.groupSessionsByProject ? Theme.claudeOrange : Theme.dimText)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(
                        (prefs.groupSessionsByProject ? Theme.claudeOrange : Theme.dimText)
                            .opacity(0.12)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)

                Spacer()

                Menu {
                    Button("Find project…") { openProjectFilter() }
                        .keyboardShortcut("p", modifiers: [.option, .command])
                    Divider()
                    Section("Group by") {
                        Toggle("Session directory", isOn: $prefs.groupSessionsByProject)
                        Toggle("Hide empty projects", isOn: $prefs.hideEmptyProjects)
                    }
                    Section("Sort sessions by") {
                        Picker("", selection: $prefs.sessionSortMode) {
                            Text("Last activity").tag("recency")
                            Text("Last reply").tag("last_reply")
                            Text("Most recently started").tag("started")
                            Text("Oldest first").tag("started_oldest")
                            Text("Name A–Z").tag("name")
                        }
                        Toggle("Drafts first", isOn: $prefs.draftsFirstInSidebar)
                        Toggle("Only sessions with drafts",
                               isOn: $prefs.onlySessionsWithDrafts)
                    }
                    Section("Sort projects by") {
                        Picker("", selection: $prefs.projectSortMode) {
                            Text("Most recent activity").tag("recency")
                            Text("Name A–Z").tag("name")
                            Text("Session count").tag("count")
                            Text("Manual order").tag("manual")
                        }
                    }
                    Divider()
                    Button("New project…") {
                        newProjectName = ""
                        showingNewProject = true
                    }
                    Button("Expand all") { setAllCollapsed(false) }
                    Button("Collapse all") { setAllCollapsed(true) }
                    Divider()
                    Button("Refresh all icons") {
                        for p in projects.projects {
                            projects.refreshAutoIcon(for: p.id)
                        }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dimText)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(8)
    }

    // MARK: - Search scope picker
    //
    // Narrows the FTS query to only the initial prompt, only sent (user)
    // messages, or only received (assistant/guest) messages. Hidden until
    // the user starts typing so the empty sidebar stays clean.
    @ViewBuilder
    private var searchScopePicker: some View {
        if !searchQuery.isEmpty {
            HStack(spacing: 4) {
                ForEach(SessionStore.SearchScope.allCases) { scope in
                    Button(action: {
                        searchScope = scope
                        searchHits = store.search(searchQuery, scope: scope)
                    }) {
                        Text(scope.label)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(searchScope == scope ? Theme.claudeOrange : Theme.dimText)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(
                                (searchScope == scope ? Theme.claudeOrange : Theme.dimText)
                                    .opacity(searchScope == scope ? 0.18 : 0.08)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                        .help("Search only \(scope.label.lowercased())")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Transient project filter strip

    private var projectFilterStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 11))
                .foregroundColor(Theme.claudeOrange)
            NativeTextField(placeholder: "filter projects",
                            text: $projectFilterText,
                            onSubmit: jumpToFirstFilteredProject,
                            monospaced: true,
                            autoFocus: true)
                .frame(height: 22)
                .onExitCommand(perform: closeProjectFilter)
            if !projectFilterText.isEmpty {
                Text("\(filteredProjectCount)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Theme.claudeOrange.opacity(0.15))
                    .clipShape(Capsule())
            }
            Button(action: closeProjectFilter) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(Theme.dimText).font(.system(size: 11))
            }.buttonStyle(.plain)
                .help("Close (Esc)")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.claudeOrange.opacity(0.08))
        .overlay(
            Rectangle()
                .fill(Theme.claudeOrange.opacity(0.4))
                .frame(height: 1),
            alignment: .bottom
        )
    }

    private func openProjectFilter() {
        // Make sure we're in grouped mode — the filter only makes sense when
        // projects are actually rendered as groups.
        if !prefs.groupSessionsByProject {
            prefs.groupSessionsByProject = true
        }
        projectFilterActive = true
    }

    private func closeProjectFilter() {
        projectFilterActive = false
        projectFilterText = ""
    }

    private var filteredProjectCount: Int {
        orderedProjects().count
    }

    private func jumpToFirstFilteredProject() {
        guard let first = orderedProjects().first else { return }
        if first.project.isCollapsed {
            projects.toggleCollapsed(first.project.id)
        }
        if let session = first.sessions.first {
            onSelect(session.id)
        }
        closeProjectFilter()
    }

    private func projectMatchesFilter(_ project: ProjectStore.Project) -> Bool {
        let q = projectFilterText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        if project.name.range(of: q, options: .caseInsensitive) != nil { return true }
        let dirs = projects.directories[project.id] ?? []
        for d in dirs {
            if d.path.range(of: q, options: .caseInsensitive) != nil { return true }
        }
        return false
    }

    // MARK: - Grouped list

    private var groupedList: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(orderedProjects()) { group in
                ProjectGroupView(
                    group: group,
                    isBeingRenamed: editingProjectId == group.project.id,
                    renameText: $editingProjectName,
                    currentSessionId: $currentSessionId,
                    liveSessionIds: Set(store.liveSessions.filter { $0.value.isStreaming }.map(\.key)),
                    onSelect: onSelect,
                    onPopOut: { id in onSelect(id); onPopOut(id) },
                    onDelete: { id in
                        store.deleteSession(id)
                        if currentSessionId == id { currentSessionId = nil }
                    },
                    onStartRename: {
                        editingProjectId = group.project.id
                        editingProjectName = group.project.name
                    },
                    onCommitRename: {
                        if let pid = editingProjectId {
                            projects.renameProject(pid, to: editingProjectName)
                        }
                        editingProjectId = nil
                    },
                    onCancelRename: { editingProjectId = nil },
                    onMoveSession: { sessionId, targetProjectId in
                        store.setSessionProject(sessionId, to: targetProjectId)
                    },
                    onNewInDir: onNewInDir,
                    onPasteSendNewInDir: onPasteSendNewInDir,
                    onPasteSendInSession: onPasteSendInSession
                )
            }

            if orderedProjects().isEmpty {
                Text(prefs.onlySessionsWithDrafts
                     ? "No sessions with unsent drafts."
                     : "No sessions yet. ⌘N to start.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText).padding()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    // MARK: - Flat list

    private var flatList: some View {
        let rows = sortedSessions(store.sessions)
        return LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(rows) { row in
                SessionListRow(
                    row: row,
                    isSelected: currentSessionId == row.id,
                    isStreaming: store.liveSessions[row.id]?.isStreaming ?? false,
                    projectIcon: nil,
                    projectColor: nil,
                    onSelect: { onSelect(row.id) },
                    onPopOut: { onSelect(row.id); onPopOut(row.id) },
                    onDelete: {
                        store.deleteSession(row.id)
                        if currentSessionId == row.id { currentSessionId = nil }
                    },
                    onMoveTo: { pid in
                        store.setSessionProject(row.id, to: pid)
                    },
                    onPasteSend: { onPasteSendInSession(row.id) }
                )
            }
            if rows.isEmpty {
                Text(prefs.onlySessionsWithDrafts
                     ? "No sessions with unsent drafts."
                     : "No sessions yet. ⌘N to start.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText).padding()
            }
        }
        .padding(6)
    }

    // MARK: - Search results

    private var searchResults: some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            Text("\(searchHits.count) hits")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
                .padding(.horizontal, 8).padding(.top, 4)
            ForEach(searchHits) { hit in
                SearchHitRow(hit: hit) { onSelectHit(hit) }
            }
        }
        .padding(6)
    }

    // MARK: - Grouping computation

    struct OrderedGroup: Identifiable {
        let id: UUID
        let project: ProjectStore.Project
        let sessions: [SessionStore.SessionRow]
    }

    /// Build the ordered list of visible groups. Respects hideEmptyProjects
    /// and projectSortMode.
    private func orderedProjects() -> [OrderedGroup] {
        let allSessions = store.sessions
        var buckets: [UUID: [SessionStore.SessionRow]] = [:]
        var orphans: [SessionStore.SessionRow] = []
        for s in allSessions {
            if let pid = s.projectId, projects.project(for: pid) != nil {
                buckets[pid, default: []].append(s)
            } else {
                orphans.append(s)
            }
        }
        // Any orphans still show up — ensureSession handles new sessions but
        // some legacy sessions may slip through. Bucket them by cwd into a
        // "dangling" implicit group so they are never hidden.
        for s in orphans {
            // Lazily assign
            let pid = projects.ensureProjectForCwd(s.workingDir)
            store.setSessionProject(s.id, to: pid)
            buckets[pid, default: []].append(s)
        }

        var groups: [OrderedGroup] = []
        for proj in projects.projects {
            let list = sortedSessions(buckets[proj.id] ?? [])
            if prefs.hideEmptyProjects && list.isEmpty { continue }
            // Drafts-only mode is itself a filter — auto-hide projects that
            // contributed nothing so the user only sees groups they're
            // actually drafting in.
            if prefs.onlySessionsWithDrafts && list.isEmpty { continue }
            if projectFilterActive && !projectMatchesFilter(proj) { continue }
            groups.append(OrderedGroup(id: proj.id, project: proj, sessions: list))
        }

        // Sort the groups themselves.
        switch prefs.projectSortMode {
        case "name":
            groups.sort { $0.project.name.localizedCaseInsensitiveCompare($1.project.name) == .orderedAscending }
        case "count":
            groups.sort { $0.sessions.count > $1.sessions.count }
        case "manual":
            groups.sort { $0.project.sortOrder < $1.project.sortOrder }
        case "recency":
            fallthrough
        default:
            groups.sort { (a, b) in
                let aDate = a.sessions.first?.updatedAt ?? a.project.updatedAt
                let bDate = b.sessions.first?.updatedAt ?? b.project.updatedAt
                return aDate > bDate
            }
        }
        return groups
    }

    private func sortedSessions(_ list: [SessionStore.SessionRow]) -> [SessionStore.SessionRow] {
        let filtered = prefs.onlySessionsWithDrafts
            ? list.filter { composer.hasDraft(for: $0.id) }
            : list
        let base: [SessionStore.SessionRow]
        switch prefs.sessionSortMode {
        case "name":
            base = filtered.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case "started_oldest", "created":
            base = filtered.sorted { $0.createdAt < $1.createdAt }
        case "started":
            base = filtered.sorted { $0.createdAt > $1.createdAt }
        case "last_reply":
            // Sessions with no replies fall to the bottom under created-time
            // so the "needs first reply" rows surface predictably.
            base = filtered.sorted {
                ($0.lastReplyAt ?? .distantPast) > ($1.lastReplyAt ?? .distantPast)
            }
        case "recency":
            fallthrough
        default:
            base = filtered.sorted { $0.updatedAt > $1.updatedAt }
        }
        return draftsFirstIfEnabled(base)
    }

    private func draftsFirstIfEnabled(_ list: [SessionStore.SessionRow]) -> [SessionStore.SessionRow] {
        // When the filter mode is active, every visible row is already a
        // draft — no need to partition.
        guard prefs.draftsFirstInSidebar, !prefs.onlySessionsWithDrafts else { return list }
        var withDraft: [SessionStore.SessionRow] = []
        var rest: [SessionStore.SessionRow] = []
        for row in list {
            if composer.hasDraft(for: row.id) { withDraft.append(row) } else { rest.append(row) }
        }
        return withDraft + rest
    }

    private func setAllCollapsed(_ collapsed: Bool) {
        for p in projects.projects where p.isCollapsed != collapsed {
            projects.toggleCollapsed(p.id)
        }
    }

    // MARK: - New project sheet

    private var newProjectSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New project").font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.text)
            Text("Create a project to group sessions from one or more working directories.")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "Project name", text: $newProjectName, fontSize: 13)
                .frame(height: 26)
                .padding(.horizontal, 6)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            HStack {
                Spacer()
                Button("Cancel") { showingNewProject = false }
                Button("Create") {
                    let trimmed = newProjectName.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { return }
                    let color = ProjectStore.pickColor(for: trimmed)
                    _ = projects.createProject(name: trimmed, colorHex: color, isImplicit: false)
                    showingNewProject = false
                }
                .keyboardShortcut(.return)
                .disabled(newProjectName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

// MARK: - Project group

struct ProjectGroupView: View {
    let group: SessionSidebar.OrderedGroup
    let isBeingRenamed: Bool
    @Binding var renameText: String
    @Binding var currentSessionId: UUID?
    let liveSessionIds: Set<UUID>
    let onSelect: (UUID) -> Void
    let onPopOut: (UUID) -> Void
    let onDelete: (UUID) -> Void
    let onStartRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void
    let onMoveSession: (UUID, UUID?) -> Void
    let onNewInDir: (String) -> Void
    let onPasteSendNewInDir: (String) -> Void
    let onPasteSendInSession: (UUID) -> Void

    @Bindable var projects = ProjectStore.shared
    @State private var isTargeted = false
    @State private var hovering = false
    @State private var showingIconPicker = false
    @State private var showingReassociate = false

    private var icon: NSImage? { projects.iconImage(for: group.project) }
    private var accentColor: Color { Color(hex: group.project.colorHex) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            if !group.project.isCollapsed {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(group.sessions) { row in
                        SessionListRow(
                            row: row,
                            isSelected: currentSessionId == row.id,
                            isStreaming: liveSessionIds.contains(row.id),
                            projectIcon: icon,
                            projectColor: accentColor,
                            onSelect: { onSelect(row.id) },
                            onPopOut: { onPopOut(row.id) },
                            onDelete: { onDelete(row.id) },
                            onMoveTo: { pid in onMoveSession(row.id, pid) },
                            onPasteSend: { onPasteSendInSession(row.id) }
                        )
                        .onDrag {
                            NSItemProvider(object: row.id.uuidString as NSString)
                        }
                    }
                }
                .padding(.leading, 4)
                .padding(.bottom, 4)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .top)),
                    removal: .opacity
                ))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    isTargeted
                        ? accentColor.opacity(0.12)
                        : (hovering ? Theme.cardBg.opacity(0.4) : Color.clear)
                )
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentColor.opacity(group.project.isCollapsed ? 0.5 : 1.0))
                .frame(width: 2)
                .padding(.vertical, 2)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(accentColor, style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
                .opacity(isTargeted ? 0.8 : 0)
        )
        .animation(.easeInOut(duration: 0.15), value: group.project.isCollapsed)
        .onDrop(of: [.text], isTargeted: $isTargeted) { providers in
            guard let provider = providers.first else { return false }
            provider.loadObject(ofClass: NSString.self) { obj, _ in
                guard let str = obj as? String, let uuid = UUID(uuidString: str) else { return }
                DispatchQueue.main.async {
                    onMoveSession(uuid, group.project.id)
                }
            }
            return true
        }
        .onHover { hovering = $0 }
        .fileImporter(
            isPresented: $showingIconPicker,
            allowedContentTypes: [.png, .jpeg, .icns, .image],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first,
               let img = NSImage(contentsOf: url) {
                _ = projects.saveCustomIcon(img, for: group.project.id)
            }
        }
        .sheet(isPresented: $showingReassociate) {
            ReassociateProjectSheet(
                projectName: group.project.name,
                currentDirs: projects.directories[group.project.id] ?? [],
                onCancel: { showingReassociate = false },
                onConfirm: { newPath, removeOthers, renameToBase in
                    applyReassociate(newPath: newPath,
                                     removeOthers: removeOthers,
                                     renameToBase: renameToBase)
                    showingReassociate = false
                }
            )
        }
    }

    @ViewBuilder
    private var headerRow: some View {
        HStack(spacing: 8) {
            Button(action: { projects.toggleCollapsed(group.project.id) }) {
                Image(systemName: group.project.isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(Theme.dimText)
                    .frame(width: 10)
            }.buttonStyle(.plain)

            ProjectIconBadge(project: group.project, icon: icon, size: 28)

            if isBeingRenamed {
                NativeTextField(
                    placeholder: "name",
                    text: $renameText,
                    onSubmit: onCommitRename,
                    monospaced: false,
                    fontSize: 12
                )
                .frame(height: 22)
                .padding(.horizontal, 4)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(accentColor, lineWidth: 1))
                .onExitCommand(perform: onCancelRename)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(group.project.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Text(headerSubtitle)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                }
                .onTapGesture(count: 2) { onStartRename() }
            }

            Spacer(minLength: 0)

            Text("\(group.sessions.count)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(accentColor)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(accentColor.opacity(0.15))
                .clipShape(Capsule())

            Button(action: {
                if let dir = projects.primaryDirectory(for: group.project.id)?.path {
                    onNewInDir(dir)
                }
            }) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.dimText)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New chat session")
            .disabled(projects.primaryDirectory(for: group.project.id) == nil)
            .opacity(hovering ? 1 : 0.35)

            Menu {
                projectMenuContent
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .opacity(hovering ? 1 : 0.35)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { projects.toggleCollapsed(group.project.id) }
        .contextMenu { projectMenuContent }
    }

    private var headerSubtitle: String {
        let dirs = projects.directories[group.project.id] ?? []
        if dirs.isEmpty { return "no directories" }
        let primary = dirs.first(where: { $0.isPrimary })?.path ?? dirs.first!.path
        let shortened = (primary as NSString).abbreviatingWithTildeInPath
        if dirs.count > 1 { return "\(shortened) +\(dirs.count - 1)" }
        return shortened
    }

    @ViewBuilder
    private var projectMenuContent: some View {
        Button("Rename…") { onStartRename() }
        Button("Change icon…") { showingIconPicker = true }
        Menu("Color") {
            ForEach(["D97757", "6BA3E0", "5FB56B", "E0A84B", "C678DD",
                     "56B6C2", "E26B6B", "9B7EDE", "4FC3B2", "F18CAB"], id: \.self) { hex in
                Button(action: { projects.setColor(hex, for: group.project.id) }) {
                    HStack {
                        Circle().fill(Color(hex: hex)).frame(width: 10, height: 10)
                        Text("#\(hex)")
                    }
                }
            }
        }
        Button("Re-associate to folder…") { showingReassociate = true }
        Divider()
        Menu("Share with Guest Agent") {
            Button("Share entire project…") {
                openShareWindow(initial: .entireProject)
            }
            Button("Share specific folder…") {
                pickFolderThenShare()
            }
            Button("Share specific file…") {
                pickFileThenShare()
            }
        }
        .disabled(projects.primaryDirectory(for: group.project.id) == nil)
        Divider()
        Button("New session in primary directory") {
            if let dir = projects.primaryDirectory(for: group.project.id)?.path {
                onNewInDir(dir)
            }
        }
        Button("Paste & Send to New Chat") {
            if let dir = projects.primaryDirectory(for: group.project.id)?.path {
                onPasteSendNewInDir(dir)
            }
        }
        .disabled(
            projects.primaryDirectory(for: group.project.id) == nil
            || !ClipboardHelper.hasText
        )
        Menu("Directories") {
            Button("Add folder…") { pickAndAddDirectory() }
            if !(projects.directories[group.project.id] ?? []).isEmpty {
                Divider()
                ForEach(projects.directories[group.project.id] ?? []) { d in
                    Menu((d.path as NSString).abbreviatingWithTildeInPath) {
                        Button(d.isPrimary ? "Primary (current)" : "Make primary") {
                            projects.setPrimaryDirectory(d.id, for: group.project.id)
                        }
                        .disabled(d.isPrimary)
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: d.path)
                        }
                        Divider()
                        Button("Remove from project", role: .destructive) {
                            projects.removeDirectory(d.id)
                        }
                    }
                }
            }
        }
        Button("Refresh icon") { projects.refreshAutoIcon(for: group.project.id, overrideCustom: false) }
        Button("Reset to folder icon") { projects.resetIconToAutoDetected(for: group.project.id) }
            .disabled(group.project.iconSource != "custom")
        Divider()
        Button("Delete project (sessions become unassigned)", role: .destructive) {
            projects.deleteProject(group.project.id)
        }
    }

    private func pickAndAddDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            if response == .OK, let url = panel.url {
                projects.addDirectory(url.path, to: group.project.id, isPrimary: false)
            }
        }
    }

    // MARK: - Share with Guest Agent

    private func openShareWindow(initial: ProjectShareBundler.BundleScope.Kind) {
        let dirs = projects.directories[group.project.id] ?? []
        guard !dirs.isEmpty else { return }
        ProjectSharePanelOpener.open(
            project: group.project,
            directories: dirs,
            initialKind: initial
        )
    }

    private func pickFolderThenShare() {
        let dirs = projects.directories[group.project.id] ?? []
        guard let primary = dirs.first(where: { $0.isPrimary }) ?? dirs.first else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: primary.path)
        panel.begin { response in
            if response == .OK, let url = panel.url {
                openShareWindow(initial: .folder(url.path))
            }
        }
    }

    private func pickFileThenShare() {
        let dirs = projects.directories[group.project.id] ?? []
        guard let primary = dirs.first(where: { $0.isPrimary }) ?? dirs.first else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: primary.path)
        panel.begin { response in
            if response == .OK, let url = panel.url {
                openShareWindow(initial: .file(url.path))
            }
        }
    }

    private func applyReassociate(newPath: String, removeOthers: Bool, renameToBase: Bool) {
        let pid = group.project.id
        let dirsBefore = projects.directories[pid] ?? []
        let normalized = ProjectStore.normalize(newPath)
        guard !normalized.isEmpty else { return }

        projects.addDirectory(normalized, to: pid, isPrimary: false)

        guard let newDir = projects.directories[pid]?.first(where: {
            ProjectStore.normalize($0.path) == normalized
        }) else { return }

        projects.setPrimaryDirectory(newDir.id, for: pid)

        if removeOthers {
            for d in dirsBefore where d.id != newDir.id {
                projects.removeDirectory(d.id)
            }
        }

        if renameToBase {
            let base = URL(fileURLWithPath: normalized).lastPathComponent
            if !base.isEmpty && base != "/" && base != group.project.name {
                projects.renameProject(pid, to: base)
            }
        }

        projects.refreshAutoIcon(for: pid, overrideCustom: false)
    }
}

// MARK: - Re-associate sheet

private struct ReassociateProjectSheet: View {
    let projectName: String
    let currentDirs: [ProjectStore.ProjectDirectory]
    let onCancel: () -> Void
    let onConfirm: (_ newPath: String, _ removeOthers: Bool, _ renameToBase: Bool) -> Void

    @State private var newPath: String = ""
    @State private var removeOthers: Bool = false
    @State private var renameToBase: Bool = true

    private var newBasename: String {
        let normalized = ProjectStore.normalize(newPath)
        guard !normalized.isEmpty else { return "" }
        let last = URL(fileURLWithPath: normalized).lastPathComponent
        return last == "/" ? "" : last
    }

    private var shortenedNewPath: String {
        newPath.isEmpty ? "" : (newPath as NSString).abbreviatingWithTildeInPath
    }

    private var otherDirs: [ProjectStore.ProjectDirectory] {
        guard !newPath.isEmpty else { return currentDirs }
        let target = ProjectStore.normalize(newPath)
        return currentDirs.filter { ProjectStore.normalize($0.path) != target }
    }

    private var canRename: Bool {
        !newBasename.isEmpty && newBasename != projectName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Re-associate project")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.text)

            VStack(alignment: .leading, spacing: 4) {
                summaryRow("Project", projectName)
                folderRow
                summaryRow("Becomes primary",
                           newPath.isEmpty
                               ? "—"
                               : "yes — new sessions will open here")
            }

            Divider().overlay(Theme.divider)

            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $renameToBase) {
                    HStack(spacing: 4) {
                        Text("Rename project to")
                            .foregroundColor(Theme.text)
                        Text(newBasename.isEmpty ? "(pick a folder first)" : "\"\(newBasename)\"")
                            .foregroundColor(newBasename.isEmpty ? Theme.dimText : Theme.claudeOrange)
                            .fontWeight(.semibold)
                    }
                    .font(.system(size: 12))
                }
                .toggleStyle(.checkbox)
                .disabled(!canRename)

                Toggle(isOn: $removeOthers) {
                    Text("Remove the project's other directories")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                }
                .toggleStyle(.checkbox)
                .disabled(otherDirs.isEmpty)

                if removeOthers && !otherDirs.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(otherDirs) { d in
                            Text("• \((d.path as NSString).abbreviatingWithTildeInPath)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(.leading, 18)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Re-associate") {
                    onConfirm(newPath, removeOthers, renameToBase && canRename)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newPath.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var folderRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("New folder:")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
                .frame(width: 130, alignment: .leading)
            if newPath.isEmpty {
                Text("(none selected)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            } else {
                Text(shortenedNewPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Button(newPath.isEmpty ? "Choose…" : "Change…") { pickFolder() }
                .controlSize(.small)
        }
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(label):")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
                .frame(width: 130, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(Theme.text)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Pick the new folder to associate with this project"
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            let path = ProjectStore.normalize(url.path)
            newPath = path
            let base = URL(fileURLWithPath: path).lastPathComponent
            renameToBase = !base.isEmpty && base != "/" && base != projectName
        }
    }
}

// MARK: - Icon badge (the star of the live project view)

struct ProjectIconBadge: View {
    let project: ProjectStore.Project
    let icon: NSImage?
    let size: CGFloat

    var body: some View {
        ZStack {
            if let img = icon {
                // Real icon wins — render on a transparent background so the
                // system / app artwork speaks for itself.
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                // No icon detected — fall back to a colored initials tile.
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(hex: project.colorHex),
                                Color(hex: project.colorHex).opacity(0.7)
                            ],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                            .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                    )
                Text(initial)
                    .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(icon == nil ? 0.25 : 0.15), radius: 1.5, y: 1)
    }

    private var initial: String {
        let trimmed = project.name.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return "·" }
        return String(first).uppercased()
    }
}

// MARK: - Shared session row (grouped + flat)

struct SessionListRow: View {
    let row: SessionStore.SessionRow
    let isSelected: Bool
    let isStreaming: Bool
    let projectIcon: NSImage?
    let projectColor: Color?
    let onSelect: () -> Void
    let onPopOut: () -> Void
    let onDelete: () -> Void
    let onMoveTo: (UUID?) -> Void
    let onPasteSend: () -> Void
    @State private var hovering = false
    @Bindable private var projects = ProjectStore.shared
    @Bindable private var composer = ComposerStore.shared

    @ViewBuilder
    private var rowMenu: some View {
        Button("Pop into floating window", action: onPopOut)
        Divider()
        Button("Paste & Send Here", action: onPasteSend)
            .disabled(!ClipboardHelper.hasText)
        Divider()
        Button("Restart Session") { SessionRestart.restart(sessionId: row.id) }
            .disabled(!SessionRestart.hasFirstPrompt(row.id))
            .help("Replay this thread's first prompt + attachments verbatim in a new session with the same agent")
        Divider()
        Menu("Move to project") {
            ForEach(projects.projects.filter { $0.id != row.projectId }) { p in
                Button(action: { onMoveTo(p.id) }) {
                    HStack {
                        Circle().fill(Color(hex: p.colorHex)).frame(width: 8, height: 8)
                        Text(p.name)
                    }
                }
            }
            if row.projectId != nil {
                Divider()
                Button("Unassign") { onMoveTo(nil) }
            }
        }
        Divider()
        Button("Delete session", role: .destructive, action: onDelete)
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(leadingDotColor)
                .frame(width: 6, height: 6)
                .shadow(color: leadingDotGlow, radius: 3)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(row.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if composer.hasDraft(for: row.id) {
                        Image(systemName: "pencil")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Theme.claudeOrange)
                            .help("Unsent draft")
                    }
                    let bgRunning = BackgroundTaskStore.shared.runningCount(for: row.id.uuidString.lowercased())
                    if bgRunning > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "hourglass").font(.system(size: 7, weight: .bold))
                            Text("\(bgRunning)").font(.system(size: 8, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Theme.claudeOrange)
                        .clipShape(Capsule())
                        .help("\(bgRunning) background task\(bgRunning == 1 ? "" : "s") running")
                    }
                }
                HStack(spacing: 4) {
                    // In flat mode (no project context supplied), show the
                    // owning project inline so grouping is still legible.
                    if projectColor == nil,
                       let pid = row.projectId,
                       let p = projects.project(for: pid) {
                        Circle().fill(Color(hex: p.colorHex)).frame(width: 5, height: 5)
                        Text(p.name).font(.system(size: 9)).foregroundColor(Color(hex: p.colorHex))
                        Text("·").font(.system(size: 9)).foregroundColor(Theme.dimText)
                    }
                    Image(systemName: "play.circle")
                        .font(.system(size: 8))
                        .foregroundColor(Theme.dimText)
                        .help("Session started")
                    Text(relativeTime(row.createdAt))
                        .font(.system(size: 9)).foregroundColor(Theme.dimText)
                    Text("·").font(.system(size: 9)).foregroundColor(Theme.dimText.opacity(0.6))
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.system(size: 8))
                        .foregroundColor(Theme.dimText)
                        .help("Last reply")
                    if let r = row.lastReplyAt {
                        Text(relativeTime(r))
                            .font(.system(size: 9)).foregroundColor(Theme.dimText)
                    } else {
                        Text("—")
                            .font(.system(size: 9)).foregroundColor(Theme.dimText.opacity(0.6))
                            .help("No replies yet")
                    }
                }
            }
            Spacer(minLength: 0)
            if let err = row.lastApiError {
                ApiErrorBadge(error: err)
            }
            if hovering {
                Menu {
                    rowMenu
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 11)).foregroundColor(Theme.dimText)
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(
            isSelected
                ? (projectColor ?? Theme.claudeOrange).opacity(0.18)
                : (hovering ? Theme.cardBg : Color.clear)
        )
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(projectColor ?? Theme.claudeOrange).frame(width: 2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .contextMenu { rowMenu }
    }

    private var leadingDotColor: Color {
        if row.lastApiError != nil { return Theme.error }
        return isStreaming ? Theme.claudeOrange : Theme.dimText.opacity(0.35)
    }

    private var leadingDotGlow: Color {
        if row.lastApiError != nil { return Theme.error }
        return isStreaming ? Theme.claudeOrange : .clear
    }
}

// MARK: - API error badge (sidebar)

/// Compact red badge showing the HTTP code for the last API error in a
/// session. Tooltip carries the full type + label so the user can hover to
/// disambiguate (e.g. 529 = Overloaded, 429 = Rate limit).
struct ApiErrorBadge: View {
    let error: SessionStore.ApiErrorInfo

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8, weight: .bold))
            Text(error.httpCode)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 4).padding(.vertical, 1)
        .background(Theme.error)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .help("API error · \(error.label) (\(error.typeKey))")
    }
}

// MARK: - Search hit row (unchanged, pulled out of ContentView)

struct SearchHitRow: View {
    let hit: SessionStore.SearchHit
    let onTap: () -> Void

    /// Renders the FTS5 snippet, replacing the `[[` … `]]` markers with bold,
    /// claude-orange highlighted runs. Falls back to a plain string when no
    /// markers are present (e.g. matched-column couldn't be determined).
    private var highlightedSnippet: AttributedString {
        var out = AttributedString()
        let s = hit.snippet
        var idx = s.startIndex
        while idx < s.endIndex {
            if let openRange = s.range(of: "[[", range: idx..<s.endIndex),
               let closeRange = s.range(of: "]]", range: openRange.upperBound..<s.endIndex) {
                if openRange.lowerBound > idx {
                    out += AttributedString(String(s[idx..<openRange.lowerBound]))
                }
                var match = AttributedString(String(s[openRange.upperBound..<closeRange.lowerBound]))
                match.foregroundColor = Theme.claudeOrange
                match.font = Font2.mono11.weight(.bold)
                out += match
                idx = closeRange.upperBound
            } else {
                out += AttributedString(String(s[idx..<s.endIndex]))
                break
            }
        }
        return out
    }

    private var matchKindLabel: String {
        switch hit.matchedColumn {
        case "tool_name": return "tool name"
        case "tool_input": return "tool args"
        case "text": return hit.kind.rawValue
        default: return hit.kind.rawValue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(hit.sessionTitle)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.claudeOrange)
                    .lineLimit(1)
                Text(matchKindLabel)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                if let tname = hit.toolName {
                    Text("· \(tname)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange.opacity(0.85))
                        .lineLimit(1)
                }
                Spacer()
                Text(relativeTime(hit.timestamp))
                    .font(.system(size: 9)).foregroundColor(Theme.dimText)
            }
            if hit.snippet.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("(no preview)")
                    .font(Font2.mono11)
                    .foregroundColor(Theme.dimText.opacity(0.7))
                    .italic()
            } else {
                Text(highlightedSnippet)
                    .font(Font2.mono11)
                    .foregroundColor(Theme.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(8)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - Clipboard helper (paste & send)

enum ClipboardHelper {
    static var hasText: Bool {
        guard let s = NSPasteboard.general.string(forType: .string) else { return false }
        return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    static func readText() -> String? {
        let s = NSPasteboard.general.string(forType: .string)
        let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : (s ?? trimmed)
    }
}
