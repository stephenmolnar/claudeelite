import SwiftUI
import AppKit

/// ⌘K palette: unified fuzzy search across built-in slash commands, user
/// skills, user agents, CLI subcommands, and app-level actions.
struct CommandPalette: View {
    @Binding var isPresented: Bool
    @Binding var query: String
    let onPick: (CommandItem) -> Void

    @State private var selection: Int = 0
    @State private var items: [CommandItem] = []
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ClaudeLogo(tint: Theme.claudeOrange, size: 16)
                NativeTextField(placeholder: "run a command, open an agent, jump to a skill…",
                                text: $query, monospaced: true, fontSize: 14)
                    .frame(height: 32)
                    .onChange(of: query) { _, _ in
                        items = CommandIndex.all.search(query)
                        selection = 0
                    }
                Text("⌘K").font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText)
            }.padding(12)
            Divider().overlay(Theme.divider)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                            CommandRow(item: item, selected: i == selection)
                                .id(i)
                                .onTapGesture {
                                    onPick(item); isPresented = false
                                }
                        }
                    }
                }
                .onChange(of: selection) { _, v in
                    withAnimation(.easeOut(duration: 0.08)) { proxy.scrollTo(v) }
                }
            }
        }
        .frame(width: 680, height: 480)
        .background(Theme.bg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.claudeOrange.opacity(0.5), lineWidth: 1))
        .background(KeyCapture(isPresented: $isPresented, selection: $selection, count: items.count) {
            if !items.isEmpty { onPick(items[selection]); isPresented = false }
        })
        .onAppear {
            items = CommandIndex.all.search(query)
            focused = true
        }
    }
}

struct CommandRow: View {
    let item: CommandItem
    let selected: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind.icon).foregroundColor(item.kind.color).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(selected ? Theme.claudeOrange : Theme.text)
                    Text(item.kind.label).font(.system(size: 9))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(item.kind.color.opacity(0.2))
                        .foregroundColor(item.kind.color)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                }
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.system(size: 10)).foregroundColor(Theme.dimText)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let shortcut = item.shortcut {
                Text(shortcut).font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.dimText)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(selected ? Theme.claudeOrange.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Theme.claudeOrange).frame(width: 3) }
        }
    }
}

// MARK: - Command index

struct CommandItem: Identifiable, Hashable {
    var id: String { "\(kind.rawValue):\(title)" }
    let title: String
    let subtitle: String
    let kind: Kind
    let payload: String
    var shortcut: String? = nil

    enum Kind: String { case builtin, skill, agent, action, cli, model, setting
        var icon: String {
            switch self {
            case .builtin: return "command"
            case .skill: return "sparkles"
            case .agent: return "person.2.fill"
            case .action: return "bolt.fill"
            case .cli: return "terminal"
            case .model: return "cpu"
            case .setting: return "gearshape.2"
            }
        }
        var color: Color {
            switch self {
            case .builtin: return Theme.claudeOrange
            case .skill: return Color(hex: "9C7DEB")
            case .agent: return Theme.success
            case .action: return Theme.warning
            case .cli: return Theme.info
            case .model: return Theme.claudeOrange
            case .setting: return Theme.dimText
            }
        }
        var label: String { rawValue }
    }
}

@MainActor
final class CommandIndex {
    static let all = CommandIndex()

