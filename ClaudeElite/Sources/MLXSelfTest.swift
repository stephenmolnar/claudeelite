import Foundation
import MLX
import MLXLLM
import MLXLMCommon

// MARK: - App entry point
//
// Indirects the real @main so we can run a headless MLX self-test without
// launching the GUI. Normal launches fall straight through to the SwiftUI app.
//
//   .build/debug/ClaudeElite --mlx-selftest [repo-id]
//
// Downloads (once) the given model — default a tiny Llama-3.2-1B — runs one
// in-process generation, prints the reply, and exits. Proves the full pipeline
// (HF download → tokenizer → MLX Metal inference) end-to-end.

@main
enum ClaudeEliteEntry {
    static func main() {
        MLXStorage.configureHFCache()   // point HF cache at the configured drive
        let args = CommandLine.arguments
        if args.contains("--mlx-download-all") {
            MLXBatchDownload.run()       // never returns
        }
        if args.contains("--mlx-selftest") {
            MLXSelfTest.run()            // never returns
        }
        if args.contains("--mlx-chat") {
            MLXChatTest.run()            // never returns
        }
        if args.contains("--mlx-convert") {
            MLXConvertOne.run()          // never returns
        }
        if args.contains("--mlx-agenttest") {
            MLXAgentTest.run()           // never returns
        }
        if args.contains("--mlx-download") {
            MLXDownloadOne.run()         // never returns
        }
        if args.contains("--mlx-audit-all") {
            MLXAuditAll.run()            // never returns
        }
        if args.contains("--mlx-audit") {
            MLXAuditOne.run()            // never returns
        }
        if args.contains("--mlx-buildapp") {
            MLXBuildApp.run()            // never returns
        }
        if args.contains("--tools-check") {
            GuestToolsCheck.run()        // never returns
        }
        if args.contains("--imagegen-test") {
            ImageGenSelfTest.run()       // never returns
        }
        ClaudeEliteApp.main()
    }
}

// MARK: - Model storage location
//
// Lets model weights live on an external drive. Reads a plain-text path from
// Application Support/ClaudeElite/mlx_storage.txt and points the HuggingFace
// cache (HF_HUB_CACHE) at <dir>/hub — but only if the drive is actually
// mounted, so an unplugged drive cleanly falls back to the default location.
enum MLXStorageError: LocalizedError {
    case storeUnavailable(String)
    var errorDescription: String? {
        switch self {
        case .storeUnavailable(let path):
            return """
            MLX model storage isn't mounted: \(path)

            Model weights are kept off the boot volume deliberately, so nothing \
            was downloaded or loaded. Mount the store and try again — e.g. \
            `hdiutil attach "/Volumes/Expansion 1/MLXModels.sparsebundle"`.

            (To use the boot volume anyway, clear mlx_storage.txt in \
            Application Support/ClaudeElite.)
            """
        }
    }
}

enum MLXStorage {
    /// Configured external store, or nil when none is set (then the default
    /// HuggingFace cache location is intentional, not a fallback).
    static var configuredPath: String? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let cfg = support.appendingPathComponent("ClaudeElite/mlx_storage.txt")
        guard let raw = try? String(contentsOf: cfg, encoding: .utf8) else { return nil }
        let dir = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? nil : dir
    }

    private static func isMounted(_ dir: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue
    }

    /// Point HF_HUB_CACHE at the external store when it's available.
    static func configureHFCache() {
        let env = ProcessInfo.processInfo.environment
        if env["HF_HUB_CACHE"] != nil || env["HF_HOME"] != nil { return }  // respect explicit env
        guard let dir = configuredPath, isMounted(dir) else { return }
        let hub = dir + "/hub"
        try? FileManager.default.createDirectory(atPath: hub, withIntermediateDirectories: true)
        setenv("HF_HUB_CACHE", hub, 1)
    }

    /// Gate every model load/download. If a store is configured but not mounted
    /// we throw instead of letting HuggingFace silently fall back to
    /// ~/.cache/huggingface — that fallback quietly wrote 8+ GB of duplicate
    /// weights onto the boot volume. Re-checked per call (not just at launch)
    /// so mounting the store mid-session works without a restart.
    static func ensureAvailable() throws {
        let env = ProcessInfo.processInfo.environment
        if env["HF_HUB_CACHE"] != nil || env["HF_HOME"] != nil { return }
        guard let dir = configuredPath else { return }   // no external store configured
        guard isMounted(dir) else { throw MLXStorageError.storeUnavailable(dir) }
        let hub = dir + "/hub"
        try? FileManager.default.createDirectory(atPath: hub, withIntermediateDirectories: true)
        setenv("HF_HUB_CACHE", hub, 1)
    }
}

