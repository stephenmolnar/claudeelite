import SwiftUI
import AppKit

/// A selectable, right-clickable text block backed by NSTextView. Adds custom
/// menu items for:
///   · Copy
///   · Reply to this message (entire text → composer quote)
///   · Reply to selection (only the highlighted range)
///   · Add selection as snippet to session → submenu
///   · Add message as snippet to session → submenu
/// All items target the *current visible session's* composer by default, but
/// the submenu lets the user route it anywhere.
struct SelectableMessageView: NSViewRepresentable {
    let text: String
    let sourceSessionId: UUID
    let sourceSessionTitle: String
    let sourceTimestamp: Date
    /// Whose message this is — affects label ("reply to this" vs "quote yourself").
    let isUser: Bool
    /// The session whose composer will receive replies/snippets by default.
    let activeSessionId: UUID
    /// Owning event id — needed so the "Send to guest agent" context menu
    /// can forward exactly this message. nil for synthetic rows that aren't
    /// backed by a ChatEvent (none today, but kept optional for safety).
    var eventId: UUID? = nil
    /// Per-row overrides. Default: monospace 12 / labelColor (assistant style).
    var font: NSFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var textColor: NSColor = .labelColor
    /// Assistant messages render with our minimal Markdown renderer
    /// (headers, bold, inline code, fenced blocks with diff highlighting,
    /// etc.). User bubbles stay plain.
    var renderMarkdown: Bool = false
    /// When non-nil, the text is rendered inside an enclosing NSScrollView
    /// so AppKit tiles the layer instead of producing a single Metal texture
    /// sized to the full intrinsic content height. Without this, very long
    /// pasted messages (or huge tool outputs) push the row past the GPU's
    /// max texture size (~16384 backing px, ≈8192 pt at 2x retina) and the
    /// row renders as a black rectangle until the user wiggles the outer
    /// scrollbar to force a repaint.
    var maxRenderHeight: CGFloat? = nil

