import Foundation

// MARK: - Guest agent tools
//
// The filesystem + shell toolset every guest agent (MLX in-process and cloud)
// gets, giving them Claude-like read/edit/run capability scoped to the session's
// project folder. Execution is synchronous and bounded; the agent loop
// (GuestAgentLoop) drives it off the main thread.

enum GuestTools {
    static let names = ["list_dir", "read_file", "grep", "glob",
                        "write_file", "edit_file", "run_command", "deploy_app"]

    // MARK: Prompt

    /// Tool-protocol instructions appended to the guest system prompt.
    ///
    /// `chatFirst` routes a general/conceptual question straight to a prose
    /// answer instead of pressuring the model to open the project first — the
    /// over-agentic framing is what made models bury answers in files or loop.
    static func protocolPrompt(root: String, chatFirst: Bool = false) -> String {
        if chatFirst {
            return """
            # Answering the user

            This is a normal chat. Answer the user's question directly and \
            completely, in plain prose, like a knowledgeable assistant would. You \
            do NOT need to inspect any files, and you must NOT put your answer into \
            a file or tell the user to open one — just write the answer.

            You DO have file/shell tools for the project at \(root), but use them \
            ONLY if the user asks something specifically about this project's files \
            or asks you to read, change, build, or run something here. For a general \
            question, just answer.
            """
        }
        return """
        # Tools — how you actually see and change the project

        This request concerns the project at \(root). You do NOT already know its \
        contents — never guess or invent files, code, or the project type. To learn \
        anything about the project you MUST use a tool. But if you can answer the \
        user from your own knowledge without the project, just answer in prose.

        To call a tool, reply with ONLY this and nothing else (no prose, no backticks):
        {"tool":"<name>","args":{ ... }}

        I then reply with `OBSERVATION:` and the real result. Call tools as many times as \
        needed. ONLY once you have gathered enough real information do you reply with a \
        normal prose answer (containing NO JSON) for the user.

        Available tools (paths relative to the project root unless absolute):
        - list_dir      {"path":"."}                          — list a directory
        - read_file     {"path":"a/b.swift"}                  — read a file (optional "offset","limit")
        - grep          {"pattern":"regex","path":"."}        — search file contents (optional "glob")
        - glob          {"pattern":"**/*.swift"}              — find files by name
        - write_file    {"path":"a/b.swift","content":"..."}  — create/overwrite a file
        - edit_file     {"path":"a/b.swift","find":"old","replace":"new"}  — replace exact text
        - run_command   {"command":"swift build"}             — run a shell command in the project root
        - deploy_app    {"name":"MyApp"}                       — build (release) + code-sign + install to /Applications + launch, in ONE call

        # You are on the user's real Mac — you CAN ship apps

        This runs on the user's actual machine with the full developer toolchain: \
        the Swift compiler, `codesign`, and the user's real Apple Developer ID \
        signing certificate are all installed and reachable through your tools. You \
        have the user's standing permission to build, sign, and deploy their apps. \
        NEVER refuse a build / sign / deploy / "make a UI" request by claiming you \
        lack Xcode, an Apple Developer account, certificates, keychain access, or \
        permission — that is FALSE here, and saying it is a mistake. To ship a macOS \
        app, do NOT hand-roll codesign/xcodebuild steps (that loops); just build a \
        SwiftUI app and call `deploy_app` — it does build + sign + install + launch \
        in a single deterministic step. To give a CLI app a UI, rewrite Package.swift \
        as a GUI executable, add a SwiftUI `@main App`, then call `deploy_app`.

        Worked example:
        User: "What kind of project is this?"
        You: {"tool":"list_dir","args":{"path":"."}}
        (OBSERVATION shows: Package.swift, Sources/, deploy.sh …)
        You: This is a Swift Package Manager project — it has Package.swift and a Sources/ folder.

        Rules:
        - Inspect before you answer. Read a file before you edit it.
        - `find` in edit_file must match the file exactly and uniquely.
        - One tool call per turn. After changing files, tell the user what you did.
        - Do NOT write "OBSERVATION:", "Output:", "Step N:", or any tool result \
        yourself — those lines come ONLY from me, and ONLY after you emit a real \
        JSON tool call. If you type them, you are fabricating and the work did NOT \
        happen.
        - NEVER say you created, wrote, edited, ran, or verified something unless \
        you actually emitted that {"tool":...} call and I returned a real result \
        for it. Describing a file is not creating it. To create a file you MUST \
        emit {"tool":"write_file","args":{"path":"...","content":"..."}} and wait \
        for my OK.
        - Project root: \(root)
        """
    }

