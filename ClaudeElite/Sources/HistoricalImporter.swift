import Foundation
import SwiftUI

/// Scans every `~/.claude/projects/**/*.jsonl` file on disk, extracts usage
/// metadata from assistant messages, prices each one with current Anthropic
/// rates, and imports the results into UsageStore so every dashboard surface
/// reflects real lifetime data — not just what's been sent through ClaudeElite.
@MainActor
@Observable final class HistoricalImporter {
    static let shared = HistoricalImporter()

    var isRunning: Bool = false
    var progress: Double = 0
    var filesScanned: Int = 0
    var totalFiles: Int = 0
    var entriesImported: Int = 0
    var lastRun: Date?
    var lastError: String = ""
    var projectsSeen: Set<String> = []
    var rateLimitEventsSeen: Int = 0

    private var stateFile: String {
        DemoMode.supportRoot
            .appendingPathComponent("import-state.json").path
    }
    /// Bump this when entry shape changes — a mismatch on launch triggers
    /// a full re-scan so historical entries pick up new fields like
    /// projectPath or costIsExact.
    private static let currentSchemaVersion = 3

    private struct State: Codable {
        var importedFilePaths: [String: String] = [:]  // path → last-seen mtime
        var lastRun: Date?
        var schemaVersion: Int = 1
    }
    private var state = State()

    init() { loadState() }

    // MARK: - Pricing

    /// Cost per 1M tokens (USD). Values below reflect published list prices
    /// for the Claude 4.x generation as of 2026-04. Cache read is 10% of base
    /// input; cache creation is billed at base input rate (5m) or 1.25× (1h).
    struct ModelPricing {
        let inPerM: Double
        let outPerM: Double
        let cacheReadPerM: Double
        let cacheWritePerM: Double
    }

    nonisolated static let pricing: [String: ModelPricing] = [
        // Opus 4.x
        "claude-opus-4-7":        .init(inPerM: 15, outPerM: 75, cacheReadPerM: 1.50, cacheWritePerM: 18.75),
        "claude-opus-4-7[1m]":    .init(inPerM: 15, outPerM: 75, cacheReadPerM: 1.50, cacheWritePerM: 18.75),
        "claude-opus-4-6":        .init(inPerM: 15, outPerM: 75, cacheReadPerM: 1.50, cacheWritePerM: 18.75),
        // Sonnet 4.x
        "claude-sonnet-4-6":      .init(inPerM: 3,  outPerM: 15, cacheReadPerM: 0.30, cacheWritePerM: 3.75),
        "claude-sonnet-4-6[1m]":  .init(inPerM: 3,  outPerM: 15, cacheReadPerM: 0.30, cacheWritePerM: 3.75),
        // Haiku 4.5
        "claude-haiku-4-5-20251001": .init(inPerM: 0.80, outPerM: 4, cacheReadPerM: 0.08, cacheWritePerM: 1.00),
    ]

    nonisolated static func priceFor(_ model: String) -> ModelPricing {
        if let exact = pricing[model] { return exact }
        let lower = model.lowercased()
        if lower.contains("opus") {
            return pricing["claude-opus-4-7"] ?? .init(inPerM: 15, outPerM: 75, cacheReadPerM: 1.50, cacheWritePerM: 18.75)
        }
        if lower.contains("sonnet") {
            return pricing["claude-sonnet-4-6"] ?? .init(inPerM: 3, outPerM: 15, cacheReadPerM: 0.30, cacheWritePerM: 3.75)
        }
        if lower.contains("haiku") {
            return pricing["claude-haiku-4-5-20251001"] ?? .init(inPerM: 0.80, outPerM: 4, cacheReadPerM: 0.08, cacheWritePerM: 1.00)
        }
        // Unknown model — zero it out so we don't invent numbers.
        return .init(inPerM: 0, outPerM: 0, cacheReadPerM: 0, cacheWritePerM: 0)
    }

    // MARK: - Import

