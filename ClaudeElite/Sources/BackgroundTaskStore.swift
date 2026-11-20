import Foundation
import SwiftUI
import SQLite3
import Darwin

// MARK: - Background task tracking
//
// A per-session registry of background work — anything an agent (or ClaudeElite
// itself) kicks off that keeps running after the turn: `run_in_background` Bash,
// Monitor watches, scheduled wake-ups, long downloads, etc. Surfaced in the UI
// as a badge on the session, a full-window pane, and a per-task detail view.
//
// Anything can register a task by POSTing to the local /bg/* API (see
// BackgroundTaskAPI); a task backed by a real process should pass its `pid` so
// the store can prove liveness across an app restart instead of guessing. When
// the registrant can't supply one — the PostToolUse hook can't see the pid of a
// process the harness spawned — BackgroundTaskWarden adopts it by walking the
// session's process tree.
//
// State lives in SQLite (bg_tasks table in sessions.sqlite) alongside the rest
// of the durable app state, so a running task survives a crash and can be
// reconciled against the actual OS process on the next launch. Every transition
// is additionally appended to bg_task_events, which is the audit trail the
// detail view renders and the out-of-process warden reads.

/// The lifecycle of a background task. A real enum (not a status string) so the
/// UI, the API, and the reconciler all agree on the finite set of states and a
/// typo can never launder a dead task into a green "done".
enum TaskState: String, Codable, CaseIterable {
    case queued        // registered but not yet started
    case running       // actively executing
    case succeeded     // finished cleanly
    case failed        // finished with an error
    case cancelled     // stopped by the user
    case orphaned      // its process is gone but we never saw a clean exit
    case timedOut      // blew past its deadline
    case unknown       // was running before an app restart; liveness unprovable

    var isRunning: Bool { self == .running }

    /// Terminal states never resurrect into `running` on their own.
    ///
    /// `.unknown` counts as terminal: it means "we tried to prove this and
    /// couldn't", which is an ending, not a pending state. Leaving it live —
    /// as this originally did — parks every unprovable task in the working set
    /// forever, where it inflates the live count and gets uselessly re-probed
    /// on every tick. Only an explicit `start()` re-registration revives one.
    var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled, .orphaned, .timedOut, .unknown: return true
        case .queued, .running: return false
        }
    }

    /// Guard against illegal transitions — chiefly a dead task being flipped
    /// back to `running` by a late/duplicate update after it already ended.
    func canTransition(to next: TaskState) -> Bool {
        if self == next { return true }
        if isTerminal && (next == .running || next == .queued) { return false }
        return true
    }

    /// Back-compat string for the /bg/* JSON API and any older client that
    /// still reads "running" | "done" | "failed".
    var legacyStatus: String {
        switch self {
        case .running, .queued, .unknown: return self == .unknown ? "failed" : "running"
        case .succeeded:                  return "done"
        case .failed, .orphaned, .timedOut, .cancelled: return "failed"
        }
    }

    /// Parse an inbound status string (from the API or a legacy file) into a
    /// state. Returns nil for an unrecognized token so callers can ignore it.
    static func from(legacy raw: String) -> TaskState? {
        switch raw.lowercased() {
        case "running":                       return .running
        case "queued", "pending":             return .queued
        case "done", "success", "succeeded":  return .succeeded
        case "failed", "error":               return .failed
        case "cancelled", "canceled", "killed": return .cancelled
        case "orphaned":                      return .orphaned
        case "timeout", "timedout", "timed_out": return .timedOut
        case "unknown":                       return .unknown
        default:                              return TaskState(rawValue: raw)
        }
    }

    var display: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Running"
        case .succeeded: return "Succeeded"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .orphaned: return "Orphaned"
        case .timedOut: return "Timed out"
        case .unknown: return "Unknown"
        }
    }
}

