import SwiftUI
import AppKit

/// A generic, reusable launchpad for installing and onboarding ANY CLI coding
/// agent. The built-in entries are just seeds — the operator can add, edit, or
/// remove agents from the UI. Each agent is fully described by data:
///   • how to install it      (a shell command, streamed live)
///   • how to detect it        (a binary name / optional .app path)
///   • how to connect it to MCP (write a JSON config file, OR run a command,
///                               OR copy the config — `{{url}}`/`{{token}}`
///                               templated)
/// Custom agents persist to `agents.json`. Onboarding itself is agent-agnostic:
/// once an agent connects, the MCP server runs the same arrival→handshake→admit
/// flow regardless of which agent it is.
@MainActor
@Observable
final class AgentLaunchpad {
    static let shared = AgentLaunchpad()

    struct CatalogAgent: Identifiable, Codable, Equatable {
        var id: String
        var name: String
        var vendor: String
        var emoji: String
        var colorHex: String
        var blurb: String
        var installCommand: String
        var bin: String                 // detection: `command -v <bin>`
        var appPath: String?            // optional .app detection
        var versionFlag: String         // e.g. "--version"
        var docsURL: String
        var connectKind: String         // "file" | "command" | "copy"
        var connectFile: String?        // connectKind=file: path to merge
        var connectKey: String?         // connectKind=file: "url" | "httpUrl"
        var connectCommand: String?     // connectKind=command: `{{url}}`/`{{token}}`
        var builtin: Bool

        var color: Color { Color(hex: colorHex.isEmpty ? "E0A84B" : colorHex) }
    }

    struct InstallState: Equatable {
        var installed = false
        var version = ""
        var path = ""
        var connected = false
    }

    var agents: [CatalogAgent] = []
    var states: [String: InstallState] = [:]
    var detecting = false

    // Streaming install/connect console
    var consoleAgentId: String?
    var consoleTitle = ""
    var consoleCommand = ""
    var consoleText = ""
    var isRunning = false
    var lastExit: Int32?

    private var server: MCPHubServer { MCPHubServer.shared }
    var serverURL: String { server.baseURL }

