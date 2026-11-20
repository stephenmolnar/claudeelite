import Foundation
import SQLite3
import SwiftUI

/// Persistent worktree registry. Each row binds a git worktree directory
/// to a Project (always) and optionally a Ticket — so a "create worktree
/// for this ticket" click leaves a persistent breadcrumb the rest of the
/// app can navigate by. Lives in the same sqlite file as sessions/tickets.
@MainActor
@Observable final class WorktreeStore {
    static let shared = WorktreeStore()

    struct Worktree: Identifiable, Equatable {
        let id: UUID
        var projectId: UUID
        var repoPath: String
        var path: String
        var branch: String
        var headSha: String
        var ticketId: UUID?
        var label: String
        var createdAt: Date
        var lastUsedAt: Date
        var isArchived: Bool
        // Live git state (refreshed on demand, not persisted)
        var dirtyState: DirtyState = .unknown
        var ahead: Int = 0
        var behind: Int = 0
        var existsOnDisk: Bool = true
    }

    enum DirtyState: String { case clean, dirty, unknown }

    private var db: OpaquePointer?
    var worktrees: [Worktree] = []

    private var dbPath: String {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("sessions.sqlite").path
    }

    init() {
        openDb()
        createSchema()
        loadAll()
    }

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[WorktreeStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)
    }

    private func createSchema() {
        let sql = """
        CREATE TABLE IF NOT EXISTS worktrees (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            repo_path TEXT NOT NULL,
            path TEXT NOT NULL UNIQUE,
            branch TEXT NOT NULL DEFAULT '',
            head_sha TEXT NOT NULL DEFAULT '',
            ticket_id TEXT,
            label TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            last_used_at REAL NOT NULL,
            is_archived INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_wt_project ON worktrees(project_id, is_archived);
        CREATE INDEX IF NOT EXISTS idx_wt_ticket ON worktrees(ticket_id);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
        // Additive migration: link sessions to a worktree (nullable, idempotent fail).
        sqlite3_exec(db, "ALTER TABLE sessions ADD COLUMN worktree_id TEXT;", nil, nil, nil)
    }

    // MARK: - Load

    func loadAll() {
        worktrees.removeAll()
        let sql = """
        SELECT id, project_id, repo_path, path, branch, head_sha, ticket_id,
               label, created_at, last_used_at, is_archived
        FROM worktrees
        ORDER BY is_archived ASC, last_used_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let pidStr = String(cString: sqlite3_column_text(stmt, 1))
            let repoPath = String(cString: sqlite3_column_text(stmt, 2))
            let path = String(cString: sqlite3_column_text(stmt, 3))
            let branch = String(cString: sqlite3_column_text(stmt, 4))
            let head = String(cString: sqlite3_column_text(stmt, 5))
            let tidStr = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
            let label = String(cString: sqlite3_column_text(stmt, 7))
            let created = sqlite3_column_double(stmt, 8)
            let used = sqlite3_column_double(stmt, 9)
            let archived = sqlite3_column_int(stmt, 10) != 0
            guard let id = UUID(uuidString: idStr),
                  let pid = UUID(uuidString: pidStr) else { continue }
            var w = Worktree(
                id: id, projectId: pid,
                repoPath: repoPath, path: path,
                branch: branch, headSha: head,
                ticketId: tidStr.flatMap(UUID.init(uuidString:)),
                label: label,
                createdAt: Date(timeIntervalSince1970: created),
                lastUsedAt: Date(timeIntervalSince1970: used),
                isArchived: archived
            )
            w.existsOnDisk = FileManager.default.fileExists(atPath: path)
            worktrees.append(w)
        }
    }

    // MARK: - Lookups

    func worktrees(in projectId: UUID, includeArchived: Bool = false) -> [Worktree] {
        worktrees.filter {
            $0.projectId == projectId && (includeArchived || !$0.isArchived)
        }
    }

    func worktree(forTicket ticketId: UUID) -> Worktree? {
        worktrees.first { $0.ticketId == ticketId && !$0.isArchived }
    }

    func worktree(id: UUID) -> Worktree? {
        worktrees.first { $0.id == id }
    }

    func worktree(atPath path: String) -> Worktree? {
        let norm = ProjectStore.normalize(path)
        return worktrees.first { ProjectStore.normalize($0.path) == norm }
    }

    /// Active worktree the session sits on, if any.
    func worktree(forSession sessionId: UUID) -> Worktree? {
        if let id = sessionWorktreeId(sessionId), let w = worktree(id: id) {
            return w
        }
        // Fall back to cwd match.
        guard let cwd = SessionStore.shared.sessions.first(where: { $0.id == sessionId })?.workingDir
        else { return nil }
        return worktree(atPath: cwd)
    }

    private func sessionWorktreeId(_ sessionId: UUID) -> UUID? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT worktree_id FROM sessions WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cstr = sqlite3_column_text(stmt, 0) else { return nil }
        return UUID(uuidString: String(cString: cstr))
    }

    func setSessionWorktree(_ sessionId: UUID, to worktreeId: UUID?) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE sessions SET worktree_id=? WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        if let w = worktreeId {
            sqlite3_bind_text(stmt, 1, w.uuidString, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_text(stmt, 2, sessionId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    // MARK: - Sync from `git worktree list`

    /// Re-read worktrees in this repo and reconcile the DB. Existing rows
    /// keep their ticketId/label; new paths get registered; rows whose disk
    /// path is gone get marked archived.
    @discardableResult
    func sync(repo: String, projectId: UUID) -> [Worktree] {
        let rawList = Self.runGitWorktreeList(repo: repo)
        let now = Date()
        // Insert / update each detected worktree.
        for entry in rawList {
            if let existing = worktree(atPath: entry.path) {
                exec("""
                    UPDATE worktrees
                    SET branch=?, head_sha=?, project_id=?, repo_path=?, last_used_at=?, is_archived=0
                    WHERE id=?;
                    """, binds: [
                        .text(entry.branch),
                        .text(entry.head),
                        .text(projectId.uuidString),
                        .text(repo),
                        .double(now.timeIntervalSince1970),
                        .text(existing.id.uuidString)
                    ])
            } else {
                let id = UUID()
                exec("""
                    INSERT INTO worktrees(id, project_id, repo_path, path, branch, head_sha,
                                          ticket_id, label, created_at, last_used_at, is_archived)
                    VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, 0);
                    """, binds: [
                        .text(id.uuidString),
                        .text(projectId.uuidString),
                        .text(repo),
                        .text(entry.path),
                        .text(entry.branch),
                        .text(entry.head),
                        .text(""),
                        .double(now.timeIntervalSince1970),
                        .double(now.timeIntervalSince1970)
                    ])
            }
        }
        // Mark any rows for this repo whose path is gone as archived.
        let knownPaths = Set(rawList.map { ProjectStore.normalize($0.path) })
        for w in worktrees where w.repoPath == repo && !knownPaths.contains(ProjectStore.normalize(w.path)) {
            if !FileManager.default.fileExists(atPath: w.path) && !w.isArchived {
                exec("UPDATE worktrees SET is_archived=1 WHERE id=?;",
                     binds: [.text(w.id.uuidString)])
            }
        }
        loadAll()
        return worktrees(in: projectId)
    }

    // MARK: - Create

    enum CreateError: Error, LocalizedError {
        case repoNotFound, gitFailed(String)
        var errorDescription: String? {
            switch self {
            case .repoNotFound: return "No primary repo found for project"
            case .gitFailed(let s): return s
            }
        }
    }

    /// Create a new worktree for a ticket using a smart auto-generated branch name.
    /// Returns the persisted Worktree row. Throws on any git failure.
    @discardableResult
    func createForTicket(_ ticket: TicketStore.Ticket,
                         in projectId: UUID,
                         overrideBranch: String? = nil,
                         overridePath: String? = nil) throws -> Worktree {
        guard let dir = ProjectStore.shared.primaryDirectory(for: projectId) else {
            throw CreateError.repoNotFound
        }
        let repo = ProjectStore.normalize(dir.path)
        let proposedBranch = overrideBranch ?? BranchNamer.branchName(for: ticket)
        let proposedPath = overridePath ?? BranchNamer.worktreePath(repoPath: repo, ticket: ticket)
        let (branch, path) = Self.resolveCollisions(repo: repo,
                                                    branch: proposedBranch,
                                                    path: proposedPath,
                                                    ticket: ticket)
        try Self.gitWorktreeAdd(repo: repo, path: path, branch: branch)
        let head = Self.runGitHead(at: path)
        let id = UUID()
        let now = Date()
        exec("""
            INSERT INTO worktrees(id, project_id, repo_path, path, branch, head_sha,
                                  ticket_id, label, created_at, last_used_at, is_archived)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0);
            """, binds: [
                .text(id.uuidString),
                .text(projectId.uuidString),
                .text(repo),
                .text(path),
                .text(branch),
                .text(head),
                .text(ticket.id.uuidString),
                .text(ticket.shortId),
                .double(now.timeIntervalSince1970),
                .double(now.timeIntervalSince1970)
            ])
        loadAll()
        return worktree(atPath: path)!
    }

    /// Create a blank worktree (no ticket binding). Branch defaults to a
    /// short kebab-case name derived from the suggestion.
    @discardableResult
    func createBlank(in projectId: UUID, branchSuggestion: String) throws -> Worktree {
        guard let dir = ProjectStore.shared.primaryDirectory(for: projectId) else {
            throw CreateError.repoNotFound
        }
        let repo = ProjectStore.normalize(dir.path)
        let slug = BranchNamer.slugify(branchSuggestion)
        let branch = slug.isEmpty ? "scratch-\(Int(Date().timeIntervalSince1970))" : slug
        let parent = (repo as NSString).deletingLastPathComponent
        let name = (repo as NSString).lastPathComponent
        let path = "\(parent)/\(name)-\(branch)"
        let (b2, p2) = Self.resolveCollisions(repo: repo, branch: branch, path: path, ticket: nil)
        try Self.gitWorktreeAdd(repo: repo, path: p2, branch: b2)
        let head = Self.runGitHead(at: p2)
        let id = UUID()
        let now = Date()
        exec("""
            INSERT INTO worktrees(id, project_id, repo_path, path, branch, head_sha,
                                  ticket_id, label, created_at, last_used_at, is_archived)
            VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, 0);
            """, binds: [
                .text(id.uuidString),
                .text(projectId.uuidString),
                .text(repo),
                .text(p2),
                .text(b2),
                .text(head),
                .text(""),
                .double(now.timeIntervalSince1970),
                .double(now.timeIntervalSince1970)
            ])
        loadAll()
        return worktree(atPath: p2)!
    }

    // MARK: - Mutations

    func attachTicket(_ ticketId: UUID?, to worktreeId: UUID) {
        if let t = ticketId {
            exec("UPDATE worktrees SET ticket_id=?, label=? WHERE id=?;", binds: [
                .text(t.uuidString),
                .text(TicketStore.shared.ticket(id: t)?.shortId ?? ""),
                .text(worktreeId.uuidString)
            ])
        } else {
            exec("UPDATE worktrees SET ticket_id=NULL, label='' WHERE id=?;", binds: [
                .text(worktreeId.uuidString)
            ])
        }
        loadAll()
    }

    func touch(_ worktreeId: UUID) {
        exec("UPDATE worktrees SET last_used_at=? WHERE id=?;", binds: [
            .double(Date().timeIntervalSince1970),
            .text(worktreeId.uuidString)
        ])
        loadAll()
    }

    func archive(_ worktreeId: UUID) {
        exec("UPDATE worktrees SET is_archived=1 WHERE id=?;", binds: [
            .text(worktreeId.uuidString)
        ])
        loadAll()
    }

    func unarchive(_ worktreeId: UUID) {
        exec("UPDATE worktrees SET is_archived=0, last_used_at=? WHERE id=?;", binds: [
            .double(Date().timeIntervalSince1970),
            .text(worktreeId.uuidString)
        ])
        loadAll()
    }

    /// Run `git worktree remove`, then archive the row (kept so old sessions
    /// can still resolve the label). Set `force` to bypass dirty-tree check.
    func remove(_ worktreeId: UUID, force: Bool = false) throws {
        guard let w = worktree(id: worktreeId) else { return }
        try Self.gitWorktreeRemove(repo: w.repoPath, path: w.path, force: force)
        archive(worktreeId)
    }

    /// Hard delete — drops the row entirely. Use only for orphaned rows
    /// where the worktree has already been removed by other means.
    func purge(_ worktreeId: UUID) {
        exec("DELETE FROM worktrees WHERE id=?;", binds: [.text(worktreeId.uuidString)])
        loadAll()
    }

    // MARK: - Live git state

    /// Refresh dirty/ahead/behind for every worktree in a project.
    /// Synchronous git shell-out — call from a Task if you need it off main.
    func refreshLiveState(in projectId: UUID) {
        for (i, w) in worktrees.enumerated() where w.projectId == projectId && !w.isArchived {
            guard FileManager.default.fileExists(atPath: w.path) else {
                worktrees[i].existsOnDisk = false
                worktrees[i].dirtyState = .unknown
                continue
            }
            worktrees[i].existsOnDisk = true
            worktrees[i].dirtyState = Self.runDirtyState(at: w.path)
            let (a, b) = Self.runAheadBehind(at: w.path)
            worktrees[i].ahead = a
            worktrees[i].behind = b
        }
    }

    // MARK: - git helpers

    private struct RawEntry { var path: String; var branch: String; var head: String }

    private static func runGitWorktreeList(repo: String) -> [RawEntry] {
        let out = runGit(["-C", repo, "worktree", "list", "--porcelain"])
        var result: [RawEntry] = []
        var path = "", branch = "", head = ""
        for rawLine in out.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("worktree ") { path = String(line.dropFirst("worktree ".count)) }
            else if line.hasPrefix("HEAD ") { head = String(line.dropFirst("HEAD ".count)) }
            else if line.hasPrefix("branch ") {
                branch = String(line.dropFirst("branch ".count))
                    .replacingOccurrences(of: "refs/heads/", with: "")
            }
            else if line.isEmpty && !path.isEmpty {
                result.append(.init(path: ProjectStore.normalize(path), branch: branch, head: head))
                path = ""; branch = ""; head = ""
            }
        }
        if !path.isEmpty {
            result.append(.init(path: ProjectStore.normalize(path), branch: branch, head: head))
        }
        return result
    }

    private static func runGitHead(at path: String) -> String {
        runGit(["-C", path, "rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func runDirtyState(at path: String) -> DirtyState {
        let out = runGit(["-C", path, "status", "--porcelain"])
        return out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .clean : .dirty
    }

    private static func runAheadBehind(at path: String) -> (Int, Int) {
        let out = runGit(["-C", path, "rev-list", "--left-right", "--count", "@{upstream}...HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = out.split(whereSeparator: { $0.isWhitespace }).map { Int($0) ?? 0 }
        if parts.count == 2 { return (parts[1], parts[0]) }  // (ahead, behind)
        return (0, 0)
    }

    /// Whether a branch already exists locally or on origin.
    static func branchExists(repo: String, name: String) -> Bool {
        let local = runGitExitCode(["-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/\(name)"])
        if local == 0 { return true }
        let remote = runGitExitCode(["-C", repo, "show-ref", "--verify", "--quiet", "refs/remotes/origin/\(name)"])
        return remote == 0
    }

    static func resolveCollisions(repo: String, branch: String, path: String,
                                  ticket: TicketStore.Ticket?) -> (String, String) {
        var branch = branch
        var path = path
        if branchExists(repo: repo, name: branch) {
            if let t = ticket {
                branch = "\(branch)-\(Int(t.updatedAt.timeIntervalSince1970))"
            } else {
                branch = "\(branch)-\(Int(Date().timeIntervalSince1970))"
            }
        }
        if FileManager.default.fileExists(atPath: path) {
            var i = 2
            var attempt = "\(path)-\(i)"
            while FileManager.default.fileExists(atPath: attempt) {
                i += 1
                attempt = "\(path)-\(i)"
            }
            path = attempt
        }
        return (branch, path)
    }

    private static func gitWorktreeAdd(repo: String, path: String, branch: String) throws {
        let (code, err) = runGitWithError(["-C", repo, "worktree", "add", "-b", branch, path])
        if code != 0 {
            throw CreateError.gitFailed("git worktree add failed: \(err)")
        }
    }

    private static func gitWorktreeRemove(repo: String, path: String, force: Bool) throws {
        var args = ["-C", repo, "worktree", "remove"]
        if force { args.append("--force") }
        args.append(path)
        let (code, err) = runGitWithError(args)
        if code != 0 {
            throw CreateError.gitFailed("git worktree remove failed: \(err)")
        }
    }

    @discardableResult
    private static func runGit(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        let out = Pipe(); p.standardOutput = out
        let err = Pipe(); p.standardError = err
        do { try p.run() } catch { return "" }
        p.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    @discardableResult
    private static func runGitExitCode(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func runGitWithError(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        let out = Pipe(); p.standardOutput = out
        let err = Pipe(); p.standardError = err
        do { try p.run() } catch { return (-1, "could not launch git") }
        p.waitUntilExit()
        let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let outText = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, errText.isEmpty ? outText : errText)
    }

    // MARK: - SQL helpers

    private enum Bind {
        case text(String)
        case int(Int32)
        case double(Double)
        case null
    }

    private func exec(_ sql: String, binds: [Bind]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let v):  sqlite3_bind_int(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        sqlite3_step(stmt)
    }
}

// MARK: - BranchNamer

/// Pure-function smart-fill for branch names + worktree paths.
enum BranchNamer {
    /// "imp/imp-662a-plan-research-worktree-usage"
    static func branchName(for ticket: TicketStore.Ticket) -> String {
        let p = prefix(for: ticket.kind)
        let sid = ticket.shortId.lowercased()
        let slug = slugify(ticket.title)
        if slug.isEmpty { return "\(p)/\(sid)" }
        return "\(p)/\(sid)-\(slug)"
    }

    /// e.g. ~/Documents/ClaudeElite -> ~/Documents/ClaudeElite-imp-662a
    static func worktreePath(repoPath: String, ticket: TicketStore.Ticket) -> String {
        let repo = normalizePath(repoPath)
        let parent = (repo as NSString).deletingLastPathComponent
        let name = (repo as NSString).lastPathComponent
        return "\(parent)/\(name)-\(ticket.shortId.lowercased())"
    }

    /// Pure-function path normalizer (mirror of ProjectStore.normalize).
    /// Inlined here so call sites don't need to hop onto the main actor.
    static func normalizePath(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Maps Ticket.Kind to a short conventional prefix. Conservative —
    /// favors widely-recognized conventional-commit segments.
    static func prefix(for kind: TicketStore.Kind) -> String {
        switch kind {
        case .bug:         return "fix"
        case .feature:     return "feat"
        case .improvement: return "imp"
        case .refactor:    return "refactor"
        case .performance: return "perf"
        case .security:    return "sec"
        case .docs:        return "docs"
        case .test:        return "test"
        case .chore:       return "chore"
        case .task:        return "task"
        case .spike:       return "spike"
        case .techDebt:    return "chore"
        case .incident:    return "hotfix"
        case .question:    return "spike"
        }
    }

    /// "Plan & Research Worktree Usage" -> "plan-research-worktree-usage".
    /// Lowercase, alnum-only with single-hyphen separators, capped at maxLen,
    /// trailing partial words trimmed to the previous word boundary.
    static func slugify(_ s: String, maxLen: Int = 40) -> String {
        var out = ""
        var prevHyphen = true   // suppress leading hyphen
        for ch in s.lowercased() {
            if ch.isLetter || ch.isNumber {
                out.append(ch); prevHyphen = false
            } else if !prevHyphen {
                out.append("-"); prevHyphen = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > maxLen {
            let trunc = String(out.prefix(maxLen))
            if let lastDash = trunc.lastIndex(of: "-"), lastDash != trunc.startIndex {
                out = String(trunc[..<lastDash])
            } else {
                out = trunc
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
