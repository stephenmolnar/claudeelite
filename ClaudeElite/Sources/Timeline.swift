import Foundation
import SQLite3
import SwiftUI

// MARK: - Event model
//
// A terminal transcript is a lossy afterimage: line rewrites, replaced
// status badges, transient "thinking…" / "generating…" all disappear when
// the final answer commits. This module treats the *evolving* interaction
// as first-class data — every mutation becomes a row, chronologically
// sequenced, so we can reconstruct any phase of any turn later.
//
//   rendered state  =  ChatEvent / the final-view in SessionStore
//   true history    =  TimelineEvent stream in TimelineStore (this file)
//
// Both are preserved. The chat view shows the materialized state by
// default (fast, clean); the timeline tab replays the ground truth.

/// Semantic + render-mutation events that describe every phase of a turn.
///
/// "Semantic" events describe what the assistant is doing conceptually
/// (started thinking, finalized). "Render mutations" describe what a
/// renderer would need to apply to its DOM to stay in sync — insert a
/// block, update its contents, replace it, remove it.
enum TimelineEventKind: String, Codable, CaseIterable {
    // Lifecycle
    case turnStarted         // user submits → turn N begins
    case turnFinalized       // result event, total_cost_usd lands, turn done

    // User
    case userSubmitted       // user message sent to CLI
    case userInterrupted     // user hit cancel / escape mid-turn

    // Assistant message lifecycle
    case messageStarted      // assistant msg_X begins emitting
    case messageFinalized    // that msg is complete (stop_reason known)

    // Status transitions — the ephemeral "thinking…" / "generating…" pills
    case statusChanged       // payload in `statusLabel`

    // Block lifecycle (per content-block in an assistant message)
    case blockInserted       // a new thinking/text/tool_use block appears
    case blockUpdated        // a delta arrived (text_delta / thinking_delta / input_json_delta)
    case blockReplaced       // upstream replaced this block's content wholesale
    case blockRemoved        // block hidden/collapsed/cleared
    case blockFinalized      // no more deltas for this block

    // Tool lifecycle (independent of block events since tools can report
    // progress out of band — a Bash tool streaming stdout, for example)
    case toolCallStarted
    case toolOutputChunk
    case toolCallFinished

    // Environment
    case rateLimit
    case error

    var label: String {
        switch self {
        case .turnStarted: return "turn started"
        case .turnFinalized: return "turn finalized"
        case .userSubmitted: return "user submit"
        case .userInterrupted: return "user interrupt"
        case .messageStarted: return "msg started"
        case .messageFinalized: return "msg finalized"
        case .statusChanged: return "status"
        case .blockInserted: return "block +"
        case .blockUpdated: return "block Δ"
        case .blockReplaced: return "block ="
        case .blockRemoved: return "block −"
        case .blockFinalized: return "block ✓"
        case .toolCallStarted: return "tool start"
        case .toolOutputChunk: return "tool chunk"
        case .toolCallFinished: return "tool end"
        case .rateLimit: return "rate limit"
        case .error: return "error"
        }
    }

    var color: Color {
        switch self {
        case .turnStarted, .turnFinalized: return Theme.claudeOrange
        case .userSubmitted, .userInterrupted: return Color(hex: "4DB6FF")
        case .messageStarted, .messageFinalized: return Theme.success
        case .statusChanged: return Theme.warning
        case .blockInserted, .blockFinalized: return Theme.success
        case .blockUpdated: return Theme.info
        case .blockReplaced: return Theme.warning
        case .blockRemoved: return Theme.error
        case .toolCallStarted, .toolCallFinished: return Color(hex: "9C7DEB")
        case .toolOutputChunk: return Color(hex: "9C7DEB").opacity(0.7)
        case .rateLimit, .error: return Theme.error
        }
    }
}

/// A single append-only row in the timeline. Every stream-json frame that
/// meaningfully changes UI state produces at least one of these. Timestamps
/// can collide under async pressure, so `seq` is the durable ordering key.
struct TimelineEvent: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    let sessionId: UUID
    /// Groups events belonging to the same user→assistant turn. Derived from
    /// the message envelope the CLI emits; falls back to the turn counter.
    let turnId: UUID
    /// anthropic msg_XX id, when known
    let messageId: String?
    /// `content[i]` index within a message, or anthropic tool_use id
    let blockId: String?
    /// Monotonic per-session sequence number. Use this for ordering, not timestamp.
    let seq: Int
    let timestamp: Date
    let kind: TimelineEventKind

    /// Freeform text payload. For text_delta this is the delta; for
    /// blockInserted it can be the block "type" (text/thinking/tool_use);
    /// for errors the message; etc.
    var text: String?
    var toolName: String?
    var toolUseId: String?
    /// e.g. "thinking", "generating", "tool_selecting", "idle"
    var statusLabel: String?
    /// Arbitrary JSON blob for kind-specific payload (usage, stop_reason, etc.)
    var metadata: String?
}

// MARK: - Store (SQLite, append-only)

@MainActor
@Observable final class TimelineStore {
    static let shared = TimelineStore()

    private var db: OpaquePointer?
    private var dbPath: String {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("timeline.sqlite").path
    }

    /// Per-session monotonic sequence counters. Keeping these in memory +
    /// rehydrating from MAX(seq) on startup is simpler than serializing.
    private var seqBySession: [UUID: Int] = [:]

    init() {
        open()
        createSchema()
    }

    private func open() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[TimelineStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
    }