    private var supportDir: URL {
        let url = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var storeURL: URL { supportDir.appendingPathComponent("agents.json") }

    // MARK: - Seeds (just defaults — fully editable)

    static let seeds: [CatalogAgent] = [
        .init(id: "cursor", name: "Cursor", vendor: "Cursor", emoji: "🖱️", colorHex: "3B82F6",
              blurb: "AI code editor + agent CLI (`cursor-agent`). Speaks MCP over HTTP.",
              installCommand: "curl https://cursor.com/install -fsS | bash",
              bin: "cursor-agent", appPath: "/Applications/Cursor.app", versionFlag: "--version",
              docsURL: "https://cursor.com",
              connectKind: "file", connectFile: "~/.cursor/mcp.json", connectKey: "url",
              connectCommand: nil, builtin: true),
        .init(id: "claude-code", name: "Claude Code", vendor: "Anthropic", emoji: "✶", colorHex: "D97757",
              blurb: "Anthropic's agentic coding CLI. Native MCP client.",
              installCommand: "curl -fsSL https://claude.ai/install.sh | bash",
              bin: "claude", appPath: nil, versionFlag: "--version",
              docsURL: "https://docs.anthropic.com/claude-code",
              connectKind: "command", connectFile: nil, connectKey: nil,
              connectCommand: "claude mcp add --transport http claudeelite {{url}} --header \"Authorization: Bearer {{token}}\"",
              builtin: true),
        .init(id: "codex", name: "Codex CLI", vendor: "OpenAI", emoji: "◆", colorHex: "10A37F",
              blurb: "OpenAI's coding agent CLI.",
              installCommand: "npm install -g @openai/codex",
              bin: "codex", appPath: nil, versionFlag: "--version",
              docsURL: "https://github.com/openai/codex",
              connectKind: "copy", connectFile: nil, connectKey: nil, connectCommand: nil, builtin: true),
        .init(id: "gemini", name: "Gemini CLI", vendor: "Google", emoji: "✦", colorHex: "4285F4",
              blurb: "Google's Gemini agent CLI.",
              installCommand: "npm install -g @google/gemini-cli",
              bin: "gemini", appPath: nil, versionFlag: "--version",
              docsURL: "https://github.com/google-gemini/gemini-cli",
              connectKind: "file", connectFile: "~/.gemini/settings.json", connectKey: "httpUrl",
              connectCommand: nil, builtin: true),
        .init(id: "qwen-code", name: "Qwen Code", vendor: "Qwen", emoji: "✷", colorHex: "615CED",
              blurb: "Alibaba's Qwen agentic coding CLI (Gemini fork). Native MCP client + inherits CLAUDE.md.",
              installCommand: "npm install -g @qwen-code/qwen-code",
              bin: "qwen", appPath: nil, versionFlag: "--version",
              docsURL: "https://github.com/QwenLM/qwen-code",
              connectKind: "file", connectFile: "~/.qwen/settings.json", connectKey: "httpUrl",
              connectCommand: nil, builtin: true)
    ]

    init() { load(); Task { await detectAll() } }

    func agent(_ id: String) -> CatalogAgent? { agents.first { $0.id == id } }

    // MARK: - Persistence + CRUD

    func load() {
        var list = Self.seeds
        if let data = try? Data(contentsOf: storeURL),
           let saved = try? JSONDecoder().decode([CatalogAgent].self, from: data) {
            // Seeds first (with any saved overrides applied), then custom agents.
            let savedById = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
            list = Self.seeds.map { savedById[$0.id].map { var s = $0; s.builtin = true; return s } ?? $0 }
            let seedIds = Set(Self.seeds.map { $0.id })
            list += saved.filter { !seedIds.contains($0.id) }
        }
        agents = list
    }

    /// Persist everything that differs from / extends the seeds (custom agents
    /// + edited built-ins).
    private func persist() {
        let seedById = Dictionary(uniqueKeysWithValues: Self.seeds.map { ($0.id, $0) })
        let toSave = agents.filter { a in
            guard let seed = seedById[a.id] else { return true }   // custom
            return seed != a                                       // edited builtin
        }
        if let data = try? JSONEncoder().encode(toSave) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    func addOrUpdate(_ a: CatalogAgent) {
        if let i = agents.firstIndex(where: { $0.id == a.id }) { agents[i] = a }
        else { agents.append(a) }
        persist()
        Task { await detect(a) }
    }

    func delete(_ a: CatalogAgent) {
        guard !a.builtin else { return }
        agents.removeAll { $0.id == a.id }
        states[a.id] = nil
        persist()
    }

    func resetBuiltin(_ a: CatalogAgent) {
        guard let seed = Self.seeds.first(where: { $0.id == a.id }) else { return }
        if let i = agents.firstIndex(where: { $0.id == a.id }) { agents[i] = seed }
        persist()
        Task { await detect(seed) }
    }

    func newDraft() -> CatalogAgent {
        CatalogAgent(id: "custom-\(UUID().uuidString.prefix(8).lowercased())",
                     name: "", vendor: "", emoji: "🤖", colorHex: "E0A84B", blurb: "",
                     installCommand: "", bin: "", appPath: nil, versionFlag: "--version",
                     docsURL: "", connectKind: "command", connectFile: nil, connectKey: "url",
                     connectCommand: "", builtin: false)
    }

    func duplicate(_ a: CatalogAgent) -> CatalogAgent {
        var copy = a
        copy.id = "custom-\(UUID().uuidString.prefix(8).lowercased())"
        copy.name = a.name.isEmpty ? "New agent" : "\(a.name) copy"
        copy.builtin = false
        return copy
    }

    // MARK: - Detection

    func detectAll() async {
        detecting = true
        for a in agents { await detect(a) }
        detecting = false
    }

    func detect(_ a: CatalogAgent) async {
        guard !a.bin.isEmpty || a.appPath != nil else { states[a.id] = InstallState(); return }
        let cmd = """
        B=$(command -v \(a.bin) 2>/dev/null)
        if [ -n "$B" ]; then echo "BIN:$B"; \(a.bin) \(a.versionFlag) 2>/dev/null | head -1
        elif [ -n "\(a.appPath ?? "")" ] && [ -d "\(a.appPath ?? "")" ]; then echo "APP:\(a.appPath ?? "")"; fi
        """
        let out = await Self.capture(cmd).out
        var st = states[a.id] ?? InstallState()
        st.installed = out.contains("BIN:") || out.contains("APP:")
        let lines = out.split(separator: "\n").map(String.init)
        st.path = lines.first { $0.hasPrefix("BIN:") || $0.hasPrefix("APP:") }?
            .replacingOccurrences(of: "BIN:", with: "").replacingOccurrences(of: "APP:", with: "") ?? ""
        st.version = lines.first { !$0.hasPrefix("BIN:") && !$0.hasPrefix("APP:") && !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        st.connected = await detectConnected(a)
        states[a.id] = st
    }

    private func detectConnected(_ a: CatalogAgent) async -> Bool {
        switch a.connectKind {
        case "file":
            return fileContains(a.connectFile ?? "", "claudeelite")
        case "command":
            if a.bin == "claude" { return await Self.capture("claude mcp list 2>/dev/null").out.contains("claudeelite") }
            return false
        default:
            return false
        }
    }

    // MARK: - Install / Connect (streaming)

    func install(_ a: CatalogAgent) {
        guard !isRunning, !a.installCommand.isEmpty else { return }
        startConsole(a, title: "Installing \(a.name)", command: a.installCommand)
    }

    func connect(_ a: CatalogAgent) {
        switch a.connectKind {
        case "file":
            let ctx = a.bin == "qwen" ? ["QWEN.md", "CLAUDE.md", "AGENTS.md"] : nil
            writeMCPJSON(path: a.connectFile ?? "", urlKey: a.connectKey ?? "url", contextFiles: ctx)
            markConnected(a)
        case "command":
            guard !isRunning else { return }
            let cmd = template(a.connectCommand ?? "")
            guard !cmd.isEmpty else { return }
            startConsole(a, title: "Connecting \(a.name) to ClaudeElite MCP", command: cmd)
        default: // copy
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(server.cursorConfigJSON(), forType: .string)
        }
    }

    private func startConsole(_ a: CatalogAgent, title: String, command: String) {
        consoleAgentId = a.id
        consoleTitle = title
        consoleCommand = command
        consoleText = "$ \(command)\n\n"
        lastExit = nil
        isRunning = true
        runStream(command) { [weak self] chunk in
            self?.consoleText += chunk
        } onExit: { [weak self] code in
            guard let self else { return }
            self.isRunning = false
            self.lastExit = code
            self.consoleText += "\n\n[process exited \(code)]\n"
            Task { await self.detect(a) }
        }
    }

    func openAgent(_ a: CatalogAgent) {
        if let p = a.appPath, FileManager.default.fileExists(atPath: p) {
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
        } else if let u = URL(string: a.docsURL), !a.docsURL.isEmpty {
            NSWorkspace.shared.open(u)
        }
    }

    func dismissConsole() {
        consoleAgentId = nil
        consoleText = ""
        lastExit = nil
    }

    private func markConnected(_ a: CatalogAgent) {
        var st = states[a.id] ?? InstallState()
        st.connected = true
        states[a.id] = st
    }

    private func template(_ s: String) -> String {
        s.replacingOccurrences(of: "{{url}}", with: server.baseURL)
         .replacingOccurrences(of: "{{token}}", with: server.token)
    }

    // MARK: - Config file writing

    private func writeMCPJSON(path: String, urlKey: String, contextFiles: [String]? = nil) {
        guard !path.isEmpty else { return }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = obj
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        servers["claudeelite"] = [
            urlKey: server.baseURL,
            "headers": ["Authorization": "Bearer \(server.token)"]
        ]
        root["mcpServers"] = servers
        if let ctx = contextFiles {
            root["contextFileName"] = ctx
            var context = root["context"] as? [String: Any] ?? [:]
            context["fileName"] = ctx
            root["context"] = context
        }
        if let out = try? JSONSerialization.data(withJSONObject: root,
                                                 options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: url, options: .atomic)
        }
    }

    private func fileContains(_ path: String, _ needle: String) -> Bool {
        guard !path.isEmpty else { return false }
        let p = (path as NSString).expandingTildeInPath
        guard let s = try? String(contentsOfFile: p, encoding: .utf8) else { return false }
        return s.contains(needle)
    }

    // MARK: - Process helpers

    private func runStream(_ command: String,
                           onChunk: @escaping (String) -> Void,
                           onExit: @escaping (Int32) -> Void) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", command]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { fh in
            let d = fh.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            Task { @MainActor in onChunk(s) }
        }
        p.terminationHandler = { proc in
            handle.readabilityHandler = nil
            Task { @MainActor in onExit(proc.terminationStatus) }
        }
        do { try p.run() } catch {
            Task { @MainActor in onChunk("failed to launch: \(error)\n"); onExit(-1) }
        }
    }

    nonisolated static func capture(_ command: String) async -> (out: String, code: Int32) {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", command]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            do { try p.run() } catch { return ("", Int32(-1)) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
        }.value
    }
}
