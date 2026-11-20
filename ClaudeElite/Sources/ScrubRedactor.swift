import Foundation
import CryptoKit
import SQLite3

/// Every local store that holds chat history, and how to rewrite it.
/// The same list drives Vault's leak scan (Vault reads them itself) and the
/// redaction pass here. External backup drives are deliberately excluded.
enum ScrubStores {
    struct SQLiteStore {
        let path: String
        let table: String
        let idColumn: String
        let columns: [String]
        let sinceColumn: String?
        let ftsRebuild: String?
    }

    static var support: String { DemoMode.supportRoot.path }

    static var sqlite: [SQLiteStore] {
        [
            SQLiteStore(path: "\(support)/sessions.sqlite", table: "events", idColumn: "id",
                        columns: ["text", "tool_input", "raw"], sinceColumn: "timestamp",
                        ftsRebuild: "INSERT INTO events_fts(events_fts) VALUES('rebuild');"),
            SQLiteStore(path: "\(support)/timeline.sqlite", table: "timeline_events", idColumn: "id",
                        columns: ["text", "metadata"], sinceColumn: "timestamp", ftsRebuild: nil),
            SQLiteStore(path: "\(support)/file_activity.sqlite", table: "blobs", idColumn: "hash",
                        columns: ["data"], sinceColumn: "created_at", ftsRebuild: nil),
        ]
    }

    /// (root, extensions). Empty extensions = every file.
    static var fileRoots: [(String, [String])] {
        let home = NSHomeDirectory()
        return [
            ("\(support)/sessions", ["ndjson", "log", "input", "jsonl", "txt"]),
            ("\(home)/.claude/projects", ["jsonl"]),
            ("\(home)/.claude/history.jsonl", []),
            ("\(home)/Documents/claude/saved", ["txt"]),
        ]
    }

    /// Vault scan sources, in a fixed order: sqlite stores, then file roots.
    static var vaultSources: [VaultClient.Source] {
        sqlite.map {
            VaultClient.Source(kind: "sqlite", path: $0.path, table: $0.table, id_column: $0.idColumn,
                               columns: $0.columns)
        } + fileRoots.map { VaultClient.Source(kind: "files", path: $0.0, extensions: $0.1) }
    }
}

enum ScrubRedactor {

    struct Outcome { var applied = 0; var skipped = 0 }

    static func contextHash(_ bytes: [UInt8], offset: Int, length: Int) -> String {
        let lo = max(0, offset - 16), hi = min(bytes.count, offset + length + 16)
        var h = SHA256()
        h.update(data: Data(bytes[lo..<offset]))
        h.update(data: Data(bytes[(offset + length)..<hi]))
        return String(h.finalize().map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    private static func jsonEscaped(_ s: String) -> String {
        guard let d = try? JSONEncoder().encode(s), var str = String(data: d, encoding: .utf8) else { return s }
        str.removeFirst(); str.removeLast()
        return str
    }

    /// Replace each located range with its tag. Ranges whose surrounding bytes
    /// changed since the scan are skipped (never guess).
    static func apply(_ matches: [VaultClient.Match], tag: (VaultClient.Match) -> String) -> Outcome {
        var outcome = Outcome()
        let sqliteCount = ScrubStores.sqlite.count
        let bySource = Dictionary(grouping: matches, by: \.source_index)
        for (idx, ms) in bySource {
            if idx < sqliteCount {
                outcome.add(applySQLite(ScrubStores.sqlite[idx], ms, tag: tag))
            } else {
                for (path, fileMatches) in Dictionary(grouping: ms, by: \.location) {
                    outcome.add(applyFile(path, fileMatches, tag: tag))
                }
            }
        }
        return outcome
    }

    private static func splice(_ bytes: [UInt8], _ ms: [VaultClient.Match], tag: (VaultClient.Match) -> String,
                               outcome: inout Outcome) -> [UInt8]? {
        var out = bytes
        var changed = false
        // Descending so earlier offsets stay valid; skip overlaps.
        var lastStart = Int.max
        for m in ms.sorted(by: { $0.byte_offset > $1.byte_offset }) {
            guard m.byte_offset + m.byte_length <= bytes.count, m.byte_offset + m.byte_length <= lastStart,
                  contextHash(bytes, offset: m.byte_offset, length: m.byte_length) == m.context_hash else {
                outcome.skipped += 1; continue
            }
            out.replaceSubrange(m.byte_offset..<(m.byte_offset + m.byte_length), with: Array(tag(m).utf8))
            lastStart = m.byte_offset
            outcome.applied += 1
            changed = true
        }
        return changed ? out : nil
    }

    private static func open(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        sqlite3_busy_timeout(db, 10_000)
        return db
    }

    private static func applySQLite(_ store: ScrubStores.SQLiteStore, _ ms: [VaultClient.Match],
                                    tag: (VaultClient.Match) -> String) -> Outcome {
        var outcome = Outcome()
        guard let db = open(store.path) else { outcome.skipped += ms.count; return outcome }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        for (cell, cellMatches) in Dictionary(grouping: ms, by: { "\($0.location)\u{1F}\($0.column ?? "")" }) {
            let parts = cell.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            let rowID = String(parts[0]), col = String(parts[1])
            guard store.columns.contains(col) else { outcome.skipped += cellMatches.count; continue }
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT \(col) FROM \(store.table) WHERE \(store.idColumn)=?;", -1, &stmt, nil)
            sqlite3_bind_text(stmt, 1, rowID, -1, SQLITE_TRANSIENT_PTR)
            var bytes: [UInt8]?
            var isBlob = false
            if sqlite3_step(stmt) == SQLITE_ROW, let p = sqlite3_column_blob(stmt, 0) {
                isBlob = sqlite3_column_type(stmt, 0) == SQLITE_BLOB
                bytes = Array(UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(stmt, 0))))
            }
            sqlite3_finalize(stmt)
            guard let bytes, let newBytes = splice(bytes, cellMatches, tag: tag, outcome: &outcome) else {
                if bytes == nil { outcome.skipped += cellMatches.count }
                continue
            }
            var up: OpaquePointer?
            sqlite3_prepare_v2(db, "UPDATE \(store.table) SET \(col)=? WHERE \(store.idColumn)=?;", -1, &up, nil)
            newBytes.withUnsafeBytes { b in
                if isBlob { sqlite3_bind_blob(up, 1, b.baseAddress, Int32(b.count), SQLITE_TRANSIENT_PTR) }
                else { sqlite3_bind_text(up, 1, b.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(b.count), SQLITE_TRANSIENT_PTR) }
            }
            sqlite3_bind_text(up, 2, rowID, -1, SQLITE_TRANSIENT_PTR)
            sqlite3_step(up)
            sqlite3_finalize(up)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        if outcome.applied > 0, let fts = store.ftsRebuild { sqlite3_exec(db, fts, nil, nil, nil) }
        return outcome
    }

    /// Files are redacted IN PLACE with a same-length tag: no rename, so a
    /// transcript a live session is still appending to keeps its inode, and
    /// every other recorded offset stays valid.
    private static func applyFile(_ path: String, _ ms: [VaultClient.Match], tag: (VaultClient.Match) -> String) -> Outcome {
        var outcome = Outcome()
        guard let data = FileManager.default.contents(atPath: path) else { outcome.skipped += ms.count; return outcome }
        let bytes = Array(data)
        var writes: [(Int, [UInt8])] = []
        for m in ms {
            guard m.byte_offset + m.byte_length <= bytes.count,
                  contextHash(bytes, offset: m.byte_offset, length: m.byte_length) == m.context_hash else {
                outcome.skipped += 1; continue
            }
            writes.append((m.byte_offset, fixedTag(tag(m), length: m.byte_length)))
        }
        if overwrite(path, writes) { outcome.applied += writes.count } else { outcome.skipped += writes.count }
        return outcome
    }

    /// `tag` padded with "*" (or clipped) to exactly `length` ASCII bytes.
    static func fixedTag(_ tag: String, length: Int) -> [UInt8] {
        let t = Array(tag.utf8)
        if t.count <= length { return t + Array(repeating: UInt8(ascii: "*"), count: length - t.count) }
        return Array(t.prefix(max(0, length - 1))) + [UInt8(ascii: ">")]
    }

    private static func overwrite(_ path: String, _ writes: [(Int, [UInt8])]) -> Bool {
        guard !writes.isEmpty else { return true }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
        guard let fh = FileHandle(forUpdatingAtPath: path) else { return false }
        for (off, b) in writes {
            try? fh.seek(toOffset: UInt64(off))
            fh.write(Data(b))
        }
        try? fh.close()
        if let mtime { try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path) }
        return true
    }

