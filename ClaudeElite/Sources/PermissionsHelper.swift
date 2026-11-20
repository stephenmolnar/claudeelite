import Foundation
import AppKit

/// Full Disk Access (FDA) is the only way to stop macOS from prompting for
/// every TCC-protected location (Documents, Desktop, Downloads, Photos,
/// Apple Music, removable volumes, etc.) for a non-sandboxed app that reads
/// arbitrary user files. This helper detects FDA and walks the user to the
/// settings pane.
enum PermissionsHelper {
    /// Probes several FDA-gated locations. Any successful open means FDA is
    /// granted; only a permission error (EPERM/EACCES) counts as "missing".
    /// A missing file proves nothing — the per-user TCC.db this used to probe
    /// doesn't exist on macOS 27, so the old check returned false forever and
    /// nagged users who had already granted access.
    static var hasFullDiskAccess: Bool {
        let home = NSHomeDirectory()
        let probes = [
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "\(home)/Library/Safari/Bookmarks.plist",
            "\(home)/Library/Messages/chat.db",
            "\(home)/Library/Safari",
            "\(home)/Library/Mail",
        ]
        var denied = false
        for path in probes {
            let fd = open(path, O_RDONLY)
            if fd >= 0 { close(fd); return true }
            if errno == EPERM || errno == EACCES { denied = true }
        }
        return !denied
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    static func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Re-prompted on every launch while FDA is missing. The grant itself is
    /// what silences this — there is no "remind me later" state, because the
    /// whole bug was the user dismissing it once and then drowning in TCC
    /// prompts forever after.
    static func promptIfNeeded() {
        if hasFullDiskAccess { return }
        DispatchQueue.main.async { presentFDAAlert(force: false) }
    }

    static func presentFDAAlert(force: Bool) {
        let alert = NSAlert()
        alert.messageText = "Grant Claude Elite Full Disk Access"
        alert.informativeText = """
        macOS will keep prompting for Documents, Desktop, Downloads, Photos, \
        Apple Music, and removable volumes every time the app touches one of \
        those locations.

        Granting Full Disk Access once eliminates every one of these prompts.

        Click "Open Settings", then drag Claude Elite from the Finder window \
        that appears into the Full Disk Access list and toggle it on. You may \
        be asked to quit and relaunch the app afterward.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: force ? "Cancel" : "Later")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            revealAppInFinder()
            openFullDiskAccessSettings()
        }
    }
}
