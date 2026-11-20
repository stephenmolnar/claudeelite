import Foundation
import CryptoKit

// MARK: - Model safety audit
//
// Automated pre-load security gate for downloaded Hugging Face / MLX models.
//
// The weights themselves cannot execute (safetensors is a pure-data format and
// MLX never runs a pickle/torch deserializer). The real risk surface is:
//   1. auxiliary CODE files smuggled into a repo (.py/.sh/.dylib/pickle blobs),
//   2. remote-code TRAPS in config (auto_map / trust_remote_code / *.py refs),
//   3. a repo silently SWAPPING files under the mutable `main` branch after you
//      first trusted it.
//
// This audits every downloaded snapshot BEFORE it is ever loaded and refuses
// models that fail. It runs automatically inside `MLXHubDownloader.download`
// (so both the load path and batch downloads are gated) and on demand via
// `ClaudeElite --mlx-audit <repo>` / `--mlx-audit-all`.
//
// The chat-template path is NOT an execution vector: swift-jinja 2.4.1 has no
// filesystem/process/network primitives, so a hostile chat_template can at worst
// shape adversarial prompt text. We scan it anyway (WARN, not FAIL) as
// defence-in-depth.

struct MLXAuditViolation: Sendable {
    enum Severity: String, Sendable { case fail, warn }
    let severity: Severity
    let file: String
    let message: String
}

struct MLXAuditReport: Sendable {
    let repo: String
    let directory: String
    let filesScanned: Int
    let bytesHashed: Int64
    let deep: Bool
    let violations: [MLXAuditViolation]

    var failures: [MLXAuditViolation] { violations.filter { $0.severity == .fail } }
    var warnings: [MLXAuditViolation] { violations.filter { $0.severity == .warn } }
    var passed: Bool { failures.isEmpty }

    func summary() -> String {
        var lines: [String] = []
        lines.append("MLX_AUDIT \(passed ? "PASS" : "FAIL") · \(repo)")
        lines.append("  dir: \(directory)")
        lines.append("  files scanned: \(filesScanned)"
            + (deep ? " · hashed: \(bytesHashed / (1 << 20)) MB" : " · structural only"))
        if violations.isEmpty {
            lines.append("  ✓ no issues")
        } else {
            for v in failures { lines.append("  ✗ [\(v.file)] \(v.message)") }
            for v in warnings { lines.append("  ⚠︎ [\(v.file)] \(v.message)") }
        }
        return lines.joined(separator: "\n")
    }
}

enum MLXModelAuditError: LocalizedError {
    case failed(MLXAuditReport)
    var errorDescription: String? {
        switch self {
        case .failed(let report):
            let reasons = report.failures.map { "• [\($0.file)] \($0.message)" }.joined(separator: "\n")
            return """
            Model failed the safety audit and was NOT loaded: \(report.repo)

            \(reasons)

            This snapshot was refused before any weights were loaded. If this is a \
            legitimate upstream update (content changed on the repo), re-pin it with \
            `ClaudeElite --mlx-audit \(report.repo)` or delete the manifest for this \
            repo under Application Support/ClaudeElite/mlx_manifests/.
            """
        }
    }
}

enum MLXModelAudit {
    // MARK: Policy

    /// Files that carry executable code — a weights-only MLX repo has no reason
    /// to ship any of these. Presence is a hard fail.
    static let codeExtensions: Set<String> = [
        "py", "pyc", "pyo", "pyd", "sh", "bash", "zsh", "command", "rb", "pl",
        "js", "mjs", "cjs", "so", "dylib", "dll", "exe", "scpt", "applescript",
    ]

    /// Serialization formats that can carry a pickle/deserialization payload.
    /// MLX loads safetensors only; any of these in an mlx-community repo means
    /// it is not a clean conversion. Hard fail.
    static let pickleExtensions: Set<String> = [
        "pkl", "pickle", "pt", "pth", "bin", "ckpt", "h5", "joblib", "dill",
    ]

    /// Config keys that turn on the Hugging Face "run arbitrary python from the
    /// repo" machinery. Harmless in Swift MLX (which ignores them) but their
    /// presence means the repo expects to execute custom code — hard fail.
    static let remoteCodeKeys: Set<String> = [
        "auto_map", "custom_pipeline", "custom_object", "auto_class",
    ]

    /// Jinja / python sandbox-escape signatures. WARN only — swift-jinja can't
    /// act on them, but they should never appear in a benign chat template.
    static let templateEscapeSignatures: [String] = [
        "__class__", "__base__", "__bases__", "__subclasses__", "__mro__",
        "__globals__", "__builtins__", "__import__", "__dict__", "__init__",
        "subprocess", "os.system", "os.popen", ".popen(", "system(", "eval(",
        "exec(", "getattr(", "importlib", "request.application", "().__",
    ]

