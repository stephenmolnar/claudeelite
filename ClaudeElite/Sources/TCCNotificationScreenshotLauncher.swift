import Foundation
import AppKit

/// Spawns the bundled TCCNotificationScreenshot helper at app launch and keeps
/// a single instance alive for the host app's lifetime. The helper sits at
/// `Contents/Helpers/TCCNotificationScreenshot` next to the main binary, signed
/// with the same identity, so its Accessibility + Screen Recording grants
/// persist across rebuilds.
///
/// It ONLY screenshots TCC/system notification dialogs (Screen Recording +
/// Accessibility). It does NOT touch the microphone or any audio API — despite
/// the old "recorder" name it never recorded audio.
enum TCCNotificationScreenshotLauncher {
    private static var process: Process?

    static func startIfBundled() {
        guard process == nil || !(process?.isRunning ?? false) else { return }

        let helperURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/TCCNotificationScreenshot")
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            NSLog("[TCCNotificationScreenshotLauncher] helper not bundled at %@", helperURL.path)
            return
        }

        let p = Process()
        p.executableURL = helperURL
        // Inherit env so the helper sees the user's HOME etc.
        p.environment = ProcessInfo.processInfo.environment

        // Pipe stdout/stderr to NSLog so the helper's status shows up in
        // Console.app under "ClaudeElite" — useful when permissions are
        // missing and the helper bails.
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            if let s = String(data: fh.availableData, encoding: .utf8), !s.isEmpty {
                NSLog("[TCCNotificationScreenshot] %@", s.trimmingCharacters(in: .newlines))
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            if let s = String(data: fh.availableData, encoding: .utf8), !s.isEmpty {
                NSLog("[TCCNotificationScreenshot.err] %@", s.trimmingCharacters(in: .newlines))
            }
        }

        p.terminationHandler = { proc in
            NSLog("[TCCNotificationScreenshotLauncher] helper exited code=%d", proc.terminationStatus)
        }

        do {
            try p.run()
            process = p
            NSLog("[TCCNotificationScreenshotLauncher] helper started pid=%d", p.processIdentifier)
        } catch {
            NSLog("[TCCNotificationScreenshotLauncher] failed to launch helper: %@", error.localizedDescription)
        }
    }
}
