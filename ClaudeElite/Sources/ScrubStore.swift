import Foundation
import AppKit
import CryptoKit
import SQLite3

/// Backing store for the Scrub tab. Each click of Scrub starts a *Scrub
/// session* (a run) with three passes over the chat history:
///
///   1. Vault — Vault's daemon reads every history store itself and reports
///      where any stored Vault secret appears (values never leave Vault).
///   2. Patterns — MessageScrubber's secret-shape regexes over message and
///      tool text; each hit is checked against Vault (`check`).
///   3. Agent — a Claude session (visible in the sidebar like any other)
///      reviews pre-redacted snippets for secrets the patterns miss.
///
/// Findings already in Vault → Redact. Findings not in Vault → Add to Vault
/// (staged for approval in Vault.app, then redacted) / Redact only / Ignore.
/// Found secret values are never written to the Scrub state file — only a
/// pointer to where they live, re-read when needed.
@MainActor
@Observable
final class ScrubStore {
    static let shared = ScrubStore()

    struct ValueRef: Codable, Hashable {
        var eventId: String
        var column: String
        var byteOffset: Int
        var byteLength: Int
    }

    struct Run: Codable, Identifiable, Hashable {
        var id: String
        var startedAt: Date
        var finishedAt: Date?
        var status: String            // running | review | done | failed
        var phase: String
        var vaultStatus: String       // "" | ok | unavailable reason
        var agentSessionId: UUID?
        var rowsScanned: Int = 0
        var keysChecked: Int = 0
        var error: String?
    }

    struct Finding: Codable, Identifiable, Hashable {
        var id: String
        var runId: String
        var source: String            // vault | pattern | agent
        var kind: String
        var vaultKey: String?         // set when the value is already in Vault
        var preview: String           // masked
        var occurrences: Int
        var sessionIds: [String]
        var suggestedKey: String
        var issuer: String
        var note: String
        var state: String             // open | staged | redacted | ignored | failed
        var stageId: String?
        var ref: ValueRef?
        var matches: [VaultClient.Match]?
        var message: String?
        var valueHash: String?
    }

    private(set) var runs: [Run] = []
    private(set) var findings: [Finding] = []
    private(set) var busyFindings: Set<String> = []
    var selectedRunId: String?
    /// Highest event timestamp covered by a finished pattern/agent pass.
    private var watermark: Double = 0
    /// Short hashes of values the user already resolved (ignored/redacted).
    private var resolvedHashes: Set<String> = []
    private var stagePoller: Timer?

    var activeRun: Run? { runs.first { $0.status == "running" } }
    var isScanning: Bool { activeRun != nil }

    private var stateURL: URL { DemoMode.supportRoot.appendingPathComponent("scrub-runs.json") }
    private var dbPath: String { DemoMode.supportRoot.appendingPathComponent("sessions.sqlite").path }

    private init() {
        load()
        // A run that was mid-flight when the app quit can't resume.
        for i in runs.indices where runs[i].status == "running" {
            runs[i].status = "failed"; runs[i].error = "Interrupted (app quit)."; runs[i].phase = "Interrupted"
        }
        if findings.contains(where: { $0.state == "staged" }) { startStagePoller() }
    }

    func findings(for runId: String) -> [Finding] { findings.filter { $0.runId == runId } }

    // MARK: - Run

