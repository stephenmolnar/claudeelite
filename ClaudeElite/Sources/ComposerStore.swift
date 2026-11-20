import SwiftUI
import Foundation
import AppKit

/// Pinned context chip that rides along with a message — survives the composer
/// across session switches and is sent inline as quoted context when the user
/// submits.
struct ComposerSnippet: Identifiable, Hashable, Codable {
    var id: UUID = UUID()
    var text: String
    var sourceSessionId: UUID
    var sourceSessionTitle: String
    var sourceTimestamp: Date
}

/// A reply-to-message block above the input. Distinct from snippets because
/// there's only one at a time (like iMessage's reply threading).
struct QuotedMessage: Hashable, Codable {
    var text: String
    var sourceSessionId: UUID
    var sourceSessionTitle: String
    var sourceTimestamp: Date
    var isSelection: Bool   // true = highlighted range; false = entire message
}

/// A ticket reference snapshotted at send-time so the rendered prompt contains
/// enough info for Claude to ground its reply on the right bug/feature.
struct TicketRef: Hashable, Codable {
    var id: UUID
    var shortId: String
    var title: String
    var kind: String            // bug | feature | improvement | …
    var status: String = "open" // open | in_progress | closed | wontfix
    var priority: String = "med"
    var description: String = ""
    var messageCount: Int = 0   // prior messages already linked to this ticket
    var evidencePaths: [String] = []
    var openedAt: Date = Date()
}

struct ComposerDraft: Hashable, Codable, Identifiable {
    var id: UUID = UUID()
    var text: String = ""
    var snippets: [ComposerSnippet] = []
    var quoted: QuotedMessage?
    /// File paths of attachments (images, text files, PDFs, anything). The
    /// field name is historical — any file type is accepted. Sent to claude
    /// as `@<path>` lines prepended to the user message so the CLI picks
    /// them up as context.
    var imagePaths: [String] = []
    /// Tickets this message is tagged against — rendered into the prompt and
    /// linked to the resulting ChatEvent after send.
    var tickets: [TicketRef] = []
    /// Text snippets pasted into the composer and promoted to attachments
    /// (logs, JSON, stack traces, code dumps). Carry provenance (project/view)
    /// so Claude knows exactly where the paste came from.
    var pastedTexts: [PastedTextBlock] = []
    /// URLs pasted into the composer that have been promoted to rich link
    /// previews (Open Graph metadata + favicon + hero image), iMessage-style.
    var linkPreviews: [LinkPreviewAttachment] = []
    /// Set when this draft was pushed onto the queue. Nil while it's the
    /// live in-progress draft.
    var queuedAt: Date?
    /// When this draft first received content (typed or dictated) — stamped
    /// automatically by ComposerStore.set the moment a draft goes non-empty.
    /// Lets us report how long a message existed as a draft before it was sent.
    /// Does NOT count toward isEmpty (a bare timestamp is not composed content).
    var startedAt: Date?

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && snippets.isEmpty && quoted == nil && imagePaths.isEmpty
            && pastedTexts.isEmpty && linkPreviews.isEmpty
    }

    // Manual Codable that tolerates older JSON missing `id`, `imagePaths`,
    // or `queuedAt`. Previously the synthesized decoder required every
    // field present, so one stale draft blew up the whole file and we
    // dropped every in-progress draft on relaunch.
    enum CodingKeys: String, CodingKey { case id, text, snippets, quoted, imagePaths, tickets, pastedTexts, linkPreviews, queuedAt, startedAt }

    init(id: UUID = UUID(), text: String = "", snippets: [ComposerSnippet] = [],
         quoted: QuotedMessage? = nil, imagePaths: [String] = [],
         tickets: [TicketRef] = [], pastedTexts: [PastedTextBlock] = [],
         linkPreviews: [LinkPreviewAttachment] = [],
         queuedAt: Date? = nil, startedAt: Date? = nil) {
        self.id = id; self.text = text; self.snippets = snippets
        self.quoted = quoted; self.imagePaths = imagePaths
        self.tickets = tickets; self.pastedTexts = pastedTexts
        self.linkPreviews = linkPreviews
        self.queuedAt = queuedAt
        self.startedAt = startedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id           = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        self.text         = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.snippets     = (try? c.decode([ComposerSnippet].self, forKey: .snippets)) ?? []
        self.quoted       = try? c.decode(QuotedMessage.self, forKey: .quoted)
        self.imagePaths   = (try? c.decode([String].self, forKey: .imagePaths)) ?? []
        self.tickets      = (try? c.decode([TicketRef].self, forKey: .tickets)) ?? []
        self.pastedTexts  = (try? c.decode([PastedTextBlock].self, forKey: .pastedTexts)) ?? []
        self.linkPreviews = (try? c.decode([LinkPreviewAttachment].self, forKey: .linkPreviews)) ?? []
        self.queuedAt     = try? c.decode(Date.self, forKey: .queuedAt)
        self.startedAt    = try? c.decode(Date.self, forKey: .startedAt)
    }

    /// Render the full outgoing message: ticket banner → image refs → quoted block → snippets → body.
    func rendered() -> String {
        var parts: [String] = []
        if !tickets.isEmpty {
            parts.append(renderTicketHeader(tickets))
        }
        if !imagePaths.isEmpty {
            parts.append(imagePaths.map { "@\($0)" }.joined(separator: "\n"))
        }
        if !pastedTexts.isEmpty {
            parts.append(PastedTextRendering.render(pastedTexts))
        }
        if !linkPreviews.isEmpty {
            parts.append(LinkPreviewRendering.render(linkPreviews))
        }
        if let q = quoted {
            let lines = q.text.split(whereSeparator: { $0.isNewline }).map { "> \($0)" }
            let header = "> **from \(q.sourceSessionTitle) · \(shortTimestamp(q.sourceTimestamp))"
                + (q.isSelection ? " · selection" : "") + "**"
            parts.append(header + "\n" + lines.joined(separator: "\n"))
        }
        for s in snippets {
            let lines = s.text.split(whereSeparator: { $0.isNewline }).map { "> \($0)" }
            let header = "> _context from \(s.sourceSessionTitle) · \(shortTimestamp(s.sourceTimestamp))_"
            parts.append(header + "\n" + lines.joined(separator: "\n"))
        }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(text)
        }
        return parts.joined(separator: "\n\n")
    }
}

