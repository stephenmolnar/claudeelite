import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

// --- Single-instance + parent-death guards --------------------------------
// Historically every host-app launch spawned a fresh helper, and because the
// helper never watched its parent it was orphaned (reparented to launchd) the
// moment ClaudeElite quit — or crashed, which it did a lot. Instances piled up
// (30+ observed). Two guards stop that:
//   (1) exit the instant the launching host process goes away;
//   (2) refuse to run if another live helper already holds the lock.

// (1) Parent-death watch via kqueue NOTE_EXIT on the launching pid. Event
//     driven (no polling), and robust to reparenting because we hold the pid.
let parentPID = getppid()
if parentPID > 1 {
    let kq = kqueue()
    if kq >= 0 {
        var ev = kevent(
            ident: UInt(parentPID),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        kevent(kq, &ev, 1, nil, 0, nil)
        Thread.detachNewThread {
            var out = kevent()
            while true {
                let n = kevent(kq, nil, 0, &out, 1, nil)
                if n != 0 { exit(0) }   // parent exited (or error) → we're done
            }
        }
    }
}

// (2) Exclusive lock. flock is released automatically on exit — even a crash —
//     so a stale lock can never wedge the next launch.
let lockDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/ClaudeElite", isDirectory: true)
try? FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
let lockFD = open(lockDir.appendingPathComponent("tccrecorder.lock").path, O_CREAT | O_RDWR, 0o644)
if lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    FileHandle.standardError.write(Data("[tcc-notification-screenshot] another instance already running — exiting\n".utf8))
    exit(0)
}
// lockFD is intentionally kept open for the process lifetime to hold the lock.

// Standalone helper that auto-captures every TCC permission popup the
// system shows. Event-driven via AXObserver — zero polling.
//
// What it watches: any process that draws TCC permission dialogs
// (UserNotificationCenter on macOS 14+; tccd / SecurityAgent on older
// systems). When a new window appears, we capture just that window's
// region with CGWindowListCreateImage and write a PNG named with the
// dialog's title and a timestamp.
//
// Permissions required (one-time, persistent across rebuilds because
// the helper is signed with the same `ClaudeElite Dev` identity as the
// host app):
//   • Accessibility   — System Settings → Privacy & Security → Accessibility
//   • Screen Recording — System Settings → Privacy & Security → Screen Recording

let outDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Pictures/tcc-popups", isDirectory: true)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// Process names whose windows we treat as TCC popup candidates.
let candidateProcessNames: Set<String> = [
    "UserNotificationCenter",
    "tccd",
    "SecurityAgent",
    "CoreServicesUIAgent"
]

// Keep observers alive for the lifetime of the helper.
var observersByPid: [pid_t: AXObserver] = [:]

func capture(window: AXUIElement, ownerName: String) {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef)
    AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef)

    var origin = CGPoint.zero
    var size = CGSize.zero
    if let posRef { AXValueGetValue(posRef as! AXValue, .cgPoint, &origin) }
    if let sizeRef { AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) }
    guard size.width > 0, size.height > 0 else { return }
    let bounds = CGRect(origin: origin, size: size)

    var titleRef: CFTypeRef?
    AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
    let rawTitle = (titleRef as? String) ?? ownerName

    guard let cg = CGWindowListCreateImage(
        bounds,
        .optionOnScreenOnly,
        kCGNullWindowID,
        [.bestResolution, .boundsIgnoreFraming]
    ) else {
        FileHandle.standardError.write(Data("[tcc-notification-screenshot] CGWindowListCreateImage failed — Screen Recording permission likely missing\n".utf8))
        return
    }

    let stamp = Self_ISO8601()
    let safe = sanitize(rawTitle)
    let filename = "tcc-\(ownerName)-\(safe)-\(stamp).png"
    let url = outDir.appendingPathComponent(filename)

    let rep = NSBitmapImageRep(cgImage: cg)
    rep.size = bounds.size
    if let data = rep.representation(using: .png, properties: [:]) {
        do {
            try data.write(to: url)
            print("[tcc-notification-screenshot] captured \(filename)")
        } catch {
            FileHandle.standardError.write(Data("[tcc-notification-screenshot] write failed: \(error)\n".utf8))
        }
    }
}