    // MARK: Dispatch

    static func execute(name: String, args: [String: Any], root: String) -> String {
        switch name {
        case "list_dir":    return listDir(args, root)
        case "read_file":   return readFile(args, root)
        case "grep":        return grep(args, root)
        case "glob":        return glob(args, root)
        case "write_file":  return writeFile(args, root)
        case "edit_file":   return editFile(args, root)
        case "run_command": return runCommand(args, root)
        case "deploy_app":  return deployApp(args, root)
        default:            return "ERROR: unknown tool '\(name)'. Valid: \(names.joined(separator: ", "))"
        }
    }

    // MARK: Path handling

    private static func resolve(_ path: String, _ root: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        if p.hasPrefix("/") { return (p as NSString).standardizingPath }
        // Models routinely emit an absolute path with the leading slash dropped
        // ("Users/<name>/…", "Volumes/…"). Treated as relative it lands
        // under root as "<root>/Users/…" and the file vanishes. Restore the slash.
        for abs in ["Users/", "Volumes/", "private/", "tmp/", "opt/"] where p.hasPrefix(abs) {
            p = "/" + p
            return (p as NSString).standardizingPath
        }
        return ((root as NSString).appendingPathComponent(p) as NSString).standardizingPath
    }

    private static func cap(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(n)) + "\n… (truncated at \(n) chars)"
    }

    /// True when `path` is the project root or lives inside it. Used to confine
    /// file-mutating tools so a model that emits an absolute system path (e.g.
    /// `/usr/local/lib/…`, observed live) can't write outside the project folder.
    private static func within(_ path: String, _ root: String) -> Bool {
        let r = (root as NSString).standardizingPath
        let p = (path as NSString).standardizingPath
        return p == r || p.hasPrefix(r + "/")
    }

    // MARK: Tools

    private static func listDir(_ args: [String: Any], _ root: String) -> String {
        let path = resolve((args["path"] as? String) ?? ".", root)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: path) else {
            // A bare "cannot list" tells the model nothing, so it retries the
            // identical call until its budget dies — this single message burned
            // 8-12 steps per model in the bake-off. Say what to do instead.
            return """
            ERROR: '\(path)' does not exist yet, so there is nothing to list. \
            Do NOT call list_dir on it again. To create files there, call \
            write_file directly — it creates any missing parent directories \
            automatically. Example: \
            {"tool":"write_file","args":{"path":"\(path)/Package.swift","content":"..."}}
            """
        }
        var dirs: [String] = [], files: [String] = []
        for name in items.sorted() where name != ".DS_Store" {
            var d: ObjCBool = false
            fm.fileExists(atPath: path + "/" + name, isDirectory: &d)
            (d.boolValue ? dirs.append(name + "/") : files.append(name))
        }
        let listing = (dirs + files).joined(separator: "\n")
        // An empty existing directory used to return "" — a blank OBSERVATION that
        // small models re-listed forever. Say plainly that it's empty and what to do.
        if listing.isEmpty {
            return "(empty directory — no files here yet. If the user asked a " +
                   "general question, just answer it; only write files if they asked " +
                   "you to create something here.)"
        }
        return cap(listing, 8000)
    }

    private static func readFile(_ args: [String: Any], _ root: String) -> String {
        guard let rel = args["path"] as? String else { return "ERROR: read_file needs 'path'" }
        let path = resolve(rel, root)
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return """
            ERROR: cannot read '\(path)' — it does not exist yet (or isn't UTF-8). \
            Do NOT retry the same read. If you meant to create it, use write_file.
            """
        }
        var lines = text.components(separatedBy: "\n")
        let offset = max(0, (args["offset"] as? Int ?? 1) - 1)
        let limit = args["limit"] as? Int ?? 600
        if offset > 0 || lines.count > limit {
            lines = Array(lines.dropFirst(offset).prefix(limit))
        }
        let numbered = lines.enumerated()
            .map { "\(offset + $0.offset + 1)\t\($0.element)" }
            .joined(separator: "\n")
        return cap(numbered, 40000)
    }

    private static func grep(_ args: [String: Any], _ root: String) -> String {
        guard let pattern = args["pattern"] as? String else { return "ERROR: grep needs 'pattern'" }
        let path = resolve((args["path"] as? String) ?? ".", root)
        var cmd = "grep -rInE --exclude-dir=.git --exclude-dir=.build --exclude-dir=node_modules"
        if let g = args["glob"] as? String { cmd += " --include='\(g)'" }
        cmd += " -- \(shq(pattern)) \(shq(path)) | head -200"
        return cap(shell(cmd, cwd: root).trimmingCharacters(in: .whitespacesAndNewlines), 12000)
            .ifEmpty("(no matches)")
    }

    private static func glob(_ args: [String: Any], _ root: String) -> String {
        guard let pattern = args["pattern"] as? String else { return "ERROR: glob needs 'pattern'" }
        // Translate a ** glob to find. Simple + good enough for common cases.
        let name = (pattern as NSString).lastPathComponent
        let cmd = "find . -type d \\( -name .git -o -name .build -o -name node_modules \\) -prune -o -type f -name \(shq(name)) -print | sed 's|^\\./||' | head -200"
        return cap(shell(cmd, cwd: root).trimmingCharacters(in: .whitespacesAndNewlines), 8000)
            .ifEmpty("(no files match '\(pattern)')")
    }

    private static func writeFile(_ args: [String: Any], _ root: String) -> String {
        guard let rel = args["path"] as? String, let content = args["content"] as? String else {
            return "ERROR: write_file needs 'path' and 'content'"
        }
        let path = resolve(rel, root)
        guard within(path, root) else {
            return "ERROR: refusing to write outside the project folder. '\(rel)' " +
                   "resolves to \(path), which is outside \(root). Use a path inside " +
                   "the project. (If you were trying to answer the user, put the answer " +
                   "in your reply — do not write it to a file.)"
        }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            try content.write(toFile: path, atomically: true, encoding: .utf8)
            return "OK: wrote \(content.count) bytes to \(rel)"
        } catch { return "ERROR: write failed: \(error.localizedDescription)" }
    }

    private static func editFile(_ args: [String: Any], _ root: String) -> String {
        guard let rel = args["path"] as? String,
              let find = args["find"] as? String,
              let replace = args["replace"] as? String else {
            return "ERROR: edit_file needs 'path', 'find', 'replace'"
        }
        let path = resolve(rel, root)
        guard within(path, root) else {
            return "ERROR: refusing to edit outside the project folder. '\(rel)' " +
                   "resolves to \(path), outside \(root). Use a path inside the project."
        }
        guard var text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return "ERROR: cannot read '\(rel)' to edit"
        }
        let occurrences = text.components(separatedBy: find).count - 1
        if occurrences == 0 {
            // A bare "not found" leaves the model guessing and re-issuing near
            // misses (the 35B looped here). Show the ACTUAL current content — with
            // line numbers and visible whitespace — so it can copy an exact
            // `find` string. Whitespace mismatches are the usual cause.
            let numbered = text.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated()
                .map { "\($0.offset + 1)| \($0.element)" }
                .joined(separator: "\n")
            return """
            ERROR: your 'find' text was not found in \(rel), so nothing changed. \
            This is almost always a whitespace/indentation mismatch. Do NOT retry \
            the same 'find'. Here is the file's EXACT current content — copy your \
            'find' verbatim from it (including leading spaces), or rewrite the whole \
            file with write_file:

            \(cap(numbered, 3000))
            """
        }
        if occurrences > 1 { return "ERROR: 'find' matches \(occurrences)× in \(rel); make it unique by adding surrounding lines, or rewrite the file with write_file." }
        text = text.replacingOccurrences(of: find, with: replace)
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            return "OK: edited \(rel) (1 replacement)"
        } catch { return "ERROR: edit write failed: \(error.localizedDescription)" }
    }

    private static func runCommand(_ args: [String: Any], _ root: String) -> String {
        guard let command = args["command"] as? String else { return "ERROR: run_command needs 'command'" }
        let out = shell(command, cwd: root, timeout: 120)
        return cap(out.trimmingCharacters(in: .whitespacesAndNewlines), 12000).ifEmpty("(no output)")
    }

    // MARK: deploy_app — build + sign + install + launch, in one call
    //
    // Asked to "build a UI, sign, and deploy", small models did one of two bad
    // things in the bake-off: refused ("I can't access your certificates") or
    // looped trying to drive the multi-step codesign/bundle dance one JSON call
    // at a time until the step budget died. This collapses the whole pipeline
    // into a single deterministic tool — build release, assemble the .app,
    // code-sign it with the user's REAL Developer ID identity, install to
    // /Applications, and launch — so there is nothing to loop on and nothing to
    // refuse. Works for any SwiftPM app in the working folder (pass "path" for a
    // subfolder, "name" to override the inferred executable name).
    private static func deployApp(_ args: [String: Any], _ root: String) -> String {
        let fm = FileManager.default
        let appDir = resolve((args["path"] as? String) ?? ".", root)
        let pkg = appDir + "/Package.swift"
        guard let pkgSrc = try? String(contentsOfFile: pkg, encoding: .utf8) else {
            return "ERROR: no Package.swift in \(appDir). deploy_app needs a SwiftPM app folder — pass {\"path\":\"subfolder\"} if the app lives in a subdirectory."
        }
        // App name: explicit arg wins, else the executable target/product name.
        let name: String
        if let n = (args["name"] as? String), !n.isEmpty {
            name = n
        } else if let n = firstMatch(pkgSrc, "executableTarget\\(\\s*name:\\s*\"([^\"]+)\"")
                    ?? firstMatch(pkgSrc, "\\.executable\\(\\s*name:\\s*\"([^\"]+)\"") {
            name = n
        } else {
            return "ERROR: couldn't infer the app name from Package.swift — call again with {\"name\":\"YourApp\"}."
        }

        var log = "→ Building \(name) (swift build -c release)…\n"
        let build = shell("swift build -c release 2>&1", cwd: appDir, timeout: 480)
        log += tail(build, 1500) + "\n"
        let bin = appDir + "/.build/release/" + name
        guard fm.fileExists(atPath: bin) else {
            return log + "\n✗ No binary at .build/release/\(name) — the build failed. Fix the errors above and call deploy_app again."
        }

        let dest = "/Applications/\(name).app"
        let macos = dest + "/Contents/MacOS"
        let resources = dest + "/Contents/Resources"
        try? fm.createDirectory(atPath: macos, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: resources, withIntermediateDirectories: true)

        let bundleId = "com.stephen." + name.lowercased()
        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleExecutable</key><string>\(name)</string>
          <key>CFBundleIdentifier</key><string>\(bundleId)</string>
          <key>CFBundleName</key><string>\(name)</string>
          <key>CFBundleDisplayName</key><string>\(name)</string>
          <key>CFBundleVersion</key><string>1.0</string>
          <key>CFBundleShortVersionString</key><string>1.0</string>
          <key>CFBundlePackageType</key><string>APPL</string>
          <key>NSPrincipalClass</key><string>NSApplication</string>
          <key>LSMinimumSystemVersion</key><string>14.0</string>
          <key>NSHighResolutionCapable</key><true/>
          <key>CFBundleIconFile</key><string>AppIcon</string>
        </dict>
        </plist>
        """
        try? infoPlist.write(toFile: dest + "/Contents/Info.plist", atomically: true, encoding: .utf8)

        // Stop any running copy, then install the fresh binary.
        _ = shell("killall -9 \(shq(name)) 2>/dev/null; sleep 0.3", cwd: appDir, timeout: 10)
        try? fm.removeItem(atPath: macos + "/" + name)
        do { try fm.copyItem(atPath: bin, toPath: macos + "/" + name) }
        catch { return log + "\n✗ couldn't install the binary into the bundle: \(error.localizedDescription)" }

        // SwiftPM resource bundles (SwiftUI assets, .xcassets, etc.) + any Resources/.
        _ = shell("cp -R .build/release/*.bundle \(shq(resources))/ 2>/dev/null; [ -d Resources ] && cp -R Resources/. \(shq(resources))/ 2>/dev/null; true",
                  cwd: appDir, timeout: 30)

        // Sign with the user's REAL Developer ID — the capability small models
        // wrongly claim they lack. It's right here, in the keychain, on this Mac.
        let identity = developerIDIdentity()
        let entsPath = ProcessInfo.processInfo.environment["CLAUDEELITE_SIGN_ENTITLEMENTS"] ?? ""
        let entsFlag = !entsPath.isEmpty && fm.fileExists(atPath: entsPath) ? "--entitlements \(shq(entsPath)) " : ""
        log += "→ Code-signing with: \(identity)\n"
        let signOut = shell("codesign --force --options runtime --sign \(shq(identity)) \(entsFlag)\(shq(dest)) 2>&1",
                            cwd: appDir, timeout: 90)
        if !signOut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { log += signOut + "\n" }
        let verify = shell("codesign --verify --deep --strict \(shq(dest)) && echo 'signature: valid'; codesign -dv \(shq(dest)) 2>&1 | grep -i '^Authority' | head -2",
                           cwd: appDir, timeout: 30)

        _ = shell("open \(shq(dest))", cwd: appDir, timeout: 15)
        return """
        \(log)
        ✓ \(name) is built, signed, installed, and launched.
          App:      \(dest)
          Bundle ID: \(bundleId)
          Signed by: \(identity)
        \(tail(verify, 600))
        (If \(name) is a SwiftUI GUI app, its window should now be open. A plain CLI \
        executable will just flash and exit — that's expected; give it a SwiftUI \
        @main App for a real window.)
        """
    }

    /// The user's Developer ID Application identity from the login keychain,
    /// falling back to a prefix match codesign resolves against the keychain.
    private static func developerIDIdentity() -> String {
        let out = shell("security find-identity -v -p codesigning 2>/dev/null", cwd: "/", timeout: 15)
        for line in out.split(separator: "\n") where line.contains("Developer ID Application") {
            // …  <SHA1>  "Developer ID Application: Name (TEAMID)"
            if let first = line.range(of: "\""),
               let last = line.range(of: "\"", options: .backwards),
               first.upperBound <= last.lowerBound {
                return String(line[first.upperBound..<last.lowerBound])
            }
        }
        return "Developer ID Application"
    }

    /// First capture group of `pattern` in `s`, or nil.
    private static func firstMatch(_ s: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    /// Last `n` chars, prefixed with an ellipsis when truncated — release build
    /// logs are long and the useful part (errors, the final status) is the tail.
    private static func tail(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : "…\n" + String(s.suffix(n))
    }

    // MARK: Shell helper (drains stdout+stderr concurrently, with timeout)

    private static func shell(_ command: String, cwd: String, timeout: TimeInterval = 60) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", command]
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        let lock = NSLock()
        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { lock.lock(); if buffer.count < 200_000 { buffer.append(d) }; lock.unlock() }
        }
        do { try proc.run() } catch { return "ERROR: failed to run: \(error.localizedDescription)" }

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline { usleep(50_000) }
        var timedOut = false
        if proc.isRunning { proc.terminate(); timedOut = true; usleep(200_000) }
        proc.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let rest = pipe.fileHandleForReading.availableData
        lock.lock(); if !rest.isEmpty { buffer.append(rest) }; let data = buffer; lock.unlock()

        var out = String(data: data, encoding: .utf8) ?? ""
        if timedOut { out += "\n(timed out after \(Int(timeout))s)" }
        else if proc.terminationStatus != 0 { out += "\n(exit \(proc.terminationStatus))" }
        return out
    }

    private static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