private func shortTimestamp(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "MMM d · h:mma"
    return f.string(from: d).lowercased()
}

/// Render the full "ticket context" preamble that rides along with the user
/// message. Single-ticket form reads like a clear brief; multi-ticket form
/// lists each one in the same shape so Claude can cross-reference.
private func renderTicketHeader(_ refs: [TicketRef]) -> String {
    let intro: String
    if refs.count == 1 {
        let t = refs[0]
        let label = ticketKindLabel(t.kind)
        intro = "[Ticket context] The following message is in reference to \(label) \(t.shortId) — \"\(t.title)\". Continue treating every reply in this turn as work on that ticket until I explicitly detach it."
    } else {
        let ids = refs.map { $0.shortId }.joined(separator: ", ")
        intro = "[Ticket context] The following message is in reference to \(refs.count) tickets (\(ids)). Continue treating every reply in this turn as work on those tickets until I explicitly detach them."
    }

    var blocks: [String] = [intro]
    for t in refs {
        var lines: [String] = []
        lines.append("• \(ticketKindLabel(t.kind)) \(t.shortId) — \(t.title)")
        lines.append("  status: \(ticketStatusLabel(t.status)) · priority: \(t.priority) · opened: \(shortTimestamp(t.openedAt))")
        if t.messageCount > 0 {
            lines.append("  prior linked messages: \(t.messageCount)")
        }
        if !t.description.isEmpty {
            let trimmed = t.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let truncated = trimmed.count > 800
                ? String(trimmed.prefix(800)) + "…"
                : trimmed
            // Indent every line of the description (and drop blank lines) so a
            // multi-line description stays inside the banner block. ChatView's
            // banner parser detects banner lines by a "  " (two-space) prefix
            // and stops at the first blank line — without this, lines like
            // `## Expected Behavior` or `- bullet` leak into the user bubble.
            let descLines = truncated
                .split(separator: "\n", omittingEmptySubsequences: true)
                .enumerated()
                .map { idx, line in idx == 0 ? "  description: \(line)" : "    \(line)" }
                .joined(separator: "\n")
            lines.append(descLines)
        }
        if !t.evidencePaths.isEmpty {
            lines.append("  evidence (\(t.evidencePaths.count)): \(t.evidencePaths.prefix(6).joined(separator: ", "))")
        }
        blocks.append(lines.joined(separator: "\n"))
    }
    return blocks.joined(separator: "\n")
}

private func ticketStatusLabel(_ raw: String) -> String {
    switch raw {
    case "in_progress": return "in progress"
    case "wontfix":     return "won't fix"
    default: return raw
    }
}

/// Raw-string kind (stored in TicketRef) → human label used in the prompt banner.
private func ticketKindLabel(_ raw: String) -> String {
    switch raw {
    case "bug":         return "Bug"
    case "feature":     return "Feature"
    case "improvement": return "Improvement"
    case "refactor":    return "Refactor"
    case "performance": return "Performance"
    case "security":    return "Security"
    case "docs":        return "Docs"
    case "test":        return "Test"
    case "chore":       return "Chore"
    case "task":        return "Task"
    case "spike":       return "Spike"
    case "tech_debt":   return "Tech debt"
    case "incident":    return "Incident"
    case "question":    return "Question"
    default:            return raw.capitalized
    }
}

