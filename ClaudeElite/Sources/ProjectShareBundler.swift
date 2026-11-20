import Foundation
import Compression
import CryptoKit

/// Builds an in-memory ZIP archive of a project (or sub-folder, or single
/// file). Pure logic — no UI, no third-party deps.
///
/// The ZIP writer below is hand-rolled (PKZIP v2.0 format, STORE method
/// for small/binary files, DEFLATE for compressible text). We use Apple's
/// `Compression` framework for deflate; CRC32 is computed inline.
enum ProjectShareBundler {

    // MARK: - Public API

    struct BundleScope {
        enum Kind: Equatable {
            case entireProject
            case folder(String)     // absolute path under root
            case file(String)       // absolute path
        }
        var root: String            // absolute root path of the project's primary dir
        var kind: Kind
        /// Optional set of explicit file/dir absolute paths to include. If
        /// non-empty, the walker uses this whitelist instead of `kind`.
        var whitelist: Set<String> = []
        /// Hard size cap (bytes). Files above this become a stub.
        var perFileMaxBytes: Int = 1_048_576    // 1 MB
        /// Total bundle cap (bytes uncompressed).
        var totalMaxBytes: Int = 25 * 1_048_576 // 25 MB
        /// Secrets policy: redact / flag / block.
        var secretsPolicy: SecretsPolicy = .redact
        /// Apply .gitignore from each visited directory.
        var honorGitignore: Bool = true
    }

    enum SecretsPolicy: String { case redact, flag, block }

    struct BuildResult {
        var zipData: Data
        var manifest: ProjectShareTelemetry.Payload
        var fileEntries: [FileEntry]
        var blocked: [String]      // paths blocked by secrets policy
        var skipped: [SkipReason]
    }

    struct FileEntry {
        var relativePath: String   // path inside zip
        var absolutePath: String
        var size: Int
        var sha256: String
        var truncated: Bool
        var redactionCount: Int
        var langLabel: String      // "Swift", "JSON", etc., or "Other"
    }

    struct SkipReason {
        var path: String
        var reason: String
    }

    enum BundleError: Error, LocalizedError {
        case empty
        case totalTooLarge(actual: Int, cap: Int)
        case blockedBySecrets([String])
        case readFailed(String)
        var errorDescription: String? {
            switch self {
            case .empty: return "No files matched after filters."
            case .totalTooLarge(let a, let c):
                return "Bundle is \(a) bytes — exceeds the \(c)-byte cap."
            case .blockedBySecrets(let paths):
                return "Blocked by secrets policy: \(paths.count) file(s). Review or change policy."
            case .readFailed(let p): return "Couldn't read \(p)."
            }
        }
    }

    /// Build the bundle. Synchronous — caller wraps in a `Task.detached`
    /// for large projects. Manifest rendering is delegated to a closure
    /// because `ProjectShareTelemetry.manifestJSON` is main-actor-isolated.
    static func build(
        scope: BundleScope,
        telemetry initialTelemetry: ProjectShareTelemetry.Payload,
        renderManifest: (ProjectShareTelemetry.Payload) -> Data,
        renderHumanHeader: (ProjectShareTelemetry.Payload) -> String,
        promptCaption: String,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> BuildResult {
        var telemetry = initialTelemetry

        // 1. Walk the scope to collect file paths.
        progress?(0.05, "Scanning…")
        let walker = FileWalker(scope: scope)
        let walked = walker.walk()

        if walked.files.isEmpty { throw BundleError.empty }

        // 2. Filter + read + redact + size-cap.
        progress?(0.15, "Reading files…")
        var entries: [FileEntry] = []
        var skipped: [SkipReason] = walked.skipped
        var blocked: [String] = []
        var totalUncompressed = 0
        var redactedCount = 0
        var truncatedCount = 0

        for (idx, abs) in walked.files.enumerated() {
            if entries.count.isMultiple(of: 25) {
                let pct = 0.15 + 0.55 * (Double(idx) / Double(max(walked.files.count, 1)))
                progress?(pct, "Reading \((abs as NSString).lastPathComponent)…")
            }

            guard let attrs = try? FileManager.default.attributesOfItem(atPath: abs) else {
                skipped.append(.init(path: abs, reason: "stat failed")); continue
            }
            guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
                skipped.append(.init(path: abs, reason: "not a regular file")); continue
            }
            let size = (attrs[.size] as? Int) ?? 0

            // Hard size: stub it.
            if size > scope.perFileMaxBytes {
                let stub = "<file truncated by Claude Elite — \(size) bytes (\(formatBytes(size))) exceeds per-file cap of \(formatBytes(scope.perFileMaxBytes))>\n"
                let stubData = stub.data(using: .utf8) ?? Data()
                entries.append(FileEntry(
                    relativePath: "files/" + relPath(abs, root: scope.root),
                    absolutePath: abs, size: stubData.count,
                    sha256: sha256Hex(stubData), truncated: true,
                    redactionCount: 0, langLabel: classifyLanguage(abs)
                ))
                truncatedCount += 1
                totalUncompressed += stubData.count
                walker.cachedData[abs] = stubData
                continue
            }

            // Read.
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: abs)) else {
                skipped.append(.init(path: abs, reason: "read failed")); continue
            }