    private let builtins: [CommandItem] = [
        .init(title: "/help", subtitle: "Open help", kind: .builtin, payload: "/help"),
        .init(title: "/context", subtitle: "Show context usage", kind: .builtin, payload: "/context"),
        .init(title: "/cost", subtitle: "Show session cost", kind: .builtin, payload: "/cost"),
        .init(title: "/compact", subtitle: "Compact conversation", kind: .builtin, payload: "/compact"),
        .init(title: "/clear", subtitle: "Clear this session", kind: .builtin, payload: "/clear"),
        .init(title: "/resume", subtitle: "Resume a previous session", kind: .builtin, payload: "/resume"),
        .init(title: "/model", subtitle: "Switch model", kind: .builtin, payload: "/model"),
        .init(title: "/agents", subtitle: "List agents", kind: .builtin, payload: "/agents"),
        .init(title: "/hooks", subtitle: "List/edit hooks", kind: .builtin, payload: "/hooks"),
        .init(title: "/permissions", subtitle: "Permissions", kind: .builtin, payload: "/permissions"),
        .init(title: "/init", subtitle: "Initialize CLAUDE.md", kind: .builtin, payload: "/init"),
        .init(title: "/review", subtitle: "Review a PR", kind: .builtin, payload: "/review"),
        .init(title: "/stickers", subtitle: "View stickers", kind: .builtin, payload: "/stickers"),
        .init(title: "/buddy", subtitle: "Pet your buddy", kind: .builtin, payload: "/buddy"),
        .init(title: "/doctor", subtitle: "Health check", kind: .builtin, payload: "/doctor"),
        .init(title: "/ide", subtitle: "Connect to IDE", kind: .builtin, payload: "/ide"),
        .init(title: "/upgrade", subtitle: "Upgrade Claude Code", kind: .builtin, payload: "/upgrade"),
        .init(title: "/release-notes", subtitle: "Show release notes", kind: .builtin, payload: "/release-notes"),
        .init(title: "/config", subtitle: "Edit configuration", kind: .builtin, payload: "/config"),
        .init(title: "/heapdump", subtitle: "Dump memory for debugging", kind: .builtin, payload: "/heapdump"),
        .init(title: "/extra-usage", subtitle: "Manage extra usage", kind: .builtin, payload: "/extra-usage"),
        .init(title: "/insights", subtitle: "Show session insights", kind: .builtin, payload: "/insights"),
        .init(title: "/team-onboarding", subtitle: "Onboard a team", kind: .builtin, payload: "/team-onboarding"),
        .init(title: "/install-github-app", subtitle: "Install GitHub app", kind: .builtin, payload: "/install-github-app"),
        .init(title: "/bug", subtitle: "Report a bug", kind: .builtin, payload: "/bug"),
        .init(title: "/feedback", subtitle: "Submit feedback", kind: .builtin, payload: "/feedback"),
        .init(title: "/login", subtitle: "Sign in", kind: .builtin, payload: "/login"),
        .init(title: "/logout", subtitle: "Sign out", kind: .builtin, payload: "/logout"),
        .init(title: "/fast", subtitle: "Toggle fast mode (Opus 4.6)", kind: .builtin, payload: "/fast"),
        .init(title: "/memory", subtitle: "Open memory dir", kind: .builtin, payload: "/memory"),
        .init(title: "/save-chat", subtitle: "Save session to .txt", kind: .builtin, payload: "/save-chat"),
        .init(title: "/pr_comments", subtitle: "Fetch PR comments", kind: .builtin, payload: "/pr_comments"),
        .init(title: "/migrate-installer", subtitle: "Migrate installer", kind: .builtin, payload: "/migrate-installer"),
        .init(title: "/terminal-setup", subtitle: "Set up terminal integration", kind: .builtin, payload: "/terminal-setup"),
        .init(title: "/statusline", subtitle: "Edit statusline", kind: .builtin, payload: "/statusline"),
    ]

    private let actions: [CommandItem] = [
        .init(title: "New session", subtitle: "Start a fresh Claude conversation",
              kind: .action, payload: "action:new", shortcut: "⌘N"),
        .init(title: "Search conversations", subtitle: "Full-text search every event",
              kind: .action, payload: "action:search", shortcut: "⌘F"),
        .init(title: "Open MCP manager", subtitle: "Configured MCP servers",
              kind: .action, payload: "nav:mcp"),
        .init(title: "Open Agents", subtitle: "Edit/create agents",
              kind: .action, payload: "nav:agents"),
        .init(title: "Open Hooks", subtitle: "Edit PreToolUse/PostToolUse/etc.",
              kind: .action, payload: "nav:hooks"),
        .init(title: "Open Memory", subtitle: "Browse/edit auto-memory",
              kind: .action, payload: "nav:memory"),
        .init(title: "Open Usage", subtitle: "Cost + rate-limit dashboard",
              kind: .action, payload: "nav:usage"),
        .init(title: "Open Plugins", subtitle: "Install/disable plugins",
              kind: .action, payload: "nav:plugins"),
        .init(title: "Open Doctor", subtitle: "Run `claude doctor`",
              kind: .action, payload: "nav:doctor"),
        .init(title: "Open Schedule", subtitle: "Manage cron triggers",
              kind: .action, payload: "nav:schedule"),
        .init(title: "Open Buddy", subtitle: "Customize your ASCII companion",
              kind: .action, payload: "nav:buddy"),
        .init(title: "Hatch new buddy", subtitle: "Roll a fresh companion",
              kind: .action, payload: "action:hatch"),
        .init(title: "Open Settings file", subtitle: "~/.claude/settings.json",
              kind: .setting, payload: "open:settings"),
        .init(title: "Open Keybindings file", subtitle: "~/.claude/keybindings.json",
              kind: .setting, payload: "open:keybindings"),
        .init(title: "Pop current session to floating widget", subtitle: "NSPanel terminal",
              kind: .action, payload: "action:popout", shortcut: "⌘⇧W"),
        .init(title: "Close all floating widgets", subtitle: "Remove every NSPanel",
              kind: .action, payload: "action:closeAllPanels"),
    ]

