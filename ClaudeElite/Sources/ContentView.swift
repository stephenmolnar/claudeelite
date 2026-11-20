import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Nav destinations

enum NavPane: String, CaseIterable, Identifiable {
    case chat, starred, updates, tickets, background, api, mcp, guests, agents, hooks, memory, usage, analytics, plugins, doctor, schedule,
         statusline, keybindings, worktrees, buddy, trophies, vocabulary, contextSources, database, settings, scrub
    var id: String { rawValue }
    var label: String {
        switch self {
        case .chat: return "Chat"
        case .starred: return "Starred"
        case .scrub: return "Scrub"
        case .updates: return "Updates"
        case .tickets: return "Tickets"
        case .background: return "Tasks"
        case .api: return "API"
        case .mcp: return "MCP"
        case .guests: return "Guests"
        case .agents: return "Agents"
        case .hooks: return "Hooks"
        case .memory: return "Memory"
        case .usage: return "Usage"
        case .analytics: return "Sessions"
        case .plugins: return "Plugins"
        case .doctor: return "Doctor"
        case .schedule: return "Schedule"
        case .statusline: return "Status"
        case .keybindings: return "Keys"
        case .worktrees: return "Worktree"
        case .buddy: return "Buddy"
        case .trophies: return "Trophies"
        case .vocabulary: return "Voice"
        case .contextSources: return "Sources"
        case .database: return "Database"
        case .settings: return "Settings"
        }
    }
    var icon: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .starred: return "star.fill"
        case .scrub: return "shield.lefthalf.filled"
        case .updates: return "sparkles"
        case .tickets: return "ticket.fill"
        case .background: return "gauge.with.needle"
        case .api: return "antenna.radiowaves.left.and.right"
        case .mcp: return "server.rack"
        case .guests: return "person.wave.2.fill"
        case .agents: return "person.2.fill"
        case .hooks: return "link"
        case .memory: return "brain"
        case .usage: return "chart.xyaxis.line"
        case .analytics: return "chart.bar.doc.horizontal"
        case .plugins: return "puzzlepiece.extension"
        case .doctor: return "stethoscope"
        case .schedule: return "clock.arrow.circlepath"
        case .statusline: return "dock.rectangle"
        case .keybindings: return "keyboard"
        case .worktrees: return "arrow.triangle.branch"
        case .buddy: return "pawprint.fill"
        case .trophies: return "trophy.fill"
        case .vocabulary: return "waveform.and.mic"
        case .contextSources: return "envelope.badge.person.crop"
        case .database: return "cylinder.split.1x2.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

// MARK: - Main

struct ContentView: View {
    @Bindable var store = SessionStore.shared
    @Bindable var led = LEDModeEngine.shared
    @Bindable var rate = RateLimitStore.shared
    @State private var currentSessionId: UUID?
    @State private var nav: NavPane = .chat
    @State private var searchQuery: String = ""
    @State private var searchHits: [SessionStore.SearchHit] = []
    @State private var showingSearch = false
    @State private var showingPalette = false
    @State private var paletteQuery: String = ""
    @State private var criticalToast: (shortId: String, title: String, kind: String, priority: String)? = nil
    @State private var voiceCommandToast: (message: String, ok: Bool)? = nil
    @State private var showingConfig = false
    @State private var showingAuth = false
    @State private var showingCLILogin = false
    @State private var confirmingCLILogout = false
    @AppStorage("sidebarSessionsCollapsed") private var sessionsCollapsed = false
    @AppStorage("sidebarFilesCollapsed") private var filesCollapsed = false
    @AppStorage("sidebarLeftSplit") private var leftSplit = 0.55
    @AppStorage("sidebarRightCollapsed") private var rightCollapsed = false
    @Bindable var auth = AuthManager.shared

