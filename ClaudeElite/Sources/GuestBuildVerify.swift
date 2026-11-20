import Foundation

// MARK: - Ground-truth build verification for guest coding turns
//
// The compiler is the oracle. When a guest agent claims it's done, we don't take
// its word — if the turn produced a Swift package, we compile it and, on failure,
// hand the real error back so the model must keep iterating. This generalises
// past any single mistake (multi-line strings, missing headers, markdown fences,
// bad types): whatever the compiler rejects, the model has to fix.
//
// It self-scopes: if the turn created no Package.swift, there's nothing to verify
// and it returns nil, so ordinary (non-coding) guest chats are untouched.

enum GuestBuildVerify {

    /// Verify a Swift package created/modified during this turn. Returns a
    /// compiler-error string to inject on failure, or nil when there's nothing
    /// to check (no fresh package) or it builds clean.
    ///
    /// - workingDir: the tool root the agent has been writing into.
    /// - since: turn start; only packages touched after this are considered, so
    ///   we verify what *this* turn built rather than stale neighbours.
    static func swiftPackage(workingDir: String, since: Date) async -> String? {
        guard let dir = newestPackageDir(under: workingDir, since: since) else {
            return nil   // no package produced this turn → nothing to verify
        }
        let (code, out) = await sh("swift build", dir: dir, timeout: 180)
        if code == 0 { return nil }

        // Surface just the compiler diagnostics — the tail with `error:` lines is
        // what the model needs, not the whole build log.
        let errors = out
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.contains("error:") || $0.contains("warning:") || $0.contains(".swift:") }
            .suffix(12)
            .joined(separator: "\n")
        let shown = errors.isEmpty ? String(out.suffix(600)) : errors
        let leaf = (dir as NSString).lastPathComponent
        return "`swift build` in \(leaf) failed:\n\n\(shown)"
    }

    /// Most-recently-modified directory containing a Package.swift touched after
    /// `since`, searched a few levels deep from the working dir.
    private static func newestPackageDir(under root: String, since: Date) -> String? {
        let fm = FileManager.default
        var best: (path: String, when: Date)?
        // Shallow BFS — bake-off apps live at working/swift/bakeoff/<model>/.
        var frontier = [root]
        var depth = 0
        while !frontier.isEmpty, depth < 6 {
            var next: [String] = []
            for d in frontier {
                let pkg = (d as NSString).appendingPathComponent("Package.swift")
                if let attrs = try? fm.attributesOfItem(atPath: pkg),
                   let m = attrs[.modificationDate] as? Date, m >= since {
                    if best == nil || m > best!.when { best = (d, m) }
                }
                if let kids = try? fm.contentsOfDirectory(atPath: d) {
                    for k in kids where k != ".build" && !k.hasPrefix(".") {
                        let sub = (d as NSString).appendingPathComponent(k)
                        var isDir: ObjCBool = false
                        if fm.fileExists(atPath: sub, isDirectory: &isDir), isDir.boolValue {
                            next.append(sub)
                        }
                    }
                }
            }
            frontier = next
            depth += 1
        }
        return best?.path
    }

    /// Run a shell command in `dir`, capturing combined output, with a wall
    /// timeout so a hung build can't wedge the turn.
    private static func sh(_ cmd: String, dir: String, timeout: TimeInterval) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", cmd]
            p.currentDirectoryURL = URL(fileURLWithPath: dir)
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            let outFile = pipe.fileHandleForReading
            do { try p.run() } catch {
                cont.resume(returning: (-1, "failed to launch build: \(error.localizedDescription)"))
                return
            }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = outFile.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            cont.resume(returning: (p.terminationStatus,
                                    String(data: data, encoding: .utf8) ?? ""))
        }
    }
}
