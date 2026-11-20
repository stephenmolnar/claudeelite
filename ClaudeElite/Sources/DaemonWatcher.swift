import Foundation
import SwiftUI

/// Optional, opt-in LaunchAgent that watches for new Claude model releases even
/// while Claude Elite isn't running. It polls the public model docs on a 30-min
/// schedule and posts a macOS notification the moment a new model id appears —
/// so a launch never slips by unnoticed. Keeps its own seen-state file so it
/// seeds silently on first install (no alert storm for already-shipped models).
@MainActor
@Observable final class DaemonWatcher {
    static let shared = DaemonWatcher()

    let label = "com.claudeelite.modelwatcher"

    private var supportDir: URL {
        DemoMode.supportRoot
    }
    private var scriptURL: URL { supportDir.appendingPathComponent("model-watcher.py") }
    private var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    func install() {
        do {
            try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Self.pythonScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
            try plist().write(to: plistURL, atomically: true, encoding: .utf8)
            let domain = "gui/\(getuid())"
            run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])           // clear any stale copy
            run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
            run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(label)"])    // run once right now
        } catch {
            NSLog("DaemonWatcher install failed: \(error)")
        }
    }

    func uninstall() {
        run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
    }

    private func run(_ launch: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        p.standardOutput = nil
        p.standardError = nil
        try? p.run()
        p.waitUntilExit()
    }

    private func plist() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>/usr/bin/python3</string>
                <string>\(scriptURL.path)</string>
            </array>
            <key>RunAtLoad</key><true/>
            <key>StartInterval</key><integer>1800</integer>
            <key>ProcessType</key><string>Background</string>
        </dict>
        </plist>
        """
    }

    private static let pythonScript = #"""
    #!/usr/bin/env python3
    # Claude Elite — background model-release watcher.
    # Polls the public model docs and notifies on any newly released model id.
    import json, os, re, subprocess, urllib.request

    SUPPORT = os.path.expanduser("~/Library/Application Support/ClaudeElite")
    STATE = os.path.join(SUPPORT, "daemon_models.json")
    SOURCES = [
        "https://docs.claude.com/en/docs/about-claude/models/overview.md",
        "https://docs.claude.com/en/release-notes/api.md",
    ]
    PAT = re.compile(r"claude-(?:opus|sonnet|haiku|fable|mythos)-(?:\d|\d-\d+)(?:-\d{8})?")

    def fetch(u):
        try:
            req = urllib.request.Request(u, headers={"User-Agent": "ClaudeElite-watcher"})
            return urllib.request.urlopen(req, timeout=20).read().decode("utf-8", "ignore")
        except Exception:
            return ""

    ids = set()
    for u in SOURCES:
        ids |= set(PAT.findall(fetch(u)))

    if not ids:
        raise SystemExit(0)  # network blip — try again next interval

    os.makedirs(SUPPORT, exist_ok=True)
    seen, seeded = set(), False
    if os.path.exists(STATE):
        try:
            d = json.load(open(STATE))
            seen = set(d.get("seen", []))
            seeded = bool(d.get("seeded", False))
        except Exception:
            pass

    if not seeded:
        json.dump({"seen": sorted(ids), "seeded": True}, open(STATE, "w"))
        raise SystemExit(0)

    new = sorted(ids - seen)
    for mid in new:
        msg = f"{mid} is now live. Open Claude Elite to test it."
        subprocess.run([
            "osascript", "-e",
            f'display notification "{msg}" with title "🚀 New Claude model released" sound name "Glass"'
        ])
    if new:
        seen |= set(new)
        json.dump({"seen": sorted(seen), "seeded": True}, open(STATE, "w"))
    """#
}