struct BGTask: Identifiable, Equatable {
    let id: String
    let sessionId: String
    var title: String
    var detail: String
    var state: TaskState
    let startedAt: Date
    var updatedAt: Date
    var kind: String          // "bash" | "monitor" | "schedule" | "download" | "custom"
    /// pid + kernel start-time token for process-backed tasks; nil otherwise.
    var pid: Int32?
    var pidStarted: String?   // "<sec>.<usec>", matched against the live process
    /// Optional wall-clock deadline; the warden flips the task to `.timedOut`.
    var deadline: Date?

    // MARK: Evidence & escalation (populated by BackgroundTaskWarden)

    /// Exit status when we could observe one, either from the harness output
    /// tail or from a wrapper sentinel. nil means "ended, cause unknown".
    var exitCode: Int32?
    /// Claude Code's own background-task id, e.g. "bxbd25bz8".
    var harnessId: String?
    /// The harness output file. Its growth is the only progress signal we get
    /// for a task whose process is alive but wedged.
    var outputPath: String?
    var outputBytes: Int64
    var lastProgressAt: Date?
    /// Escalations delivered with no acknowledgement back.
    var nagCount: Int
    var lastNagAt: Date?
    /// Set when an agent (or the user) explicitly took responsibility for this
    /// task. An acked task stops nagging but still enforces its hard TTL.
    var ackedAt: Date?
    var ackNote: String?

    var isRunning: Bool { state.isRunning }
    /// Back-compat: older UI/API paths still ask for a status string.
    var status: String { state.legacyStatus }

    var age: TimeInterval { Date().timeIntervalSince(startedAt) }

    var isOverdue: Bool {
        guard !state.isTerminal, let d = deadline else { return false }
        return Date() > d
    }

    /// Alive but producing nothing. A spinning `until … sleep 5; done` loop
    /// looks perfectly healthy to a liveness check and is the failure mode you
    /// hit right after you fix the dead-but-recorded-alive one.
    func isWedged(idleAfter: TimeInterval) -> Bool {
        guard state == .running, outputPath != nil else { return false }
        let last = lastProgressAt ?? startedAt
        return Date().timeIntervalSince(last) > idleAfter
    }
}

/// One row of the append-only audit trail.
struct BGTaskEvent: Identifiable, Equatable {
    let id: Int64
    let taskId: String
    let at: Date
    let kind: String        // state | adopt | escalation | ack | kill | note
    let fromState: String?
    let toState: String?
    let actor: String       // hook | warden | user | api | kernel
    let message: String
}

@Observable
@MainActor
final class BackgroundTaskStore {
    static let shared = BackgroundTaskStore()

    private(set) var tasks: [BGTask] = []

    private var db: OpaquePointer?
    private let dbPath: String = {
        let dir = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sessions.sqlite").path
    }()

    init() {
        openDb()
        createSchema()
        migrateSchema()
        migrateFromLegacyJSONIfNeeded()
        load()
        reconcileOnLaunch()
    }

    // MARK: Queries