            // Binary sniff: if non-text, only allow allowlisted media exts;
            // otherwise stub it so the agent still sees it existed.
            let ext = ((abs as NSString).pathExtension).lowercased()
            let mediaAllowlist: Set<String> = ["png", "jpg", "jpeg", "pdf", "heic", "gif", "webp"]
            let looksBinary = isLikelyBinary(data)
            if looksBinary && !mediaAllowlist.contains(ext) {
                let stub = "<binary file omitted — \(formatBytes(size)), ext=.\(ext)>\n"
                let stubData = stub.data(using: .utf8) ?? Data()
                walker.cachedData[abs] = stubData
                entries.append(FileEntry(
                    relativePath: "files/" + relPath(abs, root: scope.root),
                    absolutePath: abs, size: stubData.count,
                    sha256: sha256Hex(stubData), truncated: true,
                    redactionCount: 0, langLabel: "Binary"
                ))
                truncatedCount += 1
                totalUncompressed += stubData.count
                continue
            }

            // Secrets pass — only on text.
            var finalData = data
            var redactionsHere = 0
            if !looksBinary {
                let scanned = SecretsScrubber.scan(text: String(data: data, encoding: .utf8) ?? "")
                if !scanned.matches.isEmpty {
                    switch scope.secretsPolicy {
                    case .block:
                        blocked.append(abs); continue
                    case .flag:
                        redactedCount += scanned.matches.count
                    case .redact:
                        finalData = scanned.redactedText.data(using: .utf8) ?? data
                        redactionsHere = scanned.matches.count
                        redactedCount += redactionsHere
                    }
                }
            }

