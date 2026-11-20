import Foundation

// MARK: - Guest project context
//
// Builds a compact, bounded description of the session's project folder so
// guest models (MLX in-process, DashScope, etc.) know WHERE they are — the
// same working directory the real Claude process runs in. This is pure
// read-only context injected into the system prompt; the guest still needs a
// tool loop (separate) to actively read arbitrary files.

enum GuestProjectContext {
    private static let skip: Set<String> = [
        ".git", ".build", "node_modules", "DerivedData", ".DS_Store",
        ".swiftpm", "Pods", ".venv", "venv", "__pycache__", ".next", "dist",
    ]

    /// A bounded summary: path, git branch, top-level tree, and CLAUDE.md/AGENTS.md.
    static func brief(workingDir: String, maxEntries: Int = 60,
                      maxDocChars: Int = 2500) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: workingDir, isDirectory: &isDir), isDir.boolValue else {
            return "Project folder: \(workingDir)\n(Folder not found or not accessible.)"
        }

        // If the session folder is an installed app bundle, resolve its real
        // source directory and describe THAT (the editable code) instead.
        var out = ""
        let source = SourceResolver.sourceDir(for: workingDir)
        let describe: String
        if let source, source != workingDir {
            out += """
            Session folder: \(workingDir)
            NOTE: that is the INSTALLED APP BUNDLE (compiled output — no editable source there).
            The editable SOURCE CODE for this app is at:
              \(source)
            Use that path with your tools (read_file/edit_file/grep/run_command) to work on the real code.

            """
            describe = source
        } else {
            describe = workingDir
        }

        out += "Project folder: \(describe)"
        if let branch = gitBranch(describe) { out += "\nGit branch: \(branch)" }

        // Top-level listing (dirs first, then files), skipping noise.
        if let items = try? fm.contentsOfDirectory(atPath: describe) {
            let visible = items.filter { !$0.hasPrefix(".") || $0 == ".env.example" }
                .filter { !skip.contains($0) }
                .sorted()
            var dirs: [String] = [], files: [String] = []
            for name in visible {
                var d: ObjCBool = false
                fm.fileExists(atPath: describe + "/" + name, isDirectory: &d)
                if d.boolValue { dirs.append(name + "/") } else { files.append(name) }
            }
            let all = (dirs + files).prefix(maxEntries)
            out += "\n\nTop-level contents (\(dirs.count) dirs, \(files.count) files):\n"
            out += all.map { "  \($0)" }.joined(separator: "\n")
            if visible.count > maxEntries { out += "\n  … (\(visible.count - maxEntries) more)" }
        }

        // Project instructions the user maintains for agents.
        for doc in ["CLAUDE.md", "AGENTS.md"] {
            let p = describe + "/" + doc
            if let text = try? String(contentsOfFile: p, encoding: .utf8), !text.isEmpty {
                let trimmed = text.count > maxDocChars
                    ? String(text.prefix(maxDocChars)) + "\n… (truncated)"
                    : text
                out += "\n\n--- \(doc) ---\n\(trimmed)"
            }
        }
        return out
    }

    private static func gitBranch(_ dir: String) -> String? {
        guard let head = try? String(contentsOfFile: dir + "/.git/HEAD", encoding: .utf8)
        else { return nil }
        let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("ref: refs/heads/") {
            return String(line.dropFirst("ref: refs/heads/".count))
        }
        return line.isEmpty ? nil : String(line.prefix(12))  // detached HEAD sha
    }
}
