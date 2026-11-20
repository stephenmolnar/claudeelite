import SwiftUI
import AppKit
import CoreServices

/// Enumerates everything under ~/.claude — skills, hooks, agents, plugins,
/// settings, memory — and exposes it as clickable buttons that insert the
/// right slash command into the active composer, or open the file in an editor.
@MainActor
@Observable final class SkillCatalog {
    static let shared = SkillCatalog()

    struct Entry: Identifiable, Hashable {
        let id: String
        let name: String
        let kind: Kind
        let path: String
        let description: String
        enum Kind: String, CaseIterable { case skill, hook, agent, plugin, settings, memory, command }
    }

    var skills: [Entry] = []
    var hooks: [Entry] = []
    var agents: [Entry] = []
    var plugins: [Entry] = []
    var settings: [Entry] = []
    var memory: [Entry] = []
    var builtInCommands: [Entry] = builtInCommandsList()

    private let claudeDir = DemoMode.claudeHome
    private var eventStream: FSEventStreamRef?
    private var refreshTask: Task<Void, Never>?

    init() {
        refresh()
        startWatching()
    }

    func refresh() {
        skills = loadSkills()
        hooks = loadHooks()
        agents = loadAgents()
        plugins = loadPlugins()
        settings = loadSettings()
        memory = loadMemory()
    }

