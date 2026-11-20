import Foundation
import SwiftUI
import AppKit

// MARK: - Model

/// One slash command, as shown in the Claude Code `/` picker.
struct SlashCommand: Identifiable, Hashable {
    var id: String { name }
    let name: String                  // leading slash, e.g. "/stickers"
    let description: String           // canonical short description
    let category: Category
    let behavior: Behavior            // what happens when you pick it
    var isUser: Bool = false
    var isPlugin: Bool = false
    var path: String? = nil

    // Hashable/Equatable just need to consider the name for identity.
    static func == (lhs: SlashCommand, rhs: SlashCommand) -> Bool { lhs.name == rhs.name }
    func hash(into hasher: inout Hasher) { hasher.combine(name) }

    enum Category: String, CaseIterable, Identifiable {
        case session, project, config, integrations, model, account, debug
        case feedback, cost, plan, hooks, agents, skills, general, fun, remote
        case browser, voice, advanced
        var id: String { rawValue }
        var label: String {
            switch self {
            case .session: return "Session"
            case .project: return "Project"
            case .config: return "Config"
            case .integrations: return "Integrations"
            case .model: return "Model"
            case .account: return "Account"
            case .debug: return "Debug"
            case .feedback: return "Feedback"
            case .cost: return "Cost / Usage"
            case .plan: return "Plan"
            case .hooks: return "Hooks"
            case .agents: return "Agents"
            case .skills: return "Skills / Plugins"
            case .general: return "General"
            case .fun: return "Fun"
            case .remote: return "Remote"
            case .browser: return "Browser"
            case .voice: return "Voice"
            case .advanced: return "Advanced"
            }
        }
    }

    /// How ClaudeElite should react when the user picks this command.
    enum Behavior: Equatable {
        /// Open a URL in the default browser.
        case openURL(String)
        /// Navigate to a local pane in the dashboard.
        case navigate(NavPaneTarget)
        /// Run a specific app-level action (session control, clipboard, etc.).
        case action(AppAction)
        /// Pass the command through to the Claude CLI as a user turn
        /// (`/branch`, `/review`, `/commit`, `/compact`, …).
        case passthrough
        /// Prefill composer, wait for user to finish typing.
        case insert(String)
    }

    enum NavPaneTarget: String {
        case chat, mcp, agents, hooks, memory, usage, analytics, plugins, doctor, schedule,
             statusline, keybindings, worktrees, buddy, trophies, settings
    }

    enum AppAction: Equatable {
        case newSession
        case clearCurrentSession
        case copyLastAssistant
        case cancelCurrentTurn
        case exitApp
        case openSettingsFile
        case openKeybindingsFile
        case openHelpDocs
        case toggleConfigPane
        case toggleFullScreen
        case popOutCurrent
        case showVersion
        case showContextGrid
        case saveChatTranscript
        case insertMascot
        case cliLogin
        case cliLogout
    }
}

// MARK: - Canonical registry

