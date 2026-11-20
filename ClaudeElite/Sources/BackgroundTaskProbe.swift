import Foundation
import Darwin

// MARK: - Process introspection for background tasks
//
// The background-task ledger is only as honest as its evidence. Everything in
// here answers questions about the *real* OS state — who is a child of whom,
// what command is a pid actually running, how much CPU has it burned, and how
// do we stop it without collateral damage — so the warden never has to guess.

enum BGProbe {

    struct ProcInfo {
        let pid: pid_t
        let ppid: pid_t
        let started: timeval
    }

    /// Every live process with its parent and kernel start time. One sysctl
    /// rather than N, so a reconcile tick over dozens of tasks is a single
    /// syscall's worth of work.
    static func snapshot() -> [ProcInfo] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // Pad: processes can appear between the sizing call and the fetch.
        let capacity = size / MemoryLayout<kinfo_proc>.stride + 32
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        var got = capacity * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &buf, &got, nil, 0) == 0 else { return [] }
        let n = got / MemoryLayout<kinfo_proc>.stride
        return (0..<n).map { i in
            ProcInfo(pid: buf[i].kp_proc.p_pid,
                     ppid: buf[i].kp_eproc.e_ppid,
                     started: timeval(tv_sec: buf[i].kp_proc.p_starttime.tv_sec,
                                      tv_usec: buf[i].kp_proc.p_starttime.tv_usec))
        }
    }

    /// Direct children of `pid`, newest first.
    static func children(of pid: pid_t, in snap: [ProcInfo]) -> [ProcInfo] {
        snap.filter { $0.ppid == pid }
            .sorted { ($0.started.tv_sec, $0.started.tv_usec) > ($1.started.tv_sec, $1.started.tv_usec) }
    }

    /// The whole subtree under `pid`, deepest first — the order you want when
    /// signalling, so a shell can't respawn a helper you already killed.
    static func descendants(of pid: pid_t, in snap: [ProcInfo]) -> [pid_t] {
        var byParent: [pid_t: [pid_t]] = [:]
        for p in snap { byParent[p.ppid, default: []].append(p.pid) }
        var out: [pid_t] = []
        func walk(_ p: pid_t, _ depth: Int) {
            guard depth < 32 else { return }   // cycle guard; the tree is never this deep
            for c in byParent[p] ?? [] {
                walk(c, depth + 1)
                out.append(c)
            }
        }
        walk(pid, 0)
        return out
    }

    /// Full argv of a process, space-joined. Empty string when the kernel won't
    /// tell us (another user's process, or it died mid-read).
    static func commandLine(_ pid: pid_t) -> String {
        var argmax: Int32 = 0
        var asize = MemoryLayout<Int32>.stride
        var amib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&amib, 2, &argmax, &asize, nil, 0) == 0, argmax > 0 else { return "" }

        var buf = [CChar](repeating: 0, count: Int(argmax))
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = Int(argmax)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.stride else { return "" }

        // Layout: <int argc><exec_path\0><\0 padding><argv[0]\0><argv[1]\0>…
        var argc: Int32 = 0
        memcpy(&argc, buf, MemoryLayout<Int32>.stride)
        guard argc > 0 else { return "" }

        var i = MemoryLayout<Int32>.stride
        while i < size && buf[i] != 0 { i += 1 }        // skip exec path
        while i < size && buf[i] == 0 { i += 1 }        // skip its padding

        var args: [String] = []
        var cur: [CChar] = []
        while i < size && args.count < Int(argc) {
            if buf[i] == 0 {
                cur.append(0)
                args.append(String(cString: cur))
                cur.removeAll(keepingCapacity: true)
            } else {
                cur.append(buf[i])
            }
            i += 1
        }
        return args.joined(separator: " ")
    }

    static func startToken(_ pid: pid_t) -> String? {
        SessionBridge.processStartTime(pid).map { "\($0.tv_sec).\($0.tv_usec)" }
    }

    /// Alive AND the same process we recorded — kernel start time defeats pid
    /// reuse, the same defence SessionBridge uses for the claude subprocess.
    static func alive(pid: pid_t, startToken: String?) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        guard let token = startToken else { return true }   // no token recorded: liveness only
        guard let live = SessionBridge.processStartTime(pid) else { return false }
        return "\(live.tv_sec).\(live.tv_usec)" == token
    }

    /// CPU seconds burned and current resident size. Powers the telemetry
    /// readout in the task detail view.
    static func usage(_ pid: pid_t) -> (cpu: Double, rss: UInt64)? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { p -> Int32 in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rp in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rp)
            }
        }
        guard rc == 0 else { return nil }
        return (Double(info.ri_user_time + info.ri_system_time) / 1_000_000_000.0,
                info.ri_resident_size)
    }

    /// Stop a task's whole process tree without collateral damage.
    ///
    /// Deliberately NOT `kill(-pgid)`: a `run_in_background` shell usually
    /// shares its process group with the `claude` CLI that spawned it, so
    /// signalling the group would take down the session — and, transitively,
    /// ClaudeElite's own child. Instead we enumerate the subtree and signal
    /// each pid individually, deepest first, then escalate survivors to
    /// SIGKILL after a grace period.
    static func terminateTree(pid: pid_t, startToken: String?,
                              grace: TimeInterval = 5,
                              completion: @escaping (Bool) -> Void) {
        guard alive(pid: pid, startToken: startToken) else { completion(false); return }
        let snap = snapshot()
        let targets = descendants(of: pid, in: snap) + [pid]
        for t in targets { _ = kill(t, SIGTERM) }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
            let after = snapshot()
            let stillAlive = Set(after.map(\.pid))
            for t in targets where stillAlive.contains(t) { _ = kill(t, SIGKILL) }
            DispatchQueue.main.async { completion(true) }
        }
    }
}