/// App-wide composer state. Every chat session has its own draft (text +
/// snippets + one quoted message) plus a FIFO queue of drafts that fire the
/// moment the current turn finishes.
@Observable
@MainActor
final class ComposerStore {
    static let shared = ComposerStore()

    /// Current in-flight draft per session.
    var drafts: [UUID: ComposerDraft] = [:]
    /// Drafts queued to send after current/future turns complete.
    var queues: [UUID: [ComposerDraft]] = [:]
    /// When each session's draft last changed — lets the iPhone companion tell
    /// whether the shared draft moved since it last synced.
    var draftUpdatedAt: [UUID: Date] = [:]
    /// When each session's draft was last cleared *by a send* (as opposed to an
    /// edit that merely emptied it). Bumped only in `clearDraft`. The iPhone
    /// companion treats an increase as an authoritative "this draft was sent"
    /// signal and clears its own composer — stopping a live mic if need be —
    /// rather than the best-effort empty-text diff a running recognizer used to
    /// suppress. This is what makes a send on one device reliably clear the
    /// draft on the other.
    var draftClearedAt: [UUID: Date] = [:]
    /// The draft text at the moment it was last sent, kept briefly so a late
    /// remote push carrying that same text (the phone's in-flight debounced
    /// write landing just after the send) can be rejected instead of
    /// resurrecting the just-sent draft on both devices.
    private var lastSentText: [UUID: String] = [:]

    private let url: URL = {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("composer.json")
    }()

    private struct Persisted: Codable {
        var drafts: [UUID: ComposerDraft]
        var queues: [UUID: [ComposerDraft]]
    }