/// Every user-facing slash command in Claude Code v2.1.x. Names and
/// descriptions mirror what the binary prints in its `/` picker so users see
/// the same text in ClaudeElite as in the real terminal.
enum SlashCommands {
    static let builtins: [SlashCommand] = [
        // ---------- session ----------
        .init(name: "/clear",      description: "Start a new session with empty context; previous session stays on disk (resumable with /resume)", category: .session, behavior: .action(.clearCurrentSession)),
        .init(name: "/compact",    description: "Free up context by summarizing the conversation so far",               category: .session, behavior: .passthrough),
        .init(name: "/autocompact",description: "Configure the auto-compact window size",                               category: .session, behavior: .insert("/autocompact ")),
        .init(name: "/context",    description: "Visualize current context usage as a colored grid",                    category: .session, behavior: .action(.showContextGrid)),
        .init(name: "/resume",     description: "Resume a previous conversation",                                       category: .session, behavior: .action(.newSession)),
        .init(name: "/rename",     description: "Rename the current conversation",                                      category: .session, behavior: .insert("/rename ")),
        .init(name: "/rewind",     description: "Restore the code and/or conversation to a previous point",             category: .session, behavior: .passthrough),
        .init(name: "/branch",     description: "Create a branch of the current conversation at this point",            category: .session, behavior: .passthrough),
        .init(name: "/btw",        description: "Ask a quick side question without interrupting the main conversation", category: .session, behavior: .insert("/btw ")),
        .init(name: "/exit",       description: "Exit the CLI",                                                         category: .session, behavior: .action(.exitApp)),
        .init(name: "/focus",      description: "Toggle focus view (show only your prompt, a tool summary, and the final response)", category: .session, behavior: .action(.toggleFullScreen)),
        .init(name: "/brief",      description: "Toggle brief-only mode",                                               category: .session, behavior: .passthrough),
        .init(name: "/tag",        description: "Toggle a searchable tag on the current session",                       category: .session, behavior: .insert("/tag ")),
        .init(name: "/recap",      description: "Generate a one-line session recap now",                                category: .session, behavior: .passthrough),
        .init(name: "/files",      description: "List all files currently in context",                                  category: .session, behavior: .passthrough),
        .init(name: "/copy",       description: "Copy Claude's last response to clipboard (or /copy N for the Nth-latest)", category: .session, behavior: .action(.copyLastAssistant)),
        .init(name: "/export",     description: "Export the current conversation to a file or clipboard",               category: .session, behavior: .action(.saveChatTranscript)),
        .init(name: "/toggle-memory", description: "Toggle automemory off/on for this session",                         category: .session, behavior: .passthrough),

        // ---------- project ----------
        .init(name: "/init",              description: "Initialize a CLAUDE.md file with codebase documentation",          category: .project, behavior: .passthrough),
        .init(name: "/init-verifiers",    description: "Create verifier skill(s) for automated verification of code changes", category: .project, behavior: .passthrough),
        .init(name: "/diff",              description: "View uncommitted changes and per-turn diffs",                        category: .project, behavior: .passthrough),
        .init(name: "/commit",            description: "Create a git commit",                                               category: .project, behavior: .passthrough),
        .init(name: "/commit-push-pr",    description: "Commit, push, and open a PR",                                       category: .project, behavior: .passthrough),
        .init(name: "/review",            description: "Review a pull request",                                             category: .project, behavior: .passthrough),
        .init(name: "/security-review",   description: "Complete a security review of the pending changes on the current branch", category: .project, behavior: .passthrough),
        .init(name: "/pr_comments",       description: "Get comments from a GitHub pull request",                           category: .project, behavior: .passthrough),
        .init(name: "/autofix-pr",        description: "Spawn a remote Claude Code session that monitors and autofixes the current PR", category: .project, behavior: .openURL("https://claude.ai/code")),
        .init(name: "/add-dir",           description: "Add a new working directory",                                       category: .project, behavior: .insert("/add-dir ")),

        // ---------- config ----------
        .init(name: "/config",        description: "Open config panel",                                           category: .config, behavior: .action(.toggleConfigPane)),
        .init(name: "/settings",      description: "Edit Claude Code settings",                                   category: .config, behavior: .navigate(.settings)),
        .init(name: "/permissions",   description: "Manage allow & deny tool permission rules",                  category: .config, behavior: .action(.toggleConfigPane)),
        .init(name: "/statusline",    description: "Set up Claude Code's status line UI",                         category: .config, behavior: .navigate(.statusline)),
        .init(name: "/theme",         description: "Change the theme",                                            category: .config, behavior: .insert("/theme ")),
        .init(name: "/color",         description: "Set the prompt bar color for this session",                  category: .config, behavior: .insert("/color ")),
        .init(name: "/tui",           description: "Set the terminal UI renderer (default | fullscreen)",         category: .config, behavior: .insert("/tui ")),
        .init(name: "/keybindings",   description: "Open or create your keybindings configuration file",          category: .config, behavior: .action(.openKeybindingsFile)),
        .init(name: "/privacy-settings", description: "View and update your privacy settings",                   category: .config, behavior: .openURL("https://claude.ai/settings/data-privacy-controls")),
        .init(name: "/output-style",  description: "Deprecated: use /config to change output style",             category: .config, behavior: .action(.toggleConfigPane)),
        .init(name: "/alias",         description: "Create or list command aliases",                              category: .config, behavior: .insert("/alias ")),
        .init(name: "/env",           description: "Open environment variables settings",                         category: .config, behavior: .action(.openSettingsFile)),

        // ---------- integrations ----------
        .init(name: "/mcp",       description: "Manage MCP servers",                                            category: .integrations, behavior: .navigate(.mcp)),
        .init(name: "/ide",       description: "Manage IDE integrations and show status",                      category: .integrations, behavior: .passthrough),
        .init(name: "/chrome",    description: "Claude in Chrome (Beta) settings",                             category: .browser,      behavior: .openURL("https://claude.ai/chrome")),
        .init(name: "/desktop",   description: "Continue the current session in Claude Desktop",               category: .integrations, behavior: .openURL("https://claude.ai/download")),
        .init(name: "/mobile",    description: "Show QR code to download the Claude mobile app",               category: .integrations, behavior: .openURL("https://claude.com/download#mobile")),
        .init(name: "/voice",     description: "Toggle voice mode",                                             category: .voice,        behavior: .passthrough),

        // ---------- model ----------
        .init(name: "/model",     description: "Set the AI model for Claude Code",                              category: .model, behavior: .action(.toggleConfigPane)),
        .init(name: "/effort",    description: "Set effort level for model usage",                              category: .model, behavior: .action(.toggleConfigPane)),
        .init(name: "/fast",      description: "Toggle fast mode",                                              category: .model, behavior: .insert("/fast ")),
        .init(name: "/advisor",   description: "Configure the Advisor Tool to consult a stronger model for guidance at key moments during a task", category: .model, behavior: .insert("/advisor ")),
        .init(name: "/passes",    description: "Configure multi-pass mode",                                     category: .model, behavior: .insert("/passes ")),

        // ---------- account ----------
        .init(name: "/login",              description: "Sign in to your Anthropic account",                   category: .account, behavior: .action(.cliLogin)),
        .init(name: "/logout",             description: "Sign out from your Anthropic account",                category: .account, behavior: .action(.cliLogout)),
        .init(name: "/upgrade",            description: "Upgrade to Max for higher rate limits and more Opus",  category: .account, behavior: .openURL("https://claude.ai/upgrade/max")),
        .init(name: "/update",             description: "Switch to the latest version (conversation continues)",category: .account, behavior: .passthrough),
        .init(name: "/install",            description: "Install Claude Code native build",                     category: .account, behavior: .passthrough),
        .init(name: "/install-github-app", description: "Set up Claude GitHub Actions for a repository",        category: .account, behavior: .openURL("https://github.com/apps/claude/installations/new")),
        .init(name: "/install-slack-app",  description: "Install the Claude Slack app",                         category: .account, behavior: .openURL("https://claude.ai/code/onboarding?magic=github-app-setup")),
        .init(name: "/team-onboarding",    description: "Help teammates ramp on Claude Code with a guide from your usage", category: .account, behavior: .passthrough),
        .init(name: "/web-setup",          description: "Setup Claude Code on the web (requires connecting your GitHub account)", category: .account, behavior: .openURL("https://claude.ai/code/onboarding?magic=github-app-setup")),
        .init(name: "/release-notes",      description: "View release notes",                                   category: .account, behavior: .openURL("https://code.claude.com/docs/en/overview")),
        .init(name: "/setup-bedrock",      description: "Reconfigure AWS Bedrock authentication, region, or model pins", category: .account, behavior: .passthrough),
        .init(name: "/setup-vertex",       description: "Reconfigure Google Vertex AI authentication, project, region, or model pins", category: .account, behavior: .passthrough),

        // ---------- debug ----------
        .init(name: "/doctor",      description: "Diagnose and verify your Claude Code installation and settings", category: .debug, behavior: .navigate(.doctor)),
        .init(name: "/debug",       description: "Enable debug logging for this session and help diagnose issues", category: .debug, behavior: .action(.toggleConfigPane)),
        .init(name: "/heapdump",    description: "Dump the JS heap to ~/Desktop",                                category: .debug, behavior: .passthrough),
        .init(name: "/version",     description: "Print the version this session is running (not what autoupdate downloaded)", category: .debug, behavior: .action(.showVersion)),
        .init(name: "/powerup",     description: "Discover Claude Code features through quick interactive lessons", category: .debug, behavior: .passthrough),

        // ---------- feedback ----------
        .init(name: "/feedback",    description: "Submit feedback about Claude Code",                           category: .feedback, behavior: .passthrough),

        // ---------- cost / usage ----------
        .init(name: "/cost",        description: "Show the total cost and duration of the current session",     category: .cost, behavior: .navigate(.usage)),
        .init(name: "/usage",       description: "Show plan usage limits",                                       category: .cost, behavior: .navigate(.usage)),
        .init(name: "/stats",       description: "Show your Claude Code usage statistics and activity",          category: .cost, behavior: .navigate(.usage)),
        .init(name: "/insights",    description: "Generate a report analyzing your Claude Code sessions",        category: .cost, behavior: .navigate(.usage)),
        .init(name: "/extra-usage", description: "Configure extra usage to keep working when limits are hit",    category: .cost, behavior: .openURL("https://claude.ai/settings/usage")),
        .init(name: "/rate-limit-options", description: "Show options when rate limit is reached",               category: .cost, behavior: .openURL("https://claude.ai/admin-settings/usage")),
        .init(name: "/status",      description: "Show Claude Code status including version, model, account, API connectivity, and tool statuses", category: .cost, behavior: .navigate(.doctor)),
        .init(name: "/fewer-permission-prompts", description: "Scan your transcripts for common read-only Bash and MCP tool calls, then add a prioritized allowlist to project .claude/settings.json to reduce permission prompts.", category: .cost, behavior: .passthrough),

        // ---------- plan / hooks / agents / skills ----------
        .init(name: "/plan",       description: "Enable plan mode or view the current session plan",            category: .plan,   behavior: .passthrough),
        .init(name: "/hooks",      description: "View hook configurations for tool events",                     category: .hooks,  behavior: .navigate(.hooks)),
        .init(name: "/stop-hook",  description: "Set a session-only Stop hook with a quick prompt",             category: .hooks,  behavior: .insert("/stop-hook ")),
        .init(name: "/agents",     description: "Manage agent configurations",                                   category: .agents, behavior: .navigate(.agents)),
        .init(name: "/skills",     description: "List available skills",                                         category: .skills, behavior: .passthrough),
        .init(name: "/plugin",     description: "Manage Claude Code plugins",                                    category: .skills, behavior: .navigate(.plugins)),
        .init(name: "/reload-plugins", description: "Activate pending plugin changes in the current session",   category: .skills, behavior: .passthrough),
        .init(name: "/simplify",   description: "Review changed code for reuse, quality, and efficiency, then fix any issues found.", category: .skills, behavior: .passthrough),
        .init(name: "/memory",     description: "Edit Claude memory files",                                      category: .skills, behavior: .navigate(.memory)),
        .init(name: "/loops",      description: "List, create, and delete recurring loops and stop-hooks",      category: .skills, behavior: .navigate(.schedule)),
        .init(name: "/tasks",      description: "List and manage background tasks",                              category: .skills, behavior: .passthrough),

        // ---------- remote ----------
        .init(name: "/teleport",    description: "Resume a Claude Code session from claude.ai",                  category: .remote, behavior: .openURL("https://claude.ai/code")),
        .init(name: "/remote-env",  description: "Configure the default remote environment for teleport sessions", category: .remote, behavior: .insert("/remote-env ")),
        .init(name: "/session",     description: "Show remote session URL and QR code",                          category: .remote, behavior: .openURL("https://claude.ai/code/scheduled/")),
        .init(name: "/vim",         description: "Toggle between Vim and Normal editing modes",                  category: .advanced, behavior: .insert("/vim ")),

        // ---------- general / fun ----------
        .init(name: "/help",        description: "Show help and available commands",                             category: .general, behavior: .action(.openHelpDocs)),
        .init(name: "/stickers",    description: "Order Claude Code stickers",                                   category: .fun, behavior: .openURL("https://www.stickermule.com/claudecode")),
        .init(name: "/thinkback",   description: "Your 2025 Claude Code Year in Review",                         category: .fun, behavior: .passthrough),
        .init(name: "/thinkback-play", description: "Play the thinkback animation",                              category: .fun, behavior: .passthrough),
        .init(name: "/buddy",       description: "Pet your buddy companion",                                     category: .fun, behavior: .navigate(.buddy)),
        .init(name: "/trophies",    description: "View your Claude Elite trophies and unlock progress",          category: .fun, behavior: .navigate(.trophies)),
    ]