    func makeNSView(context: Context) -> NSView {
        let textView = ContextMenuTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.font = font
        textView.textColor = textColor
        textView.delegate = context.coordinator
        textView.contextProvider = context.coordinator
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        applyText(to: textView)
        if maxRenderHeight != nil {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.scrollerStyle = .overlay
            scroll.usesPredominantAxisScrolling = true
            scroll.documentView = textView
            return scroll
        }
        return textView
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let textView: ContextMenuTextView
        if let scroll = nsView as? NSScrollView,
           let tv = scroll.documentView as? ContextMenuTextView {
            textView = tv
        } else if let tv = nsView as? ContextMenuTextView {
            textView = tv
        } else {
            return
        }
        context.coordinator.parent = self
        textView.font = font
        textView.textColor = textColor
        if textView.string != text {
            applyText(to: textView)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    private func applyText(to textView: ContextMenuTextView) {
        // Strip ANSI control sequences — keeping them renders garbage in a plain
        // NSTextView. We lose color here; richer rendering can come later.
        let cleaned = stripAnsi(text)
        let attributed: NSMutableAttributedString
        if renderMarkdown {
            attributed = NSMutableAttributedString(
                attributedString: MarkdownRenderer.render(cleaned, baseFont: font, baseColor: textColor)
            )
        } else {
            attributed = NSMutableAttributedString(string: cleaned, attributes: [
                .font: font,
                .foregroundColor: textColor,
            ])
        }
        TicketMentionStyler.apply(to: attributed)
        textView.textStorage?.setAttributedString(attributed)
        // Pin link tints to whatever the styler chose (per-kind tint), not
        // AppKit's default Aqua blue. Without this NSTextView repaints links
        // in macOS's system blue and obscures the kind color.
        textView.linkTextAttributes = [
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand,
        ]
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, ContextMenuProvider {
        var parent: SelectableMessageView
        /// NSMenuItem.target is weak — without holding strong references here,
        /// ReplyAction / SnippetAction get deallocated before the user clicks
        /// the item and AppKit grays them out.
        private var liveActions: [NSObject] = []

        init(parent: SelectableMessageView) { self.parent = parent }

        nonisolated func contextMenu(for textView: NSTextView, defaultMenu: NSMenu) -> NSMenu {
            MainActor.assumeIsolated { _contextMenu(for: textView, defaultMenu: defaultMenu) }
        }

        /// Intercept clicks on inline ticket-mention chips. Custom URL scheme
        /// `claudeelite-ticket://<uuid>` posts an attach notification so the
        /// active composer can pick the ticket up as sticky context.
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)),
                  url.scheme == TicketMentionStyler.scheme,
                  let host = url.host,
                  let id = UUID(uuidString: host) else {
                return false
            }
            NotificationCenter.default.post(
                name: .attachTicketToDraft, object: nil,
                userInfo: ["ticketId": id, "targetSession": parent.activeSessionId]
            )
            return true
        }

        private func _contextMenu(for textView: NSTextView, defaultMenu: NSMenu) -> NSMenu {
            liveActions.removeAll()
            let m = NSMenu()
            let fullTrimmed = parent.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let selectionText = (textView.string as NSString)
                .substring(with: textView.selectedRange()).trimmingCharacters(in: .whitespacesAndNewlines)
            // "Partial" means the user manually selected a subset before
            // right-clicking. A whole-message auto-select (our rightMouseDown
            // override) is treated as "no partial selection" for menu purposes.
            let hasPartialSelection = !selectionText.isEmpty && selectionText != fullTrimmed

            // Copy — standard.
            let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            copy.target = textView
            m.addItem(copy)
            m.addItem(NSMenuItem.separator())

            // Reply to the entire message — primary action.
            let replyAll = ReplyAction(sourceSessionId: parent.sourceSessionId,
                                       sourceSessionTitle: parent.sourceSessionTitle,
                                       sourceTimestamp: parent.sourceTimestamp,
                                       text: parent.text, isSelection: false,
                                       targetSession: parent.activeSessionId)
            liveActions.append(replyAll)
            let replyAllItem = NSMenuItem(title: "Reply to this message",
                                          action: #selector(ReplyAction.handle(_:)), keyEquivalent: "")
            replyAllItem.target = replyAll
            m.addItem(replyAllItem)

            if hasPartialSelection {
                let replySel = ReplyAction(sourceSessionId: parent.sourceSessionId,
                                           sourceSessionTitle: parent.sourceSessionTitle,
                                           sourceTimestamp: parent.sourceTimestamp,
                                           text: selectionText, isSelection: true,
                                           targetSession: parent.activeSessionId)
                liveActions.append(replySel)
                let replySelItem = NSMenuItem(title: "Reply to selection",
                                              action: #selector(ReplyAction.handle(_:)), keyEquivalent: "")
                replySelItem.target = replySel
                m.addItem(replySelItem)
            }
            m.addItem(NSMenuItem.separator())

            // Snippet submenu.
            let snippetItem = NSMenuItem(
                title: "Add this message as snippet to…",
                action: nil, keyEquivalent: "")
            snippetItem.submenu = buildSessionSubmenu(payload: parent.text)
            m.addItem(snippetItem)

            if hasPartialSelection {
                let selSnippetItem = NSMenuItem(
                    title: "Add selection as snippet to…",
                    action: nil, keyEquivalent: "")
                selSnippetItem.submenu = buildSessionSubmenu(payload: selectionText)
                m.addItem(selSnippetItem)
            }

            // Send to guest agent — forward this message (or just the
            // selection) as a one-shot prompt to a guest model.
            if let evId = parent.eventId {
                m.addItem(NSMenuItem.separator())
                let title = hasPartialSelection
                    ? "Send selection to guest agent"
                    : "Send this message to guest agent"
                let label = hasPartialSelection
                    ? "the highlighted selection"
                    : "this message"
                let guestItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                guestItem.submenu = buildGuestSubmenu(
                    eventIds: [evId],
                    sourceLabel: label
                )
                m.addItem(guestItem)
            }

            // Quick-reply template builder — assistant messages only. Spins
            // up a fresh session in the ClaudeElite source repo and prompts
            // Claude to add a new fast-path Pattern + chips that would
            // handle messages of this shape going forward.
            if !parent.isUser {
                m.addItem(NSMenuItem.separator())
                let tplAction = CreateTemplateAction(messageText: parent.text)
                liveActions.append(tplAction)
                let tplItem = NSMenuItem(
                    title: "Create quick-reply template from this message…",
                    action: #selector(CreateTemplateAction.handle(_:)),
                    keyEquivalent: "")
                tplItem.target = tplAction
                m.addItem(tplItem)
            }

            // .md file references → "Open in viewer" (MarkdownViewer.app).
            // We scan the message body (or the user's selection if any) for
            // path-like tokens ending in .md, resolve them against the
            // session's working dir + common roots, and only surface paths
            // that actually exist on disk.
            let workingDir = SessionStore.shared.sessions
                .first(where: { $0.id == parent.activeSessionId })?.workingDir
            let scanText = hasPartialSelection ? selectionText : parent.text
            let mdPaths = MarkdownPathDetector.paths(in: scanText, sessionWorkingDir: workingDir)
            if !mdPaths.isEmpty {
                m.addItem(NSMenuItem.separator())
                if mdPaths.count == 1 {
                    let path = mdPaths[0]
                    let action = OpenInMarkdownViewerAction(path: path)
                    liveActions.append(action)
                    let title = "Open \((path as NSString).lastPathComponent) in viewer"
                    let item = NSMenuItem(title: title,
                                          action: #selector(OpenInMarkdownViewerAction.handle(_:)),
                                          keyEquivalent: "")
                    item.target = action
                    m.addItem(item)
                } else {
                    let parentItem = NSMenuItem(title: "Open in viewer",
                                                action: nil, keyEquivalent: "")
                    let sub = NSMenu()
                    for path in mdPaths {
                        let action = OpenInMarkdownViewerAction(path: path)
                        liveActions.append(action)
                        let item = NSMenuItem(
                            title: (path as NSString).lastPathComponent,
                            action: #selector(OpenInMarkdownViewerAction.handle(_:)),
                            keyEquivalent: "")
                        item.target = action
                        item.toolTip = path
                        sub.addItem(item)
                    }
                    parentItem.submenu = sub
                    m.addItem(parentItem)
                }
            }

            return m
        }

        /// Submenu for "Send to guest agent ▸". Shows the recently-used
        /// guest models first, then a "Choose model…" entry that opens the
        /// GetAgentSheet picker with the forwarded events pre-loaded.
        private func buildGuestSubmenu(eventIds: [UUID], sourceLabel: String) -> NSMenu {
            let sub = NSMenu()
            let recents = GuestStore.shared.recentModelKeys
                .compactMap { GuestModelCatalog.model(forKey: $0) }
            for guest in recents {
                let action = SendToGuestAction(
                    sessionId: parent.activeSessionId,
                    eventIds: eventIds,
                    sourceLabel: sourceLabel,
                    modelKey: GuestModelCatalog.key(for: guest)
                )
                liveActions.append(action)
                let item = NSMenuItem(
                    title: guest.displayName,
                    action: #selector(SendToGuestAction.handle(_:)),
                    keyEquivalent: ""
                )
                item.target = action
                sub.addItem(item)
            }
            if !recents.isEmpty { sub.addItem(NSMenuItem.separator()) }
            let chooseAction = SendToGuestAction(
                sessionId: parent.activeSessionId,
                eventIds: eventIds,
                sourceLabel: sourceLabel,
                modelKey: nil
            )
            liveActions.append(chooseAction)
            let chooseItem = NSMenuItem(
                title: "Choose model…",
                action: #selector(SendToGuestAction.handle(_:)),
                keyEquivalent: ""
            )
            chooseItem.target = chooseAction
            sub.addItem(chooseItem)
            return sub
        }

        private func buildSessionSubmenu(payload: String) -> NSMenu {
            let sub = NSMenu()
            let current = SessionStore.shared.sessions.first(where: { $0.id == parent.activeSessionId })
            if let c = current {
                let action = SnippetAction(sourceSessionId: parent.sourceSessionId,
                                           sourceSessionTitle: parent.sourceSessionTitle,
                                           sourceTimestamp: parent.sourceTimestamp,
                                           text: payload, targetSession: c.id)
                liveActions.append(action)
                let item = NSMenuItem(title: "▸ \(c.title) (this session)",
                                      action: #selector(SnippetAction.handle(_:)), keyEquivalent: "")
                item.target = action
                sub.addItem(item)
                sub.addItem(NSMenuItem.separator())
            }

            // "New session in…" — spawns a fresh session in the chosen
            // project's primary cwd and drops the snippet into its composer.
            let newSessionItem = NSMenuItem(
                title: "New session in…", action: nil, keyEquivalent: "")
            newSessionItem.submenu = buildNewSessionProjectSubmenu(payload: payload)
            sub.addItem(newSessionItem)
            sub.addItem(NSMenuItem.separator())

            for row in SessionStore.shared.sessions where row.id != parent.activeSessionId {
                let action = SnippetAction(sourceSessionId: parent.sourceSessionId,
                                           sourceSessionTitle: parent.sourceSessionTitle,
                                           sourceTimestamp: parent.sourceTimestamp,
                                           text: payload, targetSession: row.id)
                liveActions.append(action)
                let item = NSMenuItem(title: row.title, action: #selector(SnippetAction.handle(_:)), keyEquivalent: "")
                item.target = action
                sub.addItem(item)
            }
            return sub
        }

        /// Submenu listing every project; selecting one creates a new
        /// session in that project's primary directory and seeds its
        /// composer with the snippet.
        private func buildNewSessionProjectSubmenu(payload: String) -> NSMenu {
            let sub = NSMenu()
            let store = ProjectStore.shared
            let projects = store.projects
            if projects.isEmpty {
                let empty = NSMenuItem(title: "No projects", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                sub.addItem(empty)
                return sub
            }
            for p in projects {
                let dir = store.primaryDirectory(for: p.id)?.path
                let action = NewSessionSnippetAction(
                    sourceSessionId: parent.sourceSessionId,
                    sourceSessionTitle: parent.sourceSessionTitle,
                    sourceTimestamp: parent.sourceTimestamp,
                    text: payload,
                    projectId: p.id,
                    workingDir: dir ?? NSHomeDirectory()
                )
                liveActions.append(action)
                let item = NSMenuItem(
                    title: p.name,
                    action: #selector(NewSessionSnippetAction.handle(_:)),
                    keyEquivalent: ""
                )
                item.target = action
                if let icon = store.iconImage(for: p) {
                    let copy = icon.copy() as? NSImage ?? icon
                    copy.size = NSSize(width: 16, height: 16)
                    item.image = copy
                }
                if dir == nil {
                    item.isEnabled = false
                    item.toolTip = "Project has no primary directory"
                } else {
                    item.toolTip = dir
                }
                sub.addItem(item)
            }
            return sub
        }
    }
}

/// NSTextView subclass that calls out to a provider for its menu, and
/// reports its laid-out height as intrinsicContentSize so SwiftUI can give
/// it the right amount of vertical room (otherwise long messages clip).
final class ContextMenuTextView: NSTextView {
    weak var contextProvider: ContextMenuProvider?

    /// Override right-click handling so AppKit doesn't auto-select the word
    /// (or line) under the cursor. If the user hasn't made a selection yet,
    /// highlight the whole message so "Reply to this message" visibly maps
    /// to exactly what the user is about to quote.
    override func rightMouseDown(with event: NSEvent) {
        if selectedRange().length == 0 {
            let fullRange = NSRange(location: 0, length: (string as NSString).length)
            setSelectedRange(fullRange)
        }
        if let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let defaultMenu = super.menu(for: event) ?? NSMenu()
        return contextProvider?.contextMenu(for: self, defaultMenu: defaultMenu) ?? defaultMenu
    }

    override var intrinsicContentSize: NSSize {
        guard let layoutManager = layoutManager, let container = textContainer else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 20)
        }
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(used.height) + 2)
    }

    override func didChangeText() {
        super.didChangeText()
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        invalidateIntrinsicContentSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        invalidateIntrinsicContentSize()
    }
}

protocol ContextMenuProvider: AnyObject {
    nonisolated func contextMenu(for textView: NSTextView, defaultMenu: NSMenu) -> NSMenu
}

/// Bridges an Objective-C selector call into a Swift closure that knows how to
/// post the reply/snippet notification. AppKit menus drive an Obj-C target;
/// the trick is to hold the handler on a retained object linked from the
/// menu item's representedObject.
/// Bridge class that carries the reply/snippet data into an @objc target
/// that NSMenuItem can invoke. Non-@MainActor so AppKit's objc_msgSend
/// dispatch path doesn't hit isolation issues. The handler body just posts
/// notifications — those are safe from any thread.
final class ReplyAction: NSObject {
    let sourceSessionId: UUID
    let sourceSessionTitle: String
    let sourceTimestamp: Date
    let text: String
    let isSelection: Bool
    let targetSession: UUID
    init(sourceSessionId: UUID, sourceSessionTitle: String, sourceTimestamp: Date,
         text: String, isSelection: Bool, targetSession: UUID) {
        self.sourceSessionId = sourceSessionId
        self.sourceSessionTitle = sourceSessionTitle
        self.sourceTimestamp = sourceTimestamp
        self.text = text
        self.isSelection = isSelection
        self.targetSession = targetSession
    }
    @objc func handle(_ sender: Any?) {
        let q = QuotedMessage(
            text: text,
            sourceSessionId: sourceSessionId,
            sourceSessionTitle: sourceSessionTitle,
            sourceTimestamp: sourceTimestamp,
            isSelection: isSelection
        )
        NotificationCenter.default.post(
            name: .setComposerQuote,
            object: nil,
            userInfo: ["sessionId": targetSession, "quote": q]
        )
        NotificationCenter.default.post(
            name: .focusComposer, object: nil,
            userInfo: ["sessionId": targetSession])
    }
}

final class SnippetAction: NSObject {
    let sourceSessionId: UUID
    let sourceSessionTitle: String
    let sourceTimestamp: Date
    let text: String
    let targetSession: UUID
    init(sourceSessionId: UUID, sourceSessionTitle: String, sourceTimestamp: Date,
         text: String, targetSession: UUID) {
        self.sourceSessionId = sourceSessionId
        self.sourceSessionTitle = sourceSessionTitle
        self.sourceTimestamp = sourceTimestamp
        self.text = text
        self.targetSession = targetSession
    }
    @objc func handle(_ sender: Any?) {
        let s = ComposerSnippet(
            text: text,
            sourceSessionId: sourceSessionId,
            sourceSessionTitle: sourceSessionTitle,
            sourceTimestamp: sourceTimestamp
        )
        NotificationCenter.default.post(
            name: .addComposerSnippet,
            object: nil,
            userInfo: ["sessionId": targetSession, "snippet": s]
        )
    }
}

/// Spins up a brand-new session in the chosen project's primary cwd and
/// drops the snippet into its composer, then switches the UI to it.
/// Mirrors the "New thread here" path in MessageSelection.attach sheet.
final class NewSessionSnippetAction: NSObject {
    let sourceSessionId: UUID
    let sourceSessionTitle: String
    let sourceTimestamp: Date
    let text: String
    let projectId: UUID
    let workingDir: String
    init(sourceSessionId: UUID, sourceSessionTitle: String, sourceTimestamp: Date,
         text: String, projectId: UUID, workingDir: String) {
        self.sourceSessionId = sourceSessionId
        self.sourceSessionTitle = sourceSessionTitle
        self.sourceTimestamp = sourceTimestamp
        self.text = text
        self.projectId = projectId
        self.workingDir = workingDir
    }
    @objc func handle(_ sender: Any?) {
        Task { @MainActor in
            let snip = ComposerSnippet(
                text: text,
                sourceSessionId: sourceSessionId,
                sourceSessionTitle: sourceSessionTitle,
                sourceTimestamp: sourceTimestamp
            )
            let s = ClaudeSession(workingDir: workingDir)
            SessionStore.shared.liveSessions[s.id] = s
            SessionStore.shared.ensureSession(s)
            ProjectStore.shared.assignSession(s.id, to: projectId)
            SessionStore.shared.loadSessions()
            ComposerStore.shared.mutate(s.id) { $0.snippets.append(snip) }
            NotificationCenter.default.post(
                name: .selectSession, object: nil,
                userInfo: ["sessionId": s.id]
            )
        }
    }
}

/// Spawns a new session in the ClaudeElite source repo and asks Claude to
/// teach QuickReplies.swift how to handle messages shaped like this one.
final class CreateTemplateAction: NSObject {
    let messageText: String
    init(messageText: String) { self.messageText = messageText }
    @objc func handle(_ sender: Any?) {
        NotificationCenter.default.post(
            name: .createQuickReplyTemplate,
            object: nil,
            userInfo: ["messageText": messageText]
        )
    }
}

/// Bridges the right-click "Send to guest agent" / "Choose model…" menu
/// items into a NotificationCenter post. ChatView listens on
/// `.sendToGuestAgent` and opens GetAgentSheet pre-loaded with the
/// forwarded events.
final class SendToGuestAction: NSObject {
    let sessionId: UUID
    let eventIds: [UUID]
    let sourceLabel: String
    let modelKey: String?
    init(sessionId: UUID, eventIds: [UUID], sourceLabel: String, modelKey: String?) {
        self.sessionId = sessionId
        self.eventIds = eventIds
        self.sourceLabel = sourceLabel
        self.modelKey = modelKey
    }
    @objc func handle(_ sender: Any?) {
        var info: [AnyHashable: Any] = [
            "sessionId": sessionId,
            "eventIds": eventIds,
            "sourceLabel": sourceLabel,
        ]
        if let k = modelKey { info["modelKey"] = k }
        NotificationCenter.default.post(
            name: .sendToGuestAgent, object: nil, userInfo: info
        )
    }
}

/// Disables scrolling so the host SwiftUI layout controls height.
final class NonScrollingScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

/// Bridges the right-click "Open <foo>.md in viewer" menu item into a
/// MarkdownViewer.app launch. Falls back to the system default opener if
/// the bundle is missing or refuses to launch.
final class OpenInMarkdownViewerAction: NSObject {
    let path: String
    init(path: String) { self.path = path }
    @objc func handle(_ sender: Any?) {
        let fileURL = URL(fileURLWithPath: path)
        let appURL = URL(fileURLWithPath: "/Applications/MarkdownViewer.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            let cfg = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: cfg) { _, err in
                if err != nil {
                    DispatchQueue.main.async { NSWorkspace.shared.open(fileURL) }
                }
            }
        } else {
            NSWorkspace.shared.open(fileURL)
        }
    }
}

/// Pulls .md path candidates out of a free-form chat message and returns
/// the ones that resolve to an existing file on disk. Used by the
/// SelectableMessageView right-click menu to power "Open in viewer".
enum MarkdownPathDetector {
    /// Path-like token ending in `.md`. Either rooted (`/`, `~`, `./`,
    /// `../`) or a simple word path (`docs/foo.md`, `MEMORY.md`). Stops at
    /// whitespace, quotes, parens, angle brackets, backticks.
    private static let pattern: String = #"(?:\.{1,2}/|/|~/?)?[\w./\-]*\.md\b"#