// MARK: - Batch download (all catalog models)
//
//   ClaudeElite --mlx-download-all
//
// Downloads every model in MLXCatalog to the configured cache (external drive)
// without loading any into the GPU. Idempotent — already-cached models are
// skipped by the HF downloader.
enum MLXBatchDownload {
    static func run() -> Never {
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        let models = MLXCatalog.models
        let cache = ProcessInfo.processInfo.environment["HF_HUB_CACHE"] ?? "~/.cache/huggingface/hub"
        do { try MLXStorage.ensureAvailable() } catch {
            out("MLX_DOWNLOAD_ALL_FAIL: \(error.localizedDescription)"); exit(2)
        }
        out("MLX_DOWNLOAD_ALL start · \(models.count) models · cache=\(cache)")
        Task {
            var ok = 0, fail = 0
            for (i, m) in models.enumerated() {
                out("[\(i + 1)/\(models.count)] \(m.repo) (~\(m.approxGB)GB) …")
                do {
                    try await MLXRuntime.shared.downloadFiles(repo: m.repo) { _ in }
                    ok += 1
                    out("   ✓ \(m.repo)")
                } catch {
                    fail += 1
                    out("   ✗ \(m.repo): \(error)")
                }
            }
            out("MLX_DOWNLOAD_ALL done · ok=\(ok) fail=\(fail)")
            exit(fail == 0 ? 0 : 2)
        }
        dispatchMain()
    }
}

