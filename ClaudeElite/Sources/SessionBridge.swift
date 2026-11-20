import Foundation
import Darwin

/// Per-session on-disk spawn artifacts. The claude subprocess writes its
/// stream-json stdout to a file rather than a pipe, so it survives the parent
/// (ClaudeElite) being killed mid-build. When ClaudeElite relaunches, it
/// tails from the last consumed byte offset and the chat re-animates with
/// everything that happened while it was gone.
enum SessionBridge {
    /// ~/Library/Application Support/ClaudeElite/sessions/<uuid>/
    static func dir(for id: UUID) -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite/sessions/\(id.uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.path
    }

    static func streamPath(for id: UUID) -> String { "\(dir(for: id))/stream.ndjson" }
    static func stderrPath(for id: UUID) -> String { "\(dir(for: id))/stderr.log" }
    static func turnInputPath(for id: UUID) -> String { "\(dir(for: id))/turn.input" }
    static func pidPath(for id: UUID) -> String { "\(dir(for: id))/claude.pid" }
    static func offsetPath(for id: UUID) -> String { "\(dir(for: id))/tail.offset" }

    /// Returns true only if the recorded pid is still alive AND is the same
    /// process we spawned. macOS recycles pids, so a stale `claude.pid` left by
    /// a crash can point at an unrelated live process — `kill(pid, 0)` alone
    /// then reports a long-dead session as "running", which on relaunch pins a
    /// stuck orange "streaming" dot on a thread whose turn ended weeks ago. We
    /// defend against reuse by matching the process start time captured when the
    /// pid was written. Legacy pid files without a start time predate this check
    /// and are treated as stale (a genuinely-live session would have been
    /// rewritten in the new format).
    static func isRunning(for id: UUID) -> Bool {
        guard let rec = readPidRecord(for: id), let started = rec.started else { return false }
        guard kill(rec.pid, 0) == 0 else { return false }
        guard let live = processStartTime(rec.pid) else { return false }
        return live.tv_sec == started.tv_sec && live.tv_usec == started.tv_usec
    }

    static func readPid(for id: UUID) -> pid_t? {
        readPidRecord(for: id)?.pid
    }

    /// The pid file holds `"<pid> <startSec>.<startUsec>"`. Older builds wrote
    /// just `"<pid>"`; `started` is nil for those.
    static func readPidRecord(for id: UUID) -> (pid: pid_t, started: timeval?)? {
        let p = pidPath(for: id)
        guard let s = try? String(contentsOfFile: p, encoding: .utf8) else { return nil }
        let tokens = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard let first = tokens.first, let pid = pid_t(first) else { return nil }
        var started: timeval? = nil
        if tokens.count > 1 {
            let parts = tokens[1].split(separator: ".")
            if parts.count == 2, let sec = Int(parts[0]), let usec = Int32(parts[1]) {
                started = timeval(tv_sec: sec, tv_usec: usec)
            }
        }
        return (pid, started)
    }

    /// Kernel-reported start time of a live process, used to distinguish the
    /// process we spawned from an unrelated one that later reused its pid.
    static func processStartTime(_ pid: pid_t) -> timeval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, 4, &info, &size, nil, 0)
        guard rc == 0, size > 0 else { return nil }
        let st = info.kp_proc.p_starttime
        // A dead/unknown pid can come back zeroed even with rc == 0.
        if st.tv_sec == 0 && st.tv_usec == 0 { return nil }
        return timeval(tv_sec: st.tv_sec, tv_usec: st.tv_usec)
    }

    static func writePid(_ pid: pid_t, for id: UUID) {
        let stamp = processStartTime(pid).map { " \($0.tv_sec).\($0.tv_usec)" } ?? ""
        try? "\(pid)\(stamp)".write(toFile: pidPath(for: id), atomically: true, encoding: .utf8)
    }

    static func clearPid(for id: UUID) {
        try? FileManager.default.removeItem(atPath: pidPath(for: id))
    }

    static func readOffset(for id: UUID) -> UInt64 {
        let p = offsetPath(for: id)
        guard let s = try? String(contentsOfFile: p, encoding: .utf8),
              let n = UInt64(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 0 }
        return n
    }

    static func writeOffset(_ n: UInt64, for id: UUID) {
        try? "\(n)".write(toFile: offsetPath(for: id), atomically: true, encoding: .utf8)
    }

    /// Wipe on-disk state (used when a session is deleted).
    static func nuke(for id: UUID) {
        try? FileManager.default.removeItem(atPath: dir(for: id))
    }
}

/// Periodically reads new bytes appended to a file and forwards them to a
/// callback. 75ms tick is plenty fast for interactive feel without burning cpu.
final class StreamTailReader {
    private let path: String
    private var offset: UInt64
    private let onChunk: (Data) -> Void
    private let onEOF: () -> Void
    private var timer: DispatchSourceTimer?
    private let checkAlive: () -> Bool
    private var handle: FileHandle?

    init(path: String,
         startOffset: UInt64,
         checkAlive: @escaping () -> Bool,
         onChunk: @escaping (Data) -> Void,
         onEOF: @escaping () -> Void) {
        self.path = path
        self.offset = startOffset
        self.checkAlive = checkAlive
        self.onChunk = onChunk
        self.onEOF = onEOF
    }

    func start() {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        handle = FileHandle(forReadingAtPath: path)
        try? handle?.seek(toOffset: offset)

        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now(), repeating: .milliseconds(75))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        try? handle?.close()
        handle = nil
    }

    /// Current read offset — use this to persist progress.
    var currentOffset: UInt64 { offset }

    private func tick() {
        guard let h = handle else { return }
        let data = h.availableData
        if !data.isEmpty {
            offset += UInt64(data.count)
            onChunk(data)
        } else {
            // No data right now. If the subprocess is gone AND we're at EOF,
            // we're done streaming.
            if !checkAlive() {
                // One last drain, in case the process wrote after our read.
                let tail = h.availableData
                if !tail.isEmpty {
                    offset += UInt64(tail.count)
                    onChunk(tail)
                } else {
                    stop()
                    onEOF()
                }
            }
        }
    }
}