    static func paths(in text: String, sessionWorkingDir: String?) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsText = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen = Set<String>()
        var out: [String] = []
        let fm = FileManager.default
        let roots = candidateRoots(sessionWorkingDir: sessionWorkingDir)

        let trimChars = CharacterSet(charactersIn: ",;:!?\"'`)]}>")
        for m in matches {
            var raw = nsText.substring(with: m.range)
            raw = raw.trimmingCharacters(in: trimChars)
            // A bare `.md` extension with no name in front isn't a path.
            if raw.isEmpty || raw == ".md" { continue }
            for resolved in resolve(raw, roots: roots) {
                let std = (resolved as NSString).standardizingPath
                if fm.fileExists(atPath: std), !seen.contains(std) {
                    seen.insert(std)
                    out.append(std)
                    break
                }
            }
        }
        // Cap results so a giant message can't produce a 50-item submenu.
        return Array(out.prefix(15))
    }

    private static func candidateRoots(sessionWorkingDir: String?) -> [String] {
        var roots: [String] = []
        if let wd = sessionWorkingDir, !wd.isEmpty { roots.append(wd) }
        let home = NSHomeDirectory()
        roots.append(home)
        roots.append("\(home)/Documents")
        roots.append("\(home)/.claude")
        roots.append("\(home)/.claude/projects/-Applications-ClaudeElite-app/memory")
        return roots
    }

    private static func resolve(_ raw: String, roots: [String]) -> [String] {
        if raw.hasPrefix("/") { return [raw] }
        if raw.hasPrefix("~") { return [(raw as NSString).expandingTildeInPath] }
        var stripped = raw
        if stripped.hasPrefix("./") { stripped.removeFirst(2) }
        return roots.map { ($0 as NSString).appendingPathComponent(stripped) }
    }
}

/// Remove ANSI control / color sequences so NSTextView doesn't display the raw
/// escape codes.
private func stripAnsi(_ s: String) -> String {
    guard let re = try? NSRegularExpression(pattern: "\u{001B}\\[[0-9;]*[A-Za-z]", options: []) else { return s }
    let range = NSRange(s.startIndex..<s.endIndex, in: s)
    return re.stringByReplacingMatches(in: s, range: range, withTemplate: "")
}
