import Foundation
import AppKit

extension Notification.Name {
    /// A voice command finished running. userInfo: message:String, ok:Bool,
    /// matched:Bool, command:String. Drives the on-screen command toast.
    static let voiceCommandExecuted = Notification.Name("ClaudeElite.voiceCommandExecuted")
}

/// Outcome of a spoken command, reported back to the caller (the iPhone over
/// HTTP, or the Mac's own command mic) so the user gets a clear confirmation.
struct VoiceCommandResult {
    let ok: Bool
    /// Whether the phrase matched a known command at all (vs. unrecognized).
    let matched: Bool
    let command: String
    let message: String
}

/// Central dispatcher for spoken COMMANDS — distinct from dictation, which types
/// words into the composer. A command is a whole phrase ("attach the most recent
/// screenshot") that performs an action. Both the iPhone command button (via
/// `/v1/voice/command`) and the Mac's own command mic funnel through `run` so
/// there is a single place that owns the vocabulary and the actions.
@MainActor
final class VoiceCommandHandler {
    static let shared = VoiceCommandHandler()

    @discardableResult
    func run(_ rawText: String) -> VoiceCommandResult {
        let norm = normalize(rawText)
        let result: VoiceCommandResult
        if norm.isEmpty {
            result = VoiceCommandResult(ok: false, matched: false, command: "empty",
                                        message: "I didn't catch a command.")
        } else if matchesAttachScreenshot(norm) {
            result = attachRecentScreenshot()
        } else if matchesOpenRecentReply(norm) {
            result = openThreadWithMostRecentReply()
        } else {
            result = VoiceCommandResult(ok: false, matched: false, command: "unknown",
                                        message: "Didn't recognize a command in “\(rawText)”.")
        }
        if let sid = RemoteComposerBridge.shared.activeSessionId {
            DictationStore.shared.record(phase: "command", text: rawText,
                                         sessionId: sid, source: "voice-command")
        }
        NotificationCenter.default.post(
            name: .voiceCommandExecuted, object: nil,
            userInfo: ["message": result.message, "ok": result.ok,
                       "matched": result.matched, "command": result.command]
        )
        return result
    }

    // MARK: - Matching

    /// Lowercased, punctuation-stripped, whitespace-collapsed — so "Attach the
    /// most-recent screenshot!" and "attach the most recent screenshot" match.
    private func normalize(_ s: String) -> String {
        let lowered = s.lowercased()
        let cleaned = String(lowered.map { ch -> Character in
            (ch.isLetter || ch.isNumber || ch == " ") ? ch : " "
        })
        return cleaned.split(whereSeparator: { $0 == " " }).joined(separator: " ")
    }

    private func matchesAttachScreenshot(_ n: String) -> Bool {
        let hasShot = n.contains("screenshot") || n.contains("screen shot")
        let recentish = n.contains("attach") || n.contains("recent")
            || n.contains("latest") || n.contains("last")
        return hasShot && recentish
    }

    private func matchesOpenRecentReply(_ n: String) -> Bool {
        let threadReply = n.contains("thread") && n.contains("reply")
        let openRecentReply = n.contains("open") && n.contains("most recent reply")
        let latestReply = n.contains("latest reply") || n.contains("recent reply")
        return threadReply || openRecentReply || latestReply
    }

    // MARK: - Commands

    /// "Attach the most recent screenshot" — grab the newest screenshot from the
    /// Desktop and append it to the focused thread's composer draft, exactly as a
    /// drag-drop would. Requires a focused thread to attach into.
    private func attachRecentScreenshot() -> VoiceCommandResult {
        guard let sid = RemoteComposerBridge.shared.activeSessionId else {
            return VoiceCommandResult(ok: false, matched: true, command: "attach-screenshot",
                message: "No thread is focused — open a thread first, then attach a screenshot.")
        }
        guard let shot = mostRecentScreenshot() else {
            return VoiceCommandResult(ok: false, matched: true, command: "attach-screenshot",
                message: "No screenshots found on your Desktop.")
        }
        let staged = ComposerImageDrop.stage(url: shot)
        ComposerStore.shared.mutate(sid) { $0.imagePaths.append(staged) }
        // Make sure the target thread is on-screen so the attachment is visible
        // landing in the draft.
        NotificationCenter.default.post(name: .selectSession, object: nil,
                                        userInfo: ["sessionId": sid])
        return VoiceCommandResult(ok: true, matched: true, command: "attach-screenshot",
            message: "📎 Attached \(shot.lastPathComponent) to the draft.")
    }

    /// Newest screenshot on the Desktop. Prefers files named like a macOS
    /// screen capture ("Screenshot …", "Screen Shot …"); if none are named that
    /// way, falls back to the newest image file on the Desktop.
    private func mostRecentScreenshot() -> URL? {
        let desktop = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: desktop, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]) else { return nil }
        let images = items.filter { ComposerImageDrop.isImagePath($0.path) }
        func mtime(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
        }
        let shots = images.filter { u in
            let n = u.lastPathComponent.lowercased()
            return n.hasPrefix("screenshot") || n.hasPrefix("screen shot")
        }
        let pool = shots.isEmpty ? images : shots
        return pool.max { mtime($0) < mtime($1) }
    }

    /// "Open thread with most recent reply" — find the session whose newest agent
    /// reply is the most recent of all, bring it on-screen, and make it the
    /// dictation/command target.
    private func openThreadWithMostRecentReply() -> VoiceCommandResult {
        let best = SessionStore.shared.sessions
            .compactMap { row -> (SessionStore.SessionRow, Date)? in
                guard let last = row.lastReplyAt else { return nil }
                return (row, last)
            }
            .max { $0.1 < $1.1 }?.0
        guard let best else {
            return VoiceCommandResult(ok: false, matched: true, command: "open-recent-reply",
                message: "No threads have any agent replies yet.")
        }
        NotificationCenter.default.post(name: .selectSession, object: nil,
                                        userInfo: ["sessionId": best.id])
        RemoteComposerBridge.shared.setActive(best.id)
        let title = best.title.isEmpty ? "Untitled" : best.title
        return VoiceCommandResult(ok: true, matched: true, command: "open-recent-reply",
            message: "💬 Opened “\(title)” — most recent reply.")
    }
}