    private func startWatching() {
        let paths = [claudeDir] as CFArray
        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let catalog = Unmanaged<SkillCatalog>.fromOpaque(info).takeUnretainedValue()
            Task { @MainActor in catalog.scheduleRefresh() }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &ctx, paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25, flags
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        eventStream = stream
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            self.refresh()
        }
    }

    private func loadSkills() -> [Entry] {
        // User slash-commands live in ~/.claude/commands/*.md and
        // ~/.claude/skills/*/SKILL.md. Enumerate both, dedupe by name
        // (subdirectory SKILL.md wins so it's the entry that opens).
        var byName: [String: Entry] = [:]
        let fm = FileManager.default

        let commandsDir = "\(claudeDir)/commands"
        if let files = try? fm.contentsOfDirectory(atPath: commandsDir) {
            for f in files where f.hasSuffix(".md") {
                let name = (f as NSString).deletingPathExtension
                let path = "\(commandsDir)/\(f)"
                byName[name] = .init(id: "skill:\(name)", name: name,
                                     kind: .skill, path: path,
                                     description: firstDescription(of: path))
            }
        }
        let skillsDir = "\(claudeDir)/skills"
        if let dirs = try? fm.contentsOfDirectory(atPath: skillsDir) {
            for d in dirs {
                let skillPath = "\(skillsDir)/\(d)/SKILL.md"
                if fm.fileExists(atPath: skillPath) {
                    byName[d] = .init(id: "skill:\(d)", name: d,
                                      kind: .skill, path: skillPath,
                                      description: firstDescription(of: skillPath))
                }
            }
        }
        return byName.values.sorted(by: { $0.name < $1.name })
    }

    private func loadHooks() -> [Entry] {
        // Hooks live in settings.json under the 'hooks' key. We surface one entry
        // per configured event so the user can click in and edit.
        var out: [Entry] = []
        let settingsPath = "\(claudeDir)/settings.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let hooks = json["hooks"] as? [String: Any] {
            for (event, _) in hooks.sorted(by: { $0.key < $1.key }) {
                out.append(.init(id: "hook:\(event)", name: event, kind: .hook,
                                path: settingsPath,
                                description: "Hook configured in settings.json"))
            }
        }
        if out.isEmpty {
            out.append(.init(id: "hook:add", name: "Add hook…", kind: .hook,
                             path: settingsPath,
                             description: "No hooks configured yet. Click to open settings.json"))
        }
        return out
    }

    private func loadAgents() -> [Entry] {
        var out: [Entry] = []
        let agentsDir = "\(claudeDir)/agents"
        if let files = try? FileManager.default.contentsOfDirectory(atPath: agentsDir) {
            for f in files where f.hasSuffix(".md") {
                let name = (f as NSString).deletingPathExtension
                let p = "\(agentsDir)/\(f)"
                out.append(.init(id: "agent:\(name)", name: name, kind: .agent,
                                 path: p, description: firstDescription(of: p)))
            }
        }
        return out.sorted(by: { $0.name < $1.name })
    }

    private func loadPlugins() -> [Entry] {
        var out: [Entry] = []
        let pluginsDir = "\(claudeDir)/plugins"
        if let dirs = try? FileManager.default.contentsOfDirectory(atPath: pluginsDir) {
            for d in dirs where !d.hasPrefix(".") {
                out.append(.init(id: "plugin:\(d)", name: d, kind: .plugin,
                                path: "\(pluginsDir)/\(d)",
                                description: "Plugin directory"))
            }
        }
        return out.sorted(by: { $0.name < $1.name })
    }

    private func loadSettings() -> [Entry] {
        let base = claudeDir
        var out: [Entry] = []
        let files = ["settings.json", "CLAUDE.md", "keybindings.json", "themes.json"]
        for f in files {
            let p = "\(base)/\(f)"
            if FileManager.default.fileExists(atPath: p) {
                out.append(.init(id: "setting:\(f)", name: f, kind: .settings,
                                 path: p, description: p))
            }
        }
        return out
    }

    private func loadMemory() -> [Entry] {
        var out: [Entry] = []
        let memDir = "\(claudeDir)/projects/-Applications/memory"
        if let files = try? FileManager.default.contentsOfDirectory(atPath: memDir) {
            for f in files.sorted() where f.hasSuffix(".md") {
                out.append(.init(id: "mem:\(f)", name: (f as NSString).deletingPathExtension,
                                kind: .memory, path: "\(memDir)/\(f)",
                                description: firstDescription(of: "\(memDir)/\(f)")))
            }
        }
        return out
    }

    private func firstDescription(of path: String) -> String {
        guard let contents = try? String(contentsOfFile: path) else { return "" }
        // Pull from YAML front-matter if present
        if contents.hasPrefix("---") {
            let lines = contents.split(separator: "\n")
            for line in lines.prefix(20) {
                if line.hasPrefix("description:") {
                    return String(line.dropFirst("description:".count)).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        // Otherwise first non-blank, non-header line
        for line in contents.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("---") { continue }
            return String(t.prefix(140))
        }
        return ""
    }

    private static func builtInCommandsList() -> [Entry] {
        [
            ("context", "Show current context usage"),
            ("cost", "Show session cost"),
            ("compact", "Compact conversation history"),
            ("clear", "Clear the current session"),
            ("resume", "Resume a previous session"),
            ("model", "Switch model for this session"),
            ("permissions", "Review or edit permissions"),
            ("agents", "List or create agents"),
            ("hooks", "List or create hooks"),
            ("help", "Open help"),
            ("init", "Initialize CLAUDE.md"),
            ("review", "Review a pull request"),
        ].map { Entry(id: "cmd:\($0.0)", name: $0.0, kind: .command,
                      path: "", description: $0.1) }
    }
}

// MARK: - Sidebar UI

struct SkillsSidebar: View {
    @Bindable var catalog = SkillCatalog.shared
    let onInsertCommand: (String) -> Void
    @State private var filter: String = ""
    @State private var selectedTab: Tab = .skills

    enum Tab: String, CaseIterable, Identifiable {
        case skills = "Skills"
        case commands = "Commands"
        case agents = "Agents"
        case hooks = "Hooks"
        case plugins = "Plugins"
        case settings = "Settings"
        case memory = "Memory"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .skills: return "sparkles"
            case .commands: return "command"
            case .agents: return "person.2"
            case .hooks: return "link"
            case .plugins: return "puzzlepiece"
            case .settings: return "gear"
            case .memory: return "brain"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Search
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "filter", text: $filter, monospaced: true)
                    .frame(height: 22)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            .padding(.horizontal, 8).padding(.top, 8)

            // Tabs
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Tab.allCases) { tab in
                        Button(action: { selectedTab = tab }) {
                            HStack(spacing: 4) {
                                Image(systemName: tab.icon).font(.system(size: 10))
                                Text(tab.rawValue).font(.system(size: 10, weight: .semibold))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(selectedTab == tab ? Theme.claudeOrange.opacity(0.2) : Color.clear)
                            .foregroundColor(selectedTab == tab ? Theme.claudeOrange : Theme.dimText)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
            }
            .padding(.vertical, 6)

            Divider().overlay(Theme.divider)

            // List
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered()) { entry in
                        SkillButton(entry: entry, onInsert: onInsertCommand)
                    }
                    if filtered().isEmpty {
                        Text("nothing here").font(Font2.mono11).foregroundColor(Theme.dimText)
                            .padding(10)
                    }
                }
                .padding(6)
            }

            // Footer: new-skill
            Divider().overlay(Theme.divider)
            VStack(spacing: 4) {
                Button(action: { openNewSkillTemplate() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle.fill")
                            .foregroundColor(Theme.claudeOrange)
                        Text("New skill…")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.text)
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }.buttonStyle(.plain)
                Button(action: { catalog.refresh() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(Theme.dimText)
                        Text("Refresh")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 4)
                }.buttonStyle(.plain)
            }
            .padding(.bottom, 6)
        }
        .frame(width: 240)
        .background(Theme.panelBg)
    }

    private func entries(for tab: Tab) -> [SkillCatalog.Entry] {
        switch tab {
        case .skills: return catalog.skills
        case .commands: return catalog.builtInCommands
        case .agents: return catalog.agents
        case .hooks: return catalog.hooks
        case .plugins: return catalog.plugins
        case .settings: return catalog.settings
        case .memory: return catalog.memory
        }
    }

    private func filtered() -> [SkillCatalog.Entry] {
        let all = entries(for: selectedTab)
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
        }
    }

    private func openNewSkillTemplate() {
        let fm = FileManager.default
        let claudeDir = DemoMode.claudeHome
        let commandsDir = "\(claudeDir)/commands"
        try? fm.createDirectory(atPath: commandsDir, withIntermediateDirectories: true)

        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let path = "\(commandsDir)/new_skill_\(stamp).md"
        let template = """
        ---
        name: new_skill
        description: Describe what this skill does and when to use it.
        ---

        # new_skill

        Replace this content with your skill's prompt / instructions.
        """
        try? template.write(toFile: path, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
        catalog.refresh()
    }
}

struct SkillButton: View {
    let entry: SkillCatalog.Entry
    let onInsert: (String) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(Theme.claudeOrange.opacity(0.8))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.name)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(Theme.text)
                if !entry.description.isEmpty {
                    Text(entry.description)
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
            if hovering {
                Button(action: { openInEditor() }) {
                    Image(systemName: "pencil")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(hovering ? Theme.cardBg : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { insertOrOpen() }
        .help(entry.description)
    }

    private var icon: String {
        switch entry.kind {
        case .skill: return "sparkles"
        case .command: return "command"
        case .agent: return "person.2"
        case .hook: return "link"
        case .plugin: return "puzzlepiece"
        case .settings: return "gear"
        case .memory: return "brain"
        }
    }

    private func insertOrOpen() {
        switch entry.kind {
        case .skill, .command:
            onInsert("/\(entry.name)")
        case .agent:
            onInsert("@agent:\(entry.name) ")
        case .memory:
            onInsert("Recall memory: \(entry.name)\n")
        case .hook, .settings, .plugin:
            openInEditor()
        }
    }

    private func openInEditor() {
        if !entry.path.isEmpty && FileManager.default.fileExists(atPath: entry.path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
        }
    }
}
