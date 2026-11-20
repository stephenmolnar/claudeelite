import Foundation
import CryptoKit

/// Two-pass secret scrubber for chat-message text. Mirrors the genesis
/// audit's PASS 1 (literal vault values) + PASS 2 (generic regex shapes).
///
/// PASS 3 (vault-bypass code patterns) doesn't apply to message text —
/// that pass checks code structure, not content.
///
/// Performance budget: the scan is `O(N × K)` where N = text bytes and
/// K = number of vault values. For 200 KB of text + 30 vault values
/// (the typical worst case for a 100-message multi-select), this is
/// well under 50 ms on Apple Silicon.
enum MessageScrubber {

    struct Result {
        var redactedText: String
        var vaultHits: [Hit]      // PASS 1
        var shapeHits: [Hit]      // PASS 2
        var anyHits: Bool { !vaultHits.isEmpty || !shapeHits.isEmpty }
    }

    struct Hit {
        var kind: String          // e.g. "vault:openaiKey", "aws-access-key"
        var line: Int
        var sha256Fingerprint: String   // 12-char prefix of sha256 of the matched bytes
    }

    // PASS 2 — same patterns as ProjectShareBundler's SecretsScrubber,
    // expanded to cover the full set referenced by the genesis audit.
    private static let shapePatterns: [(kind: String, regex: String)] = [
        ("aws-access-key",  #"AKIA[0-9A-Z]{16}"#),
        ("aws-secret-key",  #"(?i)aws.{0,20}?(?:secret|sk).{0,5}?[=:][\s'\"]*([A-Za-z0-9/+=]{40})"#),
        ("github-pat-classic", #"ghp_[A-Za-z0-9]{30,}"#),
        ("github-pat-fine",  #"github_pat_[A-Za-z0-9_]{20,}"#),
        ("openai-key",       #"sk-(?:proj-)?[A-Za-z0-9_-]{20,}"#),
        ("anthropic-key",    #"sk-ant-[a-zA-Z0-9_-]{20,}"#),
        ("slack-token",      #"xox[baprs]-[A-Za-z0-9-]{10,}"#),
        ("jwt",              #"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#),
        ("gcp-key",          #"AIza[0-9A-Za-z_-]{30,}"#),
        ("private-key-pem",  #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        ("mongo-uri",        #"mongodb(?:\+srv)?:\/\/[^:\s<>'\"%\\$()]+:[^@\s<>'\"%\\$()]+@[^\s'\"]+"#),
        ("bearer-header",    #"(?i)\bbearer\s+[A-Za-z0-9._\-+/=]{20,}"#),
        ("solana-keypair",   #"\[\s*(?:\d{1,3}\s*,\s*){62,}\d{1,3}\s*\]"#),
        ("password-literal", #"(?i)(?:password|passwd|pwd)\s*[:=]\s*[\"'][^\"'\s]{6,}[\"']"#)
    ]

    /// Allowlist tokens that look secret-shape but are placeholders or
    /// safe interpolations. If a match is fully INSIDE one of these
    /// substrings on the line, skip it.
    private static let allowlistMarkers: [String] = [
        "<vault:", "${", "process.env", "Secrets.", "cached[", "Vault.",
        "vault:", ".rawValue", "<REDACTED:"
    ]

    static func scrub(_ text: String, vaultValues: [VaultValue] = []) -> Result {
        guard !text.isEmpty else {
            return Result(redactedText: text, vaultHits: [], shapeHits: [])
        }

        var working = text
        var vaultHits: [Hit] = []
        var shapeHits: [Hit] = []

        // PASS 1 — literal vault value substring matching. Done first so
        // the redaction tag survives the regex pass.
        for v in vaultValues where v.value.count >= 8 {
            // Iterate in reverse so range mutations don't break indices.
            var ranges: [Range<String.Index>] = []
            var search = working.startIndex..<working.endIndex
            while let r = working.range(of: v.value, range: search) {
                ranges.append(r)
                search = r.upperBound..<working.endIndex
            }
            for r in ranges.reversed() {
                let line = working[..<r.lowerBound].filter { $0 == "\n" }.count + 1
                let fp = sha256Prefix(v.value, length: 12)
                vaultHits.append(Hit(kind: "vault:\(v.key)", line: line, sha256Fingerprint: fp))
                working.replaceSubrange(r, with: "<REDACTED:vault:\(v.key)>")
            }
        }

        // PASS 2 — shape regexes.
        for (kind, pat) in shapePatterns {
            guard let re = try? NSRegularExpression(pattern: pat, options: []) else { continue }
            let nsRange = NSRange(working.startIndex..., in: working)
            let matches = re.matches(in: working, options: [], range: nsRange)
            for m in matches.reversed() {
                guard let r = Range(m.range, in: working) else { continue }
                // Allowlist check — context-aware suppression.
                if isInAllowlistedContext(working, range: r) { continue }
                let matched = String(working[r])
                let line = working[..<r.lowerBound].filter { $0 == "\n" }.count + 1
                let fp = sha256Prefix(matched, length: 12)
                shapeHits.append(Hit(kind: kind, line: line, sha256Fingerprint: fp))
                working.replaceSubrange(r, with: "<REDACTED:\(kind)>")
            }
        }

        return Result(redactedText: working, vaultHits: vaultHits, shapeHits: shapeHits)
    }

    /// PASS 2 only, returning each matched secret-shaped string (allowlisted
    /// contexts skipped). Cheap literal anchors gate each regex so a scan
    /// over the whole history stays fast.
    static func shapeMatches(in text: String) -> [(kind: String, value: String)] {
        let lower = text.lowercased()
        var out: [(String, String)] = []
        for (kind, pat) in shapePatterns {
            if let anchors = shapeAnchors[kind], !anchors.contains(where: { lower.contains($0) }) { continue }
            guard let re = compiled(kind, pat) else { continue }
            for m in re.matches(in: text, options: [], range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range, in: text), !isInAllowlistedContext(text, range: r) else { continue }
                let v = String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: "`.,;:)]}>"))
                if isPlausibleSecret(kind: kind, v, before: r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]) {
                    out.append((kind, v))
                }
            }
        }
        return out
    }

    /// Drops the common false positives: hyphenated words that happen to
    /// contain "sk-" ("task-runner-…"), display-truncated strings ("…"),
    /// and shell/template references ("$TOKEN", "${…}").
    private static func isPlausibleSecret(kind: String, _ v: String, before: Character?) -> Bool {
        if v.contains("…") || v.contains("$") || v.contains("...") { return false }
        switch kind {
        case "openai-key", "anthropic-key":
            if let b = before, b.isLetter || b.isNumber || b == "-" || b == "_" { return false }
            let body = v.drop(while: { $0 != "-" }).dropFirst()
            return body.contains(where: \.isNumber) && body.contains(where: \.isUppercase)
        case "bearer-header":
            let tok = v.split(separator: " ").last.map(String.init) ?? ""
            return tok.contains(where: \.isNumber) && tok.contains(where: \.isLetter)
        default:
            return true
        }
    }

    private static let shapeAnchors: [String: [String]] = [
        "aws-access-key": ["akia"], "aws-secret-key": ["aws"], "github-pat-classic": ["ghp_"],
        "github-pat-fine": ["github_pat_"], "openai-key": ["sk-"], "anthropic-key": ["sk-ant-"],
        "slack-token": ["xox"], "jwt": ["eyj"], "gcp-key": ["aiza"], "private-key-pem": ["-----begin"],
        "mongo-uri": ["mongodb"], "bearer-header": ["bearer"], "solana-keypair": ["["],
        "password-literal": ["password", "passwd", "pwd"],
    ]

    private static let regexLock = NSLock()
    nonisolated(unsafe) private static var regexCache: [String: NSRegularExpression] = [:]
    private static func compiled(_ kind: String, _ pat: String) -> NSRegularExpression? {
        regexLock.lock(); defer { regexLock.unlock() }
        if let r = regexCache[kind] { return r }
        let r = try? NSRegularExpression(pattern: pat, options: [])
        regexCache[kind] = r
        return r
    }

    private static func isInAllowlistedContext(_ haystack: String, range: Range<String.Index>) -> Bool {
        // Examine the surrounding ~100 chars of the line for an allowlist marker.
        let lineStart = haystack[..<range.lowerBound].lastIndex(of: "\n")
            .map { haystack.index(after: $0) } ?? haystack.startIndex
        let lineEnd = haystack[range.upperBound...].firstIndex(of: "\n")
            ?? haystack.endIndex
        let lineSlice = haystack[lineStart..<lineEnd]
        for marker in allowlistMarkers {
            if lineSlice.contains(marker) { return true }
        }
        return false
    }

    private static func sha256Prefix(_ s: String, length: Int) -> String {
        let h = SHA256.hash(data: Data(s.utf8))
        let hex = h.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }
}

// MARK: - Vault value source

/// Represents a single live vault value, with key + raw value. We keep
/// these in a process-memory cache and never log the value field.
struct VaultValue {
    var key: String
    var value: String
}

/// Cache of vault values pulled once per session. The first scrub call
/// triggers a load; subsequent calls reuse the in-memory snapshot.
@MainActor
final class VaultValueCache {
    static let shared = VaultValueCache()

    private(set) var values: [VaultValue] = []
    private(set) var loadedAt: Date?
    private(set) var lastError: String?

    private init() {}

    /// Reload from the project's vault. ClaudeElite has an in-repo Vault
    /// module — when that exists, this method should grab its enumerated
    /// keys. Until then, this is a no-op stub returning an empty list,
    /// which makes the scrubber a pure PASS 2 scanner.
    func reload() {
        // Hook for future in-repo Vault integration. Today: empty.
        // When ClaudeElite ships its own `Vault.swift`, replace this body
        // with: `values = Vault.allKeys.compactMap { VaultValue(key: $0, value: Vault.read($0) ?? "") }`
        values = []
        loadedAt = Date()
    }

    func ensureLoaded() {
        if loadedAt == nil { reload() }
    }
}
