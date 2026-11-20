import Foundation
import SwiftUI
import AppKit

/// Dispatches slash-command behaviors by posting notifications that the
/// dashboard listens for. All picker surfaces (empty-state launcher, composer
/// dropdown, palette) call `run(_:fullInput:session:)` and get a single,
/// consistent outcome back.
@MainActor
enum SlashRunner {

    /// - `.consumed`: command was fully handled in-app, caller should clear composer
    /// - `.passthrough(text)`: caller should send `text` to the Claude CLI as a user turn
    /// - `.insert(text)`: caller should pre-fill the composer with `text` and wait
    enum Outcome { case consumed, passthrough(String), insert(String) }

    static func run(_ cmd: SlashCommand, fullInput: String, session: ClaudeSession?) -> Outcome {
        switch cmd.behavior {
        case .openURL(let url):
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            logLocal(cmd, session: session, note: "opened \(url)")
            if cmd.name == "/stickers" { StickerStore.shared.unlock("stickers_ordered") }
            return .consumed

        case .navigate(let target):
            NotificationCenter.default.post(
                name: .navigateTo, object: nil,
                userInfo: ["pane": target.rawValue])
            logLocal(cmd, session: session, note: "opened \(target.rawValue) pane")
            return .consumed

        case .action(let a):
            return runAction(a, cmd: cmd, session: session)

        case .passthrough:
            return .passthrough(fullInput)

        case .insert(let prefill):
            return .insert(prefill)
        }
    }

    // MARK: - Actions

    private static func runAction(_ action: SlashCommand.AppAction,
                                  cmd: SlashCommand,
                                  session: ClaudeSession?) -> Outcome {
        switch action {
        case .newSession, .clearCurrentSession:
            NotificationCenter.default.post(name: .claudeAppAction, object: nil,
                                            userInfo: ["action": "newSession"])
            return .consumed

        case .copyLastAssistant:
            if let s = session, let last = s.events.reversed().first(where: { $0.kind == .assistantText }) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(last.text, forType: .string)
                logLocal(cmd, session: s, note: "copied \(last.text.count) chars to clipboard")
            } else {
                logLocal(cmd, session: session, note: "no assistant response yet")
            }
            return .consumed

        case .cancelCurrentTurn:
            session?.cancel()
            return .consumed

        case .exitApp:
            NSApp.terminate(nil)
            return .consumed

        case .openSettingsFile:
            openAtOrCreate("~/.claude/settings.json", content: "{}")
            return .consumed

        case .openKeybindingsFile:
            openAtOrCreate("~/.claude/keybindings.json", content: "{}")
            return .consumed

        case .openHelpDocs:
            NSWorkspace.shared.open(URL(string: "https://code.claude.com/docs/en/overview")!)
            return .consumed

        case .toggleConfigPane:
            NotificationCenter.default.post(name: .claudeAppAction, object: nil,
                                            userInfo: ["action": "toggleConfig"])
            return .consumed

        case .toggleFullScreen:
            NSApp.keyWindow?.toggleFullScreen(nil)
            return .consumed

        case .popOutCurrent:
            if let s = session { ClaudeWindowManager.shared.openTerminal(for: s) }
            return .consumed

        case .showVersion:
            Task {
                let v = await ClaudeCLI.version()
                logLocal(cmd, session: session,
                         note: "Claude CLI \(v.isEmpty ? "unknown" : v) · ClaudeElite 1.0.0")
            }
            return .consumed

        case .showContextGrid:
            NotificationCenter.default.post(name: .navigateTo, object: nil,
                                            userInfo: ["pane": "usage"])
            return .consumed

        case .saveChatTranscript:
            Task { await exportTranscript(session: session) }
            return .consumed

        case .insertMascot:
            return .insert("(clawd) ")

        case .cliLogin:
            NotificationCenter.default.post(name: .claudeAppAction, object: nil,
                                            userInfo: ["action": "cliLogin"])
            return .consumed

        case .cliLogout:
            NotificationCenter.default.post(name: .claudeAppAction, object: nil,
                                            userInfo: ["action": "cliLogout"])
            return .consumed
        }
    }

    // MARK: - Helpers

    private static func openAtOrCreate(_ tilde: String, content: String) {
        let p = NSString(string: tilde).expandingTildeInPath
        if !FileManager.default.fileExists(atPath: p) {
            try? content.write(toFile: p, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    /// Record the command locally into the session so the user sees the outcome.
    static func logLocal(_ cmd: SlashCommand, session: ClaudeSession?, note: String) {
        guard let s = session else { return }
        let event = ChatEvent(
            sessionId: s.id, kind: .systemInit,
            text: "\(cmd.name) — \(note)"
        )
        SessionStore.shared.appendEvent(event)
        s.events.append(event)
    }

    private static func exportTranscript(session: ClaudeSession?) async {
        guard let s = session else { return }
        let base = "\(NSHomeDirectory())/Documents/ClaudeElite-Transcripts"
        try? FileManager.default.createDirectory(
            atPath: base, withIntermediateDirectories: true)
        let filename = "\(s.title.replacingOccurrences(of: "/", with: "-"))-\(Int(Date().timeIntervalSince1970)).txt"
        let path = "\(base)/\(filename)"
        var txt = "# \(s.title)\n"
        txt += "Session: \(s.id)\nStarted: \(Date())\n\n"
        for e in s.events {
            txt += "\n── [\(e.kind.rawValue)] \(e.timestamp) ──\n"
            txt += e.text
            if !e.text.hasSuffix("\n") { txt += "\n" }
        }
        try? txt.write(toFile: path, atomically: true, encoding: .utf8)
        logLocal(
            SlashCommand(name: "/export", description: "",
                         category: .session, behavior: .passthrough),
            session: s,
            note: "wrote \(txt.count) bytes to \(path)"
        )
        NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: base)
    }
}

extension Notification.Name {
    static let claudeAppAction = Notification.Name("claudeAppAction")
    static let navigateTo = Notification.Name("navigateTo")
}
