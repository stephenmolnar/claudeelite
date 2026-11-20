import Foundation
import SwiftUI

/// Walks every `~/.claude/projects/**/*.jsonl` on disk and translates the
/// transcript into ClaudeElite's SessionStore, so every past CLI conversation
/// becomes a row in the sidebar and is full-text searchable via FTS5.
///
/// Heavy — can touch hundreds of thousands of rows — so it's triggered
/// manually from Settings → Privacy rather than on every launch.
@MainActor
@Observable final class SessionImporter {
    static let shared = SessionImporter()

    var isRunning: Bool = false
    var progress: Double = 0
    var filesScanned: Int = 0
    var totalFiles: Int = 0
    var sessionsImported: Int = 0
    var eventsImported: Int = 0
    var lastRun: Date?
    var lastError: String = ""

    private var stateFile: String {
        DemoMode.supportRoot
            .appendingPathComponent("session-import-state.json").path
    }
    private struct State: Codable {
        var importedFilePaths: [String: String] = [:]
        var lastRun: Date?
    }
    private var state = State()

    init() { loadState() }

    func importAll(force: Bool = false) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false; lastRun = Date(); saveState() }

        guard !DemoMode.isActive else {
            lastError = "disabled in Demo Mode"; return
        }
        let root = NSString(string: "~/.claude/projects").expandingTildeInPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else {
            lastError = "no ~/.claude/projects directory"; return
        }

        let files: [URL] = collectJSONL(root: root, fm: fm)
            .filter { !$0.path.contains("/subagents/") }  // subagent logs are noise here
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b   // newest first so the sidebar fills up quickly
            }

        totalFiles = files.count
        filesScanned = 0
        sessionsImported = 0
        eventsImported = 0

        for url in files {
            filesScanned += 1
            progress = Double(filesScanned) / Double(max(1, totalFiles))

            let path = url.path
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            let mtimeStr = String(mtime)
            if !force, state.importedFilePaths[path] == mtimeStr { continue }

            await importFile(url)
            state.importedFilePaths[path] = mtimeStr

            if filesScanned % 20 == 0 {
                await Task.yield()
                SessionStore.shared.loadSessions()
            }
        }
        SessionStore.shared.loadSessions()
    }

    private func collectJSONL(root: String, fm: FileManager) -> [URL] {
        var out: [URL] = []
        let base = URL(fileURLWithPath: root)
        guard let enumerator = fm.enumerator(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles], errorHandler: nil
        ) else { return [] }
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            out.append(url)
        }
        return out
    }

    private func importFile(_ url: URL) async {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoNoFrac = ISO8601DateFormatter()

        // First pass: find sessionId, cwd, slug, earliest user message, summary
        var sessionUUID: UUID?
        var cwd = ""
        var slug = ""
        var firstUser = ""
        var earliestTs: Date = .distantPast
        var events: [ChatEvent] = []

        var line = Data()
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x0A {
                if !line.isEmpty {
                    if let parsed = parseLine(line, iso: iso, isoNoFrac: isoNoFrac) {
                        if sessionUUID == nil, let sid = parsed.sessionId {
                            sessionUUID = sid
                        }
                        if cwd.isEmpty, !parsed.cwd.isEmpty { cwd = parsed.cwd }
                        if slug.isEmpty, !parsed.slug.isEmpty { slug = parsed.slug }
                        if firstUser.isEmpty, parsed.kind == .userMessage {
                            firstUser = parsed.text
                        }
                        if earliestTs == .distantPast || parsed.timestamp < earliestTs {
                            earliestTs = parsed.timestamp
                        }
                        if let sid = sessionUUID {
                            var evt = parsed.event
                            evt = ChatEvent(
                                id: evt.id, sessionId: sid,
                                kind: evt.kind, timestamp: evt.timestamp,
                                text: evt.text, toolName: evt.toolName,
                                toolInput: evt.toolInput, toolUseId: evt.toolUseId,
                                isError: evt.isError, model: evt.model, raw: evt.raw
                            )
                            events.append(evt)
                        }
                    }
                }
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(b)
            }
            i += 1
        }

        guard let sid = sessionUUID else { return }

        // Build a title: ticket-context banner first, then first user message
        // (first line, 60 chars), then slug.
        let title: String = {
            let trimmed = firstUser.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let derived = ClaudeSession.deriveDescriptiveTitle(from: trimmed)
                if !derived.isEmpty { return derived }
            }
            if !slug.isEmpty { return slug.replacingOccurrences(of: "-", with: " ") }
            return "Imported · \(sid.uuidString.prefix(8))"
        }()

        // Upsert the session row
        let session = ClaudeSession(
            id: sid,
            title: title,
            workingDir: cwd.isEmpty ? NSHomeDirectory() : cwd
        )
        session.hasEverRun = true
        // Imported from a real Claude CLI session file (sid is its session id),
        // so the CLI can --resume it.
        session.claudeHasRun = true
        SessionStore.shared.ensureSession(session)

        // Append events
        for e in events {
            SessionStore.shared.appendEvent(e)
        }

        sessionsImported += 1
        eventsImported += events.count
    }

    private struct ParsedLine {
        let sessionId: UUID?
        let cwd: String
        let slug: String
        let kind: ChatEventKind
        let text: String
        let timestamp: Date
        let event: ChatEvent
    }

    private func parseLine(_ line: Data, iso: ISO8601DateFormatter, isoNoFrac: ISO8601DateFormatter) -> ParsedLine? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        let type = obj["type"] as? String ?? ""
        let sid = (obj["sessionId"] as? String).flatMap(UUID.init(uuidString:))
        let cwd = obj["cwd"] as? String ?? ""
        let slug = obj["slug"] as? String ?? ""
        let tsStr = obj["timestamp"] as? String ?? ""
        let ts = iso.date(from: tsStr) ?? isoNoFrac.date(from: tsStr) ?? Date()

        var kind: ChatEventKind = .systemInit
        var text = ""
        var toolName: String?
        var toolInput: String?
        var toolUseId: String?
        var isErr = false
        var model: String?

        if type == "user" {
            kind = .userMessage
            if let msg = obj["message"] as? [String: Any] {
                if let s = msg["content"] as? String { text = s }
                else if let arr = msg["content"] as? [[String: Any]] {
                    // Could be tool_result blocks embedded in user frames
                    for block in arr {
                        let btype = block["type"] as? String ?? ""
                        if btype == "tool_result" {
                            kind = .toolResult
                            toolUseId = block["tool_use_id"] as? String
                            isErr = block["is_error"] as? Bool ?? false
                            if let s = block["content"] as? String { text += s }
                            else if let items = block["content"] as? [[String: Any]] {
                                for item in items { if let t = item["text"] as? String { text += t } }
                            }
                        } else if btype == "text" {
                            text += (block["text"] as? String ?? "")
                        }
                    }
                }
            }
        } else if type == "assistant" {
            kind = .assistantText
            if let msg = obj["message"] as? [String: Any] {
                model = msg["model"] as? String
                if let content = msg["content"] as? [[String: Any]] {
                    for block in content {
                        let btype = block["type"] as? String ?? ""
                        switch btype {
                        case "text": text += (block["text"] as? String ?? "")
                        case "thinking":
                            if text.isEmpty { kind = .assistantThinking }
                            text += (block["thinking"] as? String ?? "")
                        case "tool_use":
                            kind = .toolUse
                            toolName = block["name"] as? String
                            toolUseId = block["id"] as? String
                            if let input = block["input"],
                               let d = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted]),
                               let s = String(data: d, encoding: .utf8) {
                                toolInput = s
                            }
                            text = toolName ?? "tool"
                        default: break
                        }
                    }
                }
            }
        } else if type == "summary" {
            kind = .systemInit
            text = obj["summary"] as? String ?? ""
        } else {
            return nil
        }

        // Skip empty events so the DB stays useful
        if text.isEmpty && toolName == nil { return nil }

        let event = ChatEvent(
            sessionId: UUID(),   // Re-bound to session id by caller
            kind: kind, timestamp: ts, text: text,
            toolName: toolName, toolInput: toolInput, toolUseId: toolUseId,
            isError: isErr, model: model, raw: nil
        )
        return ParsedLine(sessionId: sid, cwd: cwd, slug: slug,
                          kind: kind, text: text, timestamp: ts, event: event)
    }

    // MARK: - State

    private func loadState() {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: stateFile)),
           let s = try? JSONDecoder().decode(State.self, from: d) {
            state = s
            lastRun = s.lastRun
        }
    }
    private func saveState() {
        state.lastRun = lastRun
        let dir = URL(fileURLWithPath: stateFile).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(state) {
            try? d.write(to: URL(fileURLWithPath: stateFile))
        }
    }
}
