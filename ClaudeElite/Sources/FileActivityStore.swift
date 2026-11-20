import Foundation
import SQLite3
import CryptoKit
import SwiftUI

// MARK: - File activity + code snapshots
//
// The chat transcript already carries every Edit's `old_string`/`new_string`,
// but a fragment is not a restore point: you cannot rebuild a file from a
// three-line hunk, and you cannot answer "what did this file look like before
// the agent touched it" without the surrounding context.
//
// So this store keeps two layers:
//
//   touches    — every file the agent looked at (Read/Grep/Glob/Bash). Cheap,
//                high-volume, drives the live "the agent is in this folder
//                right now" animation in the sidebar.
//   revisions  — every mutation (Edit/MultiEdit/Write/NotebookEdit), with the
//                WHOLE file content before and after, content-addressed and
//                gzipped in a shared blob table. This is what makes the
//                revision shuttle and "revert to this snapshot" real rather
//                than decorative.
//
// Getting a trustworthy "before" is the only subtle part. When the tool_use
// block finishes streaming we immediately snapshot the file off-main — but the
// CLI is racing us to actually run the edit. So at tool_result time we verify
// the candidate and fall back down a ladder:
//
//   1. the pre-snapshot, if it still contains the edit's `old_string`
//   2. the previous revision's `after` blob for the same file this session
//   3. reverse-applying the edit to the on-disk content
//
// Layer 3 is exact for Edit/MultiEdit (the payload is a literal substring
// swap), so a lost race degrades to "correct anyway" rather than "wrong diff".

let SQLITE_TRANSIENT_FA = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum FileAction: String, Codable {
    case read, search, edit, create, delete, run, revert

    var glyph: String {
        switch self {
        case .read:   return "eye"
        case .search: return "magnifyingglass"
        case .edit:   return "pencil"
        case .create: return "plus.circle"
        case .delete: return "trash"
        case .run:    return "terminal"
        case .revert: return "arrow.uturn.backward"
        }
    }

    var isMutation: Bool {
        self == .edit || self == .create || self == .delete || self == .revert
    }
}

enum TouchStatus: String, Codable {
    case pending, ok, error
}

struct FileTouch: Identifiable {
    let id: String
    let sessionId: UUID
    let toolUseId: String?
    let ts: Date
    let root: String
    let relPath: String
    let tool: String
    let action: FileAction
    var status: TouchStatus
    /// Free-text detail — the grep pattern, the glob, the bash command head.
    let detail: String
}

struct FileRevision: Identifiable {
    let id: String
    let sessionId: UUID
    let toolUseId: String?
    let ts: Date
    let root: String
    let relPath: String
    /// 1-based, per (session, file). Revision 1 is the first edit this session.
    let seq: Int
    let beforeHash: String?
    let afterHash: String?
    let added: Int
    let removed: Int
    let tool: String
    let note: String
    /// The conversation turn this edit belongs to — the unit a whole-turn
    /// revert operates on. Nil for external changes and pre-migration rows.
    let turnId: String?
    /// "agent" | "external" | "revert" — where the write came from.
    let source: String

    var isExternal: Bool { source == "external" }
}

/// Every revision made during one conversation turn, across all files.
struct TurnChangeset: Identifiable {
    let turnId: String
    let sessionId: UUID
    let ts: Date
    let revisions: [FileRevision]

    var id: String { turnId }
    var files: [String] { Array(Set(revisions.map { $0.relPath })).sorted() }
    var added: Int { revisions.reduce(0) { $0 + $1.added } }
    var removed: Int { revisions.reduce(0) { $0 + $1.removed } }
}

/// Rolled-up per-file state for the tree UI.
struct FileActivitySummary {
    var edits = 0
    var reads = 0
    var searches = 0
    var added = 0
    var removed = 0
    var lastTs: Date = .distantPast
    var lastAction: FileAction = .read
}

@MainActor
@Observable final class FileActivityStore {
    static let shared = FileActivityStore()

    // MARK: Live (observable) state

    /// Per-session, keyed by `root \u{1} relPath`. A session is not confined to
    /// one directory — an agent working in a Swift app routinely edits a Go
    /// service next door — so the root has to be part of the key or two
    /// projects' `config/chains.go` collide.
    private(set) var summaries: [UUID: [String: FileActivitySummary]] = [:]

