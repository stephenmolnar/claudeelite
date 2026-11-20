import Foundation
import SwiftUI

// MARK: - Claude models — every model the CLI accepts

struct ClaudeModel: Identifiable, Hashable {
    let id: String          // what --model accepts
    let displayName: String
    let family: Family
    let contextWindow: Int  // tokens
    let isFast: Bool
    let is1M: Bool
    let note: String?

    enum Family: String, CaseIterable { case mythos, opus, sonnet, haiku }

    /// The curated, hand-tuned catalog. `all` merges in any models the
    /// ChangelogStore auto-discovered from the live model list, so a freshly
    /// released model shows up in every picker without a code change.
    static let staticCatalog: [ClaudeModel] = [
        // Mythos-class (frontier)
        .init(id: "claude-fable-5", displayName: "Fable 5 (1M)",
              family: .mythos, contextWindow: 1_000_000, isFast: false, is1M: true,
              note: "Mythos-class · Max-included through 2026-06-22 · falls back to Opus 4.8 on refusal"),
        .init(id: "claude-mythos-5", displayName: "Mythos 5 (1M)",
              family: .mythos, contextWindow: 1_000_000, isFast: false, is1M: true,
              note: "Frontier · no safety classifiers · Project Glasswing partners only"),
        // Opus
        .init(id: "claude-opus-4-8[1m]", displayName: "Opus 4.8 (1M)",
              family: .opus, contextWindow: 1_000_000, isFast: false, is1M: true,
              note: "Newest Opus · 1M context"),
        .init(id: "claude-opus-4-8", displayName: "Opus 4.8",
              family: .opus, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Newest Opus · 200K · Fable 5 refusal fallback"),
        .init(id: "claude-opus-4-7[1m]", displayName: "Opus 4.7 (1M)",
              family: .opus, contextWindow: 1_000_000, isFast: false, is1M: true,
              note: "1M context window"),
        .init(id: "claude-opus-4-7", displayName: "Opus 4.7",
              family: .opus, contextWindow: 200_000, isFast: false, is1M: false,
              note: "200K context"),
        .init(id: "claude-opus-4-6", displayName: "Opus 4.6",
              family: .opus, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Supports /fast mode"),
        .init(id: "opus", displayName: "Opus (alias)",
              family: .opus, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Always the latest Opus"),
        // Sonnet
        .init(id: "claude-sonnet-4-6", displayName: "Sonnet 4.6",
              family: .sonnet, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Balanced speed + quality"),
        .init(id: "sonnet", displayName: "Sonnet (alias)",
              family: .sonnet, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Always the latest Sonnet"),
        // Haiku
        .init(id: "claude-haiku-4-5-20251001", displayName: "Haiku 4.5",
              family: .haiku, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Fastest · cheapest"),
        .init(id: "haiku", displayName: "Haiku (alias)",
              family: .haiku, contextWindow: 200_000, isFast: false, is1M: false,
              note: "Always the latest Haiku"),
    ]

    /// Static catalog plus auto-discovered models (deduped by id), sorted by
    /// family rank then newest-version first so the freshest frontier model
    /// (e.g. Opus 5.5) always sits at the top of its block.
    static var all: [ClaudeModel] {
        let existing = Set(staticCatalog.map { $0.id })
        let discovered = DiscoveredModels.shared.current
            .filter { !existing.contains($0.id) }
            .map { d -> ClaudeModel in
                ClaudeModel(
                    id: d.id,
                    displayName: d.displayName,
                    family: Family(rawValue: d.family) ?? .opus,
                    contextWindow: d.contextWindow,
                    isFast: false,
                    is1M: d.is1M,
                    note: d.note
                )
            }
        return (discovered + staticCatalog).sorted(by: pickerOrder)
    }

    /// Family rank for pickers: Opus is the flagship default, Mythos-class is
    /// specialty, so it drops to the bottom.
    private static func familyRank(_ f: Family) -> Int {
        switch f {
        case .opus:   return 0
        case .sonnet: return 1
        case .haiku:  return 2
        case .mythos: return 3
        }
    }

    /// Numeric sort key from an id. `claude-opus-5-5` → 5.05, `claude-opus-5` → 5.0,
    /// `claude-opus-4-7` → 4.07. Dateless aliases (`opus`, `sonnet`, `haiku`)
    /// return -1 so they sort to the bottom of their family.
    private static func versionKey(_ id: String) -> Double {
        guard id.hasPrefix("claude-") else { return -1 }
        let body = id.replacingOccurrences(of: "[1m]", with: "")
                     .replacingOccurrences(of: "claude-", with: "")
        var parts = body.split(separator: "-").map(String.init)
        if !parts.isEmpty { parts.removeFirst() } // drop family
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        let major = Double(parts.first ?? "0") ?? 0
        let minor = parts.count > 1 ? (Double(parts[1]) ?? 0) : 0
        return major + minor / 100
    }

    private static func pickerOrder(_ a: ClaudeModel, _ b: ClaudeModel) -> Bool {
        let fa = familyRank(a.family), fb = familyRank(b.family)
        if fa != fb { return fa < fb }
        let va = versionKey(a.id), vb = versionKey(b.id)
        if va != vb { return va > vb }
        if a.is1M != b.is1M { return a.is1M }
        return a.id < b.id
    }

    var color: Color {
        switch family {
        case .mythos: return Color(hex: "E5B441")
        case .opus:   return Theme.claudeOrange
        case .sonnet: return Color(hex: "9C7DEB")
        case .haiku:  return Color(hex: "5EC9D3")
        }
    }
}

// MARK: - Effort level (--effort)

enum EffortLevel: String, CaseIterable, Identifiable {
    case low, medium, high, xhigh, max
    var id: String { rawValue }
    var label: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "X-High"
        case .max: return "Max"
        }
    }
    var systemIcon: String {
        switch self {
        case .low: return "gauge.low"
        case .medium: return "gauge.medium"
        case .high: return "gauge.high"
        case .xhigh: return "flame"
        case .max: return "bolt.fill"
        }
    }
    var color: Color {
        switch self {
        case .low: return Theme.dimText
        case .medium: return Theme.info
        case .high: return Theme.success
        case .xhigh: return Theme.warning
        case .max: return Theme.claudeOrange
        }
    }
}

// MARK: - Permission mode (--permission-mode)

enum PermissionMode: String, CaseIterable, Identifiable {
    case `default` = "default"
    case acceptEdits = "acceptEdits"
    case auto = "auto"
    case dontAsk = "dontAsk"
    case plan = "plan"
    case bypassPermissions = "bypassPermissions"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .default: return "Default (ask every tool)"
        case .acceptEdits: return "Accept Edits"
        case .auto: return "Auto (classifier decides)"
        case .dontAsk: return "Don't Ask"
        case .plan: return "Plan Only"
        case .bypassPermissions: return "Bypass (⚠ dangerous)"
        }
    }
    var color: Color {
        switch self {
        case .default: return Theme.info
        case .acceptEdits: return Theme.success
        case .auto: return Color(hex: "9C7DEB")
        case .dontAsk: return Theme.warning
        case .plan: return Theme.claudeOrange
        case .bypassPermissions: return Theme.error
        }
    }
    var icon: String {
        switch self {
        case .default: return "questionmark.circle"
        case .acceptEdits: return "pencil.circle"
        case .auto: return "gearshape.2"
        case .dontAsk: return "forward.fill"
        case .plan: return "list.bullet.rectangle"
        case .bypassPermissions: return "exclamationmark.shield"
        }
    }
}

// MARK: - Output styles

enum OutputStyle: String, CaseIterable, Identifiable {
    case `default` = "default"
    case concise = "concise"
    case verbose = "verbose"
    case explanatory = "explanatory"
    case mentorship = "mentorship"
    case learning = "learning"
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

// MARK: - Built-in tool names (--tools / --allowedTools / --disallowedTools)

enum ClaudeTool: String, CaseIterable, Identifiable {
    case Task, AskUserQuestion, Bash, Edit, Glob, Grep, NotebookEdit, Read,
         Write, WebFetch, WebSearch, TodoWrite, Skill, ToolSearch,
         EnterPlanMode, ExitPlanMode, EnterWorktree, ExitWorktree,
         CronCreate, CronList, CronDelete, Monitor, RemoteTrigger,
         PushNotification, ScheduleWakeup, TaskOutput, TaskStop
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .Task, .TaskOutput, .TaskStop: return "person.2"
        case .AskUserQuestion: return "questionmark.bubble"
        case .Bash: return "terminal"
        case .Edit: return "pencil"
        case .Glob: return "doc.on.doc"
        case .Grep: return "magnifyingglass"
        case .NotebookEdit: return "book"
        case .Read: return "doc.text"
        case .Write: return "square.and.pencil"
        case .WebFetch, .WebSearch: return "globe"
        case .TodoWrite: return "checklist"
        case .Skill: return "sparkles"
        case .ToolSearch: return "wrench.and.screwdriver"
        case .EnterPlanMode, .ExitPlanMode: return "list.bullet.rectangle"
        case .EnterWorktree, .ExitWorktree: return "arrow.triangle.branch"
        case .CronCreate, .CronList, .CronDelete: return "clock.arrow.circlepath"
        case .Monitor: return "waveform"
        case .RemoteTrigger: return "antenna.radiowaves.left.and.right"
        case .PushNotification: return "bell.badge"
        case .ScheduleWakeup: return "alarm"
        }
    }
    var group: String {
        switch self {
        case .Read, .Write, .Edit, .NotebookEdit: return "File"
        case .Bash: return "Shell"
        case .Grep, .Glob: return "Search"
        case .WebFetch, .WebSearch: return "Web"
        case .Task, .TaskOutput, .TaskStop: return "Agents"
        case .Skill, .ToolSearch: return "Meta"
        case .TodoWrite, .AskUserQuestion: return "Chat"
        case .EnterPlanMode, .ExitPlanMode: return "Plan"
        case .EnterWorktree, .ExitWorktree: return "Git"
        case .CronCreate, .CronList, .CronDelete, .ScheduleWakeup, .Monitor, .RemoteTrigger, .PushNotification: return "Remote"
        }
    }
}

// MARK: - SessionConfig — every flag the CLI accepts, per-session

struct SessionConfig: Codable, Equatable {
    var model: String = "opus"
    /// When non-empty ("providerId:modelId", e.g. "xai:grok-4.3"), this thread
    /// is driven by a GUEST model instead of the Claude CLI. Each turn reads
    /// this live, so switching it mid-thread switches the agent on the next send.
    var guestModelKey: String = ""
    var effort: String = "medium"
    var permissionMode: String = "acceptEdits"
    var outputStyle: String = "default"
    var allowedTools: [String] = []
    var disallowedTools: [String] = []
    var addDirs: [String] = []
    var mcpConfigPath: String? = nil
    var strictMcpConfig: Bool = false
    var pluginDirs: [String] = []
    var bare: Bool = false
    var ide: Bool = false
    var worktree: Bool = false
    var worktreeName: String = ""
    var forkSession: Bool = false
    var fallbackModel: String = ""
    var systemPromptAppend: String = ""
    var systemPromptReplace: String = ""
    var maxBudgetUsd: Double = 0    // 0 = no cap
    var settingSources: [String] = []   // user, project, local
    var excludeDynamicSystemPromptSections: Bool = false
    var disableSlashCommands: Bool = false
    var includeHookEvents: Bool = true
    var name: String = ""
    var tmux: Bool = false
    var chrome: Bool = true
    var verbose: Bool = true
    var debug: String = ""               // empty = off; filter string
    var debugFile: String = ""
    var betas: [String] = []
    var dangerouslySkipPermissions: Bool = false
}