    /// Full import: scans every jsonl file, skips files that haven't changed
    /// since last run, and merges new usage entries into UsageStore.
    func importAll(force: Bool = false) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false; lastRun = Date(); saveState() }

        // Schema bump → wipe state + existing entries so we re-ingest with
        // the new fields populated.
        var mustReset = force
        if state.schemaVersion < Self.currentSchemaVersion {
            mustReset = true
            state.importedFilePaths.removeAll()
            state.schemaVersion = Self.currentSchemaVersion
            UsageStore.shared.resetAll()
        }

        let root = NSString(string: "~/.claude/projects").expandingTildeInPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else {
            lastError = "no ~/.claude/projects directory"; return
        }

        // Collect every jsonl path once, sorted oldest→newest by mtime so the
        // imported entries accumulate chronologically in UsageStore.
        let files: [URL] = collectJSONL(root: root, fm: fm)
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
        totalFiles = files.count
        filesScanned = 0
        entriesImported = 0

        // De-dupe against already-imported entries by (sessionId, timestamp).
        var seenKeys = Set<String>(UsageStore.shared.entries.map { "\($0.sessionId.uuidString)|\($0.timestamp.timeIntervalSince1970)" })
        var newEntries: [UsageStore.Entry] = []

        for url in files {
            filesScanned += 1
            progress = Double(filesScanned) / Double(max(1, totalFiles))

            let path = url.path
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            let mtimeStr = String(mtime)

            if !force && !mustReset, state.importedFilePaths[path] == mtimeStr { continue }

            await scanFile(url, newEntries: &newEntries, seenKeys: &seenKeys)
            state.importedFilePaths[path] = mtimeStr

            if filesScanned % 25 == 0 {
                // Yield to main thread so UI stays responsive during a big sweep
                await Task.yield()
            }
        }

        // One-shot batch import preserves real historical timestamps.
        if !newEntries.isEmpty {
            UsageStore.shared.importBatch(newEntries)
            entriesImported = newEntries.count
        }
    }

    private func collectJSONL(root: String, fm: FileManager) -> [URL] {
        var out: [URL] = []
        let base = URL(fileURLWithPath: root)
        guard let enumerator = fm.enumerator(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles],
            errorHandler: nil
        ) else { return [] }
        for case let url as URL in enumerator {
            if url.pathExtension == "jsonl" { out.append(url) }
        }
        return out
    }

    private func scanFile(_ url: URL, newEntries: inout [UsageStore.Entry], seenKeys: inout Set<String>) async {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return }
        // Stream line by line
        var line = Data()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoNoFrac = ISO8601DateFormatter()

        for byte in data {
            if byte == 0x0A {  // '\n'
                if !line.isEmpty {
                    process(line: line, url: url, iso: iso, isoNoFrac: isoNoFrac,
                            newEntries: &newEntries, seenKeys: &seenKeys)
                }
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(byte)
            }
        }
        if !line.isEmpty {
            process(line: line, url: url, iso: iso, isoNoFrac: isoNoFrac,
                    newEntries: &newEntries, seenKeys: &seenKeys)
        }
    }

    private func process(
        line: Data, url: URL,
        iso: ISO8601DateFormatter, isoNoFrac: ISO8601DateFormatter,
        newEntries: inout [UsageStore.Entry], seenKeys: inout Set<String>
    ) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let type = obj["type"] as? String ?? ""

        // Record which projects we've seen, for the importer summary UI.
        if let cwd = obj["cwd"] as? String {
            projectsSeen.insert(cwd)
        }

        if type != "assistant" { return }
        guard let msg = obj["message"] as? [String: Any] else { return }
        guard let model = msg["model"] as? String else { return }
        guard let usage = msg["usage"] as? [String: Any] else { return }
        let cwd = obj["cwd"] as? String

        let input   = usage["input_tokens"] as? Int ?? 0
        let output  = usage["output_tokens"] as? Int ?? 0
        let cRead   = usage["cache_read_input_tokens"] as? Int ?? 0
        let cWrite  = usage["cache_creation_input_tokens"] as? Int ?? 0

        // Skip empties so our list stays useful.
        if input == 0 && output == 0 && cRead == 0 && cWrite == 0 { return }

        // Timestamp
        let tsStr = obj["timestamp"] as? String ?? ""
        let ts = iso.date(from: tsStr) ?? isoNoFrac.date(from: tsStr) ?? Date()

        // Session ID — jsonl uses a real UUID string; fall back to file-derived UUID if missing.
        let sessionIdStr = obj["sessionId"] as? String ?? ""
        let sessionId = UUID(uuidString: sessionIdStr) ?? UUID()

        let dedupeKey = "\(sessionId.uuidString)|\(ts.timeIntervalSince1970)"
        if seenKeys.contains(dedupeKey) { return }
        seenKeys.insert(dedupeKey)

        let p = Self.priceFor(model)
        let cost =
            Double(input)  * p.inPerM        / 1_000_000 +
            Double(output) * p.outPerM       / 1_000_000 +
            Double(cRead)  * p.cacheReadPerM / 1_000_000 +
            Double(cWrite) * p.cacheWritePerM / 1_000_000

        newEntries.append(.init(
            sessionId: sessionId, timestamp: ts, model: model,
            inputTokens: input, outputTokens: output,
            cacheReadTokens: cRead, cacheWriteTokens: cWrite,
            costUsd: cost,
            projectPath: cwd,
            costIsExact: false   // list-price estimate from tokens only
        ))
    }

    // MARK: - State

    private func loadState() {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: stateFile)),
           let s = try? JSONDecoder().decode(State.self, from: d) {
            state = s
            lastRun = s.lastRun
        }
    }

    private func saveState() {
        state.lastRun = lastRun
        let dir = URL(fileURLWithPath: stateFile).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(state) {
            try? d.write(to: URL(fileURLWithPath: stateFile))
        }
    }

    /// Launch-time sweep. Always runs — the per-file mtime dedupe in `state`
    /// means subsequent launches only touch files that actually changed.
    static func autoImportIfNeeded() {
        // Demo mode's usage numbers come from the seeder. Scanning the real
        // ~/.claude/projects here would pull the user's actual project paths
        // and spend into the demo dashboards.
        guard !DemoMode.isActive else { return }
        Task { @MainActor in
            await HistoricalImporter.shared.importAll()
        }
    }
}
