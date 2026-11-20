import Foundation

/// On-disk copy of the thread list, projects, and every transcript the phone
/// has synced, so History and chats stay readable when the Mac is unreachable
/// (off Wi-Fi, WAN down). Transcripts are stored LZFSE-compressed — full
/// tool-output JSON is ~600MB raw across all threads but compresses ~8x.
actor ConversationCache {
    static let shared = ConversationCache()

    private let root: URL
    private let transcriptsDir: URL
    /// thread id → the `updatedAt` we last fully synced, so a background sync
    /// only re-pulls threads that changed on the Mac.
    private var syncedAt: [String: Double]

    init() {
        let fm = FileManager.default
        var base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ConversationCache", isDirectory: true)
        transcriptsDir = base.appendingPathComponent("t", isDirectory: true)
        try? fm.createDirectory(at: transcriptsDir, withIntermediateDirectories: true)
        // Re-derivable from the Mac — keep it out of iCloud backups.
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? base.setResourceValues(rv)
        root = base
        syncedAt = (try? JSONDecoder().decode([String: Double].self,
                                              from: Data(contentsOf: base.appendingPathComponent("sync.json")))) ?? [:]
    }

    // MARK: Threads + projects

    func threads() -> [ThreadSummary] {
        (try? JSONDecoder().decode([ThreadSummary].self,
                                   from: Data(contentsOf: root.appendingPathComponent("threads.json")))) ?? []
    }

    /// Merge a fetched thread list into the cache. `complete` means the fetch
    /// covered every thread on the Mac, so anything missing was deleted there.
    func saveThreads(_ fresh: [ThreadSummary], complete: Bool) {
        var merged: [ThreadSummary]
        if complete {
            merged = fresh
        } else {
            var byId = Dictionary(threads().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for t in fresh { byId[t.id] = t }
            merged = Array(byId.values)
        }
        // Nothing is streaming from the cache's point of view.
        merged = merged.map { var t = $0; t.streaming = false; return t }
        merged.sort { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
        write(merged, to: root.appendingPathComponent("threads.json"))
    }

    func cachedThreads(query: String, limit: Int) -> [ThreadSummary] {
        var all = threads()
        let q = query.lowercased()
        if !q.isEmpty {
            all = all.filter {
                ($0.title ?? "").lowercased().contains(q) || ($0.workingDir ?? "").lowercased().contains(q)
            }
        }
        return Array(all.prefix(limit))
    }

    func projects() -> [ProjectSummary] {
        (try? JSONDecoder().decode([ProjectSummary].self,
                                   from: Data(contentsOf: root.appendingPathComponent("projects.json")))) ?? []
    }

    func saveProjects(_ p: [ProjectSummary]) {
        write(p, to: root.appendingPathComponent("projects.json"))
    }

    // MARK: Transcripts

    private func transcriptURL(_ id: String) -> URL {
        transcriptsDir.appendingPathComponent(id + ".lzfse")
    }

    func transcript(_ id: String) -> MessagesResponse? {
        guard let raw = try? Data(contentsOf: transcriptURL(id)),
              let data = try? (raw as NSData).decompressed(using: .lzfse) as Data else { return nil }
        return try? JSONDecoder().decode(MessagesResponse.self, from: data)
    }

    /// Fold a fetched page into the stored transcript (dedup by event id, keep
    /// timestamp order). Returns the merged message count.
    @discardableResult
    func merge(_ resp: MessagesResponse) -> Int {
        let existing = transcript(resp.sessionId)
        var msgs = existing?.messages ?? []
        var index = Dictionary(msgs.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = existing == nil
        for m in resp.messages {
            if let i = index[m.id] {
                if msgs[i] != m { msgs[i] = m; changed = true }
            } else {
                index[m.id] = msgs.count
                msgs.append(m)
                changed = true
            }
        }
        guard changed else { return msgs.count }
        msgs = msgs.enumerated()
            .sorted { ($0.element.timestamp ?? 0, $0.offset) < ($1.element.timestamp ?? 0, $1.offset) }
            .map(\.element)
        var out = MessagesResponse(sessionId: resp.sessionId,
                                   title: resp.title ?? existing?.title,
                                   total: msgs.count, streaming: false, messages: msgs)
        out.sessionTotal = msgs.count
        out.model = resp.model ?? existing?.model
        out.modelDisplay = resp.modelDisplay ?? existing?.modelDisplay
        out.modelFamily = resp.modelFamily ?? existing?.modelFamily
        out.guestModelKey = resp.guestModelKey ?? existing?.guestModelKey
        if let json = try? JSONEncoder().encode(out),
           let packed = try? (json as NSData).compressed(using: .lzfse) as Data {
            try? packed.write(to: transcriptURL(resp.sessionId), options: .atomic)
        }
        return msgs.count
    }

    /// Serve the same window shapes as `/v1/threads/{id}/messages` from disk:
    /// the newest `limit` events, or those ≤ `until`, or those ≥ `since`.
    func window(_ id: String, limit: Int, until: Double?, since: Double?) -> MessagesResponse? {
        guard var t = transcript(id) else { return nil }
        let all = t.messages
        var picked = all
        if let since { picked = picked.filter { ($0.timestamp ?? 0) >= since } }
        if let until { picked = picked.filter { ($0.timestamp ?? 0) <= until } }
        t = MessagesResponse(sessionId: t.sessionId, title: t.title,
                             total: since == nil && until == nil ? all.count : picked.count,
                             streaming: false, messages: Array(picked.suffix(limit)))
        t.sessionTotal = all.count
        return t
    }

    func lastTimestamp(_ id: String) -> Double? { transcript(id)?.messages.last?.timestamp }

    // MARK: Sync bookkeeping

    func needsSync(_ t: ThreadSummary) -> Bool {
        guard let u = t.updatedAt else { return syncedAt[t.id] == nil }
        return syncedAt[t.id] != u
    }

    func markSynced(_ id: String, updatedAt: Double?) {
        syncedAt[id] = updatedAt ?? 0
        write(syncedAt, to: root.appendingPathComponent("sync.json"))
    }

    func stats() -> (threads: Int, bytes: Int64) {
        let files = (try? FileManager.default.contentsOfDirectory(at: transcriptsDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let bytes = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return (files.count, bytes)
    }

    // MARK: Offline search

    /// Title/path matches across every cached thread, plus content matches in
    /// the most recent cached transcripts (scanning all ~2k compressed
    /// transcripts per keystroke would be too slow).
    func search(_ query: String, limit: Int) -> [SearchHit] {
        let q = query.lowercased()
        guard !q.isEmpty else { return [] }
        var hits: [SearchHit] = []
        let all = threads()
        for t in all where (t.title ?? "").lowercased().contains(q) {
            hits.append(SearchHit(id: "title-" + t.id, sessionId: t.id, sessionTitle: t.title, kind: "title",
                                  snippet: Self.highlight(t.title ?? "", q), matchedColumn: "title",
                                  toolName: nil, timestamp: t.updatedAt))
            if hits.count >= limit { return hits }
        }
        for t in all.prefix(200) {
            guard let tr = transcript(t.id) else { continue }
            for m in tr.messages.reversed() where m.text.lowercased().contains(q) {
                hits.append(SearchHit(id: m.id, sessionId: t.id, sessionTitle: t.title, kind: m.kind,
                                      snippet: Self.highlight(m.text, q), matchedColumn: "content",
                                      toolName: m.toolName, timestamp: m.timestamp))
                break
            }
            if hits.count >= limit { break }
        }
        return hits
    }

    /// ~160-char excerpt around the first match, wrapped in `[[ ]]` like the
    /// Mac's search snippets.
    private static func highlight(_ text: String, _ q: String) -> String {
        guard let r = text.range(of: q, options: .caseInsensitive) else { return String(text.prefix(160)) }
        let start = text.index(r.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(r.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
        let pre = start == text.startIndex ? "" : "…"
        let post = end == text.endIndex ? "" : "…"
        return pre + text[start..<r.lowerBound] + "[[" + text[r] + "]]" + text[r.upperBound..<end] + post
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        if let data = try? JSONEncoder().encode(value) { try? data.write(to: url, options: .atomic) }
    }
}