    var body: some View {
        // Content respects safe area (title bar); background fills the whole
        // window including behind the title bar. Fixes the "TopBar sits
        // behind the traffic lights" cutoff.
        VStack(spacing: 0) {
                TopBar(
                    onNewSession: newSession,
                    onPopOut: { if let id = currentSessionId { popOutSession(id) } },
                    onToggleSearch: { showingSearch.toggle() },
                    onTogglePalette: { paletteQuery = ""; showingPalette = true },
                    onToggleConfig: { showingConfig.toggle() },
                    onOpenSettings: { nav = .settings },
                    onOpenAuth: { showingAuth = true }
                )

                HStack(spacing: 0) {
                    // Left: nav rail + session sidebar
                    LeftRail(nav: $nav)
                        .frame(width: 56)

                    Divider().overlay(Theme.divider)

                    if nav != .tickets && nav != .api && nav != .updates && nav != .guests && nav != .database && nav != .vocabulary && nav != .background {
                        StackedSidebarColumn(
                            topCollapsed: $sessionsCollapsed,
                            bottomCollapsed: $filesCollapsed,
                            splitFraction: $leftSplit,
                            width: 260,
                            topTitle: "Sessions",
                            topIcon: "bubble.left.and.bubble.right.fill",
                            bottomTitle: "Project Files",
                            bottomIcon: "folder.fill",
                            top: {
                                SessionSidebar(
                                    currentSessionId: $currentSessionId,
                                    searchQuery: $searchQuery,
                                    searchHits: $searchHits,
                                    onNew: newSession,
                                    onNewInDir: { newSession(in: $0) },
                                    onSelect: { selectSession($0) },
                                    onSelectHit: { hit in openSearchHit(hit) },
                                    onPopOut: { popOutSession($0) },
                                    onPasteSendNewInDir: { pasteSendNew(in: $0) },
                                    onPasteSendInSession: { pasteSend(in: $0) }
                                )
                            },
                            bottom: {
                                FileActivitySidebar(session: activeSession())
                            }
                        )

                        Divider().overlay(Theme.divider)
                    }

                    // Center
                    Group {
                        switch nav {
                        case .chat:
                            ChatArea(
                                session: activeSession(),
                                currentSessionId: $currentSessionId,
                                showingConfig: $showingConfig,
                                onPickCommand: handleLauncherPick,
                                onStartFresh: newSession
                            )
                        case .starred:
                            StarredPane(
                                onOpen: { sid, eventId in
                                    currentSessionId = sid
                                    nav = .chat
                                    _ = eventId
                                }
                            )
                        case .scrub:
                            ScrubPanel()
                        case .updates:
                            UpdatesPanel()
                        case .tickets:
                            TicketsPanel()
                        case .background: BackgroundTasksPane()
                        case .api: APIDashboardPanel()
                        case .mcp: MCPPanel()
                        case .guests: MCPHubPanel()
                        case .agents: AgentsPanel()
                        case .hooks: HooksPanel()
                        case .memory: MemoryPanel()
                        case .usage: UsageDashboard()
                        case .analytics: SessionsAnalyticsPane()
                        case .plugins: PluginsPanel()
                        case .doctor: DoctorPanel()
                        case .schedule: SchedulePanel()
                        case .statusline: StatuslineEditor()
                        case .keybindings: KeybindingsPanel()
                        case .worktrees: WorktreesPanel()
                        case .buddy: BuddyPanel()
                        case .trophies: TrophiesPanel()
                        case .vocabulary: VocabularyPanel()
                        case .contextSources: ContextSourcesPanel()
                        case .database: DatabaseViewerPane()
                        case .settings: SettingsPane()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider().overlay(Theme.divider)

                    // Right: skills sidebar (collapsible via hover chevron)
                    if rightCollapsed {
                        SidebarExpandStrip(side: .right) {
                            withAnimation(.easeInOut(duration: 0.18)) { rightCollapsed = false }
                        }
                    } else {
                        CollapsibleSidebar(side: .right, onCollapse: {
                            withAnimation(.easeInOut(duration: 0.18)) { rightCollapsed = true }
                        }) {
                            SkillsSidebar(onInsertCommand: { cmd in
                                NotificationCenter.default.post(
                                    name: .insertIntoComposer, object: nil,
                                    userInfo: ["text": cmd]
                                )
                            })
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg.ignoresSafeArea())
        .overlay(alignment: .top) {
            if let a = StickerStore.shared.justUnlocked {
                UnlockToast(achievement: a)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, 56)   // clear the top bar
            }
        }
        .overlay(alignment: .top) {
            if let t = criticalToast {
                CriticalTicketToast(
                    shortId: t.shortId, title: t.title,
                    kind: t.kind, priority: t.priority
                )
                .transition(.move(edge: .top).combined(with: .opacity))
                .padding(.top, 56)
            }
        }
        .overlay(alignment: .top) {
            if let t = voiceCommandToast {
                VoiceCommandToast(message: t.message, ok: t.ok)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, 56)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: StickerStore.shared.justUnlocked)
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: criticalToast?.shortId)
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: voiceCommandToast?.message)
        .onReceive(NotificationCenter.default.publisher(for: .ticketCriticalEvent)) { note in
            let info = note.userInfo ?? [:]
            criticalToast = (
                shortId: (info["shortId"] as? String) ?? "",
                title: (info["title"] as? String) ?? "",
                kind: (info["kind"] as? String) ?? "",
                priority: (info["priority"] as? String) ?? ""
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { criticalToast = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .voiceCommandExecuted)) { note in
            let info = note.userInfo ?? [:]
            voiceCommandToast = (
                message: (info["message"] as? String) ?? "",
                ok: (info["ok"] as? Bool) ?? false
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { voiceCommandToast = nil }
        }
        .sheet(isPresented: $showingSearch) {
            SearchSheet(isPresented: $showingSearch, onOpenHit: { hit in
                showingSearch = false
                openSearchHit(hit)
            })
        }
        .sheet(isPresented: $showingPalette) {
            CommandPalette(isPresented: $showingPalette, query: $paletteQuery,
                           onPick: handlePaletteItem)
        }
        .sheet(isPresented: $showingAuth) {
            AuthFlow(isPresented: $showingAuth)
        }
        .sheet(isPresented: $showingCLILogin) {
            CLILoginSheet(isPresented: $showingCLILogin)
        }
        .confirmationDialog("Sign out of Claude Code?", isPresented: $confirmingCLILogout) {
            Button("Sign out", role: .destructive) {
                Task { _ = await CLILoginController.shared.logout() }
            }
        } message: {
            Text("Runs `claude auth logout`. This also signs out the `claude` command in your terminal.")
        }
        .onAppear {
            led.start()
            // One-time backfill so every legacy session (pre-project-grouping)
            // gets an implicit project for its cwd. Safe to run every launch.
            store.backfillProjectAssignments()
            store.backfillTicketSessionTitles()
            store.backfillUninformativeTitles()
            // Re-run icon detection once per version bump — catches projects
            // whose icons were resolved by an older, less accurate pipeline.
            ProjectStore.shared.migrateIconsIfNeeded()
            if currentSessionId == nil, let first = store.sessions.first {
                selectSession(first.id)
            }
            // First-run: if we have no credentials in Keychain at all, show auth.
            if !auth.isAuthenticated && auth.source == .none {
                // Wait for refresh() to actually finish — `claude auth status`
                // routinely takes over a second on a cold launch, and a fixed
                // timer flashed the sign-in sheet at already-logged-in users.
                Task {
                    while !auth.didInitialRefresh {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    if !auth.isAuthenticated { showingAuth = true }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .startSessionIfEmpty)) { _ in
            if currentSessionId == nil { newSession() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateTo)) { note in
            if let raw = note.userInfo?["pane"] as? String,
               let p = NavPane(rawValue: raw) { nav = p }
        }
        // A background-task chip in a thread deep-links to the full-size view
        // of that task. The pane itself listens for the same notification to
        // set its selection.
        .onReceive(NotificationCenter.default.publisher(for: .openBackgroundTask)) { _ in
            nav = .background
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectSession)) { note in
            if let sid = note.userInfo?["sessionId"] as? UUID {
                let switching = (currentSessionId != sid)
                selectSession(sid)
                if let eid = note.userInfo?["eventId"] as? UUID {
                    let delay: TimeInterval = switching ? 0.25 : 0.05
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        NotificationCenter.default.post(name: .scrollToEvent, object: nil,
                                                        userInfo: ["eventId": eid, "highlight": true])
                    }
                }
            }
        }
        .onChange(of: currentSessionId) { _, newVal in
            // Leaving a thread while it's dictating should stop listening, same as
            // hitting Done — commit whatever was captured into that thread's draft.
            if NativeDictation.shared.isRecording,
               NativeDictation.shared.activeSession != newVal {
                NativeDictation.shared.stop(commit: true)
            }
            // Mirror the on-screen thread to the companion (iPhone) in real time.
            guard let sid = newVal else { return }
            FocusStore.shared.set(sessionId: sid, pane: nav.rawValue,
                                  projectId: projectId(for: sid), source: "mac")
        }
        .onReceive(NotificationCenter.default.publisher(for: .claudeAppAction)) { note in
            guard let action = note.userInfo?["action"] as? String else { return }
            switch action {
            case "newSession":   newSession()
            case "toggleConfig": showingConfig.toggle()
            case "search":       showingSearch = true
            case "popOut":       if let id = currentSessionId { popOutSession(id) }
            case "cliLogin":     showingCLILogin = true
            case "cliLogout":    confirmingCLILogout = true
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .createQuickReplyTemplate)) { note in
            guard let msg = note.userInfo?["messageText"] as? String else { return }
            startQuickReplyTemplateSession(for: msg)
        }
        .onReceive(NotificationCenter.default.publisher(for: .tryModelInNewSession)) { note in
            guard let modelId = note.userInfo?["modelId"] as? String else { return }
            let s = ClaudeSession(workingDir: NSHomeDirectory())
            s.config.model = modelId
            s.config.guestModelKey = ""
            store.liveSessions[s.id] = s
            store.ensureSession(s)
            store.loadSessions()
            currentSessionId = s.id
            nav = .chat
            AchievementTracker.shared.noteNewSession()
        }
    }

    // MARK: - Session handling

    private func activeSession() -> ClaudeSession? {
        guard let id = currentSessionId else { return nil }
        if let live = store.liveSessions[id] { return live }
        let row = store.sessions.first(where: { $0.id == id })
        let s = ClaudeSession(id: id,
                              title: row?.title ?? "Session",
                              workingDir: row?.workingDir ?? NSHomeDirectory())
        if let persisted = store.loadConfig(for: id) {
            s.config = persisted
        }
        s.events = store.loadEvents(for: id)
        s.recomputeRunFlags()
        s.totalCostUsd = row?.totalCost ?? 0
        s.primeStreamUuidsFromEvents()
        store.liveSessions[id] = s
        // If claude is still streaming for this session from a previous
        // ClaudeElite launch, pick the chat back up where it left off.
        s.reattachIfRunning()
        return s
    }

    private func newSession() {
        newSession(in: NSHomeDirectory())
    }

    private func newSession(in dir: String) {
        let s = ClaudeSession(workingDir: dir)
        store.liveSessions[s.id] = s
        store.ensureSession(s)
        store.loadSessions()
        currentSessionId = s.id
        nav = .chat
        AchievementTracker.shared.noteNewSession()
    }

    private func pasteSendNew(in dir: String) {
        guard let text = ClipboardHelper.readText() else {
            NSSound.beep()
            return
        }
        let s = ClaudeSession(workingDir: dir)
        store.liveSessions[s.id] = s
        store.ensureSession(s)
        store.loadSessions()
        currentSessionId = s.id
        nav = .chat
        AchievementTracker.shared.noteNewSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            s.send(text)
        }
    }

    private func pasteSend(in sessionId: UUID) {
        guard let text = ClipboardHelper.readText() else {
            NSSound.beep()
            return
        }
        let prev = currentSessionId
        currentSessionId = sessionId
        nav = .chat
        guard let s = activeSession() else {
            currentSessionId = prev
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            s.send(text)
        }
    }

    /// Spawn a session in the ClaudeElite source repo and prefill the
    /// composer with a prompt that teaches QuickReplies.swift how to handle
    /// messages shaped like the captured one. Composer is prefilled (not
    /// auto-sent) so the user can tweak before firing.
    private func startQuickReplyTemplateSession(for messageText: String) {
        let repo = "\(NSHomeDirectory())/Documents/ClaudeElite"
        let dir = FileManager.default.fileExists(atPath: repo) ? repo : NSHomeDirectory()
        newSession(in: dir)
        let prompt = templatePrompt(for: messageText)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NotificationCenter.default.post(
                name: .insertIntoComposer, object: nil,
                userInfo: ["text": prompt])
        }
    }

    private func templatePrompt(for messageText: String) -> String {
        return """
        Teach the ClaudeElite quick-reply system to recognize assistant messages \
        shaped like the one below and surface tappable reply chips for them.

        --- captured assistant message ---
        \(messageText)
        --- end ---

        Please:
        1. Read Sources/QuickReplies.swift to see how the `patterns: [Pattern]` \
        array drives `extractReplies(from:)`.
        2. Identify the structural feature of the captured message (e.g. \
        "asks user to confirm an action", "offers an optional follow-up", \
        "presents a numbered list to pick from", "ends with a yes/no \
        question"). Don't overfit to the literal words.
        3. Add a new `Pattern` entry whose regex robustly matches that shape, \
        and whose `build` closure returns 2–3 contextual `QuickReply` chips \
        (`label` <= 30 chars, `text` is what gets sent if tapped).
        4. Place the new pattern in the right slot — specific patterns must \
        come before generic catch-alls like the bare `\\?\\s*$` rule.
        5. Skim the rest of `patterns` to make sure your addition doesn't \
        regress an existing match. Adjust if it does.
        6. Build & deploy with the /deploy skill, then verify the captured \
        message above now produces chips by tracing through `extractReplies`.
        """
    }

    private func selectSession(_ id: UUID) { currentSessionId = id; nav = .chat }

    /// The project a session belongs to, for cross-device focus mirroring.
    private func projectId(for id: UUID) -> UUID? {
        store.sessions.first(where: { $0.id == id })?.projectId
    }

    /// Search-result navigation: switch to the hit's session, jump into the
    /// chat pane, then post a `.scrollToEvent` notification so ChatView
    /// scrolls to the matched event and triggers the highlight flash.
    private func openSearchHit(_ hit: SessionStore.SearchHit) {
        let switching = (currentSessionId != hit.sessionId)
        selectSession(hit.sessionId)
        // Newly-loaded sessions need an extra beat for events to layout
        // before ScrollViewReader can target the id.
        let delay: TimeInterval = switching ? 0.25 : 0.05
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NotificationCenter.default.post(
                name: .scrollToEvent,
                object: nil,
                userInfo: ["eventId": hit.id, "highlight": true]
            )
        }
    }

    private func popOutSession(_ id: UUID) {
        if let s = activeSession() ?? store.liveSessions[id] {
            ClaudeWindowManager.shared.openTerminal(for: s)
            StickerStore.shared.unlock("floating_5")
        }
    }

    /// Empty-state launcher pick: if the command is self-contained (opens URL,
    /// navigates a pane, clears, etc.) run it straight through the runner.
    /// Otherwise spin up a session and route it into the composer.
    private func handleLauncherPick(_ cmd: SlashCommand) {
        switch cmd.behavior {
        case .openURL, .navigate, .action:
            _ = SlashRunner.run(cmd, fullInput: cmd.name, session: nil)
        case .passthrough:
            // These need a session — create one and send the command through.
            if currentSessionId == nil { newSession() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if let s = activeSession() {
                    s.send(cmd.name)
                    SessionStore.shared.ensureSession(s)
                }
            }
        case .insert(let prefill):
            if currentSessionId == nil { newSession() }
            NotificationCenter.default.post(
                name: .insertIntoComposer, object: nil,
                userInfo: ["text": prefill])
        }
    }

    // MARK: - Palette actions

    private func handlePaletteItem(_ item: CommandItem) {
        // Slash commands + skills + agents: insert into composer
        if item.payload.hasPrefix("/") || item.payload.hasPrefix("agent:") {
            let text = item.payload.hasPrefix("agent:")
                ? "@" + String(item.payload.dropFirst("agent:".count)) + " "
                : item.payload + " "
            NotificationCenter.default.post(name: .insertIntoComposer, object: nil,
                                            userInfo: ["text": text])
            return
        }
        // Models
        if item.payload.hasPrefix("model:") {
            if let s = activeSession() {
                s.config.model = String(item.payload.dropFirst("model:".count))
            }
            return
        }
        // Nav
        if item.payload.hasPrefix("nav:") {
            let target = String(item.payload.dropFirst("nav:".count))
            if let p = NavPane(rawValue: target) { nav = p }
            return
        }
        // Opens
        if item.payload.hasPrefix("open:settings") {
            NSWorkspace.shared.open(URL(fileURLWithPath:
                DemoMode.claudeHome("settings.json")))
            return
        }
        if item.payload.hasPrefix("open:keybindings") {
            NSWorkspace.shared.open(URL(fileURLWithPath:
                DemoMode.claudeHome("keybindings.json")))
            return
        }
        if item.payload.hasPrefix("open:memory:") {
            let path = String(item.payload.dropFirst("open:memory:".count))
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return
        }
        // Actions
        switch item.payload {
        case "action:new": newSession()
        case "action:search": showingSearch = true
        case "action:popout": if let id = currentSessionId { popOutSession(id) }
        case "action:closeAllPanels": ClaudeWindowManager.shared.closeAll()
        case "action:hatch": BuddyStore.shared.hatch(); nav = .buddy
        case "cli:auth login": showingCLILogin = true
        default: break
        }
        // CLI helpers — just run in background and show result as a toast (skipped for now)
    }
}

// MARK: - Left rail

struct LeftRail: View {
    @Binding var nav: NavPane
    @Bindable var led = LEDModeEngine.shared
    @Bindable var changelog = ChangelogStore.shared
    @State private var bgTasks = BackgroundTaskStore.shared
    var body: some View {
        VStack(spacing: 0) {
            // Nav icons scroll if they don't all fit vertically (smaller
            // windows). Buddy stays pinned to the bottom.
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(NavPane.allCases) { pane in
                        Button {
                            nav = pane
                            AchievementTracker.shared.notePaneVisit(pane.rawValue)
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: pane.icon)
                                    .font(.system(size: 16))
                                    .foregroundColor(nav == pane ? Theme.claudeOrange : Theme.dimText)
                                    .overlay(alignment: .topTrailing) {
                                        if pane == .updates && changelog.unreadCount > 0 {
                                            Text(changelog.unreadCount > 9 ? "9+" : "\(changelog.unreadCount)")
                                                .font(.system(size: 8, weight: .bold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(Color.red))
                                                .offset(x: 10, y: -7)
                                        }
                                        // Live background work, red once anything
                                        // is past its deadline — the number that
                                        // should never sit non-zero unattended.
                                        if pane == .background, !bgTasks.liveTasks.isEmpty {
                                            let overdue = !bgTasks.overdueTasks.isEmpty
                                            Text("\(bgTasks.liveTasks.count > 9 ? "9+" : "\(bgTasks.liveTasks.count)")")
                                                .font(.system(size: 8, weight: .bold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(overdue ? Color.red : Theme.claudeOrange))
                                                .offset(x: 10, y: -7)
                                        }
                                    }
                                Text(pane.label)
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundColor(nav == pane ? Theme.claudeOrange : Theme.dimText)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(nav == pane ? Theme.claudeOrange.opacity(0.12) : Color.clear)
                            .overlay(alignment: .leading) {
                                if nav == pane {
                                    Rectangle().fill(Theme.claudeOrange).frame(width: 2)
                                }
                            }
                        }.buttonStyle(.plain)
                        .help(pane.label)
                    }
                }
                .padding(.vertical, 4)
            }
            BuddyMiniButton()
                .padding(.bottom, 6)
        }
        .background(Theme.panelBg)
    }
}

struct BuddyMiniButton: View {
    @Bindable var store = BuddyStore.shared
    var body: some View {
        Button {
            StickerStore.shared.unlock("buddy_pet")
        } label: {
            BuddyView(bones: store.active.bones, size: 6, animate: true)
                .padding(.vertical, 4)
        }.buttonStyle(.plain)
        .help("\(store.active.name) — pet your buddy")
    }
}

// MARK: - Top bar

struct TopBar: View {
    let onNewSession: () -> Void
    let onPopOut: () -> Void
    let onToggleSearch: () -> Void
    let onTogglePalette: () -> Void
    let onToggleConfig: () -> Void
    let onOpenSettings: () -> Void
    let onOpenAuth: () -> Void
    @Bindable var led = LEDModeEngine.shared
    @Bindable var rate = RateLimitStore.shared
    @Bindable var auth = AuthManager.shared