    /// Replace every occurrence of each value (raw and JSON-escaped) with its
    /// tag, across all stores. Used for secrets ClaudeElite itself found.
    static func redactValues(_ pairs: [(value: String, tag: String)]) -> Outcome {
        var outcome = Outcome()
        let variants: [(String, String)] = pairs.flatMap { p -> [(String, String)] in
            let esc = jsonEscaped(p.value)
            return esc == p.value ? [(p.value, p.tag)] : [(p.value, p.tag), (esc, p.tag)]
        }.filter { $0.0.utf8.count >= 6 }
        guard !variants.isEmpty else { return outcome }

        for store in ScrubStores.sqlite {
            guard let db = open(store.path) else { continue }
            sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
            var touched = 0
            for (v, t) in variants {
                for col in store.columns {
                    var stmt: OpaquePointer?
                    let sql = "UPDATE \(store.table) SET \(col)=replace(\(col), ?1, ?2) WHERE instr(\(col), ?1) > 0;"
                    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
                    sqlite3_bind_text(stmt, 1, v, -1, SQLITE_TRANSIENT_PTR)
                    sqlite3_bind_text(stmt, 2, t, -1, SQLITE_TRANSIENT_PTR)
                    sqlite3_step(stmt)
                    touched += Int(sqlite3_changes(db))
                    sqlite3_finalize(stmt)
                }
            }
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
            if touched > 0, let fts = store.ftsRebuild { sqlite3_exec(db, fts, nil, nil, nil) }
            outcome.applied += touched
            sqlite3_close(db)
        }

        let needles = variants.map { (Data($0.0.utf8), $0.1) }
        for path in candidateFiles() {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped),
                  needles.contains(where: { data.range(of: $0.0) != nil }) else { continue }
            var writes: [(Int, [UInt8])] = []
            for (needle, tag) in needles {
                var search = data.startIndex..<data.endIndex
                while let r = data.range(of: needle, in: search) {
                    writes.append((r.lowerBound - data.startIndex, fixedTag(tag, length: needle.count)))
                    search = r.upperBound..<data.endIndex
                }
            }
            if overwrite(path, writes) { outcome.applied += writes.count }
        }
        return outcome
    }

    static func candidateFiles() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for (root, exts) in ScrubStores.fileRoots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            if !isDir.boolValue { out.append(root); continue }
            let want = Set(exts)
            let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isRegularFileKey])
            while let u = e?.nextObject() as? URL {
                if !want.isEmpty && !want.contains(u.pathExtension.lowercased()) { continue }
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(u.path) }
            }
        }
        return out
    }
}

private extension ScrubRedactor.Outcome {
    mutating func add(_ o: ScrubRedactor.Outcome) { applied += o.applied; skipped += o.skipped }
}

private let SQLITE_TRANSIENT_PTR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