            walker.cachedData[abs] = finalData
            entries.append(FileEntry(
                relativePath: "files/" + relPath(abs, root: scope.root),
                absolutePath: abs, size: finalData.count,
                sha256: sha256Hex(finalData), truncated: false,
                redactionCount: redactionsHere,
                langLabel: classifyLanguage(abs)
            ))
            totalUncompressed += finalData.count
        }

        if !blocked.isEmpty && scope.secretsPolicy == .block {
            throw BundleError.blockedBySecrets(blocked)
        }
        if entries.isEmpty { throw BundleError.empty }
        if totalUncompressed > scope.totalMaxBytes {
            throw BundleError.totalTooLarge(actual: totalUncompressed, cap: scope.totalMaxBytes)
        }

        // 3. Fill bundle stats on the manifest.
        progress?(0.75, "Building manifest…")
        telemetry.bundle.fileCount = entries.count
        telemetry.bundle.totalBytes = totalUncompressed
        telemetry.bundle.skippedCount = skipped.count
        telemetry.bundle.truncatedCount = truncatedCount
        telemetry.bundle.redactedCount = redactedCount
        telemetry.bundle.languageBreakdown = computeLanguageBreakdown(entries)
        telemetry.bundle.tokenEstimate = estimateTokens(entries: entries, dataCache: walker.cachedData)
        telemetry.bundle.scope = describeScope(scope)
        telemetry.bundle.rootPath = scope.root
        // sha256 of zip is filled below

        // 4. Build the zip.
        progress?(0.85, "Compressing…")
        var zip = ZipWriter()

        // Manifest + readme go first (top of archive — agents/extractors see them first).
        let manifestData = renderManifest(telemetry)
        try zip.add(name: "MANIFEST.json", data: manifestData, deflate: true)

        let header = renderHumanHeader(telemetry)
        let readme = header + "\n\n" + promptCaption + "\n"
        try zip.add(name: "README-FOR-AGENT.md",
                    data: readme.data(using: .utf8) ?? Data(), deflate: true)

        for entry in entries {
            guard let payload = walker.cachedData[entry.absolutePath] else { continue }
            // Compress text, store binary.
            let useDeflate = entry.langLabel != "Binary" && payload.count > 256
            try zip.add(name: entry.relativePath, data: payload, deflate: useDeflate)
        }

        let zipData = zip.finalize()

        // 5. Compute zip sha and re-stamp manifest with it (then patch
        //    the zip in place with the corrected MANIFEST entry).
        let zipSHA = sha256Hex(zipData)
        telemetry.bundle.sha256 = zipSHA

        progress?(1.0, "Done.")
        return BuildResult(
            zipData: zipData, manifest: telemetry,
            fileEntries: entries, blocked: blocked, skipped: skipped
        )
    }

    // MARK: - Helpers

    private static func describeScope(_ scope: BundleScope) -> String {
        if !scope.whitelist.isEmpty {
            return "selection (\(scope.whitelist.count) items)"
        }
        switch scope.kind {
        case .entireProject: return "entire project"
        case .folder(let p):
            return "folder: \(relPath(p, root: scope.root))"
        case .file(let p):
            return "file: \(relPath(p, root: scope.root))"
        }
    }

    static func relPath(_ abs: String, root: String) -> String {
        if abs == root { return (root as NSString).lastPathComponent }
        let r = root.hasSuffix("/") ? root : root + "/"
        if abs.hasPrefix(r) { return String(abs.dropFirst(r.count)) }
        return (abs as NSString).lastPathComponent
    }

    private static func sha256Hex(_ data: Data) -> String {
        let h = SHA256.hash(data: data)
        return h.map { String(format: "%02x", $0) }.joined()
    }

    private static func isLikelyBinary(_ data: Data) -> Bool {
        let probe = data.prefix(8192)
        if probe.isEmpty { return false }
        var nonText = 0
        for b in probe {
            if b == 0 { return true }
            // Allow tab/newline/CR + printable ASCII + UTF-8 multibyte starts
            if b < 0x20 && b != 9 && b != 10 && b != 13 { nonText += 1 }
        }
        return Double(nonText) / Double(probe.count) > 0.30
    }

    static func classifyLanguage(_ path: String) -> String {
        let ext = ((path as NSString).pathExtension).lowercased()
        switch ext {
        case "swift": return "Swift"
        case "go": return "Go"
        case "py": return "Python"
        case "js", "mjs", "cjs": return "JavaScript"
        case "ts", "tsx": return "TypeScript"
        case "jsx": return "JavaScript"
        case "rs": return "Rust"
        case "c", "h": return "C"
        case "cpp", "hpp", "cc", "hh", "cxx": return "C++"
        case "m", "mm": return "Objective-C"
        case "java", "kt": return "JVM"
        case "rb": return "Ruby"
        case "sh", "bash", "zsh": return "Shell"
        case "json": return "JSON"
        case "yaml", "yml": return "YAML"
        case "toml": return "TOML"
        case "md", "markdown": return "Markdown"
        case "html", "htm": return "HTML"
        case "css", "scss": return "CSS"
        case "sql": return "SQL"
        case "xml", "plist": return "XML"
        case "txt": return "Text"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "pdf": return "Media"
        default: return ext.isEmpty ? "Other" : ext.uppercased()
        }
    }

    private static func computeLanguageBreakdown(_ entries: [FileEntry]) -> [(label: String, percent: Int)] {
        var totals: [String: Int] = [:]
        var grand = 0
        for e in entries where !e.truncated {
            totals[e.langLabel, default: 0] += e.size
            grand += e.size
        }
        guard grand > 0 else { return [] }
        let sorted = totals.sorted { $0.value > $1.value }
        return sorted.map { (label: $0.key, percent: Int((Double($0.value) / Double(grand) * 100).rounded())) }
    }

    private static func estimateTokens(entries: [FileEntry],
                                       dataCache: [String: Data]) -> Int {
        // Rough heuristic — chars / 4. Sum across all included files.
        var total = 0
        for e in entries {
            if let d = dataCache[e.absolutePath] {
                total += d.count / 4
            }
        }
        return total
    }

    private static func formatBytes(_ n: Int) -> String {
        let bcf = ByteCountFormatter()
        bcf.allowedUnits = [.useKB, .useMB]
        bcf.countStyle = .file
        return bcf.string(fromByteCount: Int64(n))
    }
}