    /// Composite key for the summary map.
    static func key(_ root: String, _ relPath: String) -> String { root + "\u{1}" + relPath }
    static func splitKey(_ key: String) -> (root: String, relPath: String)? {
        let parts = key.split(separator: "\u{1}", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
    /// Currently in-flight touches keyed by tool_use_id — the animation source.
    private(set) var liveTouches: [String: FileTouch] = [:]
    /// The most recent touch per session, for "the agent is here now".
    private(set) var focus: [UUID: FileTouch] = [:]
    /// Bounded tail of recent touches per session — feeds the header's
    /// activity strip. Not persisted; the sqlite rows are the durable copy.
    private(set) var recent: [UUID: [FileTouch]] = [:]
    /// Bumped on every mutation so views that read through helpers re-render.
    private(set) var revision: Int = 0

    /// Revisions cached in memory per session, newest last, for instant shuttle.
    private(set) var revisionsBySession: [UUID: [FileRevision]] = [:]
    /// Total compressed bytes held in the blob table, refreshed on prune.
    private(set) var storageBytes: Int64 = 0

    // MARK: Internals

    private var db: OpaquePointer?
    /// Pre-tool-use file snapshots keyed by tool_use_id.
    private var preSnapshots: [String: String] = [:]
    /// Tool metadata parked between tool_use and tool_result.
    private var pending: [String: PendingMutation] = [:]
    /// In-flight Bash calls, with the content of every project file they might
    /// touch captured before the command ran.
    private var bashWindows: [String: BashWindow] = [:]
    /// Paths a Bash window has claimed, so the filesystem watcher doesn't
    /// double-report an agent write as an outside edit.
    private var bashClaimed: [String: Date] = [:]
    /// Absolute paths this store wrote recently, so the filesystem watcher
    /// doesn't mistake our own writes for someone editing in another app.
    private var recentlyWritten: [String: Date] = [:]
    /// Project-scope revision lookups, cleared whenever a revision lands.
    private var pathMemo: [String: [FileRevision]] = [:]

    private var watcher: FSEventStreamRef?
    /// Every project root with an active session, not just the most recent
    /// one. A single watched root meant that with sessions open in two
    /// projects, whichever ran a tool last stole the watcher and the other
    /// project's writes went unseen.
    private var watchedRoots: [String] = []
    private var externalCheckTask: Task<Void, Never>?
    private var externalCandidates: Set<String> = []

    private struct PendingMutation {
        let sessionId: UUID
        let root: String
        let relPath: String
        let absPath: String
        let tool: String
        /// Literal (old, new) substring pairs, in application order.
        let swaps: [(String, String)]
        let isCreate: Bool
        let turnId: String?
    }

    /// A Bash tool call, bracketed. `pre` holds pre-command content for every
    /// path we could identify up front; `dirty` accumulates whatever the
    /// filesystem watcher sees change while the command runs, which catches
    /// the writes a script performs on paths the command line never named.
    private struct BashWindow {
        let sessionId: UUID
        let root: String
        let turnId: String?
        var pre: [String: String?]
        var dirty: Set<String>
        let openedAt: Date
    }

    private var dbPath: String {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("file_activity.sqlite").path
    }

    /// Files above this size are tracked but not snapshotted — a 40 MB blob per
    /// edit would bloat the store for content nobody will read as a diff.
    private let maxSnapshotBytes = 4 * 1024 * 1024

    private init() {
        open()
        createSchema()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            self.pruneStorage()
        }
    }

    private func open() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[FileActivityStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
    }

    private func createSchema() {
        let sql = """
        CREATE TABLE IF NOT EXISTS blobs (
            hash TEXT PRIMARY KEY,
            data BLOB NOT NULL,
            size INTEGER NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS file_touches (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            tool_use_id TEXT,
            ts REAL NOT NULL,
            root TEXT NOT NULL,
            rel_path TEXT NOT NULL,
            tool TEXT NOT NULL,
            action TEXT NOT NULL,
            status TEXT NOT NULL,
            detail TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_touch_session ON file_touches(session_id, ts);
        CREATE INDEX IF NOT EXISTS idx_touch_path ON file_touches(session_id, rel_path);
        CREATE TABLE IF NOT EXISTS file_revisions (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            tool_use_id TEXT,
            ts REAL NOT NULL,
            root TEXT NOT NULL,
            rel_path TEXT NOT NULL,
            seq INTEGER NOT NULL,
            before_hash TEXT,
            after_hash TEXT,
            added INTEGER NOT NULL DEFAULT 0,
            removed INTEGER NOT NULL DEFAULT 0,
            tool TEXT NOT NULL,
            note TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_rev_session ON file_revisions(session_id, ts);
        CREATE INDEX IF NOT EXISTS idx_rev_path ON file_revisions(session_id, rel_path, seq);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
        // Additive migrations — these fail silently once the column exists.
        sqlite3_exec(db, "ALTER TABLE file_revisions ADD COLUMN turn_id TEXT;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE file_revisions ADD COLUMN source TEXT NOT NULL DEFAULT 'agent';", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_rev_root ON file_revisions(root, rel_path, ts);", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_rev_turn ON file_revisions(turn_id, ts);", nil, nil, nil)
    }

    // MARK: - Capture entry points (called from ClaudeSession's stream parser)

    /// A tool_use block finished streaming. Records the touch and, for
    /// mutating tools, races to grab the pre-edit file content.
    func noteToolUse(sessionId: UUID, workingDir: String, toolUseId: String?,
                     toolName: String, inputJSON: String, turnId: UUID? = nil) {
        let root = Self.normalizedRoot(workingDir)
        watch(root: root)
        guard let obj = Self.parseJSON(inputJSON) else { return }
        // Opened before the no-targets bail on purpose: plenty of commands
        // write files they never name (`make`, a codemod script, a heredoc
        // whose path is computed). Those produce no targets, but the watcher
        // still needs an open window to attribute the writes to.
        if toolName == "Bash", let tid = toolUseId {
            openBashWindow(tid, sessionId: sessionId, root: root,
                           command: obj["command"] as? String ?? "", turnId: turnId?.uuidString)
        }

        let targets = Self.targets(tool: toolName, obj: obj, root: root)
        guard !targets.isEmpty else { revision &+= 1; return }

        for target in targets {
            let touch = FileTouch(
                id: UUID().uuidString, sessionId: sessionId, toolUseId: toolUseId,
                ts: Date(), root: target.root, relPath: target.relPath, tool: toolName,
                action: target.action, status: .pending, detail: target.detail
            )
            insert(touch)
            applyToSummary(touch)
            // A project discovered mid-session needs watching too, or outside
            // edits to it would go unnoticed.
            if target.root != root { watch(root: target.root) }
            focus[sessionId] = touch
            var tail = recent[sessionId] ?? []
            tail.append(touch)
            if tail.count > 120 { tail.removeFirst(tail.count - 120) }
            recent[sessionId] = tail
            if let tid = toolUseId { liveTouches[tid] = touch }
        }

        // Only the first target of a mutating call carries a snapshot — every
        // mutating tool addresses exactly one file.
        guard let tid = toolUseId,
              let target = targets.first, target.action.isMutation else { revision &+= 1; return }

        let abs = (root as NSString).appendingPathComponent(target.relPath)
        pending[tid] = PendingMutation(
            sessionId: sessionId, root: root, relPath: target.relPath, absPath: abs,
            tool: toolName, swaps: Self.swaps(tool: toolName, obj: obj),
            isCreate: toolName == "Write" && !FileManager.default.fileExists(atPath: abs),
            turnId: turnId?.uuidString
        )
        let cap = maxSnapshotBytes
        Task.detached(priority: .userInitiated) {
            let text = Self.readText(abs, limit: cap)
            await MainActor.run { if let text { self.preSnapshots[tid] = text } }
        }
        revision &+= 1
    }

    /// The matching tool_result arrived. Finalizes status and, for mutations,
    /// writes the revision with a verified before/after pair.
    func noteToolResult(toolUseId: String?, isError: Bool) {
        guard let tid = toolUseId else { return }
        if let t = liveTouches[tid] {
            var updated = t
            updated.status = isError ? .error : .ok
            liveTouches[tid] = updated
            focus[t.sessionId] = updated
            updateStatus(id: t.id, status: updated.status)
        }
        // Keep the row visible briefly so the completion checkmark can be seen.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self.liveTouches.removeValue(forKey: tid)
            self.revision &+= 1
        }

        if bashWindows[tid] != nil { closeBashWindow(tid) }

        guard let p = pending.removeValue(forKey: tid) else { revision &+= 1; return }
        let pre = preSnapshots.removeValue(forKey: tid)
        guard !isError else { revision &+= 1; return }

        let cap = maxSnapshotBytes
        Task.detached(priority: .userInitiated) {
            let after = Self.readText(p.absPath, limit: cap)
            await MainActor.run { self.commitRevision(p, pre: pre, after: after) }
        }
    }

    private func commitRevision(_ p: PendingMutation, pre: String?, after: String?) {
        guard let after else { revision &+= 1; return }   // binary / oversize / gone
        let before = resolveBefore(p, pre: pre, after: after)
        guard before != after else { revision &+= 1; return }

        let stat = DiffEngine.stat(old: before, new: after)
        let seq = (revisions(sessionId: p.sessionId, relPath: p.relPath).last?.seq ?? 0) + 1
        let rev = FileRevision(
            id: UUID().uuidString, sessionId: p.sessionId, toolUseId: nil, ts: Date(),
            root: p.root, relPath: p.relPath, seq: seq,
            beforeHash: putBlob(before), afterHash: putBlob(after),
            added: stat.added, removed: stat.removed, tool: p.tool,
            note: p.isCreate ? "created" : "", turnId: p.turnId, source: "agent"
        )
        insert(rev)
        revisionsBySession[p.sessionId, default: []].append(rev)
        recentlyWritten[p.absPath] = Date()
        pathMemo.removeAll(keepingCapacity: true)

        var s = summaries[p.sessionId]?[Self.key(p.root, p.relPath)] ?? FileActivitySummary()
        applyRevision(rev, into: &s)
        summaries[p.sessionId, default: [:]][Self.key(p.root, p.relPath)] = s
        revision &+= 1
    }

    /// The before-content ladder described at the top of this file.
    private func resolveBefore(_ p: PendingMutation, pre: String?, after: String) -> String {
        if let pre, p.swaps.isEmpty || p.swaps.allSatisfy({ pre.contains($0.0) }) { return pre }
        if let prior = revisions(sessionId: p.sessionId, relPath: p.relPath).last,
           let hash = prior.afterHash, let text = blobText(hash) { return text }
        if !p.swaps.isEmpty {
            var reconstructed = after
            for (old, new) in p.swaps.reversed() where !new.isEmpty {
                if let r = reconstructed.range(of: new) {
                    reconstructed.replaceSubrange(r, with: old)
                }
            }
            return reconstructed
        }
        return pre ?? ""
    }

    // MARK: - Revert

    enum RevertTarget { case before, after }

    /// Writes a stored snapshot back to disk and records the write as a new
    /// revision, so reverting is itself undoable and the history stays linear.
    /// `attributedTo` records the write against the session doing the
    /// reverting rather than the one that made the original edit — otherwise
    /// reverting an older session's change files the entry in that session's
    /// changeset, where you'd never look for it.
    @discardableResult
    func revert(_ rev: FileRevision, to target: RevertTarget, attributedTo: UUID? = nil) -> Bool {
        let hash = target == .before ? rev.beforeHash : rev.afterHash
        guard let hash, let text = blobText(hash) else { return false }
        let abs = (rev.root as NSString).appendingPathComponent(rev.relPath)
        let current = Self.readText(abs, limit: maxSnapshotBytes) ?? ""
        guard current != text else { return true }

        do {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: abs).deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try text.write(toFile: abs, atomically: true, encoding: .utf8)
        } catch {
            print("[FileActivityStore] revert write failed: \(error)")
            return false
        }

        let owner = attributedTo ?? rev.sessionId
        let stat = DiffEngine.stat(old: current, new: text)
        let seq = (revisions(sessionId: owner, relPath: rev.relPath).last?.seq ?? 0) + 1
        let entry = FileRevision(
            id: UUID().uuidString, sessionId: owner, toolUseId: nil, ts: Date(),
            root: rev.root, relPath: rev.relPath, seq: seq,
            beforeHash: putBlob(current), afterHash: hash,
            added: stat.added, removed: stat.removed, tool: "Revert",
            note: "reverted to \(target == .before ? "before" : "after") #\(rev.seq)",
            turnId: nil, source: "revert"
        )
        insert(entry)
        revisionsBySession[owner, default: []].append(entry)
        recentlyWritten[abs] = Date()
        pathMemo.removeAll(keepingCapacity: true)
        var s = summaries[owner]?[Self.key(rev.root, rev.relPath)] ?? FileActivitySummary()
        applyRevision(entry, into: &s)
        summaries[owner, default: [:]][Self.key(rev.root, rev.relPath)] = s
        revision &+= 1
        return true
    }

    // MARK: - Queries

    func revisions(sessionId: UUID) -> [FileRevision] {
        if let cached = revisionsBySession[sessionId] { return cached }
        let loaded = loadRevisions(sessionId: sessionId)
        revisionsBySession[sessionId] = loaded
        return loaded
    }

    func revisions(sessionId: UUID, relPath: String) -> [FileRevision] {
        revisions(sessionId: sessionId).filter { $0.relPath == relPath }
    }

    /// Composite-keyed summary for the whole session, across every project it
    /// touched.
    func summary(sessionId: UUID) -> [String: FileActivitySummary] {
        if let s = summaries[sessionId] { return s }
        let rebuilt = rebuildSummary(sessionId: sessionId)
        summaries[sessionId] = rebuilt
        return rebuilt
    }

    /// Just one project's slice, keyed by path relative to that root — what a
    /// tree needs.
    func summary(sessionId: UUID, root: String) -> [String: FileActivitySummary] {
        var out: [String: FileActivitySummary] = [:]
        for (key, value) in summary(sessionId: sessionId) {
            guard let (r, rel) = Self.splitKey(key), r == root else { continue }
            out[rel] = value
        }
        return out
    }

    /// Every project this session touched, the session's own root first, then
    /// the rest by most recent activity.
    func roots(sessionId: UUID, primary: String) -> [String] {
        var lastSeen: [String: Date] = [:]
        for (key, value) in summary(sessionId: sessionId) {
            guard let (r, _) = Self.splitKey(key) else { continue }
            lastSeen[r] = max(lastSeen[r] ?? .distantPast, value.lastTs)
        }
        lastSeen.removeValue(forKey: primary)
        return [primary] + lastSeen.sorted { $0.value > $1.value }.map(\.key)
    }

    /// Totals for the sidebar header. `touched` counts every file with any
    /// activity; `files` counts only the ones actually written — showing a
    /// single "files" number next to a longer list reads as a bug.
    func totals(sessionId: UUID) -> (touched: Int, files: Int, edits: Int, added: Int, removed: Int) {
        let all = summary(sessionId: sessionId).filter {
            Self.splitKey($0.key).map { $0.relPath != "." } ?? false
        }
        let edited = all.values.filter { $0.edits > 0 }
        return (all.count, edited.count, edited.reduce(0) { $0 + $1.edits },
                edited.reduce(0) { $0 + $1.added }, edited.reduce(0) { $0 + $1.removed })
    }

    /// Every touch of one file this session, oldest first. Powers the "you
    /// read this but never wrote it" explanation in the inspector — a bare
    /// "no edits" is technically true and practically useless.
    func touches(sessionId: UUID, relPath: String) -> [FileTouch] {
        var out: [FileTouch] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, tool_use_id, ts, root, tool, action, status, detail
        FROM file_touches WHERE session_id = ? AND rel_path = ? ORDER BY ts ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT_FA)
        while sqlite3_step(stmt) == SQLITE_ROW {
            func str(_ i: Int32) -> String? {
                guard let c = sqlite3_column_text(stmt, i) else { return nil }
                return String(cString: c)
            }
            out.append(FileTouch(
                id: str(0) ?? UUID().uuidString, sessionId: sessionId, toolUseId: str(1),
                ts: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                root: str(3) ?? "", relPath: relPath, tool: str(4) ?? "",
                action: FileAction(rawValue: str(5) ?? "read") ?? .read,
                status: TouchStatus(rawValue: str(6) ?? "ok") ?? .ok,
                detail: str(7) ?? ""))
        }
        return out
    }

    /// Files with any recorded activity this session, edited or not.
    func touchedFileCount(sessionId: UUID) -> Int {
        summary(sessionId: sessionId).filter { key, value in
            (Self.splitKey(key).map { $0.relPath != "." } ?? false)
                && (value.edits + value.reads + value.searches) > 0
        }.count
    }

    /// Warms the in-memory caches for a session (called when the tree appears).
    func prime(sessionId: UUID) {
        _ = revisions(sessionId: sessionId)
        _ = summary(sessionId: sessionId)
    }

    /// Every revision of one file across every session that ran in this
    /// project directory, oldest first. The session-scoped shuttle answers
    /// "what did the agent do just now"; this answers "who last touched this".
    func revisionsForPath(root: String, relPath: String) -> [FileRevision] {
        let key = root + "\u{1}" + relPath
        if let memo = pathMemo[key] { return memo }
        var out: [FileRevision] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, tool_use_id, ts, root, rel_path, seq, before_hash, after_hash, added, removed,
               tool, note, turn_id, source, session_id
        FROM file_revisions WHERE root = ? AND rel_path = ? ORDER BY ts ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, root, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT_FA)
        while sqlite3_step(stmt) == SQLITE_ROW {
            func str(_ i: Int32) -> String? {
                guard let c = sqlite3_column_text(stmt, i) else { return nil }
                return String(cString: c)
            }
            out.append(FileRevision(
                id: str(0) ?? UUID().uuidString,
                sessionId: UUID(uuidString: str(14) ?? "") ?? UUID(),
                toolUseId: str(1),
                ts: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                root: str(3) ?? "", relPath: str(4) ?? "",
                seq: Int(sqlite3_column_int(stmt, 5)),
                beforeHash: str(6), afterHash: str(7),
                added: Int(sqlite3_column_int(stmt, 8)),
                removed: Int(sqlite3_column_int(stmt, 9)),
                tool: str(10) ?? "", note: str(11) ?? "",
                turnId: str(12), source: str(13) ?? "agent"))
        }
        pathMemo[key] = out
        return out
    }

    // MARK: - Turns

    /// This session's revisions grouped into conversation turns, newest first.
    /// Revisions with no turn (external edits, reverts) each become their own
    /// group so nothing is silently dropped from the changeset.
    func turns(sessionId: UUID) -> [TurnChangeset] {
        var groups: [String: [FileRevision]] = [:]
        var order: [String] = []
        for r in revisions(sessionId: sessionId) {
            let key = r.turnId ?? ("solo-" + r.id)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(r)
        }
        return order.reversed().compactMap { key in
            guard let revs = groups[key], let first = revs.first else { return nil }
            return TurnChangeset(turnId: key, sessionId: sessionId, ts: first.ts, revisions: revs)
        }
    }

    /// Rewinds every file the turn touched to its state before the turn began —
    /// the earliest revision's `before` blob for each path. Returns how many
    /// files were written.
    @discardableResult
    func revertTurn(_ turn: TurnChangeset) -> Int {
        var earliest: [String: FileRevision] = [:]
        for r in turn.revisions.sorted(by: { $0.ts < $1.ts }) where earliest[r.relPath] == nil {
            earliest[r.relPath] = r
        }
        var written = 0
        for (_, rev) in earliest where revert(rev, to: .before, attributedTo: turn.sessionId) {
            written += 1
        }
        return written
    }

    // MARK: - Bash writes
    //
    // Edit/Write hand us the file path and the exact substrings being swapped.
    // Bash hands us a shell command — which, depending on how the session is
    // configured, may be how *most* edits arrive (`sed -i`, a heredoc, a
    // codemod script). Without this the snapshot store silently records nothing
    // for those sessions.
    //
    // So a Bash call gets bracketed: snapshot every project file the command
    // names before it runs, let the filesystem watcher collect anything else it
    // dirties, then diff both sets afterwards. Paths named on the command line
    // get an exact before/after; paths only the watcher saw fall back to the
    // last known content, and failing that are recorded as a first snapshot.

    private func openBashWindow(_ toolUseId: String, sessionId: UUID, root: String,
                                command: String, turnId: String?) {
        let candidates = Self.bashWritableCandidates(command, root: root)
        var pre: [String: String?] = [:]
        // Read synchronously: the command starts the moment this returns, and a
        // correct "before" is worth a couple of milliseconds on the main thread.
        for path in candidates {
            // updateValue, not subscript assignment: `pre[path] = nil` would
            // REMOVE the key, losing the fact that we looked and found nothing.
            // An explicit nil is what marks "this file did not exist yet".
            pre.updateValue(Self.readText(path, limit: maxSnapshotBytes), forKey: path)
            bashClaimed[path] = Date()
        }
        bashWindows[toolUseId] = BashWindow(sessionId: sessionId, root: root, turnId: turnId,
                                            pre: pre, dirty: Set(candidates), openedAt: Date())
    }

    private func closeBashWindow(_ toolUseId: String) {
        // Hold briefly: FSEvents coalesces, so writes from the tail of the
        // command can still be in flight when the tool result lands.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard let window = self.bashWindows.removeValue(forKey: toolUseId) else { return }
            await self.reconcileBashWindow(window)
            // Second pass. A write that lands after the first reconcile would
            // otherwise be lost for good: `bashClaimed` suppresses the external
            // watcher for those same paths, so nothing else would ever look at
            // them again. Cheap — it only re-reads files this window knows about.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await self.reconcileBashWindow(window, latePass: true)
        }
    }

    private func reconcileBashWindow(_ window: BashWindow, latePass: Bool = false) async {
        var touched = Set(window.pre.keys)
        touched.formUnion(window.dirty)
        var wrote = false

        // File reads and line diffs run off the main thread. A Bash call that
        // dirtied a few multi-MB files used to stall the UI for seconds here:
        // every read plus an O(n·m) LCS per file, all on the main actor.
        let cap = maxSnapshotBytes
        let candidates: [(abs: String, root: String, rel: String)] = touched.compactMap { absPath in
            guard let (fileRoot, rel) = Self.attribute(absPath, sessionRoot: window.root),
                  !Self.isIgnored(rel) else { return nil }
            return (absPath, fileRoot, rel)
        }
        let reads: [String: (exists: Bool, text: String?)] = await Task.detached(priority: .utility) {
            var out: [String: (exists: Bool, text: String?)] = [:]
            for c in candidates {
                out[c.abs] = (FileManager.default.fileExists(atPath: c.abs), Self.readText(c.abs, limit: cap))
            }
            return out
        }.value

        var pending: [(abs: String, root: String, rel: String, existsNow: Bool,
                       before: String?, after: String)] = []
        for c in candidates {
            guard let read = reads[c.abs] else { continue }
            let existsNow = read.exists
            guard let after = read.text ?? (existsNow ? nil : "")
            else { continue }   // still there but binary/oversize — nothing to diff

            let prior = revisionsForPath(root: c.root, relPath: c.rel).last
            // Already recorded as deleted and still gone: nothing new to say.
            // Without this the late pass would re-record the deletion forever.
            if !existsNow, let prior, prior.afterHash == nil { continue }

            let preContent = window.pre[c.abs].flatMap { $0 }

            // First pass trusts the pre-command snapshot — it is the only
            // accurate "before" when the file drifted since we last saw it.
            //
            // The late pass prefers what the first pass recorded, since the
            // snapshot is by then stale. But it must still FALL BACK to the
            // snapshot: when the first pass recorded nothing (the command only
            // read the file), there is no prior revision, and treating the
            // baseline as nil turned every grepped file into a bogus whole-file
            // "first snapshot" five seconds later.
            let before: String?
            if latePass {
                before = prior?.afterHash.flatMap { blobText($0) } ?? preContent
            } else {
                before = preContent ?? prior?.afterHash.flatMap { blobText($0) }
            }
            guard before != after else { continue }
            // A vanished file we never had content for isn't a deletion we can
            // describe, and an empty-to-empty pair isn't a change.
            if !existsNow && before == nil { continue }
            pending.append((c.abs, c.root, c.rel, existsNow, before, after))
        }
        guard !pending.isEmpty else { return }

        let pairs = pending.map { ($0.before ?? "", $0.after) }
        let stats = await Task.detached(priority: .utility) {
            pairs.map { DiffEngine.stat(old: $0.0, new: $0.1) }
        }.value

        for (i, p) in pending.enumerated() {
            let absPath = p.abs, fileRoot = p.root, rel = p.rel
            let existsNow = p.existsNow, before = p.before, after = p.after
            let stat = stats[i]
            let seq = (revisions(sessionId: window.sessionId, relPath: rel)
                        .filter { $0.root == fileRoot }.last?.seq ?? 0) + 1
            let entry = FileRevision(
                id: UUID().uuidString, sessionId: window.sessionId, toolUseId: nil, ts: Date(),
                root: fileRoot, relPath: rel, seq: seq,
                beforeHash: before.flatMap { putBlob($0) },
                // A nil after-hash IS the deletion marker — the shuttle renders
                // it as an all-removed diff and "Revert this edit" undeletes.
                afterHash: existsNow ? putBlob(after) : nil,
                added: stat.added, removed: stat.removed, tool: "Bash",
                note: !existsNow ? "deleted"
                    : (before == nil ? "first snapshot"
                       : (stat.added == 0 && stat.removed == 0 ? "whitespace only" : "")),
                turnId: window.turnId, source: "agent")
            insert(entry)
            revisionsBySession[window.sessionId, default: []].append(entry)
            recentlyWritten[absPath] = Date()
            bashClaimed[absPath] = Date()

            var sum = summaries[window.sessionId]?[Self.key(fileRoot, rel)] ?? FileActivitySummary()
            applyRevision(entry, into: &sum)
            summaries[window.sessionId, default: [:]][Self.key(fileRoot, rel)] = sum
            wrote = true
        }

        if wrote {
            pathMemo.removeAll(keepingCapacity: true)
            revision &+= 1
        }
    }

    /// Paths named in a shell command that already exist inside the project.
    /// Broader than `bashTargets` (which drives the activity animation and
    /// stays deliberately shy) because a missed candidate here means a lost
    /// snapshot, while a spurious one just means one extra unchanged file read.
    private static func bashWritableCandidates(_ cmd: String, root: String) -> [String] {
        var found: [String] = []
        let bases = Self.commandBases(cmd, root: root)
        for token in Self.shellTokens(cmd) {
            guard token.count > 1, !token.hasPrefix("-") else { continue }
            guard token.contains("/") || token.contains(".") else { continue }
            guard let abs = Self.resolveToken(token, bases: bases) else { continue }
            guard let (_, rel) = Self.attribute(abs, sessionRoot: root), !Self.isIgnored(rel) else { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: abs, isDirectory: &isDir), isDir.boolValue { continue }
            if !found.contains(abs) { found.append(abs) }
            if found.count == 24 { break }
        }
        return found
    }

    private static func shellTokens(_ cmd: String) -> [String] {
        cmd.split(whereSeparator: { " \t\n\"'|;&<>()`,".contains($0) }).map(String.init)
    }

    /// Directories a relative path in this command could be relative to.
    ///
    /// Agents overwhelmingly write `cd <subdir> && edit foo.js`, which makes
    /// `foo.js` relative to the subdirectory, not the project root. Resolving
    /// only against the root silently missed every file in every subfolder an
    /// agent worked in — the command's own `cd` targets are the missing half.
    /// Most recent `cd` first, project root last.
    private static func commandBases(_ cmd: String, root: String) -> [String] {
        var bases: [String] = []
        let tokens = Self.shellTokens(cmd)
        for (i, t) in tokens.enumerated() where t == "cd" && i + 1 < tokens.count {
            let target = tokens[i + 1]
            let abs = target.hasPrefix("/") || target.hasPrefix("~")
                ? (target as NSString).expandingTildeInPath
                : (root as NSString).appendingPathComponent(target)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: abs, isDirectory: &isDir), isDir.boolValue
            else { continue }
            if !bases.contains(abs) { bases.append(abs) }
        }
        return bases.reversed() + [root]
    }

    /// Absolute path for a shell token: existing files win, then a path whose
    /// parent directory exists (the file is about to be created).
    private static func resolveToken(_ token: String, bases: [String]) -> String? {
        let fm = FileManager.default
        if token.hasPrefix("/") || token.hasPrefix("~") {
            return (token as NSString).expandingTildeInPath
        }
        for base in bases {
            let abs = (base as NSString).appendingPathComponent(token)
            if fm.fileExists(atPath: abs) { return abs }
        }
        for base in bases {
            let abs = (base as NSString).appendingPathComponent(token)
            var isDir: ObjCBool = false
            let parent = (abs as NSString).deletingLastPathComponent
            if fm.fileExists(atPath: parent, isDirectory: &isDir), isDir.boolValue { return abs }
        }
        return nil
    }

    /// Build output and vendored dependencies churn constantly during a Bash
    /// call and are never what the user wants snapshotted.
    static func isIgnored(_ relPath: String) -> Bool {
        relPath.split(separator: "/").contains { ProjectFileTree.ignoredDirs.contains(String($0)) }
    }

    // MARK: - External edits
    //
    // If you fix a typo in Xcode between turns, the agent's next "before"
    // snapshot would silently absorb your change and the diff chain would lie
    // about who wrote what. Watching the project root and recording outside
    // writes as their own revisions keeps the chain honest — and makes your own
    // edits revertible too.

    func watch(root: String) {
        guard !root.isEmpty, !watchedRoots.contains(root) else { return }
        watchedRoots.append(root)
        // Bounded: a long-lived app that visits many projects shouldn't hold an
        // unbounded number of recursive FSEvents subscriptions.
        if watchedRoots.count > 6 { watchedRoots.removeFirst() }
        rebuildWatcher()
    }

    /// The root a path belongs to, or nil when it's outside every project.
    private func owningRoot(_ path: String) -> String? {
        watchedRoots.first { path == $0 || path.hasPrefix($0 + "/") }
    }

    private func rebuildWatcher() {
        stopWatching()
        guard !watchedRoots.isEmpty else { return }

        var ctx = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, pathsPtr, _, _ in
            guard let info, count > 0 else { return }
            let store = Unmanaged<FileActivityStore>.fromOpaque(info).takeUnretainedValue()
            let paths = (unsafeBitCast(pathsPtr, to: NSArray.self) as? [String]) ?? []
            Task { @MainActor in store.noteFilesystemEvents(paths) }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents
                           | kFSEventStreamCreateFlagNoDefer
                           | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &ctx, watchedRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4, flags
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        watcher = stream
    }

    private func stopWatching() {
        guard let watcher else { return }
        FSEventStreamStop(watcher)
        FSEventStreamInvalidate(watcher)
        FSEventStreamRelease(watcher)
        self.watcher = nil
    }

    private func noteFilesystemEvents(_ paths: [String]) {
        // Only files we already have history for are worth checking — a build
        // that rewrites 4000 objects shouldn't cost us 4000 hashes.
        for path in paths {
            guard let root = owningRoot(path),
                  let rel = Self.relative(path, root: root), rel != "." else { continue }
            guard !Self.isIgnored(rel) else { continue }
            // Anything dirtied while a Bash call is open belongs to that call,
            // including files its command line never mentioned. But "open Bash
            // call" is not unique: several sessions can be running commands in
            // the same project at once, and fanning a path out to every open
            // window records one session's edit as everybody's. So ownership is
            // explicit first, and ambiguity is resolved by declining to guess.
            if !bashWindows.isEmpty {
                let owners = bashWindows.filter { $0.value.pre[path] != nil }.map(\.key)
                if !owners.isEmpty {
                    for key in owners { bashWindows[key]?.dirty.insert(path) }
                } else if Set(bashWindows.values.map { $0.sessionId }).count == 1,
                          let newest = bashWindows.max(by: { $0.value.openedAt < $1.value.openedAt })?.key {
                    // Several commands in flight but all from one session, so
                    // the session and turn are unambiguous even if which command
                    // in the batch did the write isn't. Agents routinely fire a
                    // batch of Bash calls in a single message; refusing to
                    // attribute those would lose most of the history.
                    bashWindows[newest]?.dirty.insert(path)
                }
                // else: commands from different sessions are in flight and none
                // named this path — attributing it to any of them would record
                // one session's edit as another's.
                bashClaimed[path] = Date()
                continue
            }
            guard !revisionsForPath(root: root, relPath: rel).isEmpty else { continue }
            externalCandidates.insert(path)
        }
        guard !externalCandidates.isEmpty else { return }
        externalCheckTask?.cancel()
        externalCheckTask = Task { @MainActor [weak self] in
            // Long enough that an editor's write-temp-then-rename settles.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self else { return }
            let candidates = self.externalCandidates
            self.externalCandidates.removeAll()
            for path in candidates { self.checkExternalChange(path) }
        }
    }

    private func checkExternalChange(_ absPath: String) {
        // Our own writes and in-flight agent edits are not "external".
        if pending.values.contains(where: { $0.absPath == absPath }) { return }
        if let t = recentlyWritten[absPath], Date().timeIntervalSince(t) < 8 { return }
        if let t = bashClaimed[absPath], Date().timeIntervalSince(t) < 12 { return }
        if !bashWindows.isEmpty { return }
        guard let root = owningRoot(absPath),
              let rel = Self.relative(absPath, root: root) else { return }

        let history = revisionsForPath(root: root, relPath: rel)
        guard let last = history.last, let lastHash = last.afterHash,
              let known = blobText(lastHash) else { return }
        let existsNow = FileManager.default.fileExists(atPath: absPath)
        let now: String
        if existsNow {
            guard let text = Self.readText(absPath, limit: maxSnapshotBytes), text != known else { return }
            now = text
        } else {
            now = ""
        }

        let stat = DiffEngine.stat(old: known, new: now)
        let seq = (revisions(sessionId: last.sessionId, relPath: rel).last?.seq ?? last.seq) + 1
        let entry = FileRevision(
            id: UUID().uuidString, sessionId: last.sessionId, toolUseId: nil, ts: Date(),
            root: root, relPath: rel, seq: seq,
            beforeHash: lastHash, afterHash: existsNow ? putBlob(now) : nil,
            added: stat.added, removed: stat.removed, tool: "External",
            note: existsNow ? "edited outside ClaudeElite" : "deleted outside ClaudeElite",
            turnId: nil, source: "external")
        insert(entry)
        if revisionsBySession[last.sessionId] != nil {
            revisionsBySession[last.sessionId]?.append(entry)
        }
        var sum = summaries[last.sessionId]?[Self.key(root, rel)] ?? FileActivitySummary()
        applyRevision(entry, into: &sum)
        summaries[last.sessionId, default: [:]][Self.key(root, rel)] = sum
        pathMemo.removeAll(keepingCapacity: true)
        revision &+= 1
    }

    // MARK: - Retention
    //
    // Every edit stores a whole gzipped file. Content addressing dedupes the
    // unchanged majority, but a long session on a large file still adds up, so
    // the store trims itself: drop unreferenced blobs, then drop the oldest
    // revisions until it fits under the cap.

    @discardableResult
    func pruneStorage(retentionDays: Int = UserDefaults.standard.object(forKey: "snapshotRetentionDays") as? Int ?? 45,
                      capBytes: Int64 = Int64(UserDefaults.standard.object(forKey: "snapshotCapMB") as? Int ?? 512) * 1024 * 1024) -> Int64 {
        if retentionDays > 0 {
            let cutoff = Date().timeIntervalSince1970 - Double(retentionDays) * 86_400
            sqlite3_exec(db, "DELETE FROM file_revisions WHERE ts < \(cutoff);", nil, nil, nil)
            sqlite3_exec(db, "DELETE FROM file_touches WHERE ts < \(cutoff);", nil, nil, nil)
        }
        dropOrphanBlobs()

        var total = measureStorage()
        var guardCount = 0
        while total > capBytes, guardCount < 40 {
            guardCount += 1
            // Oldest 5% of revisions per pass — enough to converge quickly
            // without nuking recent history in one step.
            sqlite3_exec(db, """
                DELETE FROM file_revisions WHERE id IN (
                    SELECT id FROM file_revisions ORDER BY ts ASC
                    LIMIT MAX(1, (SELECT COUNT(*) FROM file_revisions) / 20)
                );
                """, nil, nil, nil)
            dropOrphanBlobs()
            let next = measureStorage()
            if next >= total { break }
            total = next
        }
        sqlite3_exec(db, "VACUUM;", nil, nil, nil)
        storageBytes = measureStorage()
        revisionsBySession.removeAll()
        pathMemo.removeAll()
        blobCache.removeAll()
        revision &+= 1
        return storageBytes
    }

    private func dropOrphanBlobs() {
        sqlite3_exec(db, """
            DELETE FROM blobs WHERE hash NOT IN (
                SELECT before_hash FROM file_revisions WHERE before_hash IS NOT NULL
                UNION
                SELECT after_hash FROM file_revisions WHERE after_hash IS NOT NULL
            );
            """, nil, nil, nil)
    }

    @discardableResult
    func measureStorage() -> Int64 {
        var stmt: OpaquePointer?
        var total: Int64 = 0
        if sqlite3_prepare_v2(db, "SELECT COALESCE(SUM(LENGTH(data)), 0) FROM blobs;", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW {
            total = sqlite3_column_int64(stmt, 0)
        }
        sqlite3_finalize(stmt)
        storageBytes = total
        return total
    }

    // MARK: - Demo seeding

    /// Demo Mode only: writes authored history straight into the (demo)
    /// database. Live capture needs a running CLI, which seeded transcripts
    /// never had, so without this the sidebar reads 0 touched / 0 edited.
    func seedDemoTouch(_ t: FileTouch) {
        guard DemoMode.isActive else { return }
        insert(t)
    }

    func seedDemoRevision(sessionId: UUID, root: String, relPath: String, ts: Date,
                          before: String, after: String, tool: String, created: Bool,
                          turnId: String?) {
        guard DemoMode.isActive, before != after else { return }
        let stat = DiffEngine.stat(old: before, new: after)
        let seq = (revisions(sessionId: sessionId, relPath: relPath).last?.seq ?? 0) + 1
        let rev = FileRevision(
            id: UUID().uuidString, sessionId: sessionId, toolUseId: nil, ts: ts,
            root: root, relPath: relPath, seq: seq,
            beforeHash: putBlob(before), afterHash: putBlob(after),
            added: stat.added, removed: stat.removed, tool: tool,
            note: created ? "created" : "", turnId: turnId, source: "agent"
        )
        insert(rev)
        revisionsBySession[sessionId, default: []].append(rev)
    }

    /// Drop every cache the seeding pass may have warmed so the next read
    /// rebuilds from the rows just written.
    func finishDemoSeed() {
        summaries.removeAll()
        revisionsBySession.removeAll()
        pathMemo.removeAll()
        revision &+= 1
    }

    // MARK: - Blob store

    private func putBlob(_ text: String) -> String? {
        guard let raw = text.data(using: .utf8) else { return nil }
        let hash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let compressed = (try? (raw as NSData).compressed(using: .zlib)) as Data? ?? raw
        var stmt: OpaquePointer?
        let sql = "INSERT OR IGNORE INTO blobs (hash, data, size, created_at) VALUES (?,?,?,?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, hash, -1, SQLITE_TRANSIENT_FA)
        _ = compressed.withUnsafeBytes { buf in
            sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(compressed.count), SQLITE_TRANSIENT_FA)
        }
        sqlite3_bind_int64(stmt, 3, Int64(raw.count))
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        sqlite3_step(stmt)
        return hash
    }

    private var blobCache: [String: String] = [:]

    func blobText(_ hash: String) -> String? {
        if let c = blobCache[hash] { return c }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT data, size FROM blobs WHERE hash = ?;", -1, &stmt, nil) == SQLITE_OK
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, hash, -1, SQLITE_TRANSIENT_FA)
        guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        let data = Data(bytes: bytes, count: len)
        let decompressed = (try? (data as NSData).decompressed(using: .zlib)) as Data? ?? data
        let text = String(data: decompressed, encoding: .utf8)
        if let text {
            if blobCache.count > 64 { blobCache.removeAll(keepingCapacity: true) }
            blobCache[hash] = text
        }
        return text
    }

    // MARK: - Persistence

    private func insert(_ t: FileTouch) {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO file_touches (id, session_id, tool_use_id, ts, root, rel_path, tool, action, status, detail)
        VALUES (?,?,?,?,?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, t.id, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 2, t.sessionId.uuidString, -1, SQLITE_TRANSIENT_FA)
        if let tid = t.toolUseId { sqlite3_bind_text(stmt, 3, tid, -1, SQLITE_TRANSIENT_FA) }
        else { sqlite3_bind_null(stmt, 3) }
        sqlite3_bind_double(stmt, 4, t.ts.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, t.root, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 6, t.relPath, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 7, t.tool, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 8, t.action.rawValue, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 9, t.status.rawValue, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 10, t.detail, -1, SQLITE_TRANSIENT_FA)
        sqlite3_step(stmt)
    }

    private func updateStatus(id: String, status: TouchStatus) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE file_touches SET status = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK
        else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, status.rawValue, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT_FA)
        sqlite3_step(stmt)
    }

    private func insert(_ r: FileRevision) {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO file_revisions
          (id, session_id, tool_use_id, ts, root, rel_path, seq, before_hash, after_hash,
           added, removed, tool, note, turn_id, source)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, r.id, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 2, r.sessionId.uuidString, -1, SQLITE_TRANSIENT_FA)
        if let tid = r.toolUseId { sqlite3_bind_text(stmt, 3, tid, -1, SQLITE_TRANSIENT_FA) }
        else { sqlite3_bind_null(stmt, 3) }
        sqlite3_bind_double(stmt, 4, r.ts.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, r.root, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 6, r.relPath, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_int(stmt, 7, Int32(r.seq))
        if let h = r.beforeHash { sqlite3_bind_text(stmt, 8, h, -1, SQLITE_TRANSIENT_FA) } else { sqlite3_bind_null(stmt, 8) }
        if let h = r.afterHash { sqlite3_bind_text(stmt, 9, h, -1, SQLITE_TRANSIENT_FA) } else { sqlite3_bind_null(stmt, 9) }
        sqlite3_bind_int(stmt, 10, Int32(r.added))
        sqlite3_bind_int(stmt, 11, Int32(r.removed))
        sqlite3_bind_text(stmt, 12, r.tool, -1, SQLITE_TRANSIENT_FA)
        sqlite3_bind_text(stmt, 13, r.note, -1, SQLITE_TRANSIENT_FA)
        if let t = r.turnId { sqlite3_bind_text(stmt, 14, t, -1, SQLITE_TRANSIENT_FA) } else { sqlite3_bind_null(stmt, 14) }
        sqlite3_bind_text(stmt, 15, r.source, -1, SQLITE_TRANSIENT_FA)
        sqlite3_step(stmt)
    }

    private func loadRevisions(sessionId: UUID) -> [FileRevision] {
        var out: [FileRevision] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, tool_use_id, ts, root, rel_path, seq, before_hash, after_hash, added, removed,
               tool, note, turn_id, source, session_id
        FROM file_revisions WHERE session_id = ? ORDER BY ts ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT_FA)
        while sqlite3_step(stmt) == SQLITE_ROW {
            func str(_ i: Int32) -> String? {
                guard let c = sqlite3_column_text(stmt, i) else { return nil }
                return String(cString: c)
            }
            out.append(FileRevision(
                id: str(0) ?? UUID().uuidString, sessionId: sessionId, toolUseId: str(1),
                ts: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                root: str(3) ?? "", relPath: str(4) ?? "",
                seq: Int(sqlite3_column_int(stmt, 5)),
                beforeHash: str(6), afterHash: str(7),
                added: Int(sqlite3_column_int(stmt, 8)),
                removed: Int(sqlite3_column_int(stmt, 9)),
                tool: str(10) ?? "", note: str(11) ?? "",
                turnId: str(12), source: str(13) ?? "agent"))
        }
        return out
    }

    private func rebuildSummary(sessionId: UUID) -> [String: FileActivitySummary] {
        var out: [String: FileActivitySummary] = [:]
        var stmt: OpaquePointer?
        let sql = """
        SELECT rel_path, action, ts, root FROM file_touches
        WHERE session_id = ? AND status != 'error' ORDER BY ts ASC;
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT_FA)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let p = sqlite3_column_text(stmt, 0), let a = sqlite3_column_text(stmt, 1),
                      let r = sqlite3_column_text(stmt, 3) else { continue }
                let composite = Self.key(String(cString: r), String(cString: p))
                let action = FileAction(rawValue: String(cString: a)) ?? .read
                var s = out[composite] ?? FileActivitySummary()
                bump(&s, action)
                s.lastTs = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                s.lastAction = action
                out[composite] = s
            }
        }
        sqlite3_finalize(stmt)
        for r in revisions(sessionId: sessionId) {
            let composite = Self.key(r.root, r.relPath)
            var s = out[composite] ?? FileActivitySummary()
            applyRevision(r, into: &s)
            out[composite] = s
        }
        return out
    }

    private func applyToSummary(_ t: FileTouch) {
        var s = summaries[t.sessionId]?[Self.key(t.root, t.relPath)] ?? FileActivitySummary()
        bump(&s, t.action)
        s.lastTs = t.ts
        s.lastAction = t.action
        summaries[t.sessionId, default: [:]][Self.key(t.root, t.relPath)] = s
    }

    /// Touches only ever contribute reads and searches. Counting a mutating
    /// touch as an edit double-counted the Edit/Write path (which also writes a
    /// revision) and missed the Bash path entirely, whose touches are recorded
    /// as `.run`. One revision == one edit, everywhere.
    private func bump(_ s: inout FileActivitySummary, _ action: FileAction) {
        switch action {
        case .read: s.reads += 1
        case .search, .run: s.searches += 1
        case .edit, .create, .delete, .revert: break
        }
    }

    /// Folds one revision into a summary. Used by both the live path and the
    /// rebuild-from-sqlite path so the two can't drift — they did, and a
    /// session's edit count silently reset to zero the moment its summary was
    /// reloaded from disk.
    private func applyRevision(_ r: FileRevision, into s: inout FileActivitySummary) {
        s.edits += 1
        s.added += r.added
        s.removed += r.removed
        if r.ts >= s.lastTs {
            s.lastTs = r.ts
            s.lastAction = r.afterHash == nil ? .delete
                : (r.tool == "Revert" ? .revert : .edit)
        }
    }

    // MARK: - Tool input parsing

    struct Target {
        /// The project this path belongs to — not necessarily the session's own.
        let root: String
        let relPath: String
        let action: FileAction
        let detail: String
    }

    private static func parseJSON(_ s: String) -> [String: Any]? {
        guard let d = s.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    /// The directory activity is keyed against. Sessions are frequently opened
    /// on an installed `.app` bundle while the edits land in the source tree
    /// that builds it, so this resolves through `SourceResolver` — the same way
    /// the sidebar picks its root. If the two disagree, every path the agent
    /// touches falls outside the root and nothing is ever recorded.
    static func normalizedRoot(_ dir: String) -> String {
        let expanded = (dir as NSString).expandingTildeInPath
        let source = SourceResolver.sourceDir(for: expanded) ?? expanded
        let resolved = URL(fileURLWithPath: source).standardizedFileURL.path
        return resolved.hasSuffix("/") && resolved.count > 1 ? String(resolved.dropLast()) : resolved
    }

    /// Files an agent writes routinely land outside the directory its session
    /// was opened in — a Swift app session that also edits the Go service next
    /// door. Dropping those (the old behaviour) made that work invisible.
    /// Instead, attribute the path to its own nearest project.
    private static let projectMarkers = [
        ".git", "go.mod", "Package.swift", "package.json", "Cargo.toml",
        "pyproject.toml", "requirements.txt", "pom.xml", "build.gradle", "Makefile",
    ]

    /// Locations we never surface as a project: scratch space, caches, system
    /// trees. Everything an agent does in /tmp is noise here.
    private static func isTrackableLocation(_ absPath: String) -> Bool {
        let home = NSHomeDirectory()
        guard absPath.hasPrefix(home + "/") else { return false }
        return ![home + "/Library/", home + "/.Trash/", home + "/.cache/"]
            .contains { absPath.hasPrefix($0) }
    }

    /// The project a path belongs to: nearest ancestor carrying a project
    /// marker, else the containing directory.
    static func projectRoot(for absPath: String) -> String? {
        guard isTrackableLocation(absPath) else { return nil }
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var dir = (absPath as NSString).deletingLastPathComponent
        var depth = 0
        while dir.count > home.count, depth < 14 {
            for marker in projectMarkers
            where fm.fileExists(atPath: (dir as NSString).appendingPathComponent(marker)) {
                return dir
            }
            dir = (dir as NSString).deletingLastPathComponent
            depth += 1
        }
        let parent = (absPath as NSString).deletingLastPathComponent
        return parent.count > home.count ? parent : nil
    }

    /// Which project owns this path, and its path within it. Prefers the
    /// session's own root so in-project work is never re-attributed.
    static func attribute(_ absPath: String, sessionRoot: String) -> (root: String, relPath: String)? {
        if let rel = relative(absPath, root: sessionRoot), rel != "." {
            return (sessionRoot, rel)
        }
        guard let derived = projectRoot(for: absPath),
              let rel = relative(absPath, root: derived), rel != "." else { return nil }
        return (derived, rel)
    }

    /// Path relative to root, or nil when the path escapes the project.
    static func relative(_ abs: String, root: String) -> String? {
        let a = URL(fileURLWithPath: (abs as NSString).expandingTildeInPath).standardizedFileURL.path
        if a == root { return "." }
        guard a.hasPrefix(root + "/") else { return nil }
        return String(a.dropFirst(root.count + 1))
    }

    private static func targets(tool: String, obj: [String: Any], root: String) -> [Target] {
        /// Resolves a tool-input path and attributes it to a project, which may
        /// be a different one from the session's.
        func owned(_ key: String) -> (root: String, relPath: String)? {
            guard let p = obj[key] as? String else { return nil }
            let abs = p.hasPrefix("/") || p.hasPrefix("~")
                ? (p as NSString).expandingTildeInPath
                : (root as NSString).appendingPathComponent(p)
            return attribute(abs, sessionRoot: root)
        }

        switch tool {
        case "Read":
            guard let t = owned("file_path") else { return [] }
            return [Target(root: t.root, relPath: t.relPath, action: .read, detail: "")]

        case "Edit", "MultiEdit", "NotebookEdit":
            guard let t = owned("file_path") ?? owned("notebook_path") else { return [] }
            return [Target(root: t.root, relPath: t.relPath, action: .edit, detail: "")]

        case "Write":
            guard let t = owned("file_path") else { return [] }
            let abs = (t.root as NSString).appendingPathComponent(t.relPath)
            let exists = FileManager.default.fileExists(atPath: abs)
            return [Target(root: t.root, relPath: t.relPath,
                           action: exists ? .edit : .create, detail: "")]

        case "Grep":
            let t = owned("path") ?? (root, ".")
            return [Target(root: t.root, relPath: t.relPath, action: .search,
                           detail: (obj["pattern"] as? String).map { "/\($0)/" } ?? "")]

        case "Glob":
            let t = owned("path") ?? (root, ".")
            return [Target(root: t.root, relPath: t.relPath, action: .search,
                           detail: obj["pattern"] as? String ?? "")]

        case "Bash":
            let cmd = obj["command"] as? String ?? ""
            let head = cmd.split(separator: "\n").first.map(String.init) ?? cmd
            return bashTargets(cmd, root: root).map {
                Target(root: $0.root, relPath: $0.relPath, action: .run,
                       detail: String(head.prefix(80)))
            }

        default:
            return []
        }
    }

    /// Best-effort: pull tokens out of a shell command that resolve to real
    /// paths inside the project. Deliberately conservative — a wrong guess
    /// lights up the wrong file in the tree, which is worse than no signal.
    private static func bashTargets(_ cmd: String, root: String) -> [(root: String, relPath: String)] {
        var found: [(root: String, relPath: String)] = []
        let bases = Self.commandBases(cmd, root: root)
        // Files first: a command that `cd`s into a folder and edits a file
        // should light up the file, not the folder it happens to mention.
        var dirs: [(root: String, relPath: String)] = []
        for token in Self.shellTokens(cmd).prefix(60) {
            guard token.count > 1, !token.hasPrefix("-") else { continue }
            guard token.contains("/") || token.contains(".") else { continue }
            guard let abs = Self.resolveToken(token, bases: bases) else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: abs, isDirectory: &isDir),
                  let owned = attribute(abs, sessionRoot: root) else { continue }
            if isDir.boolValue {
                if !dirs.contains(where: { $0 == owned }) { dirs.append(owned) }
            } else if !found.contains(where: { $0 == owned }) {
                found.append(owned)
                if found.count == 3 { break }
            }
        }
        return found.isEmpty ? Array(dirs.prefix(1)) : found
    }

    /// Literal substring swaps this tool call applies, in order. Used to verify
    /// or reconstruct the pre-edit content.
    private static func swaps(tool: String, obj: [String: Any]) -> [(String, String)] {
        switch tool {
        case "Edit", "NotebookEdit":
            guard let o = obj["old_string"] as? String, let n = obj["new_string"] as? String,
                  !o.isEmpty else { return [] }
            return [(o, n)]
        case "MultiEdit":
            guard let edits = obj["edits"] as? [[String: Any]] else { return [] }
            return edits.compactMap { e in
                guard let o = e["old_string"] as? String, let n = e["new_string"] as? String,
                      !o.isEmpty else { return nil }
                return (o, n)
            }
        default:
            return []
        }
    }

    // MARK: - IO

    /// Text-only read. Binary files and anything past the cap return nil so we
    /// never try to line-diff a dylib.
    nonisolated static func readText(_ path: String, limit: Int) -> String? {
        let fm = FileManager.default
        let path = DemoMode.diskPath(path)
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int, size <= limit else { return nil }
        guard let data = fm.contents(atPath: path) else { return nil }
        if data.prefix(8000).contains(0) { return nil }
        return String(data: data, encoding: .utf8)
    }
}