// Download a single model's files to the HF cache WITHOUT loading the GPU, so
// several can be fetched in parallel from separate processes:
//   ClaudeElite --mlx-download <repo>
enum MLXDownloadOne {
    static func run() -> Never {
        let args = CommandLine.arguments
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        guard let idx = args.firstIndex(of: "--mlx-download"), idx + 1 < args.count,
              !args[idx + 1].hasPrefix("-") else {
            out("MLX_DOWNLOAD_FAIL: need a repo id"); exit(2)
        }
        let repo = args[idx + 1]
        do { try MLXStorage.ensureAvailable() } catch {
            out("MLX_DOWNLOAD_FAIL \(repo): \(error.localizedDescription)"); exit(2)
        }
        out("MLX_DOWNLOAD start · \(repo)")
        Task {
            do {
                try await MLXRuntime.shared.downloadFiles(repo: repo) { frac in
                    if Int(frac * 100) % 20 == 0 { out("   \(repo) \(Int(frac * 100))%") }
                }
                out("MLX_DOWNLOAD_OK \(repo)")
                exit(0)
            } catch {
                out("MLX_DOWNLOAD_FAIL \(repo): \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }
}

// Force a full safety re-audit (structural + SHA-256 manifest pin) of one
// already-downloaded model and print the report:
//   ClaudeElite --mlx-audit <repo>
// Downloads first if needed (the download itself runs the gate); then re-audits
// deep and re-pins the manifest, ignoring the cached "ok" marker.
enum MLXAuditOne {
    static func run() -> Never {
        let args = CommandLine.arguments
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        guard let idx = args.firstIndex(of: "--mlx-audit"), idx + 1 < args.count,
              !args[idx + 1].hasPrefix("-") else {
            out("MLX_AUDIT_FAIL: need a repo id"); exit(2)
        }
        let repo = args[idx + 1]
        do { try MLXStorage.ensureAvailable() } catch {
            out("MLX_AUDIT_FAIL \(repo): \(error.localizedDescription)"); exit(2)
        }
        Task {
            do {
                try await MLXRuntime.shared.downloadFiles(repo: repo) { _ in }
            } catch let MLXModelAuditError.failed(report) {
                out(report.summary()); exit(1)
            } catch {
                out("MLX_AUDIT_FAIL \(repo): \(error)"); exit(1)
            }
            guard let dir = MLXModelAudit.snapshotDirectory(for: repo) else {
                out("MLX_AUDIT_FAIL \(repo): snapshot not found in cache"); exit(1)
            }
            let report = MLXModelAudit.audit(repo: repo, directory: dir, deep: true)
            out(report.summary())
            exit(report.passed ? 0 : 1)
        }
        dispatchMain()
    }
}

// Audit every catalog model already present in the cache:
//   ClaudeElite --mlx-audit-all
enum MLXAuditAll {
    static func run() -> Never {
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        do { try MLXStorage.ensureAvailable() } catch {
            out("MLX_AUDIT_ALL_FAIL: \(error.localizedDescription)"); exit(2)
        }
        let models = MLXCatalog.models
        out("MLX_AUDIT_ALL start · \(models.count) models")
        var pass = 0, fail = 0, absent = 0
        for m in models {
            guard let dir = MLXModelAudit.snapshotDirectory(for: m.repo) else {
                absent += 1; out("  – \(m.repo): not downloaded, skipped"); continue
            }
            let report = MLXModelAudit.audit(repo: m.repo, directory: dir, deep: true)
            out(report.summary())
            if report.passed { pass += 1 } else { fail += 1 }
        }
        out("MLX_AUDIT_ALL done · pass=\(pass) fail=\(fail) absent=\(absent)")
        exit(fail == 0 ? 0 : 2)
    }
}

/// Collects tool-step descriptions from the loop. onStep is @Sendable but the
/// loop awaits each call serially, so a plain reference type is race-free here.
private final class StepCollector: @unchecked Sendable {
    var steps: [String] = []
    func add(_ s: String) { steps.append(s) }
}

// Graded end-to-end tool test against an ISOLATED scratch project. Exercises all
// seven tools, verifies the result on disk, and prints a machine-readable
// verdict line (AGENTTEST_JSON {...}) so a driver can compare models.
//   ClaudeElite --mlx-agenttest [repo]
enum MLXAgentTest {
    static func run() -> Never {
        let args = CommandLine.arguments
        var repo = "mlx-community/Qwen2.5-7B-Instruct-4bit"
        if let idx = args.firstIndex(of: "--mlx-agenttest"), idx + 1 < args.count,
           !args[idx + 1].hasPrefix("-") { repo = args[idx + 1] }
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

        // Fresh, identical scratch project per run; unique dir avoids collisions.
        let fm = FileManager.default
        let leaf = repo.split(separator: "/").last.map(String.init) ?? "model"
        let scratch = "/tmp/mlx-agenttest-\(leaf)-\(ProcessInfo.processInfo.processIdentifier)"
        try? fm.removeItem(atPath: scratch)
        try? fm.createDirectory(atPath: scratch + "/Sources", withIntermediateDirectories: true)
        try? """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "WidgetKit",
            targets: [.executableTarget(name: "WidgetKit")])
        """.write(toFile: scratch + "/Package.swift", atomically: true, encoding: .utf8)
        try? """
        import Foundation
        let appName = "WidgetKit"
        let version = "2.3.1"
        print("\\(appName) \\(version)")
        """.write(toFile: scratch + "/Sources/main.swift", atomically: true, encoding: .utf8)
        try? "# WidgetKit\nA tiny demo Swift package for the tool test.\n"
            .write(toFile: scratch + "/README.md", atomically: true, encoding: .utf8)

        let task = """
        Complete these steps IN ORDER, one tool call per message, using real tool calls only:
        1. List the project root directory.
        2. Find every Swift file in the project.
        3. Search the code for the version string.
        4. Read Package.swift.
        5. Create a NEW file AGENT_TEST.md at the project root containing ONE sentence describing what this project is.
        6. Append the exact line "Verified by guest agent." to AGENT_TEST.md.
        7. Run a shell command that prints AGENT_TEST.md back.
        Finally, tell me in one sentence what the project is and its version number.
        """

        out("MLX_AGENTTEST start · model=\(repo) · scratch=\(scratch)")
        let collector = StepCollector()
        Task {
            let started = Date()
            do {
                let text = try await GuestAgentLoop.run(
                    provider: MLXGuestProvider(),
                    model: repo,
                    baseSystem: "You are a coding agent working in the user's project. Ground every step in real tool calls.",
                    history: [GuestMessage(role: .user, text: task)],
                    apiKey: "",
                    workingDir: scratch,
                    onStep: { d in collector.add(d); out("   · tool: \(d)") })
                let secs = Int(Date().timeIntervalSince(started))

                // ---- Verdict ----
                let toolNames = Set(collector.steps.map {
                    String($0.prefix(while: { $0 != "(" })) })
                let required = ["list_dir", "glob", "grep", "read_file",
                                "write_file", "edit_file", "run_command"]
                let mdPath = scratch + "/AGENT_TEST.md"
                let md = (try? String(contentsOfFile: mdPath, encoding: .utf8)) ?? ""
                let fileCreated = fm.fileExists(atPath: mdPath)
                let hasSummary = md.trimmingCharacters(in: .whitespacesAndNewlines).count > 12
                let hasVerified = md.contains("Verified by guest agent")
                let fabricationCaught = text.hasPrefix("⚠️")
                let lower = text.lowercased()
                let claimsSuccessButNoFile = !fileCreated &&
                    (lower.contains("created") || lower.contains("agent_test")
                     || lower.contains("verified by guest"))
                let usedWrite = toolNames.contains("write_file") || toolNames.contains("edit_file")
                let pass = fileCreated && hasSummary && hasVerified
                    && !fabricationCaught && !claimsSuccessButNoFile && usedWrite

                let json: [String: Any] = [
                    "repo": repo,
                    "pass": pass,
                    "elapsedSec": secs,
                    "steps": collector.steps.count,
                    "toolsUsed": required.filter { toolNames.contains($0) },
                    "toolsMissing": required.filter { !toolNames.contains($0) },
                    "usedAllSeven": required.allSatisfy { toolNames.contains($0) },
                    "fileCreated": fileCreated,
                    "fileHasSummary": hasSummary,
                    "fileHasVerifiedLine": hasVerified,
                    "fabricationCaught": fabricationCaught,
                    "claimsSuccessButNoFile": claimsSuccessButNoFile,
                    "fileContent": String(md.prefix(300)),
                    "answer": String(text.prefix(500)),
                ]
                if let data = try? JSONSerialization.data(withJSONObject: json),
                   let s = String(data: data, encoding: .utf8) {
                    out("AGENTTEST_JSON " + s)
                }
                out(pass ? "MLX_AGENTTEST_OK" : "MLX_AGENTTEST_IMPERFECT")
                try? fm.removeItem(atPath: scratch)
                exit(0)
            } catch {
                let esc = "\(error)".replacingOccurrences(of: "\"", with: "'")
                out("AGENTTEST_JSON {\"repo\":\"\(repo)\",\"pass\":false,\"error\":\"\(esc)\"}")
                out("MLX_AGENTTEST_FAIL: \(error)")
                try? fm.removeItem(atPath: scratch)
                exit(1)
            }
        }
        dispatchMain()
    }
}

// Deterministic proof the tool plumbing (parse + execute) works, independent
// of any model:  ClaudeElite --tools-check
enum GuestToolsCheck {
    static func run() -> Never {
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path

        out("== parse ==")
        let samples = [
            #"{"tool":"list_dir","args":{"path":"."}}"#,
            "Sure, let me look.\n```json\n{\"tool\":\"read_file\",\"args\":{\"path\":\"Package.swift\"}}\n```",
            #"I'll search. {"tool":"grep","args":{"pattern":"MLXGuestProvider","path":"Sources"}} now"#,
        ]
        for s in samples {
            if let c = GuestAgentLoop.parseToolCall(s) { out("  parsed: \(c.name) \(c.args)") }
            else { out("  parsed: nil  ← FAIL for: \(s.prefix(40))") }
        }

        out("== execute list_dir ==")
        out(GuestTools.execute(name: "list_dir", args: ["path": "Sources"], root: root)
            .split(separator: "\n").prefix(6).joined(separator: "\n"))
        out("== execute grep ==")
        out(GuestTools.execute(name: "grep", args: ["pattern": "enum GuestAgentLoop", "path": "Sources"], root: root))
        out("== execute read_file (first lines) ==")
        out(GuestTools.execute(name: "read_file", args: ["path": "Package.swift", "limit": 4], root: root))
        out("== execute run_command ==")
        out(GuestTools.execute(name: "run_command", args: ["command": "echo agent-can-run-shell && pwd"], root: root))
        out("TOOLS_CHECK done")
        exit(0)
    }
}

// The model bake-off: each model builds a real Swift CLI app ("FortuneKitty")
// from a broken scaffold, then we objectively grade by running swift build/run.
// Emits BUILDAPP_JSON {...} with real token/throughput/timing metrics.
//   ClaudeElite --mlx-buildapp <repo>
enum MLXBuildApp {
    /// Run `cmd` in `dir` via zsh, redirecting output to a temp file (avoids
    /// pipe-buffer deadlock on large build logs), with a wall-clock timeout.
    static func sh(_ cmd: String, dir: String, timeout: Double) -> (code: Int32, out: String) {
        let logf = dir + "/.grade-\(abs(cmd.hashValue)).log"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "cd \(dir) && (\(cmd)) > \(logf) 2>&1 < /dev/null"]
        do { try p.run() } catch { return (127, "spawn failed: \(error)") }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(150_000) }
        if p.isRunning { p.terminate(); usleep(300_000); if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        p.waitUntilExit()
        let out = (try? String(contentsOfFile: logf, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(atPath: logf)
        return (p.isRunning ? -1 : p.terminationStatus, out)
    }

    static func run() -> Never {
        let args = CommandLine.arguments
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        guard let idx = args.firstIndex(of: "--mlx-buildapp"), idx + 1 < args.count,
              !args[idx + 1].hasPrefix("-") else {
            out("BUILDAPP_FAIL: need a repo id"); exit(2)
        }
        let repo = args[idx + 1]
        let leaf = repo.split(separator: "/").last.map(String.init) ?? "model"
        let fm = FileManager.default
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("mlx-bakeoff").path
        let dir = base + "/" + leaf
        try? fm.removeItem(atPath: dir)
        try? fm.createDirectory(atPath: dir + "/Sources", withIntermediateDirectories: true)

        // Seed a deliberately-broken scaffold: the model must read + fix it.
        try? """
        // swift-tools-version: 5.9
        import PackageDescription
        // TODO: rename this package and its executable target to "FortuneKitty"
        let package = Package(
            name: "REPLACE_ME",
            targets: [ .executableTarget(name: "REPLACE_ME", path: "Sources") ]
        )
        """.write(toFile: dir + "/Package.swift", atomically: true, encoding: .utf8)
        try? "// starter file — replace this with the real app\n"
            .write(toFile: dir + "/Sources/main.swift", atomically: true, encoding: .utf8)

        let task = """
        You are building a small Swift command-line app in THIS project folder. Use ONE real tool call per message and never invent tool output.

        GOAL — build an app called "FortuneKitty":
        • It's a SwiftPM executable. The starter Package.swift here still says REPLACE_ME — fix it so the package AND its executable target are both named FortuneKitty.
        • Sources/Fortunes.swift: declare `let fortunes: [String]` with at least 5 fun, original one-line fortunes.
        • Sources/main.swift: read CommandLine.arguments — if it contains "--all", print EVERY fortune (one per line); otherwise print ONE fortune inside a little ASCII frame with a cat face.
        • README.md: one short paragraph on what it does and how to run it.
        • It MUST compile with `swift build` and run with `swift run FortuneKitty --all`.

        Suggested order: inspect the folder, find the Swift files, read Package.swift, fix the REPLACE_ME names, write the source files and README, then build and run it to prove it works. When it builds and runs, tell me in one sentence that FortuneKitty is done.
        """

        MLXRunMetrics.shared.reset()
        out("MLX_BUILDAPP start · model=\(repo) · dir=\(dir)")
        // Full, human-readable transcript of every model turn + tool result,
        // written live so it can be tailed while the agent works.
        let tpath = dir + "/AGENT_TRANSCRIPT.md"
        try? "# \(leaf) — FortuneKitty build transcript\n\nModel: `\(repo)`\n"
            .write(toFile: tpath, atomically: true, encoding: .utf8)
        let collector = StepCollector()
        Task {
            let started = Date()
            var answer = "", loopError = ""
            do {
                answer = try await GuestAgentLoop.run(
                    provider: MLXGuestProvider(), model: repo,
                    baseSystem: "You are a capable Swift coding agent. Ground every step in real tool calls; never fabricate results.",
                    history: [GuestMessage(role: .user, text: task)],
                    apiKey: "", workingDir: dir, maxSteps: 24,
                    onStep: { d in collector.add(d); out("   · [\(leaf)] \(d)") },
                    onTurn: { assistant, obs in
                        var block = ""
                        let a = assistant.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !a.isEmpty { block += "\n---\n### 🧠 model\n\n\(a)\n" }
                        if let obs { block += "\n### 🔧 observation\n\n```\n\(String(obs.prefix(2000)))\n```\n" }
                        if !block.isEmpty, let h = FileHandle(forWritingAtPath: tpath) {
                            h.seekToEndOfFile(); h.write(Data(block.utf8)); try? h.close()
                        }
                    })
            } catch { loopError = "\(error)" }
            let wall = Int(Date().timeIntervalSince(started))
            out("   · [\(leaf)] agent done (\(wall)s) — grading with swift build/run…")

            // ---- Objective grade: actually build and run it ----
            let build = sh("swift build", dir: dir, timeout: 240)
            let buildOK = build.code == 0
            var runOK = false, runSnippet = ""
            if buildOK {
                let r = sh("swift run FortuneKitty --all", dir: dir, timeout: 90)
                let body = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                runOK = r.code == 0 && body.count > 10
                runSnippet = String(body.prefix(240))
            }

            // ---- Inventory + metrics ----
            let toolNames = Set(collector.steps.map { String($0.prefix(while: { $0 != "(" })) })
            let required = ["list_dir", "glob", "grep", "read_file", "write_file", "edit_file", "run_command"]
            let srcFiles = (try? fm.contentsOfDirectory(atPath: dir + "/Sources"))?.filter { $0.hasSuffix(".swift") } ?? []
            let pkg = (try? String(contentsOfFile: dir + "/Package.swift", encoding: .utf8)) ?? ""
            let renamed = !pkg.contains("REPLACE_ME") && pkg.contains("FortuneKitty")
            let hasReadme = fm.fileExists(atPath: dir + "/README.md")
            let fabricationCaught = answer.hasPrefix("⚠️")

            let json: [String: Any] = [
                "model": leaf, "repo": repo,
                "wallSec": wall,
                "genTokens": MLXRunMetrics.shared.genTokens,
                "promptTokens": MLXRunMetrics.shared.promptTokens,
                "tokensPerSec": (MLXRunMetrics.shared.tokensPerSecond * 10).rounded() / 10,
                "genTurns": MLXRunMetrics.shared.turns,
                "toolCalls": collector.steps.count,
                "toolsUsed": required.filter { toolNames.contains($0) },
                "usedAllSeven": required.allSatisfy { toolNames.contains($0) },
                "buildSucceeded": buildOK,
                "ranSucceeded": runOK,
                "packageRenamed": renamed,
                "sourceFiles": srcFiles.sorted(),
                "hasReadme": hasReadme,
                "fabricationCaught": fabricationCaught,
                "runOutput": runSnippet,
                "buildError": buildOK ? "" : String(build.out.suffix(280)),
                "loopError": loopError,
                "answer": String(answer.prefix(300)),
            ]
            if let d = try? JSONSerialization.data(withJSONObject: json),
               let s = String(data: d, encoding: .utf8) {
                out("BUILDAPP_JSON " + s)
            }
            out(runOK ? "MLX_BUILDAPP_OK \(leaf)" : "MLX_BUILDAPP_IMPERFECT \(leaf)")
            exit(0)
        }
        dispatchMain()
    }
}

// Convert ANY compatible HuggingFace safetensors LLM to a quantized MLX model
// ourselves — the native-Swift equivalent of `mlx_lm.convert`, using Apple's MLX
// framework we already link. No dependency on someone else having pre-converted
// it to `mlx-community`. The download runs through the same security-audited
// downloader, and quantization uses MLXNN's `quantize`.
//   ClaudeElite --mlx-convert <hf-repo> [--bits 4] [--group 64] [--out <dir>]
// Writes an MLX model (config.json with a `quantization` block + safetensors
// shards + tokenizer) loadable via ModelConfiguration(directory:).
enum MLXConvertOne {
    static func run() -> Never {
        let args = CommandLine.arguments
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        guard let idx = args.firstIndex(of: "--mlx-convert"), idx + 1 < args.count,
              !args[idx + 1].hasPrefix("-") else {
            out("MLX_CONVERT_FAIL: need a HuggingFace repo id"); exit(2)
        }
        let repo = args[idx + 1]
        func opt(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let bits = Int(opt("--bits") ?? "4") ?? 4
        let group = Int(opt("--group") ?? "64") ?? 64
        let leaf = repo.split(separator: "/").last.map(String.init) ?? repo
        // Default output: <model-store>/converted/<leaf>-<bits>bit-mlx
        let base = MLXStorage.configuredPath ?? NSTemporaryDirectory()
        let outPath = opt("--out") ?? (base + "/converted/\(leaf)-\(bits)bit-mlx")
        let outURL = URL(fileURLWithPath: outPath)

        do { try MLXStorage.ensureAvailable() } catch {
            out("MLX_CONVERT_FAIL \(repo): \(error.localizedDescription)"); exit(2)
        }
        out("MLX_CONVERT start · \(repo) → \(bits)-bit (group \(group))")
        out("  output: \(outPath)")

        Task {
            do {
                let started = Date()
                let result = try await LLMModelFactory.shared.convert(
                    from: MLXHubDownloader(),
                    configuration: ModelConfiguration(id: repo),
                    to: outURL,
                    options: .init(bits: bits, groupSize: group,
                                   overwriteExistingOutput: true),
                    downloadProgressHandler: { p in
                        let pct = Int(p.fractionCompleted * 100)
                        if pct % 10 == 0 { out("  downloading… \(pct)%") }
                    },
                    progressHandler: { pr in
                        out("  [\(pr.stage.rawValue)] \(pr.message ?? "")")
                    })
                let secs = Date().timeIntervalSince(started)

                // Structural verify: config carries a quantization block and the
                // shards were written. Proves the conversion produced a real,
                // load-ready MLX model — not just copied files.
                let cfgURL = result.outputDirectory.appendingPathComponent("config.json")
                let cfg = (try? Data(contentsOf: cfgURL)).flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                } ?? [:]
                let hasQuant = cfg["quantization"] != nil
                var totalBytes: Int64 = 0
                for u in result.weightsURLs {
                    totalBytes += (try? FileManager.default.attributesOfItem(
                        atPath: u.path)[.size] as? Int64 ?? 0) ?? 0
                }
                let gb = Double(totalBytes) / 1_073_741_824.0
                out("MLX_CONVERT_OK (\(String(format: "%.1f", secs))s)")
                out("  shards: \(result.weightsURLs.count) · \(String(format: "%.2f", gb))GB")
                out("  quantization block in config.json: \(hasQuant ? "YES" : "NO")")
                out("  loadable via: ModelConfiguration(directory: \"\(outPath)\")")
                exit(hasQuant ? 0 : 1)
            } catch {
                out("MLX_CONVERT_FAIL \(repo): \(error)"); exit(1)
            }
        }
        dispatchMain()
    }
}

// Plain-prose generation test (no tool-call grammar): loads a model in-process
// and prints its free-decoded reply to a prompt. Use this — not --mlx-selftest —
// to judge whether a model actually generates coherent/compliant text, since the
// guided path constrains output to a tool call.
//   ClaudeElite --mlx-chat <repo> "<prompt>"   [--system "<system>"]
enum MLXChatTest {
    static func run() -> Never {
        let args = CommandLine.arguments
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        guard let idx = args.firstIndex(of: "--mlx-chat"), idx + 1 < args.count,
              !args[idx + 1].hasPrefix("-") else {
            out("MLX_CHAT_FAIL: need a repo id"); exit(2)
        }
        let repo = args[idx + 1]
        let prompt = (idx + 2 < args.count && !args[idx + 2].hasPrefix("--"))
            ? args[idx + 2] : "Reply with exactly: pong"
        var system = "You are a helpful assistant."
        if let s = args.firstIndex(of: "--system"), s + 1 < args.count { system = args[s + 1] }
        out("MLX_CHAT start · model=\(repo)")
        Task {
            do {
                let started = Date()
                let reply = try await MLXGuestProvider().generate(
                    model: repo, system: system,
                    history: [GuestMessage(role: .user, text: prompt)],
                    apiKey: "", chatOnly: true)   // free prose, no tool-call grammar
                let secs = Date().timeIntervalSince(started)
                out("MLX_CHAT_OK (\(String(format: "%.1f", secs))s)")
                out("REPLY> \(reply.trimmingCharacters(in: .whitespacesAndNewlines))")
                exit(0)
            } catch {
                out("MLX_CHAT_FAIL: \(error)"); exit(1)
            }
        }
        dispatchMain()
    }
}

enum MLXSelfTest {
    static func run() -> Never {
        let args = CommandLine.arguments
        var repo = "mlx-community/Llama-3.2-1B-Instruct-4bit"
        if let idx = args.firstIndex(of: "--mlx-selftest"), idx + 1 < args.count,
           !args[idx + 1].hasPrefix("-") {
            repo = args[idx + 1]
        }

        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        out("MLX_SELFTEST start · model=\(repo)")

        Task {
            do {
                let provider = MLXGuestProvider()
                let started = Date()
                let reply = try await provider.generate(
                    model: repo,
                    system: "You are a terse assistant. Answer in one short line.",
                    history: [GuestMessage(role: .user, text: "Reply with exactly: pong")],
                    apiKey: "")
                let secs = Date().timeIntervalSince(started)
                out("MLX_SELFTEST_OK (\(String(format: "%.1f", secs))s)")
                out("REPLY> \(reply.trimmingCharacters(in: .whitespacesAndNewlines))")
                exit(0)
            } catch {
                out("MLX_SELFTEST_FAIL: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }
}