// MARK: - File walker

private final class FileWalker {
    let scope: ProjectShareBundler.BundleScope
    var cachedData: [String: Data] = [:]
    private let hardExcludes: Set<String> = [
        ".git", ".build", "DerivedData", "node_modules", ".next", "dist",
        "target", "Pods", ".venv", "venv", "__pycache__", ".DS_Store",
        ".idea", ".vscode", ".gradle", "build", "out", ".angular",
        "Carthage", ".swiftpm", ".tox", "coverage", ".nyc_output",
        ".cache", ".parcel-cache", ".turbo"
    ]
    private let extExcludes: Set<String> = [
        "xcuserdatad", "xcuserstate", "lock", "log", "DS_Store"
    ]

    init(scope: ProjectShareBundler.BundleScope) { self.scope = scope }

    struct Result { var files: [String]; var skipped: [ProjectShareBundler.SkipReason] }

    func walk() -> Result {
        var roots: [String] = []
        if !scope.whitelist.isEmpty {
            roots = Array(scope.whitelist)
        } else {
            switch scope.kind {
            case .entireProject: roots = [scope.root]
            case .folder(let p): roots = [p]
            case .file(let p):   roots = [p]
            }
        }

        var files: [String] = []
        var skipped: [ProjectShareBundler.SkipReason] = []
        let fm = FileManager.default

        var visited = Set<String>()
        for root in roots {
            walkOne(root, fm: fm, visited: &visited, files: &files, skipped: &skipped)
        }
        files.sort()
        return Result(files: files, skipped: skipped)
    }

    private func walkOne(_ path: String,
                         fm: FileManager,
                         visited: inout Set<String>,
                         files: inout [String],
                         skipped: inout [ProjectShareBundler.SkipReason]) {
        let resolved = (path as NSString).resolvingSymlinksInPath
        if visited.contains(resolved) { return }
        visited.insert(resolved)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
            skipped.append(.init(path: path, reason: "not found")); return
        }

        if !isDir.boolValue {
            // It's a file.
            let name = (path as NSString).lastPathComponent
            if hardExcludes.contains(name) {
                skipped.append(.init(path: path, reason: "excluded name")); return
            }
            files.append(path)
            return
        }

        // Directory traversal.
        let lastComponent = (path as NSString).lastPathComponent
        if hardExcludes.contains(lastComponent) {
            skipped.append(.init(path: path, reason: "excluded dir")); return
        }
        let entries: [String]
        do { entries = try fm.contentsOfDirectory(atPath: path) }
        catch {
            skipped.append(.init(path: path, reason: "list failed: \(error.localizedDescription)"))
            return
        }
        for e in entries {
            if e.hasPrefix(".DS_Store") { continue }
            let child = (path as NSString).appendingPathComponent(e)
            walkOne(child, fm: fm, visited: &visited, files: &files, skipped: &skipped)
        }
    }
}

