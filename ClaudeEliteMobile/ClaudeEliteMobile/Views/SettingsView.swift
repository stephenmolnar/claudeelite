import SwiftUI

struct SettingsView: View {
    @Environment(MacLink.self) private var link
    @State private var showRepairConfirm = false
    @State private var defaults: SessionDefaults?
    @State private var loadingDefaults = false
    @State private var defaultsError: String?
    @State private var modelCatalog: ModelsResponse?
    @State private var cacheStats: (threads: Int, bytes: Int64)?

    @AppStorage(NotificationSoundPrefs.enabledKey) private var soundEnabled = false
    @AppStorage(NotificationSoundPrefs.nameKey) private var soundName = SoundChoice.defaultChoice.wire

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                List {
                    connectionSection
                    deviceSyncSection
                    offlineCacheSection
                    notificationsSection
                    agentDefaultsSection
                    discoverySection
                    pairingSection
                    aboutSection
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Settings")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .onAppear { link.browser.start() }
        .task(id: link.status) {
            if link.status == .connected { await loadDefaults() }
        }
    }

    // MARK: Offline conversation cache

    private var offlineCacheSection: some View {
        Section {
            HStack {
                Label("Saved conversations", systemImage: "internaldrive")
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                if let c = cacheStats {
                    Text("\(c.threads) · \(ByteCountFormatter.string(fromByteCount: c.bytes, countStyle: .file))")
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            if let p = link.cacheSync {
                HStack(spacing: 8) {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).tint(Theme.accent)
                    Text("\(p.done)/\(p.total)").font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                }
            } else {
                Button("Sync now") { link.syncConversationCache() }
                    .foregroundStyle(Theme.accent)
                    .disabled(link.status != .connected)
            }
        } header: { header("Offline") } footer: {
            Text("Every transcript is kept on this iPhone so History stays readable when your Mac is unreachable. Syncs automatically whenever you're back on your home Wi-Fi.")
                .font(.caption2).foregroundStyle(Theme.textMuted)
        }
        .listRowBackground(Theme.surface)
        .task(id: link.cacheSync?.done) { cacheStats = await ConversationCache.shared.stats() }
    }

    // MARK: New-session defaults (permission mode + tool allowlist)

    private var agentDefaultsSection: some View {
        Section {
            if let d = defaults {
                HStack {
                    Label("Default model", systemImage: "cpu")
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Menu {
                        ForEach(modelCatalog?.families ?? [], id: \.self) { fam in
                            let members = (modelCatalog?.models ?? []).filter { $0.family == fam }
                            if !members.isEmpty {
                                Section(fam.capitalized) {
                                    ForEach(members) { m in
                                        Button {
                                            setDefaultModel(m.id)
                                        } label: {
                                            if m.id == d.model {
                                                Label(m.displayName, systemImage: "checkmark")
                                            } else {
                                                Text(m.displayName)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(d.modelDisplay ?? d.model ?? "—")
                                .font(.callout)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    .disabled(modelCatalog == nil)
                }

                Toggle(isOn: bypassBinding(d)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Bypass permissions").foregroundStyle(Theme.textPrimary)
                        Text("New sessions run tools without asking each time.")
                            .font(.caption2).foregroundStyle(Theme.textMuted)
                    }
                }
                .tint(Theme.accent)

                NavigationLink {
                    ToolsSettingsView(defaults: d) { updated in defaults = updated }
                        .environment(link)
                } label: {
                    HStack {
                        Label("Allowed tools", systemImage: "wrench.and.screwdriver.fill")
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Text("\(d.enabledToolCount)/\(d.allTools.count)")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            } else if loadingDefaults {
                HStack(spacing: 8) {
                    ProgressView().tint(Theme.accent)
                    Text("Loading defaults…").foregroundStyle(Theme.textSecondary)
                }
            } else {
                Text(defaultsError ?? "Connect to your Mac to edit session defaults.")
                    .font(.callout).foregroundStyle(Theme.textSecondary)
                if link.status == .connected {
                    Button("Retry") { Task { await loadDefaults() } }
                        .font(.caption).foregroundStyle(Theme.accent)
                }
            }
        } header: { header("New Session Defaults") } footer: {
            Text("Applies to sessions started after you change it — mirrors the Mac app's defaults.")
                .font(.caption2).foregroundStyle(Theme.textMuted)
        }
        .listRowBackground(Theme.surface)
    }

    private func bypassBinding(_ current: SessionDefaults) -> Binding<Bool> {
        Binding(
            get: { defaults?.bypassPermissions ?? current.bypassPermissions },
            set: { on in
                defaults?.bypassPermissions = on          // optimistic
                Task {
                    do { defaults = try await link.setBypassPermissions(on) }
                    catch {
                        defaultsError = error.localizedDescription
                        await loadDefaults()
                    }
                }
            }
        )
    }

    private func loadDefaults() async {
        guard link.status == .connected else { return }
        loadingDefaults = true
        defer { loadingDefaults = false }
        do { defaults = try await link.fetchDefaults(); defaultsError = nil }
        catch { defaultsError = error.localizedDescription }
        if modelCatalog == nil { modelCatalog = try? await link.fetchModels() }
    }

    private func setDefaultModel(_ id: String) {
        Task {
            do { defaults = try await link.setDefaultModel(id) }
            catch {
                defaultsError = error.localizedDescription
                await loadDefaults()
            }
        }
    }

    // MARK: Notification sound (off by default; synced to the Mac)

    private var notificationsSection: some View {
        Section {
            Toggle(isOn: soundBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Play sound").foregroundStyle(Theme.textPrimary)
                    Text("Sound when Claude replies. Off keeps replies silent.")
                        .font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
            .tint(Theme.accent)

            if soundEnabled {
                ForEach(SoundChoice.all) { choice in
                    Button {
                        soundName = choice.wire
                        SoundPreview.play(choice)
                        Task { await link.syncNotificationSound() }
                    } label: {
                        HStack {
                            Text(choice.label).foregroundStyle(Theme.textPrimary)
                            Spacer()
                            if choice.wire == soundName {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                    }
                }
            }
        } header: { header("Notifications") } footer: {
            Text("Applies to new-reply alerts pushed from your Mac — even when the app is closed. Tap a sound to preview it.")
                .font(.caption2).foregroundStyle(Theme.textMuted)
        }
        .listRowBackground(Theme.surface)
    }

    private var soundBinding: Binding<Bool> {
        Binding(
            get: { soundEnabled },
            set: { on in
                soundEnabled = on
                if on { SoundPreview.play(SoundChoice.forWire(soundName)) }
                Task { await link.syncNotificationSound() }
            }
        )
    }

    // MARK: Device sync (follow the Mac's thread, or stay independent)

    private var deviceSyncSection: some View {
        Section {
            Toggle(isOn: linkModeBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Follow Mac's thread").foregroundStyle(Theme.textPrimary)
                    Text("On: this phone opens whatever thread the Mac focuses. Off: the Mac's thread shows a tap-to-follow pill so you can stay on your own.")
                        .font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
            .tint(Theme.accent)
        } header: { header("Device Sync") } footer: {
            Text("Off keeps a draft you're composing here from ever being pulled into a different thread the Mac jumps to.")
                .font(.caption2).foregroundStyle(Theme.textMuted)
        }
        .listRowBackground(Theme.surface)
    }

    private var linkModeBinding: Binding<Bool> {
        Binding(get: { link.linkMode }, set: { link.linkMode = $0 })
    }

    private var connectionSection: some View {
        Section {
            HStack {
                StatusDot(status: link.status)
                Text(link.status.label).foregroundStyle(Theme.textPrimary)
                Spacer()
                if link.status != .connected {
                    Button("Reconnect") { link.startHealthPoll() }
                        .font(.caption).foregroundStyle(Theme.accent)
                }
            }
            row("Mac", link.macName)
            row("Address", link.hostDisplay)
            if let err = link.lastError, link.status != .connected {
                Text(err).font(.caption).foregroundStyle(Theme.danger)
            }
        } header: { header("Connection") }
        .listRowBackground(Theme.surface)
    }

    private var discoverySection: some View {
        Section {
            if link.browser.devices.isEmpty {
                Text("Searching…").font(.callout).foregroundStyle(Theme.textSecondary)
            } else {
                ForEach(link.browser.devices) { dev in
                    HStack {
                        Image(systemName: "desktopcomputer").foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dev.name).foregroundStyle(Theme.textPrimary)
                            Text(dev.resolved ? (dev.host ?? "") : "resolving…")
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                    }
                }
            }
        } header: { header("Discovered on Network") }
        .listRowBackground(Theme.surface)
    }

    private var pairingSection: some View {
        Section {
            Button(role: .destructive) {
                showRepairConfirm = true
            } label: {
                Label("Re-pair (clear credentials)", systemImage: "arrow.triangle.2.circlepath")
            }
            .confirmationDialog("Clear stored credentials and re-pair?",
                                isPresented: $showRepairConfirm, titleVisibility: .visible) {
                Button("Clear & Re-pair", role: .destructive) { link.unpair() }
                Button("Cancel", role: .cancel) {}
            }
        } header: { header("Pairing") }
        .listRowBackground(Theme.surface)
    }

    private var aboutSection: some View {
        Section {
            row("Version", appVersion)
            row("Bundle", "com.stephen.claudeelitemobile")
        } header: { header("About") }
        .listRowBackground(Theme.surface)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(Theme.textSecondary)
            Spacer()
            Text(value).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
        }
    }
    private func header(_ s: String) -> some View {
        Text(s).foregroundStyle(Theme.textMuted)
    }
}

// MARK: - Allowed tools editor

/// The per-tool allowlist new sessions seed from, grouped like the Mac's tools
/// panel. Each toggle patches the Mac immediately (optimistic, reverts on
/// failure); a header switch flips them all at once.
struct ToolsSettingsView: View {
    @Environment(MacLink.self) private var link
    @State var defaults: SessionDefaults
    var onUpdate: (SessionDefaults) -> Void

    @State private var errorText: String?

    /// Tools bucketed by their Mac `group`, in the Mac panel's rough order.
    private var groups: [(String, [ToolInfo])] {
        let order = ["File", "Shell", "Search", "Web", "Agents", "Plan", "Git", "Chat", "Meta", "Remote"]
        let byGroup = Dictionary(grouping: defaults.allTools, by: \.group)
        let keys = byGroup.keys.sorted {
            (order.firstIndex(of: $0) ?? 99, $0) < (order.firstIndex(of: $1) ?? 99, $1)
        }
        return keys.map { ($0, (byGroup[$0] ?? []).sorted { $0.name < $1.name }) }
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            List {
                Section {
                    Toggle(isOn: allBinding) {
                        Text("Enable all tools").foregroundStyle(Theme.textPrimary)
                    }
                    .tint(Theme.accent)
                    if let errorText {
                        Text(errorText).font(.caption2).foregroundStyle(Theme.danger)
                    }
                } footer: {
                    Text("Deselect any tool you don't want new sessions to use.")
                        .font(.caption2).foregroundStyle(Theme.textMuted)
                }
                .listRowBackground(Theme.surface)

                ForEach(groups, id: \.0) { group, tools in
                    Section {
                        ForEach(tools) { tool in
                            Toggle(isOn: toolBinding(tool)) {
                                Label {
                                    Text(tool.name).foregroundStyle(Theme.textPrimary)
                                } icon: {
                                    Image(systemName: tool.icon).foregroundStyle(Theme.accent)
                                }
                            }
                            .tint(Theme.accent)
                        }
                    } header: {
                        Text(group).foregroundStyle(Theme.textMuted)
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("Allowed Tools")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    private func toolBinding(_ tool: ToolInfo) -> Binding<Bool> {
        Binding(
            get: { defaults.allTools.first(where: { $0.name == tool.name })?.enabled ?? false },
            set: { on in setTool(tool.name, enabled: on) }
        )
    }

    private var allBinding: Binding<Bool> {
        Binding(get: { defaults.allToolsEnabled }, set: { on in setAll(on) })
    }

    private func setTool(_ name: String, enabled: Bool) {
        guard let idx = defaults.allTools.firstIndex(where: { $0.name == name }) else { return }
        defaults.allTools[idx].enabled = enabled          // optimistic
        onUpdate(defaults)
        Task {
            do {
                let updated = try await link.setTool(name, enabled: enabled)
                defaults = updated; onUpdate(updated); errorText = nil
            } catch {
                defaults.allTools[idx].enabled = !enabled  // revert
                onUpdate(defaults)
                errorText = "Couldn't update \(name): \(error.localizedDescription)"
            }
        }
    }

    private func setAll(_ on: Bool) {
        let names = on ? defaults.allTools.map(\.name) : []
        for i in defaults.allTools.indices { defaults.allTools[i].enabled = on }  // optimistic
        onUpdate(defaults)
        Task {
            do {
                let updated = try await link.setAllowedTools(names)
                defaults = updated; onUpdate(updated); errorText = nil
            } catch {
                errorText = error.localizedDescription
                if let refreshed = try? await link.fetchDefaults() {
                    defaults = refreshed; onUpdate(refreshed)
                }
            }
        }
    }
}