    init() {
        if let data = try? Data(contentsOf: url),
           let p = try? JSONDecoder().decode(Persisted.self, from: data) {
            drafts = p.drafts
            queues = p.queues
        }
        // Flush any pending draft write before the app exits so a freshly
        // typed character doesn't get lost inside the debounce window.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPendingSave() }
        }
        // Route snippet / quote notifications through the store so they land
        // in the target session's draft even when that session's ChatView
        // isn't currently mounted (e.g. right-clicking a message and routing
        // it to a brand-new or background session).
        NotificationCenter.default.addObserver(
            forName: .addComposerSnippet, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let sid = note.userInfo?["sessionId"] as? UUID,
                      let snip = note.userInfo?["snippet"] as? ComposerSnippet else { return }
                self.mutate(sid) { $0.snippets.append(snip) }
            }
        }
        NotificationCenter.default.addObserver(
            forName: .setComposerQuote, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let sid = note.userInfo?["sessionId"] as? UUID,
                      let q = note.userInfo?["quote"] as? QuotedMessage else { return }
                self.mutate(sid) { $0.quoted = q }
            }
        }
    }

    // MARK: - Draft access

    func draft(for sid: UUID) -> ComposerDraft {
        drafts[sid] ?? ComposerDraft()
    }

    /// True when the session has unsent text/snippets/quotes/attachments in
    /// its live composer. Sidebar uses this for the pencil indicator and
    /// the "drafts first" sort.
    func hasDraft(for sid: UUID) -> Bool {
        guard let d = drafts[sid] else { return false }
        return !d.isEmpty
    }

    func set(_ d: ComposerDraft, for sid: UUID) {
        if d.isEmpty {
            drafts.removeValue(forKey: sid)
        } else {
            var stored = d
            // Stamp the composition-start the first time a draft carries content
            // (from any source: typing, dictation, paste, snippet). Preserved
            // across later mutations so the draft's age is measured from its
            // first keystroke/word, not the most recent edit.
            if stored.startedAt == nil {
                stored.startedAt = drafts[sid]?.startedAt ?? Date()
            }
            drafts[sid] = stored
        }
        draftUpdatedAt[sid] = Date()
        save()
    }

    /// Update only the text body of a session's draft, preserving attachments,
    /// tickets, quotes, etc. Used by the iPhone companion's shared-draft sync.
    func setDraftText(_ text: String, for sid: UUID) {
        // Reject the stale echo of a just-sent draft. The phone pushes its live
        // transcript on a debounce; if the user sends (from either device) while
        // a push is in flight, that push can land right after clearDraft and
        // rewrite the just-sent text back into the store — resurrecting the draft
        // and re-serving it to both devices. If this write carries the same text
        // we just sent, within a short window of the send, drop it. A differing
        // write is a genuine new draft and supersedes the guard.
        if let sent = lastSentText[sid], text == sent,
           let clearedAt = draftClearedAt[sid],
           Date().timeIntervalSince(clearedAt) < 5 {
            return
        }
        lastSentText[sid] = nil
        mutate(sid) { $0.text = text }
    }

    func mutate(_ sid: UUID, _ block: (inout ComposerDraft) -> Void) {
        var d = draft(for: sid)
        block(&d)
        set(d, for: sid)
    }

    /// Drop the draft (typically after submit). Bumps the change stamp so the
    /// iPhone companion's poller sees the draft went empty (e.g. it was sent
    /// from the Mac) and clears its own composer to match.
    func clearDraft(for sid: UUID) {
        // Remember what we're sending so a stale remote echo of this exact text
        // (see setDraftText) can't recreate the draft moments later.
        lastSentText[sid] = drafts[sid]?.text
        drafts.removeValue(forKey: sid)
        let now = Date()
        draftUpdatedAt[sid] = now
        draftClearedAt[sid] = now
        save()
    }

    // MARK: - Queue

    func enqueue(_ d: ComposerDraft, for sid: UUID) {
        guard !d.isEmpty else { return }
        var stamped = d
        stamped.id = UUID()                  // fresh id per queue entry
        stamped.queuedAt = Date()
        queues[sid, default: []].append(stamped)
        save()
    }

    /// Reorder the queue by moving the entry with `id` to `destinationIndex`.
    func moveQueued(_ id: UUID, to destinationIndex: Int, for sid: UUID) {
        guard var q = queues[sid],
              let from = q.firstIndex(where: { $0.id == id })
        else { return }
        let clamped = max(0, min(destinationIndex, q.count - 1))
        guard from != clamped else { return }
        let item = q.remove(at: from)
        q.insert(item, at: clamped)
        queues[sid] = q
        save()
    }

    func dequeue(for sid: UUID) -> ComposerDraft? {
        guard var q = queues[sid], !q.isEmpty else { return nil }
        let first = q.removeFirst()
        if q.isEmpty { queues.removeValue(forKey: sid) } else { queues[sid] = q }
        save()
        return first
    }

    func removeQueued(at index: Int, for sid: UUID) {
        guard var q = queues[sid], index >= 0, index < q.count else { return }
        q.remove(at: index)
        if q.isEmpty { queues.removeValue(forKey: sid) } else { queues[sid] = q }
        save()
    }

    /// Pull a specific queued draft off the queue and hand it back. Used
    /// when the user clicks a queued item to edit it — the UI puts the
    /// returned draft into the live composer.
    func popQueued(id queueEntryId: UUID, for sid: UUID) -> ComposerDraft? {
        guard var q = queues[sid],
              let idx = q.firstIndex(where: { $0.id == queueEntryId }) else { return nil }
        let item = q.remove(at: idx)
        if q.isEmpty { queues.removeValue(forKey: sid) } else { queues[sid] = q }
        save()
        return item
    }

    func queueCount(for sid: UUID) -> Int { queues[sid]?.count ?? 0 }

    // MARK: - Persistence

    /// Serial background queue. Writes to ApplicationSupport are off the main
    /// thread so a 16ms typing frame is never blocked by JSON encode + disk IO.
    private static let saveQueue = DispatchQueue(
        label: "ClaudeElite.ComposerStore.save", qos: .utility
    )
    /// Pending background write — cancelled on each new mutation so rapid
    /// typing collapses into a single write per ~400ms idle window.
    private var pendingSave: DispatchWorkItem?

    private func save() {
        pendingSave?.cancel()
        let snapshot = Persisted(drafts: drafts, queues: queues)
        let target = url
        let work = DispatchWorkItem {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            if let data = try? enc.encode(snapshot) {
                try? data.write(to: target, options: .atomic)
            }
        }
        pendingSave = work
        Self.saveQueue.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Force any pending save to run synchronously. Hooked to
    /// `NSApplication.willTerminate` so a draft typed inside the last 400ms
    /// before quit is still persisted.
    func flushPendingSave() {
        pendingSave?.cancel()
        pendingSave = nil
        let snapshot = Persisted(drafts: drafts, queues: queues)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Notifications

extension Notification.Name {
    /// Payload: ["sessionId": UUID, "snippet": ComposerSnippet]
    static let addComposerSnippet = Notification.Name("ClaudeElite.addComposerSnippet")
    /// Payload: ["sessionId": UUID, "quote": QuotedMessage]
    static let setComposerQuote = Notification.Name("ClaudeElite.setComposerQuote")
    /// Payload: ["sessionId": UUID]
    static let focusComposer = Notification.Name("ClaudeElite.focusComposer")
    /// The shared draft text was changed remotely (iPhone). A mounted ChatView
    /// for the matching session adopts it live. Payload: ["sessionId": UUID, "text": String]
    static let remoteDraftUpdated = Notification.Name("ClaudeElite.remoteDraftUpdated")
}