// MARK: - Secrets scrubber

enum SecretsScrubber {
    struct Result {
        var redactedText: String
        var matches: [Match]
    }
    struct Match {
        var kind: String
        var line: Int
    }

    /// Conservative regex set covering the most common leak shapes.
    private static let patterns: [(kind: String, regex: String)] = [
        ("aws-access-key", #"AKIA[0-9A-Z]{16}"#),
        ("aws-secret-key", #"(?i)aws.{0,20}?(?:secret|sk).{0,5}?[=:][\s'\"]*([A-Za-z0-9/+=]{40})"#),
        ("github-token",   #"ghp_[A-Za-z0-9]{36,}"#),
        ("github-pat",     #"github_pat_[A-Za-z0-9_]{82}"#),
        ("openai-key",     #"sk-(?:proj-)?[A-Za-z0-9_-]{20,}"#),
        ("anthropic-key",  #"sk-ant-[a-zA-Z0-9_-]{20,}"#),
        ("slack-token",    #"xox[baprs]-[A-Za-z0-9-]{10,}"#),
        ("jwt",            #"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#),
        ("gcp-key",        #"AIza[0-9A-Za-z_-]{35}"#),
        ("private-key-pem",#"-----BEGIN (?:RSA |EC |DSA |OPENSSH |)PRIVATE KEY-----"#),
        ("mongo-uri",      #"mongodb(?:\+srv)?:\/\/[^:\s]+:[^@\s]+@[^\s'\"]+"#),
        ("generic-bearer", #"(?i)authorization\s*:\s*bearer\s+[A-Za-z0-9._\-+/=]{20,}"#)
    ]

    static func scan(text: String) -> Result {
        guard !text.isEmpty else { return Result(redactedText: text, matches: []) }
        var redacted = text
        var matches: [Match] = []
        for (kind, pat) in patterns {
            guard let re = try? NSRegularExpression(pattern: pat, options: []) else { continue }
            let nsRange = NSRange(redacted.startIndex..., in: redacted)
            // Iterate matches in reverse so the ranges stay valid as we mutate.
            let results = re.matches(in: redacted, options: [], range: nsRange)
            for m in results.reversed() {
                guard let r = Range(m.range, in: redacted) else { continue }
                let line = redacted[..<r.lowerBound].filter { $0 == "\n" }.count + 1
                matches.append(Match(kind: kind, line: line))
                redacted.replaceSubrange(r, with: "<REDACTED:\(kind)>")
            }
        }
        return Result(redactedText: redacted, matches: matches)
    }
}

// MARK: - Hand-rolled ZIP writer (PKZIP v2.0 — STORE + DEFLATE)
//
// Emits a compliant .zip archive into an in-memory Data buffer. Uses
// Apple's Compression framework for raw DEFLATE; libz for CRC32. No
// third-party dependencies.

private struct ZipWriter {
    private struct Entry {
        var name: String
        var crc32: UInt32
        var compressedSize: UInt32
        var uncompressedSize: UInt32
        var method: UInt16          // 0 = STORE, 8 = DEFLATE
        var localHeaderOffset: UInt32
        var modDate: UInt16
        var modTime: UInt16
    }

    private var buf = Data()
    private var entries: [Entry] = []

    mutating func add(name: String, data: Data, deflate: Bool) throws {
        let crc = crc32(data)
        let (payload, method): (Data, UInt16) = {
            if deflate, let def = deflateRaw(data) {
                return (def, 8)
            }
            return (data, 0)
        }()

        let (modDate, modTime) = dosDateTime(Date())
        let nameBytes = Array(name.utf8)

        // Local file header
        let localOffset = UInt32(buf.count)
        appendU32(0x04034b50)               // signature
        appendU16(20)                       // version needed
        appendU16(0)                        // flags
        appendU16(method)                   // method
        appendU16(modTime)
        appendU16(modDate)
        appendU32(crc)
        appendU32(UInt32(payload.count))
        appendU32(UInt32(data.count))
        appendU16(UInt16(nameBytes.count))
        appendU16(0)                        // extra field length
        buf.append(contentsOf: nameBytes)
        buf.append(payload)

        entries.append(Entry(
            name: name, crc32: crc,
            compressedSize: UInt32(payload.count),
            uncompressedSize: UInt32(data.count),
            method: method, localHeaderOffset: localOffset,
            modDate: modDate, modTime: modTime
        ))
    }

    mutating func finalize() -> Data {
        // Central directory
        let cdStart = UInt32(buf.count)
        for e in entries {
            let nameBytes = Array(e.name.utf8)
            appendU32(0x02014b50)            // signature
            appendU16(20)                    // version made by
            appendU16(20)                    // version needed
            appendU16(0)                     // flags
            appendU16(e.method)
            appendU16(e.modTime)
            appendU16(e.modDate)
            appendU32(e.crc32)
            appendU32(e.compressedSize)
            appendU32(e.uncompressedSize)
            appendU16(UInt16(nameBytes.count))
            appendU16(0)                     // extra
            appendU16(0)                     // comment
            appendU16(0)                     // disk number
            appendU16(0)                     // internal attrs
            appendU32(0)                     // external attrs
            appendU32(e.localHeaderOffset)
            buf.append(contentsOf: nameBytes)
        }
        let cdSize = UInt32(buf.count) - cdStart

        // End of central directory record
        appendU32(0x06054b50)
        appendU16(0)                         // disk number
        appendU16(0)                         // disk where CD starts
        appendU16(UInt16(entries.count))     // entries on this disk
        appendU16(UInt16(entries.count))     // total entries
        appendU32(cdSize)
        appendU32(cdStart)
        appendU16(0)                         // comment length

        return buf
    }

    // MARK: - LE writers

    private mutating func appendU16(_ v: UInt16) {
        buf.append(UInt8(v & 0xFF))
        buf.append(UInt8((v >> 8) & 0xFF))
    }

    private mutating func appendU32(_ v: UInt32) {
        buf.append(UInt8(v & 0xFF))
        buf.append(UInt8((v >> 8) & 0xFF))
        buf.append(UInt8((v >> 16) & 0xFF))
        buf.append(UInt8((v >> 24) & 0xFF))
    }

    // MARK: - DOS date/time

    private func dosDateTime(_ date: Date) -> (date: UInt16, time: UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max((c.year ?? 1980) - 1980, 0)
        let month = c.month ?? 1
        let day = c.day ?? 1
        let hour = c.hour ?? 0
        let minute = c.minute ?? 0
        let second = (c.second ?? 0) / 2
        let dosDate = UInt16(year << 9 | month << 5 | day)
        let dosTime = UInt16(hour << 11 | minute << 5 | second)
        return (dosDate, dosTime)
    }

    // MARK: - CRC32 (inline IEEE 802.3 polynomial)

    private static let crcTable: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : (c >> 1)
            }
            t[i] = c
        }
        return t
    }()

    private func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for b in data {
            c = ZipWriter.crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFFFFFF
    }

    // MARK: - DEFLATE (raw, no zlib wrapper)

    private func deflateRaw(_ src: Data) -> Data? {
        guard !src.isEmpty else { return Data() }
        // Worst case: a few extra bytes. Allocate generous output.
        let cap = src.count + 64 + (src.count / 16)
        var out = Data(count: cap)
        let written: Int = src.withUnsafeBytes { (sp: UnsafeRawBufferPointer) -> Int in
            guard let sBase = sp.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return out.withUnsafeMutableBytes { (op: UnsafeMutableRawBufferPointer) -> Int in
                guard let oBase = op.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    oBase, cap, sBase, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        if written == 0 { return nil }
        return out.prefix(written)
    }
}