    /// Repos outside this namespace are allowed but flagged, since the curated
    /// catalog is the vetted set.
    static let trustedNamespace = "mlx-community"

    // MARK: Automatic gate (called from the downloader)

    /// Gate a freshly-downloaded snapshot before it is loaded. Caches a per-
    /// snapshot "ok" marker so a model is only fully audited once per revision;
    /// subsequent loads are instant. Throws `MLXModelAuditError.failed` on any
    /// hard failure — the caller (loadModelContainer) then never loads it.
    static func gate(repo: String, directory: URL) throws {
        if auditMarkerExists(for: directory) { return }
        let report = audit(repo: repo, directory: directory, deep: true)
        log(report.summary())
        guard report.passed else { throw MLXModelAuditError.failed(report) }
        writeAuditMarker(for: directory)
    }

    // MARK: The audit

    /// Structural checks always run. `deep` adds full SHA-256 hashing and
    /// trust-on-first-use manifest pinning (tamper / silent-swap detection).
    static func audit(repo: String, directory: URL, deep: Bool) -> MLXAuditReport {
        var violations: [MLXAuditViolation] = []
        var filesScanned = 0
        var bytesHashed: Int64 = 0

        if !repo.hasPrefix(trustedNamespace + "/") {
            violations.append(.init(severity: .warn, file: "(repo)",
                message: "repo is outside the trusted '\(trustedNamespace)' namespace"))
        }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else {
            violations.append(.init(severity: .fail, file: directory.lastPathComponent,
                message: "could not read snapshot directory — failing closed"))
            return .init(repo: repo, directory: directory.path, filesScanned: 0,
                         bytesHashed: 0, deep: deep, violations: violations)
        }

        var currentHashes: [String: String] = [:]   // relPath -> sha256

        for case let url as URL in enumerator {
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard vals?.isRegularFile == true else { continue }
            filesScanned += 1
            let rel = url.path.replacingOccurrences(of: directory.path + "/", with: "")
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()

            // 1. No code / no pickle blobs.
            if codeExtensions.contains(ext) {
                violations.append(.init(severity: .fail, file: rel,
                    message: "executable-code file (.\(ext)) has no place in a weights repo"))
            } else if pickleExtensions.contains(ext) {
                violations.append(.init(severity: .fail, file: rel,
                    message: "pickle/torch-format file (.\(ext)) — MLX uses safetensors only"))
            }

            // 2. No executable bit set on any payload file.
            if let perms = (try? fm.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber,
               perms.uint16Value & 0o111 != 0 {
                violations.append(.init(severity: .fail, file: rel,
                    message: "file has the executable bit set"))
            }

            // 3. Safetensors header sanity.
            if ext == "safetensors", let msg = checkSafetensors(url) {
                violations.append(.init(severity: .fail, file: rel,
                    message: "malformed safetensors header: \(msg)"))
            }

            // 4. Config remote-code traps.
            if name == "config.json" || name == "tokenizer_config.json" {
                scanConfig(url, rel: rel, into: &violations)
            }

            // 5. Chat-template escape signatures (WARN).
            if ext == "jinja" || name == "chat_template.json" || name == "tokenizer_config.json" {
                scanTemplate(url, rel: rel, into: &violations)
            }

            // 6. Deep: hash for the tamper/silent-swap manifest.
            if deep {
                if let (hex, bytes) = try? sha256(of: url) {
                    currentHashes[rel] = hex
                    bytesHashed += bytes
                } else {
                    violations.append(.init(severity: .fail, file: rel,
                        message: "could not hash file for integrity manifest"))
                }
            }
        }

        if deep {
            verifyAndPinManifest(repo: repo, hashes: currentHashes, into: &violations)
        }

        return .init(repo: repo, directory: directory.path, filesScanned: filesScanned,
                     bytesHashed: bytesHashed, deep: deep, violations: violations)
    }

    // MARK: Checks

    /// Validate the safetensors 8-byte little-endian header length + JSON header
    /// without reading the (multi-GB) tensor payload. Returns an error message,
    /// or nil when the header is well-formed.
    static func checkSafetensors(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return "unreadable" }
        defer { try? h.close() }
        guard let lenData = try? h.read(upToCount: 8), lenData.count == 8 else {
            return "missing 8-byte header length"
        }
        let n = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
            as? NSNumber)?.int64Value ?? 0
        if n == 0 { return "zero-length header" }
        if n > 100_000_000 { return "implausible header length (\(n) bytes)" }
        if Int64(n) > fileSize - 8 { return "header length exceeds file size" }
        guard let hdr = try? h.read(upToCount: Int(n)), hdr.count == Int(n) else {
            return "truncated header"
        }
        guard let obj = try? JSONSerialization.jsonObject(with: hdr),
              obj is [String: Any] else {
            return "header is not a valid JSON object"
        }
        return nil
    }

    static func scanConfig(_ url: URL, rel: String, into violations: inout [MLXAuditViolation]) {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return }
        walkJSON(obj, rel: rel, into: &violations)
    }

    private static func walkJSON(_ node: Any, rel: String, into violations: inout [MLXAuditViolation]) {
        if let dict = node as? [String: Any] {
            for (k, v) in dict {
                let kl = k.lowercased()
                if remoteCodeKeys.contains(kl) {
                    violations.append(.init(severity: .fail, file: rel,
                        message: "declares '\(k)' — remote-code loader map"))
                }
                if kl == "trust_remote_code", (v as? Bool) == true {
                    violations.append(.init(severity: .fail, file: rel,
                        message: "sets trust_remote_code = true"))
                }
                if let s = v as? String, s.contains(".py") {
                    violations.append(.init(severity: .fail, file: rel,
                        message: "value for '\(k)' references a python module: \(s)"))
                }
                walkJSON(v, rel: rel, into: &violations)
            }
        } else if let arr = node as? [Any] {
            for v in arr { walkJSON(v, rel: rel, into: &violations) }
        }
    }

    static func scanTemplate(_ url: URL, rel: String, into violations: inout [MLXAuditViolation]) {
        // Pull the template text: raw .jinja, or the "chat_template" field of a
        // json config (may be a string or a list of {name,template} dicts).
        var templates: [String] = []
        if url.pathExtension.lowercased() == "jinja" {
            if let s = try? String(contentsOf: url, encoding: .utf8) { templates.append(s) }
        } else if let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let s = obj["chat_template"] as? String { templates.append(s) }
            if let arr = obj["chat_template"] as? [[String: Any]] {
                templates.append(contentsOf: arr.compactMap { $0["template"] as? String })
            }
        }
        for t in templates {
            for sig in templateEscapeSignatures where t.contains(sig) {
                violations.append(.init(severity: .warn, file: rel,
                    message: "chat template contains suspicious token '\(sig)' (non-executable in swift-jinja, but unusual)"))
            }
        }
    }

    // MARK: Integrity manifest (trust-on-first-use)

    private static func manifestURL(for repo: String) -> URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("ClaudeElite/mlx_manifests")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = repo.replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent("\(safe).json")
    }

    /// Compare freshly-computed hashes against the pinned manifest. A file whose
    /// content changed since it was first pinned is a hard fail (silent swap).
    /// New files are added to the manifest; the manifest is rewritten with the
    /// union so partial (load-path) and full (batch) downloads both converge.
    private static func verifyAndPinManifest(
        repo: String, hashes: [String: String], into violations: inout [MLXAuditViolation]) {
        guard let url = manifestURL(for: repo) else { return }
        var pinned: [String: String] = [:]
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let files = obj["files"] as? [String: String] {
            pinned = files
        }
        for (rel, sha) in hashes {
            if let old = pinned[rel], old != sha {
                violations.append(.init(severity: .fail, file: rel,
                    message: "content changed since first pinned (possible silent swap)"))
            }
            pinned[rel] = sha
        }
        // Only persist the (widened) manifest when nothing failed, so a tampered
        // download can't overwrite the good pin.
        if violations.first(where: { $0.severity == .fail }) == nil {
            let out: [String: Any] = ["repo": repo, "files": pinned]
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted]) {
                try? data.write(to: url)
            }
        }
    }

    static func sha256(of url: URL) throws -> (hex: String, bytes: Int64) {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    // MARK: Per-snapshot "already audited" marker

    private static func markerURL(for directory: URL) -> URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("ClaudeElite/mlx_audit")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = SHA256.hash(data: Data(directory.path.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(key).ok")
    }

    private static func auditMarkerExists(for directory: URL) -> Bool {
        guard let url = markerURL(for: directory) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func writeAuditMarker(for directory: URL) {
        guard let url = markerURL(for: directory) else { return }
        try? Data("\(directory.path)\n".utf8).write(to: url)
    }

    // MARK: Resolve a repo's snapshot dir in the HF cache (for the CLI)

    /// Newest snapshot directory for a repo in the active HF cache, or nil.
    static func snapshotDirectory(for repo: String) -> URL? {
        let env = ProcessInfo.processInfo.environment
        let cacheRoot: String
        if let c = env["HF_HUB_CACHE"] { cacheRoot = c }
        else if let home = env["HF_HOME"] { cacheRoot = home + "/hub" }
        else { cacheRoot = (NSHomeDirectory() as NSString).appendingPathComponent(".cache/huggingface/hub") }
        let folder = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        let snaps = URL(fileURLWithPath: cacheRoot)
            .appendingPathComponent(folder).appendingPathComponent("snapshots")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: snaps, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]), !entries.isEmpty else { return nil }
        return entries.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return da < db
        }
    }

    static func log(_ s: String) {
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }
}