    func tasks(for sessionId: String) -> [BGTask] {
        tasks.filter { $0.sessionId == sessionId }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func task(id: String) -> BGTask? { tasks.first { $0.id == id } }

    func runningCount(for sessionId: String) -> Int {
        tasks.reduce(0) { $0 + (($1.sessionId == sessionId && $1.isRunning) ? 1 : 0) }
    }

    /// Everything that still owes an answer — the number the nav rail badges
    /// and the warden's working set.
    var liveTasks: [BGTask] { tasks.filter { !$0.state.isTerminal } }

    /// Live work that has already blown its deadline. This is the count that
    /// should never be non-zero for long.
    var overdueTasks: [BGTask] { tasks.filter(\.isOverdue) }

    // MARK: Mutations

    @discardableResult
    func start(id: String? = nil, sessionId: String, title: String,
               detail: String = "", kind: String = "custom",
               pid: Int32? = nil, deadline: Date? = nil,
               harnessId: String? = nil, outputPath: String? = nil) -> String {
        let tid = id ?? UUID().uuidString
        let startedToken = pid.flatMap { BGProbe.startToken($0) }
        let now = Date()
        if let idx = tasks.firstIndex(where: { $0.id == tid }) {
            let was = tasks[idx].state
            tasks[idx].title = title
            tasks[idx].detail = detail
            // `start` is an explicit (re)launch, so it may reset a terminal task.
            tasks[idx].state = .running
            tasks[idx].updatedAt = now
            tasks[idx].nagCount = 0
            tasks[idx].lastNagAt = nil
            tasks[idx].ackedAt = nil
            if let pid { tasks[idx].pid = pid; tasks[idx].pidStarted = startedToken }
            if let deadline { tasks[idx].deadline = deadline }
            if let harnessId { tasks[idx].harnessId = harnessId }
            if let outputPath { tasks[idx].outputPath = outputPath }
            journal(taskId: tid, kind: "state", from: was, to: .running,
                    actor: "api", message: "re-registered")
        } else {
            tasks.append(BGTask(id: tid, sessionId: sessionId, title: title, detail: detail,
                                state: .running, startedAt: now, updatedAt: now, kind: kind,
                                pid: pid, pidStarted: startedToken,
                                deadline: deadline ?? Self.defaultDeadline(kind: kind, from: now),
                                exitCode: nil, harnessId: harnessId, outputPath: outputPath,
                                outputBytes: 0, lastProgressAt: nil,
                                nagCount: 0, lastNagAt: nil, ackedAt: nil, ackNote: nil))
            journal(taskId: tid, kind: "state", from: nil, to: .running,
                    actor: "hook", message: title)
        }
        prune(); save()
        BackgroundTaskWarden.shared.taskDidStart(id: tid)
        return tid
    }

    /// How long a kind of work is allowed to run before somebody has to answer
    /// for it. Generous enough not to cry wolf on a real build, tight enough
    /// that nothing quietly sits for ten hours.
    static func defaultDeadline(kind: String, from: Date) -> Date {
        let minutes: Double
        switch kind {
        case "bash":     minutes = 15
        case "monitor":  minutes = 60
        case "schedule": minutes = 30
        case "download": minutes = 60
        default:         minutes = 30
        }
        return from.addingTimeInterval(minutes * 60)
    }

    /// Nothing may outlive this regardless of kind, ack, or deadline. The
    /// backstop that doesn't depend on anyone noticing.
    static let hardTTL: TimeInterval = 2 * 3600

    func update(id: String, detail: String? = nil, status: String? = nil) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        if let detail { tasks[idx].detail = detail }
        if let status, let next = TaskState.from(legacy: status),
           tasks[idx].state.canTransition(to: next) {
            let was = tasks[idx].state
            tasks[idx].state = next
            if was != next {
                journal(taskId: id, kind: "state", from: was, to: next, actor: "api", message: "")
                BackgroundTaskWarden.shared.taskDidChangeState(tasks[idx], from: was)
            }
        }
        tasks[idx].updatedAt = Date()
        save()
    }

    /// Move a task to a terminal state, respecting transition guards so a late
    /// duplicate can't reopen an already-closed task.
    func finish(id: String, status: String = "done", exitCode: Int32? = nil,
                actor: String = "api", note: String = "") {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        let next = TaskState.from(legacy: status) ?? .succeeded
        let was = tasks[idx].state
        guard was.canTransition(to: next) else { return }
        tasks[idx].state = next
        tasks[idx].updatedAt = Date()
        if let exitCode { tasks[idx].exitCode = exitCode }
        save()
        if was != next {
            journal(taskId: id, kind: "state", from: was, to: next, actor: actor, message: note)
            BackgroundTaskWarden.shared.taskDidChangeState(tasks[idx], from: was)
        }
    }