    var body: some View {
        HStack(spacing: 10) {
            ClaudeLogo(tint: led.modulatedAccent(), size: 22)
                .shadow(color: led.modulatedAccent().opacity(0.6),
                        radius: 4 + 8 * led.energy)

            Mascot(size: 22, animated: false)
                .help("Clawd — tap the Buddy tab to customize your companion")

            Text("Claude Elite")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Text("·").foregroundColor(Theme.dimText)
            Text("\(ClaudeWindowManager.shared.openCount) floating")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(Theme.dimText)

            Spacer()

            // Unmistakable marker so a demo screenshot is never mistaken for
            // real data — and so you notice you're still in demo mode.
            if DemoMode.isActive {
                HStack(spacing: 4) {
                    Image(systemName: "theatermasks.fill").font(.system(size: 9))
                    Text("DEMO MODE").font(.system(size: 9, weight: .bold, design: .monospaced))
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .foregroundColor(Color(hex: "8B7BD8"))
                .background(Color(hex: "8B7BD8").opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .help("Showing fictional demo data. Your real data is untouched in the ClaudeElite folder.")
            }

            // Rate limit badge
            if rate.utilization > 0 {
                HStack(spacing: 4) {
                    Circle().fill(rateColor).frame(width: 8, height: 8)
                    Text("\(Int(rate.utilization * 100))%")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(rateColor)
                    if let reset = rate.humanResetIn {
                        Text("· \(reset)").font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(rateColor.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .help(rate.status)
            }

            // Command palette
            Button(action: onTogglePalette) {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.system(size: 10))
                    Text("Commands").font(.system(size: 11, weight: .medium))
                    Text("⌘K").font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).keyboardShortcut("k", modifiers: .command)

            Button(action: onToggleSearch) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11))
                    Text("⌘F").font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).keyboardShortcut("f", modifiers: .command)

            Button(action: onToggleConfig) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12)).foregroundColor(Theme.text)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(Theme.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).keyboardShortcut(",", modifiers: .command).help("Session configuration")

            // LED mode
            Menu {
                ForEach(LEDModeEngine.Mode.allCases) { m in
                    Button(m.rawValue) {
                        led.mode = m
                        if m == .rgb { StickerStore.shared.unlock("led_rgb") }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Circle().fill(led.modulatedAccent())
                        .frame(width: 10, height: 10)
                        .shadow(color: led.modulatedAccent().opacity(0.8),
                                radius: 3 + 6 * led.energy)
                    Text(led.mode.rawValue)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Theme.text)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton).fixedSize()

            Button(action: onPopOut) {
                Image(systemName: "rectangle.on.rectangle.angled")
                    .font(.system(size: 12)).foregroundColor(Theme.text)
            }.buttonStyle(.plain).help("Pop current session into a floating terminal")
                .keyboardShortcut("w", modifiers: [.command, .shift])

            Button(action: onNewSession) {
                HStack(spacing: 4) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                    Text("New").font(.system(size: 11, weight: .bold))
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(
                    LinearGradient(colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                                   startPoint: .top, endPoint: .bottom))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).keyboardShortcut("n", modifiers: .command)

            // Profile chip — opens settings, with sign-in dot when missing
            Menu {
                Button("Settings") { onOpenSettings() }
                Button(auth.isAuthenticated ? "Switch account…" : "Sign in…") { onOpenAuth() }
                Divider()
                if auth.isAuthenticated {
                    Button("Sign out", role: .destructive) { auth.signOut() }
                }
            } label: {
                HStack(spacing: 6) {
                    AvatarView(initials: auth.avatarInitials, size: 22)
                    if !auth.isAuthenticated {
                        Circle().fill(Theme.warning).frame(width: 7, height: 7)
                            .help("Not signed in")
                    }
                }
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help(auth.isAuthenticated
                  ? "\(auth.preferredName.isEmpty ? auth.displayName : auth.preferredName) · \(auth.plan.label)"
                  : "Not signed in")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panelBg.opacity(0.98))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    private var rateColor: Color {
        if rate.utilization > 0.9 { return Theme.error }
        if rate.utilization > 0.75 { return Theme.warning }
        return Theme.success
    }
}

// MARK: - Session sidebar lives in ProjectSidebar.swift (grouped, project-aware).

#if false
// Legacy flat sidebar (pre-project-grouping). Disabled — kept here temporarily
// so the old implementation can be resurrected via a single flag flip if the
// grouped version ever needs to be rolled back.
struct _LegacySessionSidebar: View {
    @Bindable var store = SessionStore.shared
    @Binding var currentSessionId: UUID?
    @Binding var searchQuery: String
    @Binding var searchHits: [SessionStore.SearchHit]
    let onNew: () -> Void
    let onNewInDir: (String) -> Void
    let onSelect: (UUID) -> Void
    let onPopOut: (UUID) -> Void
    @State private var isDropTargeted = false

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
            DispatchQueue.main.async {
                onNewInDir(url.path)
            }
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search all sessions",
                                text: $searchQuery, monospaced: true)
                    .frame(height: 22)
                    .onChange(of: searchQuery) { _, q in
                        searchHits = store.search(q)
                    }
                if !searchQuery.isEmpty {
                    Button(action: { searchQuery = ""; searchHits = [] }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(Theme.dimText).font(.system(size: 11))
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            .padding(8)

            ScrollView {
                if searchQuery.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(store.sessions) { row in
                            SessionListRow(
                                row: row,
                                isSelected: currentSessionId == row.id,
                                isStreaming: store.liveSessions[row.id]?.isStreaming ?? false
                            ) { onSelect(row.id) } onPopOut: {
                                onSelect(row.id); onPopOut(row.id)
                            } onDelete: {
                                store.deleteSession(row.id)
                                if currentSessionId == row.id { currentSessionId = nil }
                            }
                        }
                        if store.sessions.isEmpty {
                            Text("No sessions yet. ⌘N to start.")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dimText).padding()
                        }
                    }.padding(6)
                } else {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        Text("\(searchHits.count) hits")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                            .padding(.horizontal, 8).padding(.top, 4)
                        ForEach(searchHits) { hit in
                            SearchHitRow(hit: hit) {
                                onSelect(hit.sessionId)
                            }
                        }
                    }.padding(6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .background(
                isDropTargeted
                    ? Theme.claudeOrange.opacity(0.10)
                    : Color.clear
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Theme.claudeOrange, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    .padding(4)
                    .opacity(isDropTargeted ? 1 : 0)
            )
            .overlay(alignment: .center) {
                if isDropTargeted {
                    Text("Drop to open new session here")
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
        .frame(width: 240)
        .background(Theme.panelBg)
    }
}

#endif // legacy sidebar gate

// SessionListRow + SearchHitRow now live in ProjectSidebar.swift so the
// grouped and flat variants can share identical rendering.

// MARK: - Chat area

struct ChatArea: View {
    let session: ClaudeSession?
    @Binding var currentSessionId: UUID?
    @Binding var showingConfig: Bool
    let onPickCommand: (SlashCommand) -> Void
    let onStartFresh: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let s = session {
                SessionHeader(session: s, showingConfig: $showingConfig)
                if showingConfig {
                    ConfigurationPanel(session: s, isOpen: $showingConfig)
                }
                Divider().overlay(Theme.divider)
                ChatView(session: s)
            } else {
                EmptyChatPlaceholder(
                    onPickCommand: onPickCommand,
                    onStartFresh: onStartFresh
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.terminalBg)
    }
}

struct SessionHeader: View {
    @Bindable var session: ClaudeSession
    @Binding var showingConfig: Bool
    @State private var editingTitle = false
    @Bindable private var projects = ProjectStore.shared
    @Bindable private var sessionStore = SessionStore.shared

    private var activeProject: ProjectStore.Project? {
        if let pid = sessionStore.sessions.first(where: { $0.id == session.id })?.projectId,
           let p = projects.project(for: pid) {
            return p
        }
        return projects.projectForCwd(session.workingDir)
    }

    var body: some View {
        HStack(spacing: 10) {
            if let proj = activeProject {
                ProjectIconBadge(project: proj,
                                 icon: projects.iconImage(for: proj),
                                 size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text(proj.name)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Color(hex: proj.colorHex))
                        .lineLimit(1)
                    titleView
                }
            } else {
                titleView
            }
            Spacer()

            // Tickets pill for the active project.
            ProjectBugPill(session: session)

            // Context util mini gauge
            if session.contextUtilization > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.bottom.50percent").font(.system(size: 10))
                    Text("\(Int(session.contextUtilization * 100))%").font(Font2.mono11)
                }
                .foregroundColor(Theme.dimText)
                .help("Rate limit utilization")
            }

            // Compact tokens summary
            if session.totalInputTokens + session.totalOutputTokens > 0 {
                Text("↑\(formatK(session.totalInputTokens)) ↓\(formatK(session.totalOutputTokens))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }

            // Background tasks running in this thread (badge → click for details).
            BackgroundTasksBadge(sessionId: session.id.uuidString.lowercased())

            // Quick model picker — Claude families + guest agents. Picking a
            // Claude model clears the guest override; picking a guest sets it.
            Menu {
                ForEach(ClaudeModel.Family.allCases, id: \.rawValue) { family in
                    Section(family.rawValue.capitalized) {
                        ForEach(ClaudeModel.all.filter { $0.family == family }) { m in
                            Button(m.displayName) {
                                session.config.model = m.id
                                session.config.guestModelKey = ""
                                SessionStore.shared.ensureSession(session)
                                if m.is1M { StickerStore.shared.unlock("opus_1m") }
                            }
                        }
                    }
                }
                Section("Guest agents") {
                    ForEach(GuestModelCatalog.all) { g in
                        Button {
                            session.config.guestModelKey = GuestModelCatalog.key(for: g)
                            SessionStore.shared.ensureSession(session)
                        } label: {
                            if let icon = BrandIcon.nsImage(providerId: g.providerId, modelId: g.id) {
                                Label { Text(g.displayName) } icon: { Image(nsImage: icon) }
                            } else {
                                Text(g.displayName)
                            }
                        }
                    }
                }
            } label: {
                Group {
                    if !session.config.guestModelKey.isEmpty,
                       let g = GuestModelCatalog.model(forKey: session.config.guestModelKey) {
                        HStack(spacing: 4) {
                            // AppKit flattens Menu labels, so a SwiftUI Shape is
                            // dropped here — use the rasterised mark like the rows.
                            if let icon = BrandIcon.nsImage(providerId: g.providerId,
                                                            modelId: g.id, size: 11) {
                                Image(nsImage: icon)
                            }
                            Text(g.displayName).foregroundColor(g.accent)
                        }
                    } else {
                        let m = ClaudeModel.all.first(where: { $0.id == session.config.model })
                        Text(m?.displayName ?? session.config.model)
                            .foregroundColor(m?.color ?? Theme.dimText)
                    }
                }
                .font(.system(size: 10, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Theme.cardBg).clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .menuStyle(.borderlessButton).fixedSize()

            // Permission mode indicator
            let pm = PermissionMode(rawValue: session.config.permissionMode) ?? .acceptEdits
            HStack(spacing: 3) {
                Image(systemName: pm.icon).font(.system(size: 9))
                Text(pm.rawValue).font(.system(size: 9, design: .monospaced))
            }
            .foregroundColor(pm.color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(pm.color.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(pm.label)

            Text(session.workingDir)
                .font(Font2.mono11)
                .foregroundColor(Theme.dimText)
                .lineLimit(1).truncationMode(.head)
                .frame(maxWidth: 240)
            Button(action: {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true; panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    session.workingDir = url.path
                }
            }) {
                Image(systemName: "folder").font(.system(size: 11)).foregroundColor(Theme.dimText)
            }.buttonStyle(.plain)

            if session.totalCostUsd > 0 {
                Text(String(format: "$%.4f", session.totalCostUsd))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }

            // iMessage-style "Select" toggle for multi-select + ticket attach.
            let selection = MessageSelectionStore.shared
            let isSelecting = selection.isSelectionMode(in: session.id)
            Button(action: {
                if isSelecting {
                    selection.exitMode(in: session.id)
                } else {
                    selection.enterMode(in: session.id)
                }
            }) {
                Image(systemName: isSelecting ? "checkmark.circle.fill" : "checkmark.circle")
                    .font(.system(size: 12))
                    .foregroundColor(isSelecting ? Theme.claudeOrange : Theme.text)
            }
            .buttonStyle(.plain)
            .help(isSelecting ? "Exit selection mode" : "Select messages")

            Button(action: { showingConfig.toggle() }) {
                Image(systemName: showingConfig ? "chevron.up.circle.fill" : "slider.horizontal.3")
                    .font(.system(size: 12)).foregroundColor(showingConfig ? Theme.claudeOrange : Theme.text)
            }.buttonStyle(.plain).help("Toggle full configuration")

            Button(action: {
                ClaudeWindowManager.shared.openTerminal(for: session)
            }) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 12)).foregroundColor(Theme.text)
            }.buttonStyle(.plain).help("Pop out to floating window")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panelBg)
    }

    private func formatK(_ n: Int) -> String {
        if n > 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n > 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    @ViewBuilder
    private var titleView: some View {
        if editingTitle {
            NativeTextField(placeholder: "title", text: $session.title,
                            onSubmit: { editingTitle = false; SessionStore.shared.ensureSession(session) },
                            monospaced: false, fontSize: 13)
                .frame(maxWidth: 400, maxHeight: 22)
        } else {
            Text(session.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.text)
                .lineLimit(1)
                .onTapGesture(count: 2) { editingTitle = true }
        }
    }
}

struct EmptyChatPlaceholder: View {
    @State private var launcherQuery: String = ""
    let onPickCommand: (SlashCommand) -> Void
    let onStartFresh: () -> Void

    var body: some View {
        TerminalLauncher(
            query: $launcherQuery,
            onPick: onPickCommand,
            onStartFresh: onStartFresh
        )
    }
}

// MARK: - Search sheet (⌘F)

struct SearchSheet: View {
    @Binding var isPresented: Bool
    @State private var query: String = ""
    @State private var hits: [SessionStore.SearchHit] = []
    @State private var scope: SessionStore.SearchScope = .all
    let onOpenHit: (SessionStore.SearchHit) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass")
                NativeTextField(placeholder: "Search every message, tool call, and result…",
                                text: $query, monospaced: true, fontSize: 14)
                .onChange(of: query) { _, q in
                    hits = SessionStore.shared.search(q, scope: scope)
                }
                Button("Close") { isPresented = false }
                    .keyboardShortcut(.escape, modifiers: [])
            }.padding()
            HStack(spacing: 6) {
                Text("Scope")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                Picker("", selection: $scope) {
                    ForEach(SessionStore.SearchScope.allCases) { s in
                        Text(s.label).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: scope) { _, s in
                    hits = SessionStore.shared.search(query, scope: s)
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(hits) { h in
                        SearchHitRow(hit: h) { onOpenHit(h) }
                    }
                    if !query.isEmpty && hits.isEmpty {
                        Text("no hits").foregroundColor(Theme.dimText).padding()
                    }
                }.padding(8)
            }
        }
        .frame(width: 720, height: 560)
        .background(Theme.bg)
    }
}

// MARK: - Terminal panel (floating widget)

struct TerminalPanelView: View {
    @Bindable var session: ClaudeSession
    let onClose: () -> Void
    @Bindable var led = LEDModeEngine.shared
    @State private var hovering = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Theme.terminalBg)

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Circle().fill(Color(hex: "FF5F57")).frame(width: 11, height: 11)
                        .onTapGesture(perform: onClose)
                    Circle().fill(Color(hex: "FEBC2E")).frame(width: 11, height: 11)
                    Circle().fill(Color(hex: "28C840")).frame(width: 11, height: 11)
                    Spacer(minLength: 8)
                    ClaudeLogo(tint: led.modulatedAccent(), size: 11)
                    Text(session.title)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.text).lineLimit(1)
                    Spacer()
                    if session.isStreaming {
                        Circle().fill(Theme.claudeOrange)
                            .frame(width: 6, height: 6)
                            .shadow(color: Theme.claudeOrange, radius: 4)
                    }
                    Text(session.config.model)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Theme.panelBg)

                ChatView(session: session)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(led.modulatedAccent().opacity(0.6 + 0.4 * led.energy),
                        lineWidth: 1.5)
        )
        .shadow(color: led.modulatedAccent().opacity(0.3 + 0.4 * led.energy),
                radius: 8 + 20 * led.energy)
        .onHover { hovering = $0 }
    }
}

// MARK: - Helpers

func relativeTime(_ date: Date) -> String {
    let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated
    return f.localizedString(for: date, relativeTo: Date())
}

extension Notification.Name {
    static let insertIntoComposer = Notification.Name("insertIntoComposer")
    static let startSessionIfEmpty = Notification.Name("startSessionIfEmpty")
    static let createQuickReplyTemplate = Notification.Name("ClaudeElite.createQuickReplyTemplate")
    static let tryModelInNewSession = Notification.Name("ClaudeElite.tryModelInNewSession")
}
