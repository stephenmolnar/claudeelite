import AppKit

/// Guards the composer against macOS inline autocorrect mangling technical
/// text. The composer is a prompt box full of CLI verbs, flags, paths and
/// identifiers — "git-lfs" silently becoming "git-life" is worse than
/// having no autocorrect at all, because the user doesn't see it happen.
///
/// Two layers, both applied in MultilineComposer:
///   1. A word allowlist (built-ins + a user-editable file) fed to
///      NSSpellChecker as ignored words for the composer's document tag,
///      so the terms are never flagged in the first place.
///   2. A structural filter in the didCheckText delegate that drops any
///      correction sitting inside an identifier-shaped token — anything
///      touching `-`, `_`, `/`, `.`, `:`, digits, or interior capitals.
@MainActor
final class SpellingAllowlist {
    static let shared = SpellingAllowlist()

    private(set) var words: [String] = []
    private var lowered: Set<String> = []

    /// Terms that ship with the app. The user file adds to these; it can't
    /// remove them.
    static let builtIn: [String] = [
        // Project + tooling names
        "ClaudeElite",
        "rpchub", "chproxy", "ClickHouse", "MongoDB", "SQLite", "launchd",
        "launchctl", "xcodebuild", "codesign", "devicectl", "sparsebundle",
        "plist", "dylib", "metallib", "Bonjour", "TestFlight", "Xcode",
        "SwiftUI", "AppKit", "SwiftPM", "MLX", "safetensors", "tokenizer",
        "quantized", "quantization", "dequantize",
        // Crypto / chain vocabulary
        "Solana", "Jito", "Anchor", "EVM", "mainnet", "devnet", "testnet",
        "lamports", "memecoin", "tokenomics", "onchain", "ticker", "SOL",
        "RPC", "websocket", "webhook",
        // Everyday dev words the system dictionary still doesn't know
        "repo", "repos", "async", "await", "stdout", "stderr", "stdin",
        "regex", "regexes", "config", "configs", "env", "dotfile", "dotfiles",
        "namespace", "middleware", "changelog", "backoff", "throughput",
        "dedupe", "deduped", "prewarm", "debounce", "debounced", "idempotent",
        "sandboxed", "unarchive", "subagent", "subagents", "agentic",
        "kebab", "snake_case", "camelCase", "hostname", "localhost",
        "auth", "OAuth", "keychain", "cron", "crontab", "nohup", "grep",
        "ripgrep", "jq", "npm", "npx", "pnpm", "venv", "sudo", "chmod",
    ]

    var fileURL: URL {
        DemoMode.supportRoot
            .appendingPathComponent("spelling-allowlist.txt")
    }

    private init() { reload() }

    func reload() {
        var all = Self.builtIn
        all.append(contentsOf: userWords())
        var seen = Set<String>()
        words = all.filter { seen.insert($0.lowercased()).inserted }
        lowered = seen
    }

    /// Reads the user file, creating it with a commented header the first
    /// time so it's discoverable and hand-editable.
    private func userWords() -> [String] {
        let url = fileURL
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let header = """
            # ClaudeElite — composer spelling allowlist.
            # One word or token per line. Anything listed here is never
            # spell-flagged and never silently autocorrected in the composer.
            # Lines starting with # are ignored. Reloaded on app launch.

            """
            try? header.write(to: url, atomically: true, encoding: .utf8)
            return []
        }
        return text.split(separator: "\n").compactMap { line in
            let w = line.trimmingCharacters(in: .whitespaces)
            return (w.isEmpty || w.hasPrefix("#")) ? nil : w
        }
    }

    /// Appends a term to the user file and re-applies it live.
    func add(_ word: String) {
        let w = word.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty, !lowered.contains(w.lowercased()) else { return }
        _ = userWords()  // ensures the file exists
        if let fh = try? FileHandle(forWritingTo: fileURL) {
            fh.seekToEndOfFile()
            fh.write(("\(w)\n").data(using: .utf8)!)
            try? fh.close()
        }
        reload()
    }

    func contains(_ token: String) -> Bool { lowered.contains(token.lowercased()) }

    /// Registers the allowlist with the spell checker for this text view's
    /// document, so allowlisted words are never reported as misspelled and
    /// therefore never autocorrected.
    func apply(to textView: NSTextView) {
        NSSpellChecker.shared.setIgnoredWords(words,
                                              inSpellDocumentWithTag: textView.spellCheckerDocumentTag)
    }

    /// Characters that, when adjacent to a word, mark it as part of an
    /// identifier / path / flag / command rather than English prose.
    private static let identifierNeighbors = CharacterSet(charactersIn: "-_/\\.:@#$%&=+~^*|<>0123456789")

    /// True when a spelling/correction hit at `range` should be discarded.
    func shouldSuppress(in text: NSString, range: NSRange) -> Bool {
        guard range.location != NSNotFound,
              NSMaxRange(range) <= text.length else { return true }
        let token = text.substring(with: range)
        if contains(token) { return true }

        // Interior capitals or digits => identifier, not a word.
        if token.dropFirst().contains(where: { $0.isUppercase || $0.isNumber }) { return true }

        // Glued to identifier punctuation on either side ("git-lfs",
        // "foo_bar", "~/bin/thing", "obj.prop", "--flag").
        if range.location > 0 {
            let before = text.character(at: range.location - 1)
            if let s = Unicode.Scalar(before), Self.identifierNeighbors.contains(s) { return true }
        }
        if NSMaxRange(range) < text.length {
            let after = text.character(at: NSMaxRange(range))
            if let s = Unicode.Scalar(after), Self.identifierNeighbors.contains(s) { return true }
        }
        return false
    }

    /// Filters a spell-check result set, dropping suppressed spelling and
    /// correction hits.
    func filter(_ results: [NSTextCheckingResult], in text: NSString) -> [NSTextCheckingResult] {
        results.filter { r in
            guard r.resultType.contains(.correction) || r.resultType.contains(.spelling) else { return true }
            if shouldSuppress(in: text, range: r.range) { return false }
            return true
        }
    }
}