    /// An agent or the user explicitly taking responsibility. Stops the nagging
    /// (but never the hard TTL) and is recorded as a receipt.
    func acknowledge(id: String, note: String, actor: String = "agent") {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].ackedAt = Date()
        tasks[idx].ackNote = note
        tasks[idx].nagCount = 0
        tasks[idx].updatedAt = Date()
        save()
        journal(taskId: id, kind: "ack", from: nil, to: nil, actor: actor, message: note)
    }

    /// Record warden bookkeeping without pretending it was a state change.
    func noteProgress(id: String, bytes: Int64) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        guard bytes != tasks[idx].outputBytes else { return }
        tasks[idx].outputBytes = bytes
        tasks[idx].lastProgressAt = Date()
        save()
    }

    func noteEscalation(id: String, message: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].nagCount += 1
        tasks[idx].lastNagAt = Date()
        tasks[idx].updatedAt = Date()
        save()
        journal(taskId: id, kind: "escalation", from: nil, to: nil,
                actor: "warden", message: message)
    }

    func adopt(id: String, pid: Int32, startToken: String?, how: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].pid = pid
        tasks[idx].pidStarted = startToken
        tasks[idx].updatedAt = Date()
        save()
        journal(taskId: id, kind: "adopt", from: nil, to: nil, actor: "warden",
                message: "pid \(pid) — \(how)")
    }

    func setOutput(id: String, path: String?, harnessId: String?) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        if let path { tasks[idx].outputPath = path }
        if let harnessId { tasks[idx].harnessId = harnessId }
        save()
    }

    func remove(id: String) {
        tasks.removeAll { $0.id == id }
        deleteRow(id: id)
        deleteJournal(taskId: id)
    }

    func clearFinished(sessionId: String) {
        let doomed = tasks.filter { $0.sessionId == sessionId && $0.state.isTerminal }.map(\.id)
        tasks.removeAll { $0.sessionId == sessionId && $0.state.isTerminal }
        for id in doomed { deleteRow(id: id); deleteJournal(taskId: id) }
    }

    // MARK: Reconciliation

    /// On launch every task that claimed to be `running` (or `queued`) is
    /// suspect: the app may have been killed while it ran. Instead of blindly
    /// marking everything done (the old behaviour — which lied about live work)
    /// or leaving stale spinners forever, prove each one against the OS:
    ///   • process-backed + still alive  → keep `running`
    ///   • process-backed + gone         → `orphaned`
    ///   • no pid to check               → `unknown`
    /// Idempotent, so it's safe to call again after `SessionStore` has loaded.
    func reconcileOnLaunch() {
        var changed = false
        for i in tasks.indices where !tasks[i].state.isTerminal {
            let resolved: TaskState
            if let pid = tasks[i].pid, let token = tasks[i].pidStarted {
                resolved = BGProbe.alive(pid: pid, startToken: token) ? .running : .orphaned
            } else {
                resolved = .unknown
            }
            if resolved != tasks[i].state {
                let was = tasks[i].state
                tasks[i].state = resolved
                tasks[i].updatedAt = Date()
                changed = true
                journal(taskId: tasks[i].id, kind: "state", from: was, to: resolved,
                        actor: "warden", message: "launch reconcile")
            }
        }
        if changed { save() }
    }

    /// True only if `pid` is alive AND is the same process we recorded — the
    /// same pid-reuse defence SessionBridge uses for the claude subprocess.
    static func processAlive(pid: Int32, startedToken: String) -> Bool {
        BGProbe.alive(pid: pid, startToken: startedToken)
    }

    // MARK: Persistence

    /// Keep the ledger bounded without shredding the audit trail: drop finished
    /// tasks older than a week, and cap total history well above any real
    /// working set.
    private func prune() {
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let doomed = tasks.filter { $0.state.isTerminal && $0.updatedAt < cutoff }.map(\.id)
        tasks.removeAll { $0.state.isTerminal && $0.updatedAt < cutoff }
        if tasks.count > 1000 {
            let keep = Set(tasks.sorted { $0.updatedAt > $1.updatedAt }.prefix(1000).map(\.id))
            let dropped = tasks.filter { !keep.contains($0.id) }.map(\.id)
            tasks.removeAll { !keep.contains($0.id) }
            for id in dropped { deleteRow(id: id); deleteJournal(taskId: id) }
        }
        for id in doomed { deleteRow(id: id); deleteJournal(taskId: id) }
    }

    // MARK: - Audit trail

    /// Append-only. Every state change, adoption, escalation, ack and kill
    /// lands here with who did it and why, so the detail view can show a real
    /// timeline and the out-of-process warden can tell "handled" from "stuck".
    func journal(taskId: String, kind: String, from: TaskState?, to: TaskState?,
                 actor: String, message: String) {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO bg_task_events(task_id, at, kind, from_state, to_state, actor, message)
        VALUES (?,?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, taskId, -1, SQLITE_TRANSIENT_BG)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 3, kind, -1, SQLITE_TRANSIENT_BG)
        if let f = from { sqlite3_bind_text(stmt, 4, f.rawValue, -1, SQLITE_TRANSIENT_BG) } else { sqlite3_bind_null(stmt, 4) }
        if let t = to { sqlite3_bind_text(stmt, 5, t.rawValue, -1, SQLITE_TRANSIENT_BG) } else { sqlite3_bind_null(stmt, 5) }
        sqlite3_bind_text(stmt, 6, actor, -1, SQLITE_TRANSIENT_BG)
        sqlite3_bind_text(stmt, 7, message, -1, SQLITE_TRANSIENT_BG)
        sqlite3_step(stmt)
    }

    func events(for taskId: String, limit: Int = 200) -> [BGTaskEvent] {
        var out: [BGTaskEvent] = []
        let sql = """
        SELECT seq, task_id, at, kind, from_state, to_state, actor, message
        FROM bg_task_events WHERE task_id=? ORDER BY seq DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, taskId, -1, SQLITE_TRANSIENT_BG)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(BGTaskEvent(
                id: sqlite3_column_int64(stmt, 0),
                taskId: String(cString: sqlite3_column_text(stmt, 1)),
                at: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                kind: String(cString: sqlite3_column_text(stmt, 3)),
                fromState: sqlite3_column_text(stmt, 4).map { String(cString: $0) },
                toState: sqlite3_column_text(stmt, 5).map { String(cString: $0) },
                actor: String(cString: sqlite3_column_text(stmt, 6)),
                message: String(cString: sqlite3_column_text(stmt, 7))))
        }
        return out
    }

    private func deleteJournal(taskId: String) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM bg_task_events WHERE task_id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, taskId, -1, SQLITE_TRANSIENT_BG)
        sqlite3_step(stmt)
    }

    // MARK: - SQLite

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[BackgroundTaskStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA busy_timeout=3000;", nil, nil, nil)
    }

    private func createSchema() {
        let sql = """
        CREATE TABLE IF NOT EXISTS bg_tasks (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            title TEXT NOT NULL,
            detail TEXT NOT NULL DEFAULT '',
            state TEXT NOT NULL,
            kind TEXT NOT NULL DEFAULT 'custom',
            started_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            pid INTEGER,
            pid_started TEXT,
            deadline REAL
        );
        CREATE INDEX IF NOT EXISTS idx_bg_tasks_session ON bg_tasks(session_id, started_at);
        CREATE TABLE IF NOT EXISTS bg_task_events (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            task_id TEXT NOT NULL,
            at REAL NOT NULL,
            kind TEXT NOT NULL,
            from_state TEXT,
            to_state TEXT,
            actor TEXT NOT NULL DEFAULT 'system',
            message TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_bg_events_task ON bg_task_events(task_id, seq);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// Additive column migration. `ALTER TABLE … ADD COLUMN` errors when the
    /// column exists, which is exactly the "already migrated" case, so the
    /// return code is deliberately ignored.
    private func migrateSchema() {
        let additions = [
            "ALTER TABLE bg_tasks ADD COLUMN exit_code INTEGER;",
            "ALTER TABLE bg_tasks ADD COLUMN harness_id TEXT;",
            "ALTER TABLE bg_tasks ADD COLUMN output_path TEXT;",
            "ALTER TABLE bg_tasks ADD COLUMN output_bytes INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE bg_tasks ADD COLUMN last_progress_at REAL;",
            "ALTER TABLE bg_tasks ADD COLUMN nag_count INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE bg_tasks ADD COLUMN last_nag_at REAL;",
            "ALTER TABLE bg_tasks ADD COLUMN acked_at REAL;",
            "ALTER TABLE bg_tasks ADD COLUMN ack_note TEXT;",
        ]
        for sql in additions { sqlite3_exec(db, sql, nil, nil, nil) }
    }

    private func load() {
        tasks.removeAll()
        let sql = """
        SELECT id, session_id, title, detail, state, kind, started_at, updated_at, pid, pid_started, deadline,
               exit_code, harness_id, output_path, output_bytes, last_progress_at, nag_count, last_nag_at, acked_at, ack_note
        FROM bg_tasks ORDER BY started_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        func date(_ col: Int32) -> Date? {
            sqlite3_column_type(stmt, col) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, col))
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let sid = String(cString: sqlite3_column_text(stmt, 1))
            let title = String(cString: sqlite3_column_text(stmt, 2))
            let detail = String(cString: sqlite3_column_text(stmt, 3))
            let stateStr = String(cString: sqlite3_column_text(stmt, 4))
            let kind = String(cString: sqlite3_column_text(stmt, 5))
            let started = sqlite3_column_double(stmt, 6)
            let updated = sqlite3_column_double(stmt, 7)
            let pid: Int32? = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_int(stmt, 8)
            let pidStarted = sqlite3_column_text(stmt, 9).map { String(cString: $0) }
            tasks.append(BGTask(
                id: id, sessionId: sid, title: title, detail: detail,
                state: TaskState(rawValue: stateStr) ?? .unknown,
                startedAt: Date(timeIntervalSince1970: started),
                updatedAt: Date(timeIntervalSince1970: updated),
                kind: kind, pid: pid, pidStarted: pidStarted, deadline: date(10),
                exitCode: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_int(stmt, 11),
                harnessId: sqlite3_column_text(stmt, 12).map { String(cString: $0) },
                outputPath: sqlite3_column_text(stmt, 13).map { String(cString: $0) },
                outputBytes: sqlite3_column_int64(stmt, 14),
                lastProgressAt: date(15),
                nagCount: Int(sqlite3_column_int(stmt, 16)),
                lastNagAt: date(17),
                ackedAt: date(18),
                ackNote: sqlite3_column_text(stmt, 19).map { String(cString: $0) }))
        }
    }

    /// Upsert the whole in-memory set. The working set is tiny (tens of rows),
    /// so a full rewrite on mutation keeps the code simple and race-free.
    private func save() {
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        let sql = """
        INSERT INTO bg_tasks(id, session_id, title, detail, state, kind, started_at, updated_at, pid, pid_started, deadline,
                             exit_code, harness_id, output_path, output_bytes, last_progress_at, nag_count, last_nag_at, acked_at, ack_note)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title=excluded.title, detail=excluded.detail, state=excluded.state,
            kind=excluded.kind, updated_at=excluded.updated_at,
            pid=excluded.pid, pid_started=excluded.pid_started, deadline=excluded.deadline,
            exit_code=excluded.exit_code, harness_id=excluded.harness_id,
            output_path=excluded.output_path, output_bytes=excluded.output_bytes,
            last_progress_at=excluded.last_progress_at, nag_count=excluded.nag_count,
            last_nag_at=excluded.last_nag_at, acked_at=excluded.acked_at, ack_note=excluded.ack_note;
        """
        for t in tasks {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            func bindDate(_ col: Int32, _ d: Date?) {
                if let d { sqlite3_bind_double(stmt, col, d.timeIntervalSince1970) } else { sqlite3_bind_null(stmt, col) }
            }
            func bindText(_ col: Int32, _ s: String?) {
                if let s { sqlite3_bind_text(stmt, col, s, -1, SQLITE_TRANSIENT_BG) } else { sqlite3_bind_null(stmt, col) }
            }
            sqlite3_bind_text(stmt, 1, t.id, -1, SQLITE_TRANSIENT_BG)
            sqlite3_bind_text(stmt, 2, t.sessionId, -1, SQLITE_TRANSIENT_BG)
            sqlite3_bind_text(stmt, 3, t.title, -1, SQLITE_TRANSIENT_BG)
            sqlite3_bind_text(stmt, 4, t.detail, -1, SQLITE_TRANSIENT_BG)
            sqlite3_bind_text(stmt, 5, t.state.rawValue, -1, SQLITE_TRANSIENT_BG)
            sqlite3_bind_text(stmt, 6, t.kind, -1, SQLITE_TRANSIENT_BG)
            sqlite3_bind_double(stmt, 7, t.startedAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 8, t.updatedAt.timeIntervalSince1970)
            if let p = t.pid { sqlite3_bind_int(stmt, 9, p) } else { sqlite3_bind_null(stmt, 9) }
            bindText(10, t.pidStarted)
            bindDate(11, t.deadline)
            if let e = t.exitCode { sqlite3_bind_int(stmt, 12, e) } else { sqlite3_bind_null(stmt, 12) }
            bindText(13, t.harnessId)
            bindText(14, t.outputPath)
            sqlite3_bind_int64(stmt, 15, t.outputBytes)
            bindDate(16, t.lastProgressAt)
            sqlite3_bind_int(stmt, 17, Int32(t.nagCount))
            bindDate(18, t.lastNagAt)
            bindDate(19, t.ackedAt)
            bindText(20, t.ackNote)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    private func deleteRow(id: String) {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM bg_tasks WHERE id=?;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT_BG)
        sqlite3_step(stmt)
    }

    // MARK: - One-time migration off bg_tasks.json

    private var legacyURL: URL {
        DemoMode.supportRoot
            .appendingPathComponent("bg_tasks.json")
    }

    private func migrateFromLegacyJSONIfNeeded() {
        let url = legacyURL
        guard let data = try? Data(contentsOf: url) else { return }
        struct LegacyTask: Decodable {
            let id: String; let sessionId: String
            var title: String; var detail: String; var status: String
            let startedAt: Date; var updatedAt: Date; var kind: String
        }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let rows = try? dec.decode([LegacyTask].self, from: data) {
            for r in rows {
                // Legacy "running" is unprovable across the migration, so land
                // it as unknown rather than a false green check.
                let state: TaskState = (TaskState.from(legacy: r.status) ?? .unknown) == .running
                    ? .unknown : (TaskState.from(legacy: r.status) ?? .unknown)
                var stmt: OpaquePointer?
                let sql = "INSERT OR IGNORE INTO bg_tasks(id, session_id, title, detail, state, kind, started_at, updated_at) VALUES (?,?,?,?,?,?,?,?);"
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
                sqlite3_bind_text(stmt, 1, r.id, -1, SQLITE_TRANSIENT_BG)
                sqlite3_bind_text(stmt, 2, r.sessionId, -1, SQLITE_TRANSIENT_BG)
                sqlite3_bind_text(stmt, 3, r.title, -1, SQLITE_TRANSIENT_BG)
                sqlite3_bind_text(stmt, 4, r.detail, -1, SQLITE_TRANSIENT_BG)
                sqlite3_bind_text(stmt, 5, state.rawValue, -1, SQLITE_TRANSIENT_BG)
                sqlite3_bind_text(stmt, 6, r.kind, -1, SQLITE_TRANSIENT_BG)
                sqlite3_bind_double(stmt, 7, r.startedAt.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 8, r.updatedAt.timeIntervalSince1970)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        // Retire the file so we never re-import.
        try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("migrated"))
    }
}

// SQLite static binding helper (file-local; SessionStore has its own).
private let SQLITE_TRANSIENT_BG = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