func sanitize(_ s: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
    let pieces = s.unicodeScalars.split { !allowed.contains($0) }
    return pieces.map(String.init).joined(separator: "_").prefix(60).description
}

func Self_ISO8601() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone.current
    return f.string(from: Date())
}

let observerCallback: AXObserverCallback = { _, element, _, refcon in
    let owner: String
    if let refcon {
        owner = Unmanaged<NSString>.fromOpaque(refcon).takeUnretainedValue() as String
    } else {
        owner = "unknown"
    }
    // Slight delay so the window finishes laying out before we capture.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        capture(window: element, ownerName: owner)
    }
}

func attach(pid: pid_t, name: String) {
    if observersByPid[pid] != nil { return }
    var observer: AXObserver?
    let result = AXObserverCreate(pid, observerCallback, &observer)
    guard result == .success, let observer = observer else {
        FileHandle.standardError.write(Data("[tcc-notification-screenshot] AXObserverCreate failed for \(name) (\(pid)): \(result.rawValue)\n".utf8))
        return
    }
    let app = AXUIElementCreateApplication(pid)
    let nameRetained = Unmanaged.passRetained(name as NSString).toOpaque()
    let r1 = AXObserverAddNotification(observer, app, kAXWindowCreatedNotification as CFString, nameRetained)
    let r2 = AXObserverAddNotification(observer, app, kAXMainWindowChangedNotification as CFString, nameRetained)
    if r1 != .success && r2 != .success {
        FileHandle.standardError.write(Data("[tcc-notification-screenshot] AXObserverAddNotification failed for \(name): \(r1.rawValue)/\(r2.rawValue)\n".utf8))
        return
    }
    CFRunLoopAddSource(
        CFRunLoopGetMain(),
        AXObserverGetRunLoopSource(observer),
        .defaultMode
    )
    observersByPid[pid] = observer
    print("[tcc-notification-screenshot] watching \(name) (pid=\(pid))")
}

func enumerateAndAttach() {
    // NSWorkspace.runningApplications misses non-bundle daemons like tccd.
    // Fall back to scanning all on-screen windows for the candidate owner names.
    if let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
        var seen: Set<pid_t> = []
        for w in info {
            guard let owner = w[kCGWindowOwnerName as String] as? String,
                  candidateProcessNames.contains(owner),
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if seen.contains(pid) { continue }
            seen.insert(pid)
            attach(pid: pid, name: owner)
        }
    }
    // Also catch via NSWorkspace for full GUI apps.
    for app in NSWorkspace.shared.runningApplications {
        guard let name = app.localizedName, candidateProcessNames.contains(name) else { continue }
        attach(pid: app.processIdentifier, name: name)
    }
}

// One-time prompt: surface the Accessibility request immediately so the
// user can grant it without having to wait for a real TCC popup to fire.
let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
let trusted = AXIsProcessTrustedWithOptions(opts)
if !trusted {
    FileHandle.standardError.write(Data("[tcc-notification-screenshot] Accessibility permission not yet granted — System Settings prompt should be open. Helper will start watching once granted.\n".utf8))
}

enumerateAndAttach()

// Re-scan when any process launches/terminates so we catch tccd /
// UserNotificationCenter even if they spawn after the helper starts.
NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didLaunchApplicationNotification,
    object: nil, queue: .main
) { _ in enumerateAndAttach() }

// Periodic safety net (every 30s) — covers daemons NSWorkspace doesn't
// notify about. Not polling for popups; just refreshing pid list.
Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
    enumerateAndAttach()
}

print("[tcc-notification-screenshot] running, output dir: \(outDir.path)")
RunLoop.main.run()