    private let modelItems: [CommandItem] = ClaudeModel.all.map { m in
        CommandItem(title: "Model: \(m.displayName)",
                    subtitle: m.note ?? "",
                    kind: .model, payload: "model:\(m.id)")
    }

    private let cliItems: [CommandItem] = [
        .init(title: "claude mcp list", subtitle: "List MCP servers", kind: .cli, payload: "cli:mcp list"),
        .init(title: "claude mcp add", subtitle: "Add MCP server", kind: .cli, payload: "cli:mcp add"),
        .init(title: "claude plugin list", subtitle: "List plugins", kind: .cli, payload: "cli:plugin list"),
        .init(title: "claude agents", subtitle: "List agents", kind: .cli, payload: "cli:agents"),
        .init(title: "claude auth login", subtitle: "Sign in", kind: .cli, payload: "cli:auth login"),
        .init(title: "claude setup-token", subtitle: "Long-lived token", kind: .cli, payload: "cli:setup-token"),
        .init(title: "claude update", subtitle: "Install updates", kind: .cli, payload: "cli:update"),
        .init(title: "claude doctor", subtitle: "Health check", kind: .cli, payload: "cli:doctor"),
    ]

    func search(_ query: String) -> [CommandItem] {
        var pool: [CommandItem] = []
        pool.append(contentsOf: actions)
        pool.append(contentsOf: builtins)
        pool.append(contentsOf: modelItems)
        pool.append(contentsOf: cliItems)
        // user skills / agents
        for s in SkillCatalog.shared.skills {
            pool.append(.init(title: "/\(s.name)",
                              subtitle: s.description,
                              kind: .skill, payload: "/\(s.name)"))
        }
        for a in AgentsManager.shared.agents {
            pool.append(.init(title: "@\(a.name)",
                              subtitle: a.description,
                              kind: .agent, payload: "agent:\(a.name)"))
        }
        for m in MemoryStore.shared.entries {
            pool.append(.init(title: m.title,
                              subtitle: m.description,
                              kind: .setting, payload: "open:memory:\(m.path)"))
        }

        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return Array(pool.prefix(60)) }

        // Fuzzy score: exact prefix > contains > subsequence
        return pool
            .map { (score($0, q), $0) }
            .filter { $0.0 > 0 }
            .sorted { $0.0 > $1.0 }
            .prefix(80)
            .map { $0.1 }
    }

    private func score(_ item: CommandItem, _ q: String) -> Int {
        let t = item.title.lowercased()
        let s = item.subtitle.lowercased()
        if t == q { return 1000 }
        if t.hasPrefix(q) { return 600 }
        if t.contains(q) { return 300 }
        if s.contains(q) { return 150 }
        if fuzzyContains(t, q) { return 50 }
        return 0
    }

    private func fuzzyContains(_ s: String, _ q: String) -> Bool {
        var i = s.startIndex
        for c in q {
            guard let found = s[i...].firstIndex(where: { $0 == c }) else { return false }
            i = s.index(after: found)
        }
        return true
    }
}

// MARK: - NSView for keyDown capture (arrow navigation + enter/escape)

struct KeyCapture: NSViewRepresentable {
    @Binding var isPresented: Bool
    @Binding var selection: Int
    let count: Int
    let onEnter: () -> Void

    func makeNSView(context: Context) -> KeyView {
        let v = KeyView()
        v.onKey = { key in
            switch key {
            case .up: selection = max(0, selection - 1)
            case .down: selection = min(max(0, count - 1), selection + 1)
            case .enter: onEnter()
            case .escape: isPresented = false
            }
        }
        return v
    }
    func updateNSView(_ nsView: KeyView, context: Context) {}
}

final class KeyView: NSView {
    enum Key { case up, down, enter, escape }
    var onKey: ((Key) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        window?.makeFirstResponder(self)
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126: onKey?(.up)     // ↑
        case 125: onKey?(.down)   // ↓
        case 36:  onKey?(.enter)
        case 53:  onKey?(.escape)
        default: super.keyDown(with: event)
        }
    }
}