    /// All commands merged: built-ins + user skills from ~/.claude/{commands,skills}.
    @MainActor
    static func allWithUser() -> [SlashCommand] {
        var out = builtins
        let catalog = SkillCatalog.shared
        for entry in catalog.skills {
            let name = "/" + entry.name
            if out.contains(where: { $0.name == name }) { continue }
            out.append(.init(name: name,
                             description: entry.description.isEmpty ? "User skill" : entry.description,
                             category: .skills,
                             behavior: .insert("\(name) "),
                             isUser: true, path: entry.path))
        }
        for entry in catalog.plugins {
            let name = "/" + entry.name
            if out.contains(where: { $0.name == name }) { continue }
            out.append(.init(name: name,
                             description: entry.description.isEmpty ? "Plugin command" : entry.description,
                             category: .skills,
                             behavior: .insert("\(name) "),
                             isPlugin: true, path: entry.path))
        }
        return out.sorted { $0.name < $1.name }
    }

    /// Prefix filter mirroring the terminal's live autocomplete.
    @MainActor
    static func filtered(_ query: String) -> [SlashCommand] {
        let all = allWithUser()
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty || q == "/" { return all }
        let needle = q.hasPrefix("/") ? String(q.dropFirst()) : q
        return all.filter { cmd in
            let name = String(cmd.name.dropFirst()).lowercased()
            return name.contains(needle) || cmd.description.lowercased().contains(needle)
        }.sorted { a, b in
            let an = String(a.name.dropFirst()).lowercased()
            let bn = String(b.name.dropFirst()).lowercased()
            let ap = an.hasPrefix(needle), bp = bn.hasPrefix(needle)
            if ap != bp { return ap }
            return a.name < b.name
        }
    }

    @MainActor
    static func find(_ name: String) -> SlashCommand? {
        let needle = name.hasPrefix("/") ? name : "/\(name)"
        return allWithUser().first { $0.name == needle }
    }
}