    private func createSchema() {
        let sql = """
        CREATE TABLE IF NOT EXISTS timeline_events (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            turn_id TEXT NOT NULL,
            message_id TEXT,
            block_id TEXT,
            seq INTEGER NOT NULL,
            timestamp REAL NOT NULL,
            kind TEXT NOT NULL,
            text TEXT,
            tool_name TEXT,
            tool_use_id TEXT,
            status_label TEXT,
            metadata TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_tl_session_seq ON timeline_events(session_id, seq);
        CREATE INDEX IF NOT EXISTS idx_tl_turn ON timeline_events(turn_id, seq);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    // MARK: - Append

    /// Allocates a new seq for the session and writes the event. Returns the
    /// assigned seq so the caller can reference it in follow-ups.
    @discardableResult
    func append(
        sessionId: UUID,
        turnId: UUID,
        kind: TimelineEventKind,
        messageId: String? = nil,
        blockId: String? = nil,
        text: String? = nil,
        toolName: String? = nil,
        toolUseId: String? = nil,
        statusLabel: String? = nil,
        metadata: String? = nil
    ) -> Int {
        let seq = nextSeq(for: sessionId)
        let event = TimelineEvent(
            sessionId: sessionId, turnId: turnId,
            messageId: messageId, blockId: blockId,
            seq: seq, timestamp: Date(), kind: kind,
            text: text, toolName: toolName, toolUseId: toolUseId,
            statusLabel: statusLabel, metadata: metadata
        )
        insert(event)
        return seq
    }

    private func nextSeq(for sessionId: UUID) -> Int {
        if let cached = seqBySession[sessionId] {
            let next = cached + 1
            seqBySession[sessionId] = next
            return next
        }
        // First time we see this session in this process — hydrate MAX(seq)
        var stmt: OpaquePointer?
        let sql = "SELECT COALESCE(MAX(seq), 0) FROM timeline_events WHERE session_id=?;"
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT_TL)
        var maxSeq = 0
        if sqlite3_step(stmt) == SQLITE_ROW { maxSeq = Int(sqlite3_column_int(stmt, 0)) }
        sqlite3_finalize(stmt)
        let next = maxSeq + 1
        seqBySession[sessionId] = next
        return next
    }

    private func insert(_ e: TimelineEvent) {
        let sql = """
        INSERT INTO timeline_events
          (id, session_id, turn_id, message_id, block_id, seq, timestamp, kind,
           text, tool_name, tool_use_id, status_label, metadata)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, e.id.uuidString, -1, SQLITE_TRANSIENT_TL)
        sqlite3_bind_text(stmt, 2, e.sessionId.uuidString, -1, SQLITE_TRANSIENT_TL)
        sqlite3_bind_text(stmt, 3, e.turnId.uuidString, -1, SQLITE_TRANSIENT_TL)
        if let s = e.messageId  { sqlite3_bind_text(stmt, 4, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 4) }
        if let s = e.blockId    { sqlite3_bind_text(stmt, 5, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 5) }
        sqlite3_bind_int(stmt, 6, Int32(e.seq))
        sqlite3_bind_double(stmt, 7, e.timestamp.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 8, e.kind.rawValue, -1, SQLITE_TRANSIENT_TL)
        if let s = e.text        { sqlite3_bind_text(stmt, 9, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 9) }
        if let s = e.toolName    { sqlite3_bind_text(stmt, 10, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 10) }
        if let s = e.toolUseId   { sqlite3_bind_text(stmt, 11, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 11) }
        if let s = e.statusLabel { sqlite3_bind_text(stmt, 12, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 12) }
        if let s = e.metadata    { sqlite3_bind_text(stmt, 13, s, -1, SQLITE_TRANSIENT_TL) } else { sqlite3_bind_null(stmt, 13) }
        sqlite3_step(stmt)
    }

    // MARK: - Query

    func events(for sessionId: UUID) -> [TimelineEvent] {
        let sql = """
        SELECT id, turn_id, message_id, block_id, seq, timestamp, kind,
               text, tool_name, tool_use_id, status_label, metadata
        FROM timeline_events
        WHERE session_id = ?
        ORDER BY seq ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT_TL)
        var out: [TimelineEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idS = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                  let id = UUID(uuidString: idS),
                  let turnS = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
                  let turnId = UUID(uuidString: turnS) else { continue }
            let mid = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let bid = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let seq = Int(sqlite3_column_int(stmt, 4))
            let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
            let kindS = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
            guard let kind = TimelineEventKind(rawValue: kindS) else { continue }
            let text = sqlite3_column_text(stmt, 7).map { String(cString: $0) }
            let tool = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let tuid = sqlite3_column_text(stmt, 9).map { String(cString: $0) }
            let st = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
            let md = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
            out.append(.init(
                id: id, sessionId: sessionId, turnId: turnId,
                messageId: mid, blockId: bid, seq: seq, timestamp: ts,
                kind: kind, text: text, toolName: tool, toolUseId: tuid,
                statusLabel: st, metadata: md
            ))
        }
        return out
    }

    func eventCount(for sessionId: UUID) -> Int {
        let sql = "SELECT COUNT(*) FROM timeline_events WHERE session_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, SQLITE_TRANSIENT_TL)
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    /// Global count for a header stat.
    var totalEventCount: Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM timeline_events;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }
}

/// Local transient binding helper — the SessionStore file already defines
/// its own SQLITE_TRANSIENT, so we alias here to avoid a duplicate symbol.
private let SQLITE_TRANSIENT_TL = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