    func startScrub() {
        guard !isScanning else { return }
        let run = Run(id: UUID().uuidString, startedAt: Date(), status: "running",
                      phase: "Connecting to Vault…", vaultStatus: "")
        runs.insert(run, at: 0)
        selectedRunId = run.id
        save()
        let runId = run.id
        let since = watermark
        let dbPath = self.dbPath
        let skipSessions = Set(runs.compactMap { $0.agentSessionId?.uuidString.lowercased() })
        let resolved = resolvedHashes

        Task {
            // 1. Vault leak scan
            let probe = await Task.detached { VaultClient.probe() }.value
            var vaultOK = probe == nil
            var vaultMatches: [VaultClient.Match] = []
            update(runId) { $0.vaultStatus = probe ?? "ok" }
            if vaultOK {
                update(runId) { $0.phase = "Vault is scanning your chat history…" }
                do {
                    let (job, keys) = try await Task.detached { try VaultClient.scanStart(ScrubStores.vaultSources) }.value
                    update(runId) { $0.keysChecked = keys }
                    while true {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                        let st = try await Task.detached { try VaultClient.scanStatus(job) }.value
                        let gb = Double(st.scanned_bytes) / 1e9
                        update(runId) { $0.phase = String(format: "Vault scan: %@ · %.1f GB read · %d hit(s)", st.progress, gb, st.match_count) }
                        if st.state != "running" {
                            if let e = st.error { throw VaultClient.VaultError(code: "scan", message: e) }
                            break
                        }
                    }
                    vaultMatches = try await Task.detached { try VaultClient.scanResults(job) }.value
                } catch {
                    vaultOK = false
                    update(runId) { $0.vaultStatus = "Vault scan failed: \(error.localizedDescription)" }
                }
            }
            addVaultFindings(vaultMatches, runId: runId)

            // 2. Pattern pass
            update(runId) { $0.phase = "Checking message and tool text for secret patterns…" }
            let scan = await Task.detached { Self.patternPass(dbPath: dbPath, since: since, skipSessions: skipSessions) }.value
            update(runId) { $0.rowsScanned = scan.rows }
            var candidates = scan.hits.filter { !resolved.contains($0.valueHash) }
            if vaultOK && !candidates.isEmpty {
                let values = candidates.map(\.value)
                if let keys = try? await Task.detached(operation: { try VaultClient.check(values) }).value,
                   keys.count == candidates.count {
                    // Already in Vault → the Vault pass found (and reports) every copy.
                    candidates = zip(candidates, keys).filter { $0.1 == nil }.map(\.0)
                }
            }
            addValueFindings(candidates, runId: runId, source: "pattern")

            // 3. Agent review
            update(runId) { $0.phase = "Preparing snippets for the Scrub agent…" }
            let known = candidates.map(\.value)
            let dir = DemoMode.supportRoot.appendingPathComponent("scrub-sessions/\(runId)")
            let corpusCount = await Task.detached {
                Self.buildCorpus(dbPath: dbPath, since: since, skipSessions: skipSessions,
                                 knownValues: known, vaultMatches: vaultMatches, dir: dir)
            }.value
            if corpusCount > 0 {
                await runAgent(runId: runId, dir: dir, snippetCount: corpusCount, vaultOK: vaultOK, resolved: resolved)
            }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("corpus.jsonl"))

            watermark = max(watermark, scan.maxTimestamp)
            let open = findings(for: runId).contains { $0.state == "open" }
            update(runId) {
                $0.finishedAt = Date()
                $0.status = open ? "review" : "done"
                $0.phase = open ? "Waiting for your decisions" : "Complete — nothing to act on"
            }
        }
    }

    private func update(_ runId: String, _ f: (inout Run) -> Void) {
        guard let i = runs.firstIndex(where: { $0.id == runId }) else { return }
        f(&runs[i])
        save()
    }

    private func addVaultFindings(_ matches: [VaultClient.Match], runId: String) {
        for (key, ms) in Dictionary(grouping: matches, by: \.key) {
            let sessions = Self.sessionIds(for: ms)
            findings.append(Finding(
                id: UUID().uuidString, runId: runId, source: "vault", kind: "vault", vaultKey: key,
                preview: key, occurrences: ms.count, sessionIds: sessions, suggestedKey: key, issuer: "",
                note: "Stored in Vault, but its value appears in your history. Redact it here, and rotate it with the issuer if it may have been exposed.",
                state: "open", stageId: nil, ref: nil, matches: ms, message: nil, valueHash: nil))
        }
        save()
    }

    struct Hit: Sendable {
        var value: String
        var valueHash: String
        var kind: String
        var ref: ValueRef
        var sessionId: String
        var occurrences: Int
        var issuer: String = ""
        var suggestedKey: String = ""
        var note: String = ""
    }

    private func addValueFindings(_ hits: [Hit], runId: String, source: String) {
        let existing = Set(findings.filter { $0.runId == runId }.compactMap(\.valueHash))
        for h in hits where !existing.contains(h.valueHash) {
            findings.append(Finding(
                id: UUID().uuidString, runId: runId, source: source, kind: h.kind, vaultKey: nil,
                preview: Self.mask(h.value), occurrences: h.occurrences, sessionIds: [h.sessionId],
                suggestedKey: h.suggestedKey.isEmpty ? Self.suggestKey(kind: h.kind) : h.suggestedKey,
                issuer: h.issuer, note: h.note.isEmpty ? Self.describe(kind: h.kind) : h.note,
                state: "open", stageId: nil, ref: h.ref, matches: nil, message: nil, valueHash: h.valueHash))
        }
        save()
    }

    // MARK: - Agent

    private func runAgent(runId: String, dir: URL, snippetCount: Int, vaultOK: Bool, resolved: Set<String>) async {
        let store = SessionStore.shared
        let s = ClaudeSession(workingDir: dir.path)
        let df = DateFormatter(); df.dateFormat = "MMM d, h:mm a"
        s.title = "Scrub · \(df.string(from: Date()))"
        s.config.model = "sonnet"
        s.config.permissionMode = "acceptEdits"
        store.liveSessions[s.id] = s
        store.ensureSession(s)
        store.loadSessions()
        update(runId) { $0.agentSessionId = s.id; $0.phase = "Scrub agent reviewing \(snippetCount) snippet(s)…" }
        s.send(Self.agentPrompt)

        let findingsURL = dir.appendingPathComponent("findings.json")
        let deadline = Date().addingTimeInterval(45 * 60)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        while Date() < deadline {
            if !s.isStreaming && s.hasEverRun { break }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard let data = try? Data(contentsOf: findingsURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            update(runId) { $0.phase = "Scrub agent finished without a findings file" }
            return
        }
        try? FileManager.default.removeItem(at: findingsURL)
        let dbPath = self.dbPath
        var hits = await Task.detached { Self.verifyAgentFindings(arr, dbPath: dbPath) }.value
        hits = hits.filter { !resolved.contains($0.valueHash) }
        if vaultOK && !hits.isEmpty {
            let values = hits.map(\.value)
            if let keys = try? await Task.detached(operation: { try VaultClient.check(values) }).value, keys.count == hits.count {
                hits = zip(hits, keys).filter { $0.1 == nil }.map(\.0)
            }
        }
        addValueFindings(hits, runId: runId, source: "agent")
    }

    static let agentPrompt = """
    You are the Scrub agent for ClaudeElite. The file `corpus.jsonl` in this folder holds snippets from the user's chat history, one JSON object per line: {"event_id": "...", "kind": "...", "text": "..."}. Secrets that are already known appear as <REDACTED:...> tags; ignore those.

    Find any OTHER sensitive values that shouldn't sit in plain chat history: passwords, API keys and tokens, private keys, seed or recovery phrases, wallet private keys, session cookies, 2FA/TOTP secrets, database URLs with credentials, SSH keys, and personal identity or financial numbers.

    Ignore placeholders and examples ("your-api-key", "xxxx", "<token>", "sk-..."), public identifiers (wallet addresses, public keys, transaction and commit hashes, UUIDs, contract addresses), and anything already <REDACTED>.

    The corpus can be large, so use Grep to find likely lines and Read in chunks.

    Write your result to `findings.json` in this folder as a JSON array of objects:
    {"event_id": "...", "value": "<the exact secret substring as it appears in text>", "kind": "password|api-key|token|private-key|seed-phrase|cookie|totp-secret|db-url|ssh-key|personal", "issuer": "<service it belongs to, or empty>", "suggested_key": "<camelCase Vault key name, e.g. binanceApiKey>", "reason": "<one short sentence>"}
    Write [] if you find nothing. Never repeat a secret value in your chat replies; only write values to findings.json. When done, reply with a one-line summary giving counts only.
    """

    // MARK: - Actions

    func redact(_ f: Finding) {
        guard !busyFindings.contains(f.id) else { return }
        busyFindings.insert(f.id)
        let dbPath = self.dbPath
        Task {
            let outcome: ScrubRedactor.Outcome
            if let ms = f.matches, let key = f.vaultKey {
                outcome = await Task.detached { ScrubRedactor.apply(ms, tag: { _ in "<REDACTED:vault:\(key)>" }) }.value
            } else if let ref = f.ref,
                      let value = await Task.detached(operation: { Self.readValue(ref, dbPath: dbPath) }).value {
                let tag = "<REDACTED:\(f.kind)>"
                outcome = await Task.detached { ScrubRedactor.redactValues([(value, tag)]) }.value
            } else {
                setState(f.id, "failed", "The original text has changed; nothing to redact.")
                busyFindings.remove(f.id); return
            }
            let msg = outcome.skipped > 0
                ? "Redacted \(outcome.applied); \(outcome.skipped) changed since the scan (run Scrub again)."
                : "Redacted \(outcome.applied) occurrence(s)."
            if let h = f.valueHash { resolvedHashes.insert(h) }
            setState(f.id, "redacted", msg)
            busyFindings.remove(f.id)
        }
    }

    func addToVault(_ f: Finding, key: String) {
        guard let ref = f.ref, !busyFindings.contains(f.id) else { return }
        busyFindings.insert(f.id)
        let dbPath = self.dbPath
        let titles = f.sessionIds.compactMap { sid in
            SessionStore.shared.sessions.first { $0.id.uuidString.lowercased() == sid.lowercased() }?.title
        }
        let source = "ClaudeElite Scrub · found in " + (titles.isEmpty ? "chat history" : titles.prefix(3).joined(separator: ", "))
        Task {
            do {
                guard let value = await Task.detached(operation: { Self.readValue(ref, dbPath: dbPath) }).value else {
                    setState(f.id, "failed", "The original text has changed; can't read the value."); busyFindings.remove(f.id); return
                }
                let kind = f.kind, issuer = f.issuer, note = f.note
                let id = try await Task.detached {
                    try VaultClient.stage(suggestedKey: key, value: value, kind: kind, issuer: issuer, note: note, source: source)
                }.value
                if let i = findings.firstIndex(where: { $0.id == f.id }) {
                    findings[i].stageId = id; findings[i].suggestedKey = key
                }
                setState(f.id, "staged", "Waiting for approval in Vault.")
                if let vaultApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.stephen.vault") {
                    NSWorkspace.shared.openApplication(at: vaultApp, configuration: .init(), completionHandler: nil)
                }
                startStagePoller()
            } catch {
                setState(f.id, "open", "Couldn't send to Vault: \(error.localizedDescription)")
            }
            busyFindings.remove(f.id)
        }
    }

    func ignore(_ f: Finding) {
        if let h = f.valueHash { resolvedHashes.insert(h) }
        setState(f.id, "ignored", nil)
    }

    func reopen(_ f: Finding) { setState(f.id, "open", nil) }

    /// Remove a finished Scrub session and its findings from the list. The
    /// agent's chat session stays in the sidebar like any other.
    func deleteRun(_ id: String) {
        guard runs.first(where: { $0.id == id })?.status != "running" else { return }
        runs.removeAll { $0.id == id }
        findings.removeAll { $0.runId == id }
        if selectedRunId == id { selectedRunId = runs.first?.id }
        // With no sessions left, the next Scrub covers all history again.
        if runs.isEmpty { watermark = 0; resolvedHashes = [] }
        save()
    }

    private func setState(_ id: String, _ state: String, _ message: String?) {
        guard let i = findings.firstIndex(where: { $0.id == id }) else { return }
        findings[i].state = state
        findings[i].message = message
        let runId = findings[i].runId
        if let r = runs.firstIndex(where: { $0.id == runId }), runs[r].status == "review",
           !findings.contains(where: { $0.runId == runId && ($0.state == "open" || $0.state == "staged") }) {
            runs[r].status = "done"; runs[r].phase = "Complete"
        }
        save()
    }

    private func startStagePoller() {
        guard stagePoller == nil else { return }
        stagePoller = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollStaged() }
        }
    }

    private func pollStaged() {
        let staged = findings.filter { $0.state == "staged" && !busyFindings.contains($0.id) }
        if staged.isEmpty { stagePoller?.invalidate(); stagePoller = nil; return }
        let dbPath = self.dbPath
        for f in staged {
            guard let sid = f.stageId else { continue }
            busyFindings.insert(f.id)
            Task {
                let st = try? await Task.detached { try VaultClient.stageStatus(sid) }.value
                switch st?.state {
                case "stored":
                    let key = st?.key ?? f.suggestedKey
                    if let ref = f.ref, let value = await Task.detached(operation: { Self.readValue(ref, dbPath: dbPath) }).value {
                        let o = await Task.detached { ScrubRedactor.redactValues([(value, "<REDACTED:vault:\(key)>")]) }.value
                        if let h = f.valueHash { resolvedHashes.insert(h) }
                        setState(f.id, "redacted", "Saved to Vault as \(key); redacted \(o.applied) occurrence(s).")
                    } else {
                        setState(f.id, "redacted", "Saved to Vault as \(key).")
                    }
                case "rejected":
                    setState(f.id, "open", "Rejected in Vault.")
                case "unknown":
                    setState(f.id, "open", "Vault restarted before approval — add it again.")
                default:
                    break
                }
                busyFindings.remove(f.id)
            }
        }
    }

    // MARK: - History reading (background)

    struct PatternScan: Sendable { var hits: [Hit]; var rows: Int; var maxTimestamp: Double }

    nonisolated static func excludeClause(_ skip: Set<String>) -> String {
        skip.isEmpty ? "" : " AND lower(session_id) NOT IN (\(skip.map { "'\($0)'" }.joined(separator: ",")))"
    }

    nonisolated static func patternPass(dbPath: String, since: Double, skipSessions: Set<String>) -> PatternScan {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db); return PatternScan(hits: [], rows: 0, maxTimestamp: since)
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT id, session_id, timestamp, text, tool_input FROM events WHERE timestamp > ?" + excludeClause(skipSessions) + ";"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return PatternScan(hits: [], rows: 0, maxTimestamp: since) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since)
        var byValue: [String: Hit] = [:]
        var rows = 0
        var maxTs = since
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows += 1
            guard let idC = sqlite3_column_text(stmt, 0), let sidC = sqlite3_column_text(stmt, 1) else { continue }
            maxTs = max(maxTs, sqlite3_column_double(stmt, 2))
            for (ci, col) in [(3, "text"), (4, "tool_input")] {
                guard let c = sqlite3_column_text(stmt, Int32(ci)) else { continue }
                let text = String(cString: c)
                for m in MessageScrubber.shapeMatches(in: text) where !looksLikePlaceholder(m.value) {
                    if var h = byValue[m.value] { h.occurrences += 1; byValue[m.value] = h; continue }
                    guard let r = text.range(of: m.value) else { continue }
                    let off = text.utf8.distance(from: text.startIndex, to: r.lowerBound)
                    byValue[m.value] = Hit(value: m.value, valueHash: shortHash(m.value), kind: m.kind,
                                           ref: ValueRef(eventId: String(cString: idC), column: col,
                                                         byteOffset: off, byteLength: m.value.utf8.count),
                                           sessionId: String(cString: sidC), occurrences: 1)
                }
            }
        }
        return PatternScan(hits: Array(byValue.values), rows: rows, maxTimestamp: maxTs)
    }

    nonisolated static func looksLikePlaceholder(_ v: String) -> Bool {
        let l = v.lowercased()
        return ["example", "xxxx", "your_", "your-", "<", "...", "placeholder", "redacted", "dummy", "changeme"]
            .contains { l.contains($0) }
    }

    private static let sensitiveRegex = try! NSRegularExpression(pattern:
        #"(?i)(passw|passwd|pwd|secret|token|api[ _-]?key|apikey|private[ _-]?key|seed|mnemonic|recovery|2fa|totp|otp|credential|login|bearer|cookie|ssn|iban|routing|account number|card number|cvv)|[A-Za-z0-9+/_\-]{32,}|0x[0-9a-fA-F]{64}"#)

    /// Write corpus.jsonl: snippets around sensitive-looking text, newest first,
    /// with every already-known secret replaced by a tag. Returns snippet count.
    nonisolated static func buildCorpus(dbPath: String, since: Double, skipSessions: Set<String>,
                                        knownValues: [String], vaultMatches: [VaultClient.Match], dir: URL) -> Int {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return 0 }
        defer { sqlite3_close(db) }
        // Vault hits in sessions.sqlite (source 0) text columns, by event id.
        var vaultRanges: [String: [VaultClient.Match]] = [:]
        for m in vaultMatches where m.source_index == 0 && (m.column == "text" || m.column == "tool_input") {
            vaultRanges["\(m.location)|\(m.column!)", default: []].append(m)
        }
        var stmt: OpaquePointer?
        let sql = "SELECT id, kind, text, tool_input, session_id FROM events WHERE timestamp > ? AND kind IN ('userMessage','assistantText','toolResult','toolUse')"
            + excludeClause(skipSessions) + " ORDER BY timestamp DESC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since)
        // Newest first, but no session may take more than its share, so one
        // long recent session can't crowd the rest of history out.
        let cap = 6_000_000
        let perSession = 25
        var perSessionCount: [String: Int] = [:]
        var out = Data()
        var count = 0
        while sqlite3_step(stmt) == SQLITE_ROW, out.count < cap {
            guard let idC = sqlite3_column_text(stmt, 0), let kC = sqlite3_column_text(stmt, 1),
                  let sC = sqlite3_column_text(stmt, 4) else { continue }
            let id = String(cString: idC), kind = String(cString: kC), sid = String(cString: sC)
            if perSessionCount[sid, default: 0] >= perSession { continue }
            for (ci, col) in [(2, "text"), (3, "tool_input")] {
                guard let p = sqlite3_column_blob(stmt, Int32(ci)) else { continue }
                var bytes = Array(UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(stmt, Int32(ci)))))
                for m in (vaultRanges["\(id)|\(col)"] ?? []).sorted(by: { $0.byte_offset > $1.byte_offset })
                where m.byte_offset + m.byte_length <= bytes.count {
                    bytes.replaceSubrange(m.byte_offset..<(m.byte_offset + m.byte_length), with: Array("<REDACTED:vault:\(m.key)>".utf8))
                }
                var text = String(decoding: bytes, as: UTF8.self)
                for v in knownValues where text.contains(v) { text = text.replacingOccurrences(of: v, with: "<REDACTED:known>") }
                let ns = text as NSString
                var windows: [NSRange] = []
                for m in sensitiveRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
                where !isNoiseToken(ns.substring(with: m.range)) {
                    let lo = max(0, m.range.location - 300), hi = min(ns.length, m.range.location + m.range.length + 300)
                    if let last = windows.last, lo <= last.location + last.length {
                        windows[windows.count - 1] = NSRange(location: last.location, length: hi - last.location)
                    } else {
                        windows.append(NSRange(location: lo, length: hi - lo))
                    }
                }
                for w in windows.prefix(4) {
                    let line: [String: String] = ["event_id": id, "kind": kind, "text": ns.substring(with: w)]
                    if let d = try? JSONSerialization.data(withJSONObject: line) {
                        out.append(d); out.append(0x0A); count += 1
                        perSessionCount[sid, default: 0] += 1
                    }
                }
            }
        }
        guard count > 0 else { return 0 }
        let url = dir.appendingPathComponent("corpus.jsonl")
        FileManager.default.createFile(atPath: url.path, contents: out, attributes: [.posixPermissions: 0o600])
        return count
    }

    /// Long tokens that are almost never secrets: hex hashes, UUIDs, paths,
    /// and identifier-like words.
    nonisolated static func isNoiseToken(_ t: String) -> Bool {
        guard t.count >= 32 else { return false }   // keyword hits
        if t.hasPrefix("0x") { return false }
        if t.allSatisfy(\.isHexDigit) || t.filter({ $0 != "-" }).allSatisfy(\.isHexDigit) { return true }
        if t.filter({ $0 == "/" }).count >= 2 { return true }
        if !t.contains(where: \.isNumber) { return true }
        return false
    }

    /// Keep agent findings whose value really appears in the named event.
    nonisolated static func verifyAgentFindings(_ arr: [[String: Any]], dbPath: String) -> [Hit] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        var byValue: [String: Hit] = [:]
        for obj in arr {
            guard let eid = obj["event_id"] as? String, let value = obj["value"] as? String,
                  value.utf8.count >= 6, !value.contains("<REDACTED"), !looksLikePlaceholder(value) else { continue }
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT session_id, text, tool_input FROM events WHERE id=?;", -1, &stmt, nil)
            sqlite3_bind_text(stmt, 1, eid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let sidC = sqlite3_column_text(stmt, 0) else { continue }
            for (ci, col) in [(1, "text"), (2, "tool_input")] {
                guard let c = sqlite3_column_text(stmt, Int32(ci)) else { continue }
                let text = String(cString: c)
                guard let r = text.range(of: value) else { continue }
                if byValue[value] != nil { byValue[value]!.occurrences += 1; break }
                byValue[value] = Hit(
                    value: value, valueHash: shortHash(value), kind: (obj["kind"] as? String) ?? "secret",
                    ref: ValueRef(eventId: eid, column: col, byteOffset: text.utf8.distance(from: text.startIndex, to: r.lowerBound),
                                  byteLength: value.utf8.count),
                    sessionId: String(cString: sidC), occurrences: 1,
                    issuer: (obj["issuer"] as? String) ?? "", suggestedKey: (obj["suggested_key"] as? String) ?? "",
                    note: (obj["reason"] as? String) ?? "")
                break
            }
        }
        return Array(byValue.values)
    }

    nonisolated static func readValue(_ ref: ValueRef, dbPath: String) -> String? {
        guard ref.column == "text" || ref.column == "tool_input" else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT \(ref.column) FROM events WHERE id=?;", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, ref.eventId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let p = sqlite3_column_blob(stmt, 0) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, 0))
        guard ref.byteOffset + ref.byteLength <= n else { return nil }
        let bytes = UnsafeRawBufferPointer(start: p, count: n)[ref.byteOffset..<(ref.byteOffset + ref.byteLength)]
        let s = String(decoding: bytes, as: UTF8.self)
        return s.contains("<REDACTED") ? nil : s
    }

    nonisolated static func sessionIds(for ms: [VaultClient.Match]) -> [String] {
        // Session ids are directory/file names in the stream logs and transcripts.
        var out: [String] = []
        for m in ms where m.column == nil {
            let base = ((m.location as NSString).deletingPathExtension as NSString).lastPathComponent
            let parent = ((m.location as NSString).deletingLastPathComponent as NSString).lastPathComponent
            for c in [base, parent] where UUID(uuidString: c) != nil && !out.contains(c.lowercased()) {
                out.append(c.lowercased())
            }
            if out.count >= 10 { break }
        }
        return out
    }

    nonisolated static func shortHash(_ s: String) -> String {
        String(SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12))
    }

    nonisolated static func mask(_ v: String) -> String {
        let chars = Array(v)
        guard chars.count > 8 else { return String(repeating: "•", count: chars.count) }
        return String(chars.prefix(4)) + "••••" + String(chars.suffix(2)) + "  (\(chars.count) chars)"
    }

    nonisolated static func suggestKey(kind: String) -> String {
        switch kind {
        case "aws-access-key": return "awsAccessKeyId"
        case "aws-secret-key": return "awsSecretAccessKey"
        case "github-pat-classic", "github-pat-fine": return "githubTokenFound"
        case "openai-key": return "openaiApiKey"
        case "anthropic-key": return "anthropicApiKey"
        case "slack-token": return "slackToken"
        case "gcp-key": return "googleApiKey"
        case "mongo-uri": return "mongoUri"
        case "solana-keypair": return "solanaKeypair"
        case "private-key-pem": return "privateKeyPem"
        default: return kind.split(separator: "-").enumerated()
            .map { $0.offset == 0 ? $0.element.lowercased() : $0.element.capitalized }.joined() + "Found"
        }
    }

    nonisolated static func describe(kind: String) -> String {
        switch kind {
        case "jwt": return "A signed JWT. If it's still valid it can be replayed."
        case "bearer-header": return "An Authorization bearer token."
        case "password-literal": return "A password written out in code or config."
        case "private-key-pem": return "The header of a PEM private key."
        case "solana-keypair": return "A Solana keypair byte array (a wallet's private key)."
        default: return "Looks like a live \(kind.replacingOccurrences(of: "-", with: " "))."
        }
    }

    // MARK: - Persistence

    private struct Persisted: Codable {
        var runs: [Run]
        var findings: [Finding]
        var watermark: Double
        var resolvedHashes: [String]
    }

    private func load() {
        guard let d = try? Data(contentsOf: stateURL),
              let p = try? JSONDecoder().decode(Persisted.self, from: d) else { return }
        runs = p.runs; findings = p.findings; watermark = p.watermark; resolvedHashes = Set(p.resolvedHashes)
        selectedRunId = runs.first?.id
    }

    private func save() {
        let p = Persisted(runs: runs, findings: findings, watermark: watermark, resolvedHashes: Array(resolvedHashes))
        if let d = try? JSONEncoder().encode(p) {
            try? d.write(to: stateURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        }
    }
}
