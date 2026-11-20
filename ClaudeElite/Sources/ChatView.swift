import SwiftUI
import AppKit

/// Chat view: user messages as iMessage-blue bubbles (right),
/// assistant text as monospace terminal blocks (left), tool calls as
/// collapsible amber cards, tool results as collapsible mono output.
struct ChatView: View {
    @Bindable var session: ClaudeSession
    @Bindable var prefs = AppPrefs.shared
    @Bindable var composerStore = ComposerStore.shared
    @State private var composerText: String = ""
    /// Snapshot of composer text taken when iPhone voice dictation begins, so
    /// each cumulative partial transcript replaces only the dictated region.
    @State private var voiceDictationBase: String?
    /// The exact composer string we last wrote from a dictation partial. If the
    /// live composer no longer matches it, the user hand-edited the dictated
    /// text — from then on we must not overwrite their correction.
    @State private var voiceLastSet: String?
    /// The previous cumulative transcript from the recognizer, so after a manual
    /// edit we can append only what it newly added instead of replacing.
    @State private var voiceLastTranscript: String = ""
    /// Sticky once the user edits mid-dictation: stop trusting the recognizer's
    /// revisions of the shown text and only append its new words.
    @State private var voiceEdited: Bool = false
    /// Non-nil for the window right after a send-while-still-recording. Holds the
    /// cumulative transcript that was just sent. The recognizer's transcript
    /// reset (resetTranscriptForSend) is async on the audio queue, so a partial
    /// already in flight can land after the composer was cleared and carry the
    /// full just-sent transcript. While this is set we strip that sent prefix
    /// from any incoming cumulative transcript so the sent words can't re-type
    /// themselves into the freshly-cleared composer; it clears the instant the
    /// recognizer emits a genuinely fresh (non-prefixed) utterance.
    @State private var voiceSentPrefix: String?
    @State private var autoScroll: Bool = true

    @State private var slashSelection: Int = 0
    /// Active typed-ticket-id mention picker state. Non-nil while the user
    /// is mid-token on a "BUG-…" / "FEAT-…" / etc. mention so the dropdown
    /// can offer matching tickets and replace the partial token on pick.
    @State private var ticketMention: TicketMentionMatch?
    @State private var showingFileTimeline = false
    @State private var showingJumpPopover = false
    @State private var mdExportToast = false
    /// Smart-ticket suggestion: cached classifier output for the current
    /// composer text. Recomputed on every keystroke (sub-ms).
    @State private var ticketSuggestion: SmartTicketSuggest.Suggestion?
    /// User clicked × on the banner — suppress until the draft is materially
    /// edited (we re-arm when text changes by more than a few chars).
    /// Length of `composerText` (in UTF-16 units) at the moment the user
    /// dismissed the smart-ticket suggestion banner. Used to decide whether
    /// to re-show the banner without doing an O(N) string comparison on
    /// every body re-evaluation. Banner stays hidden while the composer
    /// length matches; on > 6-unit divergence the onChange handler clears
    /// this and the banner re-arms.
    @State private var suggestionDismissedAtLength: Int?
    /// Single sheet state for both the heuristic preview and the AI-drafted
    /// preview. Stacking two `.sheet(isPresented:)` modifiers on the same view
    /// is unreliable on macOS SwiftUI — only one fires consistently — so we
    /// drive both off one `.sheet(item:)`.
    @State private var activeTicketSheet: ActiveTicketSheet?
    /// Generation-via-Claude state — the user clicked "Generate ticket from
    /// prompt", we sent it as a wrapped user message, and we're now waiting
    /// for the assistant reply so we can parse + present.
    @State private var generationUserEventId: UUID?
    @State private var generationOriginalPrompt: String = ""
    @State private var aiDraftedSuggestion: SmartTicketSuggest.Suggestion?
    /// Coalesces per-keystroke side effects (composer persistence, ticket
    /// classifier, ticket-mention regex) into a single deferred run. Without
    /// this every keypress synchronously invalidated `ComposerStore` observers
    /// and re-ran the regex classifier — both of which forced ChatView's body
    /// to re-evaluate the entire transcript and froze long threads.
    @State private var composerDebounceTask: Task<Void, Never>?

    /// The sheet carries its suggestion as an associated value so the body
    /// always has a draft to render. Storing the draft only in a separate
    /// @State produced a race where SwiftUI evaluated the sheet body before
    /// both `activeTicketSheet` and the draft state had propagated, leaving
    /// the inner content as `Color.clear` inside a 480x540 panel — the
    /// "tiny frozen panel" the user saw after auto-generating a ticket.
    enum ActiveTicketSheet: Identifiable {
        case heuristic(SmartTicketSuggest.Suggestion)
        case aiDraft(SmartTicketSuggest.Suggestion)
        var id: String {
            switch self {
            case .heuristic: return "heuristic"
            case .aiDraft: return "aiDraft"
            }
        }
    }
    @Bindable private var bookmarks = BookmarksStore.shared
    @Bindable private var guestStore = GuestStore.shared
    /// Active "Get Agent" invocation for this session — non-nil while the
    /// sheet is open. Drives `.sheet(item:)` so the sheet body always has a
    /// concrete invocation to render.
    @State private var activeGuestInvocation: GuestInvocation?

    private var hasStarred: Bool {
        session.events.contains(where: { bookmarks.isBookmarked($0.id) })
    }

    private func scrollToEvent(_ id: UUID) {
        NotificationCenter.default.post(name: .scrollToEvent, object: nil,
                                        userInfo: ["eventId": id])
    }

    /// True when the composer draft has any attachment kind (images,
    /// snippets, pasted text, link previews, quoted message). Used by
    /// the Generate-from-Prompt pill so attachment-only drafts can drive
    /// ticket generation without requiring typed body text.
    private func draftHasAttachments(_ sessionId: UUID) -> Bool {
        let d = composerStore.draft(for: sessionId)
        return !d.imagePaths.isEmpty || !d.snippets.isEmpty
            || !d.pastedTexts.isEmpty || !d.linkPreviews.isEmpty
            || d.quoted != nil
    }

    private func sendPayload(_ text: String) {
        // Kill any pending debounced draft write first — otherwise it fires
        // ~250ms after clearDraft below and rewrites the just-sent text back
        // into the store, resurrecting the draft (and re-serving it to the phone).
        composerDebounceTask?.cancel()
        composerDebounceTask = nil
        var draft = composerStore.draft(for: session.id)
        draft.text = text
        // Snapshot sticky tickets into the draft so they render into the prompt
        // with enough context that Claude can treat the whole turn as ticket work.
        draft.tickets = TicketStore.shared.stickyIds(for: session.id)
            .compactMap { TicketStore.shared.ticket(id: $0) }
            .map { t -> TicketRef in
                let s = TicketStore.shared.stats(for: t.id)
                let links = TicketStore.shared.linkedEvents(for: t.id)
                var evidence: [String] = []
                for l in links where l.role == "user" {
                    evidence.append(contentsOf: TicketStore.extractAttachmentPaths(for: l.eventId))
                }
                return TicketRef(
                    id: t.id,
                    shortId: t.shortId,
                    title: t.title,
                    kind: t.kind.rawValue,
                    status: t.status.rawValue,
                    priority: t.priority.rawValue,
                    description: t.description,
                    messageCount: s.messageCount,
                    evidencePaths: Array(Set(evidence)).sorted(),
                    openedAt: t.createdAt
                )
            }
        let payload = draft.rendered()
        // Capture voice/draft telemetry before the draft is cleared so it can
        // ride along with the sent message's footer.
        let startedAt = draft.startedAt
        let tel = NativeDictation.shared.consumeVoiceTelemetry(for: session.id)
        composerStore.clearDraft(for: session.id)
        composerText = ""
        resetVoiceDictationState()
        session.send(payload, voiceSeconds: tel.voice, listenSeconds: tel.listen,
                     draftStartedAt: startedAt)
        SessionStore.shared.ensureSession(session)
    }

    /// Clear the live-dictation reconciliation bookkeeping. Called whenever the
    /// composer is emptied by a send, so a still-running recognizer's next
    /// cumulative transcript starts a fresh region instead of re-typing sent text.
    private func resetVoiceDictationState() {
        voiceDictationBase = nil
        voiceLastSet = nil
        voiceLastTranscript = ""
        voiceEdited = false
    }

    /// The suffix of `next` beyond the point where it first diverges from `prev`.
    /// When the recognizer's transcript grows by appending words (the common
    /// case at a word boundary), this is exactly the newly-recognized text; used
    /// to fold new dictation onto a composer the user has hand-edited without
    /// clobbering their correction.
    private func voiceAppendedTail(_ prev: String, _ next: String) -> String {
        var i = prev.startIndex, j = next.startIndex
        while i < prev.endIndex, j < next.endIndex, prev[i] == next[j] {
            prev.formIndex(after: &i); next.formIndex(after: &j)
        }
        return String(next[j...])
    }

    private var sessionTitle: String {
        SessionStore.shared.sessions.first(where: { $0.id == session.id })?.title ?? session.title
    }

    /// Project this session lives in — explicit binding wins over a
    /// cwd-based fallback. Drives ticket-mention search scope.
    private var sessionProjectId: UUID? {
        SessionStore.shared.sessions.first(where: { $0.id == session.id })?.projectId
            ?? ProjectStore.shared.projectForCwd(session.workingDir)?.id
    }

    /// Replace the partial mention token with the resolved ticket's shortId
    /// and auto-attach it to the session so the rendered prompt carries the
    /// full ticket context.
    private func pickTicketMention(ticket: TicketStore.Ticket, match: TicketMentionMatch) {
        var t = composerText
        // Re-detect against the current text — `match.tokenRange` was sliced
        // from the buffer at match time; if the user typed during the open
        // popover the indices may be stale.
        if let live = TicketMentionDetector.detect(in: t) {
            t.replaceSubrange(live.tokenRange, with: ticket.shortId + " ")
        } else {
            if !t.isEmpty && !t.hasSuffix(" ") { t += " " }
            t += ticket.shortId + " "
        }
        composerText = t
        ticketMention = nil
        TicketStore.shared.stick(ticket.id, to: session.id)
    }

    /// Walks at most leading-whitespace + first-token length characters so
    /// it stays cheap when the composer is large. The prior implementation
    /// called `trimmingCharacters` and `split` on the entire buffer, which
    /// were each O(N) per body re-evaluation.
    private var firstNonSpaceToken: Substring? {
        var idx = composerText.startIndex
        while idx < composerText.endIndex,
              composerText[idx].isWhitespace || composerText[idx].isNewline {
            idx = composerText.index(after: idx)
        }
        guard idx < composerText.endIndex else { return nil }
        var endIdx = composerText.index(after: idx)
        while endIdx < composerText.endIndex,
              !composerText[endIdx].isWhitespace,
              !composerText[endIdx].isNewline {
            endIdx = composerText.index(after: endIdx)
        }
        return composerText[idx..<endIdx]
    }

    private var showingSlashDropdown: Bool {
        // Show the terminal command-picker when the first token looks like a
        // slash command, not a file path. `/portfolio`, `/commit -m "x"` yes;
        // `/Applications/ClaudeElite.app`, `/Users/foo/bar`, `/tmp/x.txt` no.
        guard let token = firstNonSpaceToken, token.first == "/" else { return false }
        guard Self.looksLikeCommand(String(token)) else { return false }
        // When the token doesn't resolve to any known command, get out of the
        // way — the user is typing something slash-prefixed (`/networks`,
        // `/foo`) that just happens to start with `/` and will be sent as a
        // plain prompt. Showing a stuck "no matches" picker with no dismiss
        // key traps the user.
        return !slashMatches.isEmpty
    }

    /// True when `/foo-bar` / `/foo_bar` / `/foo.bar?`; false when the token
    /// looks like an absolute filesystem path.
    static func looksLikeCommand(_ token: String) -> Bool {
        guard token.hasPrefix("/"), token.count > 1 else { return false }
        let body = String(token.dropFirst())
        // Any second slash → it's a path.
        if body.contains("/") { return false }
        // Common path extensions / known system prefixes that are never commands.
        let pathish = [".app", ".txt", ".md", ".json", ".log", ".png", ".jpg", ".sh", ".plist"]
        for suffix in pathish where body.lowercased().hasSuffix(suffix) { return false }
        // Commands are ASCII identifiers + `-` / `_` / `.` — reject tokens
        // with characters that only paths would have.
        for ch in body {
            if !(ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".") {
                return false
            }
        }
        return true
    }

    private var slashMatches: [SlashCommand] {
        guard let token = firstNonSpaceToken else { return [] }
        return SlashCommands.filtered(String(token))
    }

    // Split into three pieces: Swift 6.4's type checker gives up on the
    // single ~500-line modifier chain this used to be.
    private var bodyBase: some View {
        VStack(spacing: 0) {
            // Session toolbar — file-changes, jump-to-bookmark, export.
            ChatToolbar(
                session: session,
                autoScroll: $autoScroll,
                onToggleFileTimeline: { showingFileTimeline.toggle() },
                onToggleJumpPopover: { showingJumpPopover.toggle() },
                onExportMarkdown: {
                    SessionMarkdown.copy(session, title: sessionTitle)
                    mdExportToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { mdExportToast = false }
                },
                showingFileTimeline: $showingFileTimeline,
                showingJumpPopover: $showingJumpPopover,
                onJumpEvent: { scrollToEvent($0) },
                onGetAgent: {
                    activeGuestInvocation = guestStore.open(for: session.id)
                }
            )

            // Pinned starred-messages strip — sticky horizontal row of this
            // session's bookmarks for one-click jumps.
            if hasStarred {
                PinnedMessagesBar(session: session, onJump: { scrollToEvent($0) })
            }

            // Multi-select toolbar — appears only when messages are selected.
            MessageSelectionBar(sessionId: session.id)

            // Messages scroll — extracted so composer-side @State (composerText,
            // ticketSuggestion, ticketMention) can no longer invalidate the
            // transcript. The transcript view's stored properties don't
            // change per keystroke, so SwiftUI skips re-evaluating its body
            // when the parent body re-renders. Chip / picked-list submissions
            // route back via `transcriptDidPickChip` notification so no
            // closure capturing parent @State has to be passed down.
            ChatTranscriptView(
                session: session,
                autoScroll: $autoScroll,
                sessionTitle: sessionTitle,
                showMdExportToast: mdExportToast
            )
            .id(session.id)

            // Slash command terminal dropdown (appears above the composer when
            // the user is typing `/...`)
            if showingSlashDropdown {
                SlashDropdown(
                    filter: slashFilter,
                    selection: $slashSelection,
                    commands: slashMatches,
                    onPick: { cmd in runPickedCommand(cmd) }
                )
            }

            // Typed-ticket mention dropdown — pops up while the user is
            // mid-token on a "BUG-…" / "FEAT-…" reference. Picking inserts
            // the full shortId into the composer.
            if let m = ticketMention {
                TicketMentionDropdown(
                    match: m,
                    projectId: sessionProjectId,
                    onPick: { ticket in pickTicketMention(ticket: ticket, match: m) }
                )
            }

            // Live status — shows continuously while claude is working so
            // the UI never looks frozen during long tool chains.
            if session.isStreaming {
                LiveStatusBar(session: session)
            }

            // Queued drafts (those waiting for turn-end auto-send)
            QueuedDraftsView(sessionId: session.id, onEdit: { editQueued($0) })

            Divider().overlay(Theme.divider)

            // Reply-to block + snippet chips + image thumbnails above the input.
            ComposerAttachmentsView(sessionId: session.id)

            // Image-generation controls — visible only when this thread's guest
            // is a local image model (Qwen-Image / FLUX). Lets the prompt in the
            // composer drive size / steps / seed / CFG for the next generation.
            ImageGenControlsBar(session: session)

            // Ticket chips — sticky across messages until removed.
            TicketComposerChipStrip(session: session)

            // Smart ticket suggestion — classifier scans the live draft and
            // proposes a ticket so the first send can already be tagged.
            if let s = ticketSuggestion,
               suggestionDismissedAtLength != (composerText as NSString).length {
                SmartTicketSuggestionBanner(
                    suggestion: s,
                    projectName: ProjectStore.shared
                        .project(for: SessionStore.shared.sessions
                            .first(where: { $0.id == session.id })?.projectId ?? UUID())?.name
                        ?? ProjectStore.shared.projectForCwd(session.workingDir)?.name,
                    onCreate: { createSuggestedTicket(s) },
                    onPreview: { activeTicketSheet = .heuristic(s) },
                    onDismiss: { suggestionDismissedAtLength = (composerText as NSString).length }
                )
            }

            // "Generate ticket from prompt" pill — visible whenever the
            // composer holds enough text OR has any attachments. Asks
            // Claude to draft a richer ticket than the heuristic banner
            // can; both the seed message and Claude's reply get
            // retroactively tagged on accept.
            if (composerText as NSString).length >= 12
                || draftHasAttachments(session.id)
                || generationUserEventId != nil {
                HStack {
                    GenerateTicketPill(
                        isWaiting: generationUserEventId != nil,
                        action: { startTicketGeneration() }
                    )
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 2)
            }

            // Composer — image drops are intercepted by FocusableTextView so
            // file paths never land as text. A SwiftUI .onDrop fallback
            // catches drops that miss the text view (e.g. on the surrounding
            // padding / send button area).
            ComposerBar(
                text: $composerText,
                isStreaming: session.isStreaming,
                sessionId: session.id,
                queueCount: composerStore.queueCount(for: session.id),
                hasAttachments: {
                    let d = composerStore.draft(for: session.id)
                    return !d.imagePaths.isEmpty || !d.snippets.isEmpty
                        || !d.pastedTexts.isEmpty || !d.linkPreviews.isEmpty
                        || d.quoted != nil
                }(),
                onSubmit: { submitOrRunCommand() },
                onQueue: { enqueueCurrent() },
                onCancel: { session.cancel() },
                onImageDrop: { paths in
                    // Stage each dropped file into ClaudeElite's own
                    // container so later re-renders don't trigger macOS's
                    // "access data from other apps" TCC prompt.
                    let staged = paths.map { p -> String in
                        ComposerImageDrop.stage(url: URL(fileURLWithPath: p))
                    }
                    composerStore.mutate(session.id) { $0.imagePaths.append(contentsOf: staged) }
                },
                onTextPaste: { text, capture in
                    // 1) Single pasted URL → rich link preview attachment.
                    if let urlString = LinkPasteDetector.detectSingleURL(text) {
                        let attachment = LinkPreviewAttachment(url: urlString)
                        let attachmentId = attachment.id
                        let sessionId = session.id
                        composerStore.mutate(sessionId) { $0.linkPreviews.append(attachment) }
                        LinkPreviewFetcher.fetch(id: attachmentId, urlString: urlString) { fetched in
                            composerStore.mutate(sessionId) { d in
                                if let idx = d.linkPreviews.firstIndex(where: { $0.id == attachmentId }) {
                                    d.linkPreviews[idx] = fetched
                                }
                            }
                        }
                        return true
                    }
                    // 2) Multi-line log / JSON / stack trace / code dump → text attachment.
                    //    Provenance preference: clipboard-supplied source URL
                    //    (Chrome's `org.chromium.source-url` etc.) > URL the
                    //    user pasted on its own line as part of the snippet.
                    let (body, extractedURL) = PastedTextDetector.extractLeadingOrTrailingURL(text)
                    guard let kind = PastedTextDetector.classify(body) else { return false }
                    let webURL = capture.sourceURL ?? extractedURL
                    // When the snippet came from a webpage, the origin IS the
                    // URL — don't auto-stamp it with the active project / app
                    // view. Leaving them empty lets `originLabel` surface the
                    // host (e.g. "chatgpt.com") in the chip and prompt header.
                    let isWebSource = capture.sourceURL != nil
                    let projName = isWebSource ? "" :
                        (ProjectStore.shared
                            .project(for: SessionStore.shared.sessions
                                .first(where: { $0.id == session.id })?.projectId ?? UUID())?.name
                         ?? ProjectStore.shared.projectForCwd(session.workingDir)?.name
                         ?? "Unknown")
                    let viewN = isWebSource ? "" : (kind == .log ? "Console" : "")
                    let block = PastedTextBlock(
                        content: body,
                        type: kind.rawValue,
                        projectName: projName,
                        viewName: viewN,
                        sourceURL: webURL,
                        sourceTitle: capture.sourceTitle,
                        sourceApp: capture.sourceApp,
                        createdAt: capture.capturedAt
                    )
                    composerStore.mutate(session.id) { $0.pastedTexts.append(block) }
                    return true
                }
            )
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                ComposerImageDrop.handleDrop(providers: providers, sessionId: session.id, store: composerStore)
            }
        }
        // Drop-anywhere-in-the-chat: any file dropped on the messages scroll,
        // toolbar, or empty area also attaches to the live draft.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            ComposerImageDrop.handleDrop(providers: providers,
                                         sessionId: session.id,
                                         store: composerStore)
        }
        .onReceive(NotificationCenter.default.publisher(for: .insertIntoComposer)) { note in
            guard let text = note.userInfo?["text"] as? String else { return }
            if composerText.isEmpty { composerText = text }
            else { composerText += (composerText.hasSuffix(" ") ? "" : " ") + text }
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteVoiceDictation)) { note in
            // iPhone voice dictation streaming into THIS thread's composer.
            // The phone sends the whole cumulative transcript each partial, so
            // we snapshot the pre-dictation text on "begin" and replace the
            // dictation region on every update — yielding a live "typing" feel.
            guard let sid = note.userInfo?["sessionId"] as? UUID, sid == session.id,
                  let phase = note.userInfo?["phase"] as? String else { return }
            let text = note.userInfo?["text"] as? String ?? ""
            switch phase {
            case "begin":
                var base = composerText
                if !base.isEmpty && !base.hasSuffix(" ") { base += " " }
                voiceDictationBase = base
                voiceLastTranscript = ""
                voiceLastSet = nil
                voiceEdited = false
                voiceSentPrefix = nil
            case "partial", "final":
                // Just-sent-while-recording: the recognizer's own transcript reset
                // is async, so a partial still in flight carries the full sent
                // transcript. Strip that sent prefix so it can't re-type itself
                // into the cleared composer; keep only speech recognized after the
                // send. Once the recognizer emits a fresh (non-prefixed) utterance
                // — its post-send restart — drop the baseline and fall through.
                if let sent = voiceSentPrefix {
                    if text.hasPrefix(sent) {
                        let tail = String(text.dropFirst(sent.count))
                            .drop(while: { $0 == " " })
                        composerText = String(tail)
                        voiceLastSet = composerText
                        voiceLastTranscript = text
                        break
                    }
                    voiceSentPrefix = nil
                }
                // The recognizer sends the whole cumulative transcript each time.
                // If "begin" was missed (e.g. the thread focused just after dictation
                // started) voiceDictationBase is nil — establish it from the current
                // text on this first update so we don't re-append the full transcript.
                if voiceDictationBase == nil {
                    var base = composerText
                    if !base.isEmpty && !base.hasSuffix(" ") { base += " " }
                    voiceDictationBase = base
                    voiceLastTranscript = ""
                    voiceLastSet = nil
                    voiceEdited = false
                }
                // If the composer no longer matches what we last wrote, the user
                // hand-corrected the dictated text. This latches for the REST of the
                // dictation session (not just this utterance): from now on we only
                // fold in words the recognizer has NEWLY added and never rewrite the
                // body the user edited — so a hand-fixed word can't be reverted when a
                // later utterance re-emits the (stale) cumulative transcript.
                if let last = voiceLastSet, composerText != last { voiceEdited = true }
                if voiceEdited {
                    let addition = voiceAppendedTail(voiceLastTranscript, text)
                    if !addition.isEmpty { composerText += addition }
                } else {
                    composerText = (voiceDictationBase ?? "") + text
                }
                voiceLastSet = composerText
                voiceLastTranscript = text
                // NB: deliberately DO NOT tear down edit-tracking on "final". In
                // continuous dictation "final" fires at every speech pause; resetting
                // here is exactly what let the next utterance overwrite a hand-
                // corrected word. State is reset only on a fresh "begin", "cancel", or
                // when the message is sent (see .remoteComposerSubmit and send()).
            case "cancel":
                if let b = voiceDictationBase { composerText = b }
                voiceDictationBase = nil
                voiceLastSet = nil
                voiceLastTranscript = ""
                voiceEdited = false
                voiceSentPrefix = nil
            default: break
            }
        }
        .modifier(RemoteDraftAdopting(sessionId: session.id, composerText: $composerText,
                                      voiceActive: voiceDictationBase != nil))
        .onReceive(NotificationCenter.default.publisher(for: .remoteComposerSubmit)) { note in
            guard let sid = note.userInfo?["sessionId"] as? UUID, sid == session.id else { return }
            voiceDictationBase = nil
            voiceLastSet = nil
            voiceLastTranscript = ""
            voiceEdited = false
            let interrupt = note.userInfo?["interrupt"] as? Bool ?? false
            if session.isStreaming && !interrupt {
                // Don't talk over Claude — park the dictated message in the
                // queue; it flushes when the current turn finishes. Mirrors the
                // Mac's own Enter-while-streaming behavior.
                enqueueCurrent()
            } else if session.isStreaming && interrupt {
                // Park the dictated message, then stop the current turn. The
                // queue-drain ships it once the process has actually exited, so
                // we never race a still-terminating turn against a fresh spawn.
                enqueueCurrent()
                session.cancel()
            } else {
                submitOrRunCommand()
            }
        }
    }

    private var bodyObservers: some View {
        bodyBase
        .onChange(of: composerText) { _, newVal in
            slashSelection = 0
            // Re-arm dismissal once the user has materially diverged from
            // the length they originally dismissed against. Length-only
            // (UTF-16) keeps this O(1); the prior version compared the
            // full dismissed string against the live text on every
            // keystroke.
            if let dlen = suggestionDismissedAtLength,
               abs((newVal as NSString).length - dlen) > 6 {
                suggestionDismissedAtLength = nil
            }
            // Defer the heavy per-keystroke work — store mutation (which
            // triggers @Observable invalidation across ChatView), classifier
            // regex sweep, and mention detector — until the user pauses
            // briefly. Keypress latency in long threads was dominated by
            // these three running synchronously every keystroke.
            composerDebounceTask?.cancel()
            let sid = session.id
            let snapshot = newVal
            composerDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                composerStore.mutate(sid) { $0.text = snapshot }
                ticketSuggestion = SmartTicketSuggest.classify(snapshot)
                ticketMention = TicketMentionDetector.detect(in: snapshot)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .attachTicketToDraft)) { note in
            // Inline ticket-mention chip in any message bubble was clicked —
            // attach the referenced ticket to the active session as sticky
            // context. Different sessions can route messages here too, so
            // honor the targetSession key when present.
            guard let id = note.userInfo?["ticketId"] as? UUID else { return }
            let target = note.userInfo?["targetSession"] as? UUID ?? session.id
            guard target == session.id else { return }
            TicketStore.shared.stick(id, to: session.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sendToGuestAgent)) { note in
            guard let target = note.userInfo?["sessionId"] as? UUID,
                  target == session.id,
                  let eventIds = note.userInfo?["eventIds"] as? [UUID],
                  let label = note.userInfo?["sourceLabel"] as? String else { return }
            let modelKey = note.userInfo?["modelKey"] as? String
            let userPrompt = note.userInfo?["userPrompt"] as? String
            let inv = guestStore.startOneShot(
                sessionId: target,
                eventIds: eventIds,
                sourceLabel: label,
                preferredModelKey: modelKey,
                additionalUserPrompt: userPrompt
            )
            activeGuestInvocation = inv
            // If the user pre-picked a model from the submenu, kick off the
            // request immediately so the picker stage is skipped end-to-end.
            if modelKey != nil {
                Task { await guestStore.run(inv, in: session) }
            }
        }
        .onChange(of: session.isStreaming) { _, streaming in
            if !streaming {
                drainQueue()
                // If we kicked off a Claude-drafted ticket, scan the latest
                // assistant text for the JSON block now that streaming has
                // settled. This is the cheapest moment to parse — the full
                // reply is committed and we don't poll mid-stream.
                if generationUserEventId != nil {
                    tryConsumeAIDraft()
                }
            }
        }
        .onChange(of: session.events.count) { _, _ in
            // Fallback: the assistant text event can land just after
            // isStreaming flips false (terminationHandler waits 150ms for
            // the tail reader to drain). Retry whenever events change while
            // a generation is armed and the sheet isn't already up.
            if !session.isStreaming
                && generationUserEventId != nil
                && activeTicketSheet?.id != "aiDraft" {
                tryConsumeAIDraft()
            }
        }
        .onChange(of: session.id) { oldId, newId in
            // Flush the previous session's in-flight typing before swapping
            // composers — otherwise the still-pending debounce would land
            // on the wrong session id and the original draft could be lost.
            composerDebounceTask?.cancel()
            composerDebounceTask = nil
            composerStore.mutate(oldId) { $0.text = composerText }
            // ChatView is reused across session switches (not keyed by
            // session.id), so onAppear only fires once. Re-point the remote
            // composer bridge here too, otherwise the iPhone keeps dictating
            // into whichever thread was focused when this view first appeared
            // — including when the user opens a brand-new, not-yet-sent thread.
            RemoteComposerBridge.shared.setActive(newId)
            // Per-event caches (chips, extras, turnCost, haikuRequestedFor)
            // live inside ChatTranscriptView and reset automatically because
            // the transcript carries `.id(session.id)` — a fresh session id
            // assigns it a new SwiftUI identity.
            composerText = composerStore.draft(for: newId).text
            ticketMention = TicketMentionDetector.detect(in: composerText)
        }
        .onReceive(NotificationCenter.default.publisher(for: .transcriptDidPickChip)) { note in
            // ChatTranscriptView posts this when a quick-reply chip or
            // pickable-list row is tapped. We dispatch the same `sendPayload`
            // path the in-line closures used to call directly. Routing
            // through a notification keeps the transcript view's stored
            // properties stable across parent re-evaluation, which is what
            // lets SwiftUI skip re-rendering the transcript on every
            // composer keystroke.
            guard let sid = note.userInfo?["sessionId"] as? UUID,
                  sid == session.id,
                  let text = note.userInfo?["text"] as? String else { return }
            sendPayload(text)
        }
    }

    var body: some View {
        bodyObservers
        .onAppear {
            RemoteComposerBridge.shared.setActive(session.id)
            composerText = composerStore.draft(for: session.id).text
            ticketSuggestion = SmartTicketSuggest.classify(composerText)
            // If the user navigated away mid-generation and came back after
            // streaming finished, the isStreaming onChange already fired on
            // a different view instance — reattempt here.
            let idleWithArmedDraft = !session.isStreaming && generationUserEventId != nil
            if idleWithArmedDraft && activeTicketSheet?.id != "aiDraft" {
                tryConsumeAIDraft()
            }
        }
        .onDisappear {
            // View teardown — debounced text might still be pending. Flush
            // synchronously so the draft survives the unmount.
            composerDebounceTask?.cancel()
            composerDebounceTask = nil
            composerStore.mutate(session.id) { $0.text = composerText }
        }
        .sheet(item: $activeTicketSheet) { which in
            let pid = SessionStore.shared.sessions
                .first(where: { $0.id == session.id })?.projectId
                ?? ProjectStore.shared.projectForCwd(session.workingDir)?.id
            Group {
                switch which {
                case .heuristic(let s):
                    TicketCreateSheet(
                        projectId: pid,
                        sessionAvailable: true,
                        initialKind: s.kind,
                        initialTitle: s.title,
                        initialDescription: s.description,
                        initialPriority: s.priority,
                        onCreate: { kind, title, desc, prio, sendStart in
                            finalizeSuggestedTicket(kind: kind, title: title,
                                                    description: desc, priority: prio,
                                                    projectId: pid,
                                                    sendStart: sendStart)
                            activeTicketSheet = nil
                        },
                        onCancel: { activeTicketSheet = nil }
                    )
                case .aiDraft(let s):
                    TicketCreateSheet(
                        projectId: pid,
                        sessionAvailable: true,
                        initialKind: s.kind,
                        initialTitle: s.title,
                        initialDescription: s.description,
                        initialPriority: s.priority,
                        onCreate: { kind, title, desc, prio, sendStart in
                            finalizeAIGeneratedTicket(kind: kind, title: title,
                                                      description: desc, priority: prio,
                                                      projectId: pid,
                                                      sendStart: sendStart)
                            activeTicketSheet = nil
                        },
                        onCancel: {
                            activeTicketSheet = nil
                            aiDraftedSuggestion = nil
                            generationUserEventId = nil
                            generationOriginalPrompt = ""
                        }
                    )
                }
            }
            .frame(width: 480, height: 540)
            .background(Theme.panelBg)
        }
        .sheet(item: $activeGuestInvocation) { inv in
            GetAgentSheet(invocation: inv, session: session)
                .onDisappear { activeGuestInvocation = nil }
        }
    }

    // MARK: - AI-driven ticket generation

    private func startTicketGeneration() {
        let prompt = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAttach = draftHasAttachments(session.id)
        guard (!prompt.isEmpty || hasAttach), generationUserEventId == nil else { return }
        let wrapped = AITicketGenerator.buildPrompt(prompt, hasAttachments: hasAttach)
        generationOriginalPrompt = prompt
        // Send through the normal pipeline so the user message lands in the
        // chat history just like any other turn. We snapshot the resulting
        // event id immediately afterward — session.send appends it
        // synchronously to events[] before spawning claude.
        sendPayload(wrapped)
        if let userEv = session.events.last(where: { $0.kind == .userMessage }) {
            generationUserEventId = userEv.id
        }
        // Safety timeout: tryConsumeAIDraft no longer clears state on parse
        // failure (it relies on the events.count fallback to retry). If
        // Claude never produces parseable JSON, the pill would stay in
        // "Drafting…" forever — bound that to 90s.
        let armedFor = generationUserEventId
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            if generationUserEventId == armedFor
                && activeTicketSheet?.id != "aiDraft" {
                generationUserEventId = nil
                generationOriginalPrompt = ""
            }
        }
    }

    private func tryConsumeAIDraft() {
        guard let userEvId = generationUserEventId,
              let userIdx = session.events.firstIndex(where: { $0.id == userEvId }) else {
            return
        }
        // Concatenate ALL assistant text blocks after the seed user message.
        // Claude's reply often comes in multiple text events (one per content
        // block) — the JSON fence may sit in any of them, not always the
        // last. Joining them lets the parser find the fence wherever it is.
        let after = session.events.suffix(from: session.events.index(after: userIdx))
        let combined = after
            .filter { $0.kind == .assistantText && !$0.text.isEmpty }
            .map { $0.text }
            .joined(separator: "\n\n")
        guard !combined.isEmpty else { return }
        guard let draft = AITicketGenerator.parseReply(combined) else {
            // Don't clear generation state on a transient miss. The streaming
            // tail can land just after isStreaming flips false, and the
            // events.count fallback re-fires this each time a new event
            // arrives. The safety timer in startTicketGeneration handles the
            // case where Claude never produces parseable JSON.
            return
        }
        // Hop to the next runloop tick before flipping the sheet state — if
        // any other sheet is mid-dismiss in this same tick, SwiftUI will
        // silently drop our presentation.
        DispatchQueue.main.async {
            aiDraftedSuggestion = draft
            activeTicketSheet = .aiDraft(draft)
        }
    }

    private func finalizeAIGeneratedTicket(kind: TicketStore.Kind, title: String,
                                           description: String,
                                           priority: TicketStore.Priority,
                                           projectId: UUID?,
                                           sendStart: Bool) {
        guard let pid = projectId,
              let userEvId = generationUserEventId else {
            generationUserEventId = nil
            return
        }
        let t = TicketStore.shared.createTicket(
            projectId: pid, kind: kind, title: title,
            description: description, priority: priority
        )
        // Retroactively attach BOTH messages — the prompt that seeded the
        // ticket and Claude's draft reply. Look up the reply id at accept
        // time (rather than caching at parse time) so any late-arriving
        // continuation tokens get picked up.
        var attaches: [(id: UUID, role: String)] = [(userEvId, "user")]
        if let userIdx = session.events.firstIndex(where: { $0.id == userEvId }) {
            let after = session.events.suffix(from: session.events.index(after: userIdx))
            if let reply = after.last(where: { $0.kind == .assistantText && !$0.text.isEmpty }) {
                attaches.append((reply.id, "assistant"))
            }
        }
        TicketStore.shared.attachEvents(attaches, sessionId: session.id, ticketIds: [t.id])
        TicketStore.shared.stick(t.id, to: session.id)
        // Clear all generation state.
        generationUserEventId = nil
        generationOriginalPrompt = ""
        aiDraftedSuggestion = nil
        ticketSuggestion = nil
        suggestionDismissedAtLength = (composerText as NSString).length
        if sendStart {
            session.send("Please start working on this ticket.")
        }
    }

    /// One-click path: skip the preview sheet, create immediately with the
    /// classifier's draft, attach it as sticky to this session so the
    /// pending message ships pre-tagged.
    private func createSuggestedTicket(_ s: SmartTicketSuggest.Suggestion) {
        let pid = SessionStore.shared.sessions
            .first(where: { $0.id == session.id })?.projectId
            ?? ProjectStore.shared.projectForCwd(session.workingDir)?.id
        finalizeSuggestedTicket(kind: s.kind, title: s.title,
                                description: s.description, priority: s.priority,
                                projectId: pid, sendStart: false)
    }

    private func finalizeSuggestedTicket(kind: TicketStore.Kind, title: String,
                                         description: String,
                                         priority: TicketStore.Priority,
                                         projectId: UUID?,
                                         sendStart: Bool) {
        guard let pid = projectId else { return }
        let t = TicketStore.shared.createTicket(
            projectId: pid, kind: kind, title: title,
            description: description, priority: priority
        )
        TicketStore.shared.stick(t.id, to: session.id)
        ticketSuggestion = nil
        suggestionDismissedAtLength = (composerText as NSString).length
        if sendStart {
            session.send("Please start working on this ticket.")
        }
    }

    private func enqueueCurrent() {
        composerDebounceTask?.cancel()
        composerDebounceTask = nil
        var draft = composerStore.draft(for: session.id)
        draft.text = composerText
        guard !draft.isEmpty else { return }
        composerStore.enqueue(draft, for: session.id)
        composerStore.clearDraft(for: session.id)
        composerText = ""
    }

    /// Pops a queued draft off the queue and loads it into the live
    /// composer for editing. Any current in-progress draft is pushed back
    /// onto the queue so nothing is lost.
    private func editQueued(_ id: UUID) {
        guard let popped = composerStore.popQueued(id: id, for: session.id) else { return }
        var current = composerStore.draft(for: session.id)
        current.text = composerText
        if !current.isEmpty {
            composerStore.enqueue(current, for: session.id)
        }
        var live = popped
        live.queuedAt = nil    // back to "live draft" status
        composerStore.set(live, for: session.id)
        composerText = live.text
    }

    private func drainQueue() {
        guard !session.isStreaming else { return }
        // Use a small delay so the UI shows "turn finished" before the next
        // send jumps in — feels less frantic.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard !session.isStreaming else { return }
            if let next = composerStore.dequeue(for: session.id) {
                session.send(next.rendered())
            }
        }
    }

    private var slashFilter: String {
        guard let token = firstNonSpaceToken, token.first == "/" else { return "" }
        return String(token.dropFirst())
    }

    private func insertCommand(_ cmd: SlashCommand) {
        var parts = composerText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if parts.isEmpty { parts.append(cmd.name) }
        else { parts[0] = cmd.name }
        composerText = parts.joined(separator: " ")
        if !composerText.hasSuffix(" ") { composerText += " " }
    }

    /// Submit flow. For slash commands we distinguish between "the user picked
    /// this command but the composer is still just the bare command name" (we
    /// may choose to pre-fill for editing) vs "the user hit Enter to actually
    /// send" (which should always ship the message to Claude unless the
    /// command is an app-level action like .openURL / .navigate / .action).
    private func submitOrRunCommand() {
        // Cancel any pending debounced draft write before we clear below, so it
        // can't fire afterwards and resurrect the just-sent text in the store.
        composerDebounceTask?.cancel()
        composerDebounceTask = nil
        // Sending while dictating: drop the transcript captured so far so the
        // just-sent words don't reappear on the next partial or the final flush
        // when the user presses Stop. Dictation keeps running from empty.
        if NativeDictation.shared.isRecording,
           NativeDictation.shared.activeSession == session.id {
            NativeDictation.shared.resetTranscriptForSend()
            voiceDictationBase = nil
            // The engine's transcript reset is async; a partial already in flight
            // still carries the just-sent transcript. Latch it as a strip prefix
            // so it can't re-type itself into the cleared composer (see the
            // .remoteVoiceDictation handler). Empty transcript → nothing to strip.
            voiceSentPrefix = voiceLastTranscript.isEmpty ? nil : voiceLastTranscript
        }
        // Fold the composer text with any pinned quote + snippet chips so the
        // model actually receives the referenced context.
        var draft = composerStore.draft(for: session.id)
        draft.text = composerText
        let rendered = draft.rendered()
        let trimmed = composerText.trimmingCharacters(in: .whitespaces)
        // Voice/draft telemetry, captured before any clear below. For a
        // send-while-recording (resetTranscriptForSend above) this snapshots the
        // seconds spoken so far and resets the count for the next message.
        let startedAt = draft.startedAt
        let tel = NativeDictation.shared.consumeVoiceTelemetry(for: session.id)

        if let first = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init),
           Self.looksLikeCommand(first),
           let cmd = SlashCommands.find(first) {
            switch cmd.behavior {
            case .openURL, .navigate, .action:
                _ = SlashRunner.run(cmd, fullInput: composerText, session: session)
                composerText = ""
                composerStore.clearDraft(for: session.id)
                return
            case .passthrough, .insert:
                composerText = ""
                composerStore.clearDraft(for: session.id)
                session.send(rendered, voiceSeconds: tel.voice, listenSeconds: tel.listen,
                             draftStartedAt: startedAt)
                SessionStore.shared.ensureSession(session)
                return
            }
        }

        composerText = ""
        composerStore.clearDraft(for: session.id)
        session.send(rendered, voiceSeconds: tel.voice, listenSeconds: tel.listen,
                     draftStartedAt: startedAt)
        SessionStore.shared.ensureSession(session)
    }

    /// User clicked a row in the dropdown.
    /// - App-level commands (openURL / navigate / action) execute instantly.
    /// - Everything else gets pre-filled so the user can add args, then
    ///   pressing Enter ships it.
    private func runPickedCommand(_ cmd: SlashCommand) {
        let trimmed = composerText.trimmingCharacters(in: .whitespaces)
        let tail: String = {
            guard let sp = trimmed.firstIndex(where: { $0.isWhitespace }) else { return "" }
            return String(trimmed[trimmed.index(after: sp)...]).trimmingCharacters(in: .whitespaces)
        }()
        switch cmd.behavior {
        case .openURL, .navigate, .action:
            let fullInput = tail.isEmpty ? cmd.name : "\(cmd.name) \(tail)"
            _ = SlashRunner.run(cmd, fullInput: fullInput, session: session)
            composerText = ""
        case .passthrough, .insert:
            composerText = tail.isEmpty ? "\(cmd.name) " : "\(cmd.name) \(tail)"
        }
    }
}

/// Slash dropdown — terminal-styled command picker that appears above the
/// composer while the user is typing `/...`. Uses the same row style as
/// the empty-state launcher so it feels like one coherent UI.
struct SlashDropdown: View {
    let filter: String
    @Binding var selection: Int
    let commands: [SlashCommand]
    let onPick: (SlashCommand) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Full command list — ScrollView inside TerminalCommandList handles
            // overflow, so the dropdown can show every match while staying
            // inside its 320pt budget.
            TerminalCommandList(
                filter: .constant(filter),
                selection: $selection,
                commands: commands,
                onPick: onPick,
                compact: true
            )
            .frame(height: 320)
        }
        .background(Theme.terminalBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
        .overlay(alignment: .topTrailing) {
            if commands.count > 12 {
                Text("\(commands.count) commands · ↑↓ to scroll")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.cardBg.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .padding(6)
            }
        }
    }
}



// MARK: - Transcript scroll view

/// Owns the messages ScrollView, the per-event chip / extras / turnCost
/// caches, the highlight-on-jump state, and the "Jump to latest" pill.
///
/// Pulled out of ChatView so composer-side `@State` (`composerText`,
/// `ticketSuggestion`, `ticketMention`, …) can no longer invalidate the
/// transcript. ChatView's body still re-evaluates on every keystroke, but
/// because this view's stored properties (`session` reference, `autoScroll`
/// binding, `sessionTitle` string, `showMdExportToast` bool) don't change
/// per keystroke, SwiftUI skips re-rendering the transcript body. Without
/// this split, typing in a long thread re-evaluated the ForEach over every
/// event each keystroke and froze the app.
///
/// Chip / picked-list submissions are dispatched via the
/// `.transcriptDidPickChip` notification rather than a closure passed in
/// from ChatView, so this view holds zero references to mutable parent
/// state.
struct ChatTranscriptView: View {
    @Bindable var session: ClaudeSession
    @Bindable var prefs = AppPrefs.shared
    @Binding var autoScroll: Bool
    let sessionTitle: String
    let showMdExportToast: Bool

    /// Regex chips cached per assistant event — keeps scroll performance
    /// stable and avoids recomputing on every redraw.
    @State private var chipsByEvent: [UUID: [QuickReply]] = [:]
    /// Pickable-list extras cached per assistant event.
    @State private var extrasByEvent: [UUID: QuickReplyExtras] = [:]
    /// Per-user-message turn cost badge cache. Recomputing this on every
    /// body re-evaluation forced a JSON parse of the matching `turnResult`
    /// per visible user row.
    @State private var turnCostByUser: [UUID: String] = [:]
    /// Last event id we issued a Haiku request for, to prevent dup work.
    @State private var haikuRequestedFor: UUID?
    /// Tracks whether the bottom of the scroll is in view (independent of
    /// the manual autoScroll toggle). Drives the "Jump to latest" pill.
    @State private var isAtBottom: Bool = true
    @State private var bottomTrackerTask: Task<Void, Never>?
    /// Event currently being flashed as the search/jump target. The border
    /// pulses for ~1.4s after navigation, then this clears.
    @State private var highlightedEventId: UUID?
    @State private var highlightClearTask: Task<Void, Never>?
    /// Whether we've done the one-time "settle to the bottom" pass for this
    /// session's transcript (the view is keyed by session.id, so this resets on
    /// every thread switch). Guards the multi-retry initial scroll that beats
    /// the LazyVStack lazy-measurement race — see `settleToBottom`.
    @State private var didInitialSettle = false

    /// Scroll to the bottom and re-assert it a few times as the LazyVStack
    /// finishes measuring its rows. A single `scrollTo` right after a whole
    /// session's history lands in one batch can settle in an un-measured region
    /// (the "blank panel" the user sees when a thread is opened programmatically
    /// by the cross-device focus sync); re-scrolling once heights are known
    /// corrects it without needing a manual scroll. All attempts are gated on
    /// `autoScroll`, so a user who scrolled up is never yanked back down.
    private func settleToBottom(_ proxy: ScrollViewProxy, initial: Bool) {
        guard autoScroll else { return }
        let delays: [TimeInterval] = initial ? [0, 0.2, 0.5, 0.9] : [0, 0.2]
        for d in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) {
                guard autoScroll else { return }
                proxy.scrollTo("__bottom", anchor: .bottom)
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(session.events.enumerated()), id: \.element.id) { idx, event in
                        EventRow(
                            event: event,
                            chips: chips(for: event),
                            extras: extras(for: event),
                            turnCost: turnCostText(forUserAt: idx),
                            onPickChip: { r in
                                NotificationCenter.default.post(
                                    name: .transcriptDidPickChip, object: nil,
                                    userInfo: ["sessionId": session.id, "text": r.text]
                                )
                            },
                            onSendPicked: { text in
                                NotificationCenter.default.post(
                                    name: .transcriptDidPickChip, object: nil,
                                    userInfo: ["sessionId": session.id, "text": text]
                                )
                            },
                            sourceSessionId: session.id,
                            sourceSessionTitle: sessionTitle,
                            activeSessionId: session.id
                        )
                            .id(event.id)
                            .modifier(SearchHighlightFlash(active: highlightedEventId == event.id))
                    }
                    if !session.partialAssistantText.isEmpty {
                        AssistantPartialRow(text: session.partialAssistantText)
                            .id("partial")
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("__bottom")
                        .onAppear {
                            bottomTrackerTask?.cancel()
                            bottomTrackerTask = nil
                            if !isAtBottom { isAtBottom = true }
                        }
                        .onDisappear {
                            bottomTrackerTask?.cancel()
                            bottomTrackerTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 600_000_000)
                                if !Task.isCancelled { isAtBottom = false }
                            }
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .background(Theme.terminalBg)
            .modifier(InitialBottomAnchorModifier())
            .onChange(of: session.events.count) { _, newCount in
                guard autoScroll else { return }
                // First time this session's events populate (async hydration
                // after a remote/cross-device navigation), do the retrying
                // settle pass; steady-state new messages just re-pin the bottom.
                let initial = !didInitialSettle && newCount > 0
                if initial { didInitialSettle = true }
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("__bottom", anchor: .bottom)
                    }
                    settleToBottom(proxy, initial: initial)
                }
            }
            .onChange(of: session.partialAssistantText) { _, _ in
                guard autoScroll else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo("__bottom", anchor: .bottom)
                }
            }
            .onChange(of: session.isStreaming) { _, streaming in
                if !streaming { maybeFetchHaikuForLatest() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // A thread opened by the phone via focus sync while the Mac
                // wasn't frontmost parks the transcript in an empty region —
                // AppKit drops proxy.scrollTo issued for a background app. Re-pin
                // to the bottom now that we're active (no-op if the user paused
                // autoScroll to read history).
                guard autoScroll else { return }
                settleToBottom(proxy, initial: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: .scrollToEvent)) { note in
                guard let id = note.userInfo?["eventId"] as? UUID else { return }
                autoScroll = false
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo(id, anchor: .center)
                }
                if (note.userInfo?["highlight"] as? Bool) == true {
                    highlightClearTask?.cancel()
                    if highlightedEventId == id {
                        highlightedEventId = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                            highlightedEventId = id
                        }
                    } else {
                        highlightedEventId = id
                    }
                    highlightClearTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if !Task.isCancelled { highlightedEventId = nil }
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !isAtBottom {
                    Button {
                        bottomTrackerTask?.cancel()
                        bottomTrackerTask = nil
                        isAtBottom = true
                        autoScroll = true
                        DispatchQueue.main.async {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo("__bottom", anchor: .bottom)
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                proxy.scrollTo("__bottom", anchor: .bottom)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 14))
                            Text("Jump to latest")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(
                            LinearGradient(colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.25), radius: 3, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isAtBottom)
            .overlay(alignment: .top) {
                if showMdExportToast {
                    Text("Copied session as Markdown")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.claudeOrange)
                        .clipShape(Capsule())
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showMdExportToast)
            .onAppear {
                maybeFetchHaikuForLatest()
                // Session hydrated with events already present: events.count
                // never transitions, so the onChange settle won't fire. Pin to
                // the bottom here (with retries) so a thread opened by the
                // cross-device focus sync doesn't paint blank.
                if !didInitialSettle && !session.events.isEmpty {
                    didInitialSettle = true
                    settleToBottom(proxy, initial: true)
                }
            }
        }
    }

    private func chips(for event: ChatEvent) -> [QuickReply] {
        guard prefs.quickRepliesEnabled, event.kind == .assistantText else { return [] }
        if let cached = chipsByEvent[event.id] { return cached }
        let extracted = QuickReplies.extractReplies(from: event.text)
        chipsByEvent[event.id] = extracted
        return extracted
    }

    private func extras(for event: ChatEvent) -> QuickReplyExtras? {
        guard prefs.quickRepliesEnabled, event.kind == .assistantText else { return nil }
        if let cached = extrasByEvent[event.id] { return cached }
        if let parsed = QuickReplies.extractDecisionGrid(from: event.text) {
            extrasByEvent[event.id] = parsed
            return parsed
        }
        if let parsed = QuickReplies.extractPickableList(from: event.text) {
            extrasByEvent[event.id] = parsed
            return parsed
        }
        return nil
    }

    private func turnCostText(forUserAt idx: Int) -> String? {
        guard session.events.indices.contains(idx),
              session.events[idx].kind == .userMessage else { return nil }
        let userId = session.events[idx].id
        if let cached = turnCostByUser[userId] {
            return cached.isEmpty ? nil : cached
        }
        for j in (idx + 1)..<session.events.count {
            let e = session.events[j]
            if e.kind == .userMessage { return nil }
            if e.kind == .turnResult {
                var parts: [String] = [e.text]
                var total = (e.statPromptTokens ?? 0) + (e.statResponseTokens ?? 0)
                          + (e.statCacheTokens ?? 0)
                if total == 0, let raw = e.raw, let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let usage = obj["usage"] as? [String: Any] {
                    let input = usage["input_tokens"] as? Int ?? 0
                    let output = usage["output_tokens"] as? Int ?? 0
                    let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                    let cacheWrite = usage["cache_creation_input_tokens"] as? Int ?? 0
                    total = input + output + cacheRead + cacheWrite
                }
                if total > 0 { parts.append(compactTokenCount(total) + " tok") }
                let badge = parts.joined(separator: " · ")
                turnCostByUser[userId] = badge
                return badge
            }
        }
        return nil
    }

    private func compactTokenCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    private func maybeFetchHaikuForLatest() {
        guard prefs.quickRepliesEnabled, prefs.quickRepliesHaikuFallback else { return }
        guard let last = session.events.last(where: { $0.kind == .assistantText }) else { return }
        if haikuRequestedFor == last.id { return }
        haikuRequestedFor = last.id
        if !chips(for: last).isEmpty { return }
        Task { [text = last.text, eid = last.id] in
            let remote = await QuickReplies.fetchHaikuReplies(for: text)
            await MainActor.run {
                if !remote.isEmpty { chipsByEvent[eid] = remote }
            }
        }
    }
}

// MARK: - Event row dispatcher

struct EventRow: View {
    let event: ChatEvent
    var chips: [QuickReply] = []
    var extras: QuickReplyExtras? = nil
    var turnCost: String? = nil
    var onPickChip: (QuickReply) -> Void = { _ in }
    var onSendPicked: (String) -> Void = { _ in }
    var sourceSessionId: UUID = UUID()
    var sourceSessionTitle: String = ""
    var activeSessionId: UUID = UUID()

    @Bindable private var selection = MessageSelectionStore.shared
    private var isSelectionMode: Bool { selection.isSelectionMode(in: activeSessionId) }
    private var isSelected: Bool { selection.isSelected(event.id, in: activeSessionId) }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            if isSelectionMode {
                MessageSelectionCircle(isSelected: isSelected, tint: Theme.claudeOrange)
                    .padding(.leading, 6)
                    .padding(.trailing, 10)
                    .transition(.asymmetric(
                        insertion: .move(edge: .leading).combined(with: .opacity),
                        removal: .move(edge: .leading).combined(with: .opacity)
                    ))
            }
            inner
                .frame(maxWidth: .infinity)
        }
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 8).fill(Theme.claudeOrange.opacity(0.08))
                : nil
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelectionMode {
                if NSEvent.modifierFlags.contains(.shift) {
                    selection.selectRange(to: event.id, in: activeSessionId)
                } else {
                    selection.toggle(event.id, in: activeSessionId)
                }
            }
        }
        .messageTicketActions(event: event, sessionId: activeSessionId)
        .animation(.spring(response: 0.3, dampingFraction: 0.78), value: isSelectionMode)
    }

    @ViewBuilder
    private var inner: some View {
        switch event.kind {
        case .userMessage:
            UserBubbleRow(
                event: event,
                turnCost: turnCost,
                sourceSessionId: sourceSessionId,
                sourceSessionTitle: sourceSessionTitle,
                activeSessionId: activeSessionId
            )
        case .assistantText:
            AssistantTextRow(
                event: event,
                chips: chips,
                extras: extras,
                onPickChip: onPickChip,
                onSendPicked: onSendPicked,
                sourceSessionId: sourceSessionId,
                sourceSessionTitle: sourceSessionTitle,
                activeSessionId: activeSessionId
            )
        case .assistantThinking:
            ThinkingBlockRow(event: event)
        case .toolUse:
            ToolUseRow(event: event)
        case .toolResult:
            ToolResultRow(event: event)
        case .systemInit:
            // A guest (local-model) turn emits its run stats as a systemInit
            // carrying structured stat fields — render it through the SAME
            // signature row as a Claude turn so both look identical. Ordinary
            // init lines (no stats) keep the plain notice styling.
            if event.statToolCalls != nil {
                TurnResultRow(event: event, activeSessionId: activeSessionId)
            } else {
                SystemNoticeRow(text: event.text, icon: "bolt.fill")
            }
        case .rateLimit:
            SystemNoticeRow(text: event.text, icon: "exclamationmark.triangle.fill")
        case .turnResult:
            TurnResultRow(event: event, activeSessionId: activeSessionId)
        case .error:
            ErrorRow(event: event)
        case .guestText:
            GuestTextRow(event: event,
                         sourceSessionId: sourceSessionId,
                         sourceSessionTitle: sourceSessionTitle,
                         activeSessionId: activeSessionId)
        }
    }
}

// MARK: - Guest agent reply (cross-model "Get Agent" event)

struct GuestTextRow: View {
    let event: ChatEvent
    var sourceSessionId: UUID = UUID()
    var sourceSessionTitle: String = ""
    var activeSessionId: UUID = UUID()

    @State private var hovering = false
    @Bindable private var bookmarks = BookmarksStore.shared

    private var model: GuestModel? {
        GuestModelCatalog.model(forKey: event.model ?? "")
    }
    private var displayName: String { model?.displayName ?? "Guest agent" }
    private var accent: Color { model?.accent ?? Theme.claudeOrange }
    private var avatar: String { model?.avatarSymbol ?? "person.crop.circle" }

    /// Image-gen replies lead with `@/abs/path.png` lines; split them off the
    /// caption so they render as a large inline image instead of raw text.
    private var parsedImages: (images: [String], body: String) {
        var images: [String] = []
        var i = 0
        let lines = event.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while i < lines.count, lines[i].hasPrefix("@/") {
            images.append(String(lines[i].dropFirst())); i += 1
        }
        if i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
        let body = i < lines.count ? lines[i...].joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (images, body)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ModelBrandLogo(providerId: model?.providerId ?? "", modelId: model?.id ?? "",
                           fallbackSymbol: avatar, accent: accent, size: 13)
                .frame(width: 22, height: 22)
                .background(accent.opacity(0.18))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(accent)
                    Text("guest · joined the thread")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                let p = parsedImages
                if !p.images.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(p.images, id: \.self) { GeneratedImageView(path: $0) }
                    }
                    .padding(.vertical, 2)
                }
                if !p.body.isEmpty {
                    SelectableMessageView(
                        text: p.body,
                        sourceSessionId: sourceSessionId,
                        sourceSessionTitle: sourceSessionTitle,
                        sourceTimestamp: event.timestamp,
                        isUser: false,
                        activeSessionId: activeSessionId,
                        eventId: event.id,
                        renderMarkdown: true
                    )
                    .padding(10)
                    .background(accent.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .stroke(accent.opacity(0.4), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                let visitURLs = VisitURLDetector.detect(in: p.body)
                if !visitURLs.isEmpty {
                    VisitURLChipBar(urls: visitURLs)
                }
            }
            Spacer(minLength: 4)
            MessageCopyButton(text: event.text, visible: hovering)
                .padding(.top, 2)
            MessageBookmarkButton(eventId: event.id,
                                  visible: hovering || bookmarks.isBookmarked(event.id))
                .padding(.top, 2)
        }
        .onHover { hovering = $0 }
    }
}

// MARK: - User (iMessage blue bubble, right aligned)

/// A very tall user bubble (huge paste, multi-thousand-line log dump) pushes
/// its row past the GPU's max texture size and the row renders as a black
/// rectangle until the user wiggles the outer scrollbar to invalidate the
/// tiles. Clamping the user-side rendered height (and embedding the
/// NSTextView in an NSScrollView via SelectableMessageView.maxRenderHeight)
/// keeps the layer tile-bounded so the compositor never trips. Only user
/// bubbles get capped — assistant text always renders at full intrinsic
/// height because hiding model output behind a tiny scroll well destroys
/// readability.
enum MessageHeightCap {
    /// Visible-height cap in points for an oversized user paste, or nil
    /// when the content is safe to render at full intrinsic height.
    static func cap(for text: String) -> CGFloat? {
        if text.utf8.count > 5_000 { return 100 }
        var newlines = 0
        for ch in text.utf8 {
            if ch == 0x0A {
                newlines += 1
                if newlines > 120 { return 100 }
            }
        }
        return nil
    }
}

/// Applies the right height constraint to a user bubble depending on
/// whether the content was over the cap. NSScrollView's lack of an
/// intrinsic size means a plain `.frame(maxHeight: cap)` would let SwiftUI
/// collapse the bubble all the way down to its `minHeight`, so the capped
/// case has to specify a fixed height.
struct UserBubbleHeightModifier: ViewModifier {
    let cap: CGFloat?
    func body(content: Content) -> some View {
        if let cap {
            content.frame(height: cap)
        } else {
            content.frame(minHeight: 22)
        }
    }
}

struct UserBubbleRow: View {
    let event: ChatEvent
    var turnCost: String? = nil
    var sourceSessionId: UUID = UUID()
    var sourceSessionTitle: String = ""
    var activeSessionId: UUID = UUID()

    /// Parses out the wire format produced by ComposerDraft.rendered():
    ///     @/abs/path/image1.png
    ///     @/abs/path/image2.jpg
    ///     <blank>
    ///     [link] https://…
    ///     [link] Title — https://…
    ///     <blank>
    ///     > **from …**
    ///     > quoted lines…
    ///     <blank>
    ///     actual user text
    private var parsed: (ticketBanner: String?, images: [String], quotes: [ParsedQuote], links: [LinkPreviewLineParser.Line], body: String) {
        let lines = event.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var images: [String] = []
        var i = 0

        // 1. Leading "[Ticket context]" banner — rendered as a collapsible
        // pill above the bubble so it's clearly visible without dominating.
        var banner: String? = nil
        if i < lines.count, lines[i].hasPrefix("[Ticket context]") {
            var bannerLines: [String] = [lines[i]]
            i += 1
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty { i += 1; break }
                if t.hasPrefix("•") || lines[i].hasPrefix("  ") {
                    bannerLines.append(lines[i])
                    i += 1
                } else {
                    break
                }
            }
            banner = bannerLines.joined(separator: "\n")
        }

        // 2. Leading @path attachment references (any file type).
        while i < lines.count, lines[i].hasPrefix("@/") {
            let path = String(lines[i].dropFirst())
            images.append(path)
            i += 1
        }
        if i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }

        // 3. One-or-more `>` quote blocks separated by blank lines.
        var quotes: [ParsedQuote] = []
        var currentBlock: [String] = []
        while i < lines.count, lines[i].hasPrefix("> ") || lines[i] == ">" {
            currentBlock.append(String(lines[i].drop(while: { $0 == ">" || $0 == " " })))
            i += 1
            if i < lines.count, !(lines[i].hasPrefix("> ") || lines[i] == ">") {
                quotes.append(ParsedQuote(lines: currentBlock))
                currentBlock.removeAll()
                if lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
            }
        }
        if !currentBlock.isEmpty { quotes.append(ParsedQuote(lines: currentBlock)) }

        let rawBody = lines[i..<lines.count].joined(separator: "\n")

        // 4. Lift `[link] <url>` / `[link] <title> — <url>` lines out of the
        // body so they render as rich preview cards instead of plain text.
        // Lines may appear before or interleaved with the user's typed text
        // depending on which composer attachments were attached.
        var links: [LinkPreviewLineParser.Line] = []
        var kept: [String] = []
        for line in rawBody.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let parsedLine = LinkPreviewLineParser.parse(line) {
                links.append(parsedLine)
            } else {
                kept.append(line)
            }
        }
        // Collapse runs of blank lines left behind once link lines were lifted.
        var cleaned: [String] = []
        var prevBlank = false
        for line in kept {
            let isBlank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if isBlank && prevBlank { continue }
            cleaned.append(line)
            prevBlank = isBlank
        }
        let body = cleaned.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (banner, images, quotes, links, body)
    }

    @State private var hovering = false
    @Bindable private var bookmarks = BookmarksStore.shared

    var body: some View {
        let p = parsed
        HStack(alignment: .top, spacing: 4) {
            Spacer(minLength: 40)
            MessageCopyButton(text: p.body.isEmpty ? event.text : p.body, visible: hovering)
                .padding(.top, 2)
            MessageBookmarkButton(eventId: event.id, visible: hovering || bookmarks.isBookmarked(event.id))
                .padding(.top, 2)
            VStack(alignment: .trailing, spacing: 4) {
                // Collapsible "ticket context sent" banner, when present.
                if let banner = p.ticketBanner {
                    TicketContextBanner(text: banner)
                }
                // Image thumbnails (iMessage-style, linked to the bubble).
                if !p.images.isEmpty {
                    BubbleImageRow(paths: p.images)
                }
                // Rich previews for any pasted-link attachments. Lifted out
                // of the body text so the user sees iMessage-style cards
                // instead of raw `[link] url` lines.
                if !p.links.isEmpty {
                    BubbleLinkPreviewRow(lines: p.links)
                }
                // Quoted reply pills — rendered above the bubble and visually
                // linked to it via a short vertical connector.
                ForEach(p.quotes.indices, id: \.self) { idx in
                    QuoteLinkedPill(quote: p.quotes[idx])
                }
                if !p.body.isEmpty {
                    let cap = MessageHeightCap.cap(for: p.body)
                    SelectableMessageView(
                        text: p.body,
                        sourceSessionId: sourceSessionId,
                        sourceSessionTitle: sourceSessionTitle,
                        sourceTimestamp: event.timestamp,
                        isUser: true,
                        activeSessionId: activeSessionId,
                        eventId: event.id,
                        font: NSFont.systemFont(ofSize: 13),
                        textColor: .white,
                        maxRenderHeight: cap
                    )
                    .frame(maxWidth: 520, alignment: .trailing)
                    .modifier(UserBubbleHeightModifier(cap: cap))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        LinearGradient(
                            colors: [Theme.userBubbleGradTop, Theme.userBubbleGradBot],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .clipShape(BubbleShape(isUser: true))
                    .shadow(color: .black.opacity(0.3), radius: 2, x: 0, y: 1)
                }
                HStack(spacing: 5) {
                    Spacer(minLength: 0)
                    // Ticket chips associated with this exact user message.
                    // The full "[Ticket context]" preamble still rides along
                    // in event.text so Claude sees it every turn.
                    let linked = ticketStore.tickets(forEvent: event.id)
                    if !linked.isEmpty {
                        ForEach(linked.prefix(3)) { t in
                            TicketChip(ticket: t, onRemove: nil, compact: true, onTap: {
                                NotificationCenter.default.post(
                                    name: .attachTicketToDraft, object: nil,
                                    userInfo: ["ticketId": t.id, "targetSession": activeSessionId]
                                )
                            })
                        }
                        if linked.count > 3 {
                            Text("+\(linked.count - 3)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                        }
                    }
                    if let voice = voiceMetaLabel {
                        HStack(spacing: 3) {
                            Image(systemName: "waveform")
                                .font(.system(size: 8))
                            Text(voice)
                                .font(.system(size: 9, design: .monospaced))
                        }
                        .foregroundColor(Theme.dimText)
                        .help(voiceMetaTooltip)
                    }
                    Text(shortTime(event.timestamp))
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                }
                .padding(.trailing, 4)
            }
        }
        .onHover { hovering = $0 }
    }

    /// Compact voice/draft footer beside the timestamp. Present only when the
    /// message was composed with dictation (voiceSeconds set). Shows spoken
    /// audio, then mic-open listening if it adds silence over the spoken time,
    /// then how long it sat as a draft if that's longer still.
    private var voiceMetaLabel: String? {
        guard let voice = event.voiceSeconds, voice > 0 else { return nil }
        var parts = ["\(fmtDur(voice)) spoken"]
        if let listen = event.listenSeconds, listen - voice > 1 {
            parts.append("\(fmtDur(listen)) mic")
        }
        if let draft = event.draftSeconds,
           draft - (event.listenSeconds ?? voice) > 1 {
            parts.append("\(fmtDur(draft)) draft")
        }
        return parts.joined(separator: " · ")
    }

    private var voiceMetaTooltip: String {
        var lines = ["Voice spoken: \(fmtDur(event.voiceSeconds ?? 0))"]
        if let listen = event.listenSeconds {
            lines.append("Mic listening: \(fmtDur(listen)) (incl. silence)")
        }
        if let draft = event.draftSeconds {
            lines.append("Draft lifetime: \(fmtDur(draft)) (first content → sent)")
        }
        return lines.joined(separator: "\n")
    }

    @Bindable private var ticketStore = TicketStore.shared
}

/// Compact duration: "8s", "1m 05s", "2m", "1h 03m".
private func fmtDur(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    if total < 60 { return "\(total)s" }
    if total < 3600 {
        let m = total / 60, s = total % 60
        return s == 0 ? "\(m)m" : "\(m)m \(String(format: "%02d", s))s"
    }
    let h = total / 3600, m = (total % 3600) / 60
    return m == 0 ? "\(h)h" : "\(h)h \(String(format: "%02d", m))m"
}

/// Collapsible pill that surfaces the "[Ticket context]" preamble Claude
/// received. Shown above the user bubble — a single tap expands to reveal
/// the full multi-line context.
struct TicketContextBanner: View {
    let text: String
    @State private var expanded = false

    private var firstLine: String {
        text.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? text
    }

    /// Count ticket bullets ("• …") for the summary label.
    private var ticketCount: Int {
        text.split(whereSeparator: { $0.isNewline })
            .filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("•") }
            .count
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button(action: { withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { expanded.toggle() } }) {
                HStack(spacing: 5) {
                    Image(systemName: "ticket.fill")
                        .font(.system(size: 9))
                    Text(ticketCount <= 1
                         ? "Ticket context sent to Claude"
                         : "Ticket context sent to Claude (\(ticketCount))")
                        .font(.system(size: 10, weight: .semibold))
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
                .foregroundColor(Theme.claudeOrange)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Theme.claudeOrange.opacity(0.12))
                .overlay(
                    Capsule().stroke(Theme.claudeOrange.opacity(0.35), lineWidth: 0.5)
                )
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .zIndex(1)

            if expanded {
                Text(text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: 520, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Theme.surfaceBg.opacity(0.85))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Theme.claudeOrange.opacity(0.25), lineWidth: 1)
                    )
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)),
                        removal: .opacity
                    ))
            }
        }
    }
}

/// iMessage-style inline row of attachment thumbnails above a user bubble.
/// Images render as previews; other file types as labeled cards. Clicking
/// any tile opens the lightbox with the full list so you can arrow between
/// attachments of the same message.
struct BubbleImageRow: View {
    let paths: [String]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(paths.enumerated()), id: \.offset) { idx, path in
                BubbleImage(path: path, allPaths: paths, index: idx)
            }
        }
        .frame(maxWidth: 520, alignment: .trailing)
    }
}

struct BubbleImage: View {
    let path: String
    var allPaths: [String] = []
    var index: Int = 0
    @State private var hovered = false

    private var isImage: Bool { ComposerImageDrop.isImagePath(path) }
    private var filename: String { (path as NSString).lastPathComponent }
    private var fileExt: String { (path as NSString).pathExtension.uppercased() }

    var body: some View {
        Group {
            if isImage, let img = NSImage(contentsOfFile: path) {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 140, height: 100)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.15), lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 2, x: 0, y: 1)
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Theme.surfaceBg)
                    .frame(width: 140, height: 100)
                    .overlay(
                        VStack(spacing: 4) {
                            Image(systemName: iconForExt(fileExt.lowercased()))
                                .font(.system(size: 24))
                                .foregroundColor(Theme.claudeOrange)
                            Text(fileExt.isEmpty ? "FILE" : fileExt)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.claudeOrange)
                            Text(filename)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(6)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { hovered = $0 }
        .scaleEffect(hovered ? 1.02 : 1)
        .animation(.easeInOut(duration: 0.1), value: hovered)
        .onTapGesture {
            let paths = allPaths.isEmpty ? [path] : allPaths
            LightboxController.shared.show(paths: paths, startIndex: min(index, paths.count - 1))
        }
        .help(path)
    }

    private func iconForExt(_ ext: String) -> String {
        switch ext {
        case "pdf": return "doc.richtext.fill"
        case "txt", "md", "markdown", "log", "json", "yaml", "yml", "toml": return "doc.text.fill"
        case "swift", "js", "ts", "py", "rb", "go", "rs", "java", "c", "cpp", "h", "m", "mm", "sh":
            return "chevron.left.forwardslash.chevron.right"
        case "mp4", "mov", "m4v", "avi", "mkv", "webm": return "film.fill"
        case "mp3", "wav", "aac", "m4a", "flac", "ogg": return "waveform"
        case "zip", "tar", "gz", "bz2", "7z": return "archivebox.fill"
        case "xls", "xlsx", "csv": return "tablecells.fill"
        case "doc", "docx": return "doc.fill"
        default: return "doc"
        }
    }
}

/// Parsed quoted block from the outgoing wire format.
struct ParsedQuote {
    let header: String?   // first line starting with **from...** if present
    let body: String      // everything else, joined with newlines

    init(lines: [String]) {
        var remaining = lines
        if let first = remaining.first,
           first.hasPrefix("**") || first.hasPrefix("_context") {
            self.header = first
            remaining.removeFirst()
        } else {
            self.header = nil
        }
        self.body = remaining.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// iMessage-style quoted-reply preview pill that shows above a user bubble.
/// Orange accent + short vertical connector tying it to the bubble below.
struct QuoteLinkedPill: View {
    let quote: ParsedQuote
    @State private var expanded = false

    private var isMulti: Bool { quote.body.contains("\n") || quote.body.count > 100 }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    if let header = quote.header {
                        HStack(spacing: 4) {
                            Image(systemName: "arrowshape.turn.up.left.fill")
                                .font(.system(size: 9))
                                .foregroundColor(Theme.claudeOrange)
                            Text(cleanHeader(header))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(Theme.claudeOrange)
                                .lineLimit(1)
                        }
                    }
                    Text(quote.body)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.text.opacity(0.85))
                        .textSelection(.enabled)
                        .lineLimit(expanded ? nil : 3)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isMulti {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.dimText)
                            .padding(2)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)
            .padding(.trailing, 10)
            .padding(.leading, 13)
            .background(Theme.claudeOrange.opacity(0.12))
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Theme.claudeOrange)
                    .frame(width: 3)
            }
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.claudeOrange.opacity(0.35), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 520, alignment: .trailing)
            // Short connector linking this pill to the bubble below it.
            Rectangle()
                .fill(Theme.claudeOrange.opacity(0.35))
                .frame(width: 2, height: 6)
                .padding(.trailing, 28)
        }
    }

    private func cleanHeader(_ s: String) -> String {
        s.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "_", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}

struct BubbleShape: Shape {
    var isUser: Bool
    func path(in rect: CGRect) -> Path {
        let r: CGFloat = 16
        return Path(roundedRect: rect, cornerRadius: r)
    }
}

// MARK: - Assistant text (monospace terminal block)

struct AssistantTextRow: View {
    let event: ChatEvent
    var chips: [QuickReply] = []
    var extras: QuickReplyExtras? = nil
    var onPickChip: (QuickReply) -> Void = { _ in }
    var onSendPicked: (String) -> Void = { _ in }
    var sourceSessionId: UUID = UUID()
    var sourceSessionTitle: String = ""
    var activeSessionId: UUID = UUID()

    @State private var hovering = false
    @Bindable private var bookmarks = BookmarksStore.shared

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ClaudeLogo(tint: Theme.claudeOrange, size: 16)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 4) {
                SelectableMessageView(
                    text: event.text,
                    sourceSessionId: sourceSessionId,
                    sourceSessionTitle: sourceSessionTitle,
                    sourceTimestamp: event.timestamp,
                    isUser: false,
                    activeSessionId: activeSessionId,
                    eventId: event.id,
                    renderMarkdown: true
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: 22)
                .padding(.vertical, 2)
                let visitURLs = VisitURLDetector.detect(in: event.text)
                if !visitURLs.isEmpty {
                    VisitURLChipBar(urls: visitURLs)
                }
                if let extras = extras, extras.hasDecisions {
                    DecisionGridBar(decisions: extras.decisions, onSend: onSendPicked)
                } else if let extras = extras, extras.hasDoAll {
                    PickableListBar(extras: extras, onSend: onSendPicked)
                } else if !chips.isEmpty {
                    QuickReplyBar(replies: chips, onPick: onPickChip)
                }
            }
            Spacer(minLength: 4)
            MessageCopyButton(text: event.text, visible: hovering)
                .padding(.top, 2)
            MessageBookmarkButton(eventId: event.id, visible: hovering || bookmarks.isBookmarked(event.id))
                .padding(.top, 2)
        }
        .onHover { hovering = $0 }
    }
}

/// One-click copy affordance: a small icon that appears on message hover and,
/// on click, copies the entire message text to the clipboard. The icon morphs
/// to a checkmark with a brief scale-and-color pulse to confirm.
struct MessageCopyButton: View {
    let text: String
    let visible: Bool

    @State private var copied = false
    @State private var pulse = false

    var body: some View {
        Button(action: copy) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: copied ? .bold : .regular))
                .foregroundColor(copied ? Theme.success : Theme.dimText)
                .scaleEffect(pulse ? 1.35 : 1.0)
                .padding(3)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .help(copied ? "Copied" : "Copy message")
        .accessibilityLabel(copied ? "Copied" : "Copy message to clipboard")
        .opacity(visible || copied ? 1 : 0)
        .allowsHitTesting(visible || copied)
        .animation(.spring(response: 0.25, dampingFraction: 0.55), value: pulse)
        .animation(.easeInOut(duration: 0.15), value: copied)
    }

    private func copy() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        withAnimation { copied = true; pulse = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            withAnimation { pulse = false }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation { copied = false }
        }
    }
}

/// Hover-revealed reaction shelf. Starred state drives the Starred pane;
/// other reactions are informational tags. Persisted reactions stay visible
/// even after the hover ends so you can see at a glance which messages you
/// tagged.
struct MessageBookmarkButton: View {
    let eventId: UUID
    let visible: Bool
    @Bindable private var bookmarks = BookmarksStore.shared
    @Bindable private var reactions = ReactionsStore.shared
    @State private var showShelf = false

    private var starred: Bool { bookmarks.isBookmarked(eventId) }
    private var activeKeys: [String] { reactions.keys(on: eventId) }
    private var anyReactions: Bool { starred || !activeKeys.isEmpty }

    var body: some View {
        HStack(spacing: 3) {
            // Active-reaction pills, always shown when set (even without hover).
            if starred {
                Image(systemName: "star.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(hex: "FFC857"))
            }
            ForEach(activeKeys, id: \.self) { k in
                if let kind = ReactionsStore.palette.first(where: { $0.key == k }),
                   k != "star" {
                    Text(kind.emoji).font(.system(size: 11))
                }
            }
            // Expand-shelf button — always present (reserves layout space so
            // hovering in/out doesn't shift the message), fades in on hover.
            Button { showShelf.toggle() } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .help("Add reaction")
            .opacity(visible || showShelf ? 1 : 0)
            .allowsHitTesting(visible || showShelf)
            .popover(isPresented: $showShelf, arrowEdge: .top) {
                ReactionShelf(eventId: eventId)
            }
        }
        .padding(.horizontal, 2)
        .opacity(visible || anyReactions || showShelf ? 1 : 0.001)
        .animation(.easeInOut(duration: 0.1), value: visible)
        .animation(.easeInOut(duration: 0.1), value: anyReactions)
    }
}

struct ReactionShelf: View {
    let eventId: UUID
    @Bindable private var bookmarks = BookmarksStore.shared
    @Bindable private var reactions = ReactionsStore.shared

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ReactionsStore.palette, id: \.key) { kind in
                let isOn: Bool = kind.key == "star"
                    ? bookmarks.isBookmarked(eventId)
                    : reactions.has(kind.key, on: eventId)
                Button {
                    if kind.key == "star" {
                        bookmarks.toggle(eventId)
                    } else {
                        reactions.toggle(kind.key, on: eventId)
                    }
                } label: {
                    VStack(spacing: 1) {
                        Text(kind.emoji).font(.system(size: 18))
                        Text(kind.label).font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                    .frame(width: 58, height: 44)
                    .background(isOn ? Theme.claudeOrange.opacity(0.15) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(kind.label)
            }
        }
        .padding(6)
    }
}

// MARK: - Assistant partial streaming text

struct AssistantPartialRow: View {
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ClaudeLogo(tint: Theme.claudeOrange.opacity(0.6 + 0.4 * Double(LEDModeEngine.shared.energy)), size: 16)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(Font2.mono12)
                    .foregroundColor(Theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                    .textSelection(.enabled)
                // animated cursor block
                BlinkingCursor()
            }
            Spacer(minLength: 50)
        }
    }
}

struct BlinkingCursor: View {
    @State private var on = true
    var body: some View {
        Rectangle().fill(Theme.claudeOrange.opacity(on ? 0.9 : 0.1))
            .frame(width: 7, height: 12)
            .onAppear {
                Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                    on.toggle()
                }
            }
    }
}

// MARK: - Thinking block (italic dim)

struct ThinkingBlockRow: View {
    let event: ChatEvent
    @State private var expanded = false
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "brain")
                .font(.system(size: 12))
                .foregroundColor(Theme.claudeOrange.opacity(0.7))
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 4) {
                Button(action: { withAnimation { expanded.toggle() } }) {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9))
                        Text("Thinking")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.dimText)
                        Text("(\(event.text.count) chars)")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText.opacity(0.7))
                    }
                }.buttonStyle(.plain)
                if expanded {
                    Text(event.text)
                        .font(Font2.mono11)
                        .foregroundColor(Theme.dimText)
                        .italic()
                        .textSelection(.enabled)
                        .padding(8)
                        .background(Theme.thinkingBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            Spacer(minLength: 50)
        }
    }
}

struct ThinkingRow: View {
    @State private var dots = 0
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ClaudeLogo(tint: Theme.claudeOrange.opacity(0.6), size: 16)
                .padding(.top, 3)
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(Theme.claudeOrange)
                        .frame(width: 5, height: 5)
                        .opacity(dots == i ? 1.0 : 0.3)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .onAppear {
                Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { _ in
                    dots = (dots + 1) % 3
                }
            }
            Spacer()
        }
    }
}

// MARK: - Tool use card (orange)

struct ToolUseRow: View {
    let event: ChatEvent
    @State private var expanded = false
    @State private var showRawJSON = false

    private var toolObject: [String: Any]? {
        guard let input = event.toolInput,
              let data = input.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private var summary: String {
        guard let obj = toolObject else { return "" }
        if let path = obj["file_path"] as? String { return path }
        if let cmd = obj["command"] as? String { return cmd }
        if let pat = obj["pattern"] as? String { return pat }
        if let q = obj["query"] as? String { return q }
        if let desc = obj["description"] as? String { return desc }
        if let url = obj["url"] as? String { return url }
        return ""
    }

    private var icon: String {
        switch event.toolName ?? "" {
        case "Read":      return "doc.text"
        case "Write":     return "square.and.pencil"
        case "Edit":      return "pencil"
        case "Bash":      return "terminal"
        case "Grep":      return "magnifyingglass"
        case "Glob":      return "doc.on.doc"
        case "WebFetch":  return "globe"
        case "WebSearch": return "safari"
        case "Task":      return "person.2"
        case "Agent":     return "person.2"
        case "TodoWrite": return "checklist"
        case "Skill":     return "sparkles"
        default:          return "wrench.adjustable"
        }
    }

    /// True for tools whose input has a natural beautified rendering that
    /// beats raw JSON (Edit / MultiEdit / Write / NotebookEdit).
    private var hasBeautifiedView: Bool {
        switch event.toolName ?? "" {
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return true
        default: return false
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(Theme.claudeOrange)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 0) {
                Button(action: { withAnimation { expanded.toggle() } }) {
                    HStack(spacing: 6) {
                        Text(event.toolName ?? "tool")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.claudeOrange)
                        if !summary.isEmpty {
                            Text(summary)
                                .font(Font2.mono11)
                                .foregroundColor(Theme.text.opacity(0.8))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }.buttonStyle(.plain)

                if expanded {
                    Divider().overlay(Theme.toolCardBorder)
                    if hasBeautifiedView && !showRawJSON {
                        VStack(alignment: .leading, spacing: 0) {
                            ToolBeautifiedView(toolName: event.toolName ?? "", obj: toolObject ?? [:])
                            HStack {
                                Spacer()
                                Button("Show raw JSON") { withAnimation { showRawJSON = true } }
                                    .font(.system(size: 10))
                                    .buttonStyle(.plain)
                                    .foregroundColor(Theme.dimText)
                                    .padding(6)
                            }
                        }
                    } else if let input = event.toolInput, !input.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ScrollView(.horizontal) {
                                Text(input)
                                    .font(Font2.mono11)
                                    .foregroundColor(Theme.text)
                                    .textSelection(.enabled)
                                    .padding(10)
                            }
                            .frame(maxHeight: 260)
                            if hasBeautifiedView {
                                HStack {
                                    Spacer()
                                    Button("Show diff view") { withAnimation { showRawJSON = false } }
                                        .font(.system(size: 10))
                                        .buttonStyle(.plain)
                                        .foregroundColor(Theme.claudeOrange)
                                        .padding(6)
                                }
                            }
                        }
                    }
                }
            }
            .background(Theme.toolCardBg)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Theme.toolCardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Spacer(minLength: 40)
        }
    }
}

// MARK: - Beautified tool input renderers

struct ToolBeautifiedView: View {
    let toolName: String
    let obj: [String: Any]

    private var lang: String {
        guard let path = obj["file_path"] as? String else { return "" }
        return (path as NSString).pathExtension.lowercased()
    }

    var body: some View {
        switch toolName {
        case "Edit":
            DiffView(oldText: obj["old_string"] as? String ?? "",
                     newText: obj["new_string"] as? String ?? "",
                     language: lang)
        case "MultiEdit":
            if let edits = obj["edits"] as? [[String: Any]] {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(edits.enumerated()), id: \.offset) { idx, edit in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Edit \(idx + 1)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                                .padding(.horizontal, 10)
                            DiffView(oldText: edit["old_string"] as? String ?? "",
                                     newText: edit["new_string"] as? String ?? "",
                                     language: lang)
                        }
                    }
                }
                .padding(.vertical, 6)
            } else {
                Text("No edits").font(Font2.mono11).foregroundColor(Theme.dimText).padding(10)
            }
        case "Write":
            DiffView(oldText: "", newText: obj["content"] as? String ?? "", language: lang)
        case "NotebookEdit":
            DiffView(oldText: obj["old_string"] as? String ?? "",
                     newText: obj["new_string"] as? String ?? "",
                     language: lang)
        default:
            EmptyView()
        }
    }
}

/// Minimal unified diff — red `- ` lines for old content, green `+ ` for new.
/// With a language hint, keywords / strings / comments / numbers get subtle
/// syntax tinting on top of the diff base color.
struct DiffView: View {
    let oldText: String
    let newText: String
    var language: String = ""

    private var oldLines: [String] { oldText.isEmpty ? [] : oldText.components(separatedBy: "\n") }
    private var newLines: [String] { newText.isEmpty ? [] : newText.components(separatedBy: "\n") }

    private static let removedColor = Color(red: 0.94, green: 0.42, blue: 0.42)
    private static let addedColor = Color(red: 0.36, green: 0.80, blue: 0.42)

    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(oldLines.enumerated()), id: \.offset) { _, line in
                    DiffLine(sign: "-", text: line, language: language,
                             baseColor: Self.removedColor,
                             bg: Self.removedColor.opacity(0.12))
                }
                ForEach(Array(newLines.enumerated()), id: \.offset) { _, line in
                    DiffLine(sign: "+", text: line, language: language,
                             baseColor: Self.addedColor,
                             bg: Self.addedColor.opacity(0.12))
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: 360)
    }
}

private struct DiffLine: View {
    let sign: String
    let text: String
    let language: String
    let baseColor: Color
    let bg: Color

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(sign)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(baseColor)
                .frame(width: 16, alignment: .center)
            SyntaxHighlightedLine(text: text, language: language, baseColor: baseColor.opacity(0.95))
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: true)
        }
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bg)
    }
}

/// Tokenizes a line for light syntax highlighting and renders it as a chain
/// of styled Text segments. Kept deliberately small — no AST, no nested
/// scopes — just what's useful for a diff preview.
struct SyntaxHighlightedLine: View {
    let text: String
    let language: String
    let baseColor: Color

    private static let keywords: [String: Set<String>] = [
        "swift": [
            "import","func","let","var","if","else","guard","return","for","while","in","do","try","catch","throws",
            "throw","switch","case","default","break","continue","struct","class","enum","protocol","extension",
            "init","self","true","false","nil","as","is","where","public","private","internal","fileprivate","static",
            "final","async","await","mutating","inout","some","any","@escaping","@MainActor","@Observable","@State",
            "@Binding","@Bindable","@ObservedObject","@StateObject","@Environment","@Published","Task","actor"
        ],
        "js": ["import","from","export","default","const","let","var","function","return","if","else","for","while","do","switch","case","break","continue","class","extends","new","this","true","false","null","undefined","async","await","try","catch","throw","typeof","instanceof"],
        "ts": ["import","from","export","default","const","let","var","function","return","if","else","for","while","do","switch","case","break","continue","class","extends","new","this","true","false","null","undefined","async","await","try","catch","throw","typeof","instanceof","interface","type","enum","readonly","public","private","protected","implements"],
        "py": ["def","class","import","from","as","return","if","elif","else","for","while","break","continue","try","except","finally","raise","with","pass","None","True","False","and","or","not","in","is","lambda","yield","global","nonlocal","async","await"],
        "go": ["package","import","func","return","if","else","for","range","switch","case","default","break","continue","struct","interface","type","var","const","map","chan","go","defer","nil","true","false"],
        "rs": ["fn","let","mut","if","else","for","while","loop","match","return","struct","enum","trait","impl","use","pub","crate","mod","self","Self","true","false","async","await","move","ref","as","where"],
        "rb": ["def","class","module","end","if","elsif","else","unless","while","until","for","do","return","break","next","begin","rescue","ensure","raise","yield","require","self","nil","true","false","and","or","not"],
    ]

    private var langKey: String {
        switch language {
        case "swift": return "swift"
        case "js", "jsx", "mjs", "cjs": return "js"
        case "ts", "tsx": return "ts"
        case "py": return "py"
        case "go": return "go"
        case "rs": return "rs"
        case "rb": return "rb"
        default: return ""
        }
    }

    private static let keywordColor = Color(red: 0.85, green: 0.55, blue: 1.0)   // purple
    private static let stringColor  = Color(red: 0.98, green: 0.76, blue: 0.32)  // amber
    private static let commentColor = Color(red: 0.55, green: 0.55, blue: 0.55)  // grey italic
    private static let numberColor  = Color(red: 0.36, green: 0.82, blue: 0.98)  // cyan

    var body: some View {
        if langKey.isEmpty {
            Text(text.isEmpty ? " " : text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(baseColor)
        } else {
            tokens(in: text)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    /// Returns a chained Text with per-token colors applied.
    private func tokens(in line: String) -> Text {
        let tokens = tokenize(line)
        return tokens.reduce(Text("")) { acc, tok in
            var seg = Text(tok.text)
            switch tok.kind {
            case .keyword: seg = seg.foregroundColor(Self.keywordColor).bold()
            case .string:  seg = seg.foregroundColor(Self.stringColor)
            case .comment: seg = seg.foregroundColor(Self.commentColor).italic()
            case .number:  seg = seg.foregroundColor(Self.numberColor)
            case .plain:   seg = seg.foregroundColor(baseColor)
            }
            return acc + seg
        }
    }

    private enum TokKind { case plain, keyword, string, comment, number }
    private struct Tok { let text: String; let kind: TokKind }

    /// Line-level tokenizer. Single-line strings ("..." or '...'), line
    /// comments (// or #), identifiers, numbers. Multi-line strings/comments
    /// would need state across lines — out of scope for diff preview.
    private func tokenize(_ line: String) -> [Tok] {
        guard !line.isEmpty else { return [Tok(text: line, kind: .plain)] }
        let kws = Self.keywords[langKey] ?? []
        // Comment: rest-of-line from // or # (Python/Ruby/Shell).
        let commentStart: String
        if langKey == "py" || langKey == "rb" { commentStart = "#" } else { commentStart = "//" }

        var out: [Tok] = []
        let chars = Array(line)
        var i = 0
        var buffer = ""
        func flushPlain() {
            if !buffer.isEmpty { out.append(Tok(text: buffer, kind: .plain)); buffer = "" }
        }

        let commentChars = Array(commentStart)
        while i < chars.count {
            let c = chars[i]
            // Comment to end of line
            if i + commentChars.count <= chars.count
               && Array(chars[i..<i + commentChars.count]) == commentChars {
                flushPlain()
                out.append(Tok(text: String(chars[i..<chars.count]), kind: .comment))
                return out
            }
            _ = c
            // String
            if c == "\"" || c == "'" {
                flushPlain()
                let quote = c
                var j = i + 1
                while j < chars.count {
                    if chars[j] == "\\" && j + 1 < chars.count { j += 2; continue }
                    if chars[j] == quote { j += 1; break }
                    j += 1
                }
                out.append(Tok(text: String(chars[i..<j]), kind: .string))
                i = j
                continue
            }
            // Identifier / keyword
            if c.isLetter || c == "_" || c == "@" {
                flushPlain()
                var j = i
                while j < chars.count, (chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "@") {
                    j += 1
                }
                let tok = String(chars[i..<j])
                let kind: TokKind = kws.contains(tok) ? .keyword : .plain
                out.append(Tok(text: tok, kind: kind))
                i = j
                continue
            }
            // Number
            if c.isNumber {
                flushPlain()
                var j = i
                while j < chars.count, (chars[j].isNumber || chars[j] == "." || chars[j] == "_") {
                    j += 1
                }
                out.append(Tok(text: String(chars[i..<j]), kind: .number))
                i = j
                continue
            }
            buffer.append(c)
            i += 1
        }
        flushPlain()
        return out
    }
}

struct ToolResultRow: View {
    let event: ChatEvent
    @State private var expanded = false

    /// Heuristic 1-line summary for common build/test/bash outputs. Scans
    /// both the first and last few lines because the payoff line is usually
    /// at one of those extremes.
    private var summaryLine: String? {
        let lines: [String] = event.text.split(separator: "\n").map(String.init)
        guard lines.count > 1 else { return nil }
        let head: [String] = Array(lines.prefix(4))
        let tail: [String] = Array(lines.suffix(4))
        let pool: [String] = head + tail
        let patterns: [String] = [
            #"Build\s+complete"#,
            #"Build\s+FAILED"#,
            #"^\s*\d+\s+tests?\s+passed"#,
            #"^\s*\d+\s+passing"#,
            #"^\s*\d+\s+failing"#,
            #"^\s*\d+\s+error"#,
            #"^\s*\d+\s+warning"#,
            #"\d+\s+files?\s+changed"#,
            #"^✓|^✖|^✗"#,
            #"exit\s+code\s+\d+"#,
            #"^\S+\s+(OK|FAIL|PASS|FAILED|PASSED)\b"#,
            #"^commit\s+[0-9a-f]{7,}"#,
            #"^\s*error:"#,
            #"^\s*warning:"#,
            #"(Deployed|Installed|Signed)\s+"#,
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
            for line in pool {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                if re.firstMatch(in: line, range: range) != nil {
                    return line.trimmingCharacters(in: CharacterSet.whitespaces)
                }
            }
        }
        // Fallback: last non-empty line if short, useful for "done" / "ok".
        if let last = lines.reversed().first(where: { !$0.trimmingCharacters(in: CharacterSet.whitespaces).isEmpty }),
           last.count < 160 {
            return last.trimmingCharacters(in: CharacterSet.whitespaces)
        }
        return nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: event.isError ? "xmark.circle" : "arrow.turn.down.right")
                .font(.system(size: 11))
                .foregroundColor(event.isError ? Theme.error : Theme.dimText)
                .padding(.top, 6).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) {
                Button(action: { withAnimation { expanded.toggle() } }) {
                    HStack(spacing: 6) {
                        Text(event.isError ? "error" : "result")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(event.isError ? Theme.error : Theme.dimText)
                        Text(firstLine(of: event.text))
                            .font(Font2.mono11)
                            .foregroundColor(Theme.text.opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
                        Text("\(event.text.count)b")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText.opacity(0.6))
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                }.buttonStyle(.plain)

                // Summary line (only when collapsed & we can extract something useful).
                if !expanded, let s = summaryLine, s != firstLine(of: event.text) {
                    HStack(spacing: 4) {
                        Image(systemName: event.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundColor(event.isError ? Theme.error : Theme.claudeOrange)
                        Text(s)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.text.opacity(0.9))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 8).padding(.bottom, 4)
                }

                if expanded {
                    Divider().overlay(Theme.divider)
                    ScrollView {
                        AnsiText(event.text)
                            .font(Font2.mono11)
                            .foregroundColor(Theme.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    .frame(maxHeight: 360)
                }
            }
            .background(Theme.surfaceBg)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(event.isError ? Theme.error.opacity(0.5) : Theme.divider, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6))
            Spacer(minLength: 60)
        }
    }
}

// MARK: - System notices

struct SystemNoticeRow: View {
    let text: String
    let icon: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundColor(Theme.dimText)
            Text(text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Spacer()
        }
        .padding(.vertical, 4)
    }
}

struct TurnResultRow: View {
    let event: ChatEvent
    var activeSessionId: UUID = UUID()
    @Bindable private var ticketStore = TicketStore.shared

    // Prefer the structured stat fields; for turnResults recorded before those
    // existed, fall back to re-parsing the raw Anthropic usage frame so old
    // history still shows a token breakdown.
    private var legacyUsage: (prompt: Int, response: Int, cache: Int)? {
        guard let raw = event.raw, let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = obj["usage"] as? [String: Any] else { return nil }
        let input = usage["input_tokens"] as? Int ?? 0
        let output = usage["output_tokens"] as? Int ?? 0
        let cache = (usage["cache_read_input_tokens"] as? Int ?? 0)
                  + (usage["cache_creation_input_tokens"] as? Int ?? 0)
        return (input, output, cache)
    }

    private var promptTokens: Int { event.statPromptTokens ?? legacyUsage?.prompt ?? 0 }
    private var responseTokens: Int { event.statResponseTokens ?? legacyUsage?.response ?? 0 }
    private var cacheTokens: Int { event.statCacheTokens ?? legacyUsage?.cache ?? 0 }

    private func fmt(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    private func fmtDuration(_ s: Double) -> String {
        if s >= 3600 {
            let h = Int(s) / 3600, m = (Int(s) % 3600) / 60
            return "\(h)h \(m)m"
        }
        if s >= 60 {
            let m = Int(s) / 60, sec = Int(s) % 60
            return "\(m)m \(sec)s"
        }
        return String(format: "%.1fs", s)
    }

    // Everything between the cost/label and the timestamp — each shown only when
    // present, so Claude and local-model turns render the same shape. Order:
    // what it consumed (tokens) → what it did (tools/turns) → how fast (tok/s) →
    // how long (wall).
    private var statSegments: [String] {
        var s: [String] = []
        if promptTokens > 0 { s.append("↑\(fmt(promptTokens)) in") }
        if responseTokens > 0 { s.append("↓\(fmt(responseTokens)) out") }
        if cacheTokens > 0 { s.append("⚡\(fmt(cacheTokens)) cache") }
        if let t = event.statToolCalls, t > 0 { s.append("\(t) \(t == 1 ? "tool" : "tools")") }
        if let e = event.statToolErrors, e > 0 { s.append("\(e) failed") }
        if let n = event.statTurns, n > 1 { s.append("\(n) turns") }
        if let tps = event.statTokensPerSec, tps > 0 { s.append(String(format: "%.0f tok/s", tps)) }
        if let w = event.statWallSeconds, w > 0 { s.append(fmtDuration(w)) }
        return s
    }

    private var turnTickets: [TicketStore.Ticket] {
        ticketStore.tickets(forEvent: event.id)
    }

    var body: some View {
        HStack(spacing: 6) {
            Spacer()
            if !turnTickets.isEmpty {
                ForEach(turnTickets.prefix(2)) { t in
                    TicketChip(ticket: t, onRemove: nil, compact: false, onTap: {
                        NotificationCenter.default.post(
                            name: .attachTicketToDraft, object: nil,
                            userInfo: ["ticketId": t.id, "targetSession": activeSessionId]
                        )
                    })
                }
                if turnTickets.count > 2 {
                    Text("+\(turnTickets.count - 2)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                Text("·").font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
            }
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 9))
                .foregroundColor(Theme.claudeOrange.opacity(0.7))
            Text(event.text)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(Theme.claudeOrange.opacity(0.85))
            ForEach(Array(statSegments.enumerated()), id: \.offset) { _, seg in
                Text("·").font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
                Text(seg)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            Text("·").font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
            Text(shortTime(event.timestamp))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

struct ErrorRow: View {
    let event: ChatEvent
    @State private var restarting = false

    /// Signal-kill exits ("claude exited with code 143") are wedged-session
    /// failures, not bad requests — offer a one-click replay of the original
    /// prompt into a fresh session with the same agent.
    private var canRestart: Bool { SessionRestart.isRestartableError(event) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.error)
                    .padding(.top, 2)
                Text(event.text)
                    .font(Font2.mono11)
                    .foregroundColor(Theme.error)
                    .textSelection(.enabled)
                Spacer()
            }
            if canRestart {
                Button(action: restart) {
                    HStack(spacing: 5) {
                        Image(systemName: restarting ? "checkmark.circle.fill" : "arrow.clockwise.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(restarting ? "Restarted" : "Restart Session")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(restarting ? Theme.dimText : Theme.claudeOrange)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background((restarting ? Theme.dimText : Theme.claudeOrange).opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 5)
                        .stroke((restarting ? Theme.dimText : Theme.claudeOrange).opacity(0.45), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .disabled(restarting)
                .help("Resubmit this thread's original prompt and attachments verbatim in a new session with the same agent")
                .padding(.leading, 17)
            }
        }
        .padding(8)
        .background(Theme.error.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.error.opacity(0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func restart() {
        guard SessionRestart.restart(sessionId: event.sessionId) != nil else {
            NSSound.beep()
            return
        }
        restarting = true
    }
}

// MARK: - Composer

// MARK: - Chat toolbar + pinned bar

extension Notification.Name {
    static let scrollToEvent = Notification.Name("ClaudeElite.scrollToEvent")
    /// Posted by ChatTranscriptView when a quick-reply chip or pickable-list
    /// row is tapped. Routed through a notification (rather than a closure
    /// passed in from ChatView) so the transcript view's stored properties
    /// stay equal across parent re-evaluations — that's what lets SwiftUI
    /// skip re-rendering the transcript when the composer text changes.
    /// Payload: `["sessionId": UUID, "text": String]`.
    static let transcriptDidPickChip = Notification.Name("ClaudeElite.transcriptDidPickChip")
}

/// Anchors the transcript scroll view's initial offset to the bottom so
/// switching threads opens at the most recent message instead of scrolling
/// from the top. Also makes the LazyVStack lay out bottom rows first, which
/// removes the brief "blank panel" when opening long sessions or scrolling
/// to the bottom of one. Uses the surgical macOS 15 `for: .initialOffset`
/// variant where available so size-change behaviour (manual scroll-up while
/// streaming) keeps working as before; falls back to the broader
/// `defaultScrollAnchor(.bottom)` on macOS 14.
struct InitialBottomAnchorModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

/// Wraps a chat row in a glowing claude-orange border that fades out over
/// ~1.4s. Triggered by `.scrollToEvent` notifications carrying
/// `highlight: true` — search results, pinned-bar jumps, ticket links — to
/// emphasise the matched/target message after navigation.
struct SearchHighlightFlash: ViewModifier {
    let active: Bool
    @State private var glow: Double = 0

    func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Theme.claudeOrange.opacity(glow), lineWidth: 2)
                    .shadow(color: Theme.claudeOrange.opacity(glow * 0.7),
                            radius: 10 * glow)
                    .padding(-3)
                    .allowsHitTesting(false)
            )
            .onChange(of: active) { _, isActive in
                if isActive {
                    glow = 1.0
                    withAnimation(.easeOut(duration: 1.35)) {
                        glow = 0
                    }
                } else if glow != 0 {
                    withAnimation(.easeOut(duration: 0.2)) { glow = 0 }
                }
            }
    }
}

struct ChatToolbar: View {
    @Bindable var session: ClaudeSession
    @Binding var autoScroll: Bool
    let onToggleFileTimeline: () -> Void
    let onToggleJumpPopover: () -> Void
    let onExportMarkdown: () -> Void
    @Binding var showingFileTimeline: Bool
    @Binding var showingJumpPopover: Bool
    let onJumpEvent: (UUID) -> Void
    var onGetAgent: () -> Void = {}

    var body: some View {
        HStack(spacing: 4) {
            Button { autoScroll.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: autoScroll ? "arrow.down.to.line.compact" : "pause.rectangle")
                    Text(autoScroll ? "Auto-scroll" : "Paused")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(autoScroll ? Theme.claudeOrange : Theme.dimText)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(autoScroll ? Theme.claudeOrange.opacity(0.12) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(autoScroll ? "Auto-scroll ON — click to pause" : "Auto-scroll paused — click to resume")

            Button(action: onToggleFileTimeline) {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text.below.ecg")
                    Text("Files")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dimText)
                .padding(.horizontal, 6).padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .help("Files touched this session")
            .popover(isPresented: $showingFileTimeline, arrowEdge: .bottom) {
                FileTimelinePopover(session: session) { id in
                    showingFileTimeline = false
                    onJumpEvent(id)
                }
            }

            Button(action: onToggleJumpPopover) {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                    Text("Starred")
                    Text("⌘J").font(.system(size: 8, design: .monospaced)).foregroundColor(Theme.dimText.opacity(0.7))
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dimText)
                .padding(.horizontal, 6).padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("j", modifiers: [.command])
            .help("Jump to a starred message in this session")
            .popover(isPresented: $showingJumpPopover, arrowEdge: .bottom) {
                JumpToBookmarkPopover(session: session) { id in
                    showingJumpPopover = false
                    onJumpEvent(id)
                }
            }

            Button(action: onExportMarkdown) {
                HStack(spacing: 4) {
                    Image(systemName: "doc.on.doc")
                    Text("Export .md")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dimText)
                .padding(.horizontal, 6).padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .help("Copy this session as Markdown to the clipboard")

            // Get Agent — invite another model into the thread to draft a reply.
            Button(action: onGetAgent) {
                HStack(spacing: 4) {
                    Image(systemName: "person.2.wave.2.fill")
                    Text("Get Agent")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Theme.claudeOrange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("Invite another model (Claude, ChatGPT, Grok, Gemini, …) to read this thread and draft a reply")

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Theme.panelBg.opacity(0.5))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }
}

struct PinnedMessagesBar: View {
    @Bindable var session: ClaudeSession
    @Bindable var bookmarks = BookmarksStore.shared
    let onJump: (UUID) -> Void

    private var pinned: [ChatEvent] {
        session.events.filter { bookmarks.isBookmarked($0.id) }
    }

    var body: some View {
        if !pinned.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .foregroundColor(Color(hex: "FFC857"))
                        .font(.system(size: 10))
                    ForEach(pinned) { e in
                        Button {
                            onJump(e.id)
                        } label: {
                            Text(firstLine(of: e.text))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.text)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 220, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Theme.surfaceBg)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(hex: "FFC857").opacity(0.4), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .help(e.text)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .background(Color(hex: "FFC857").opacity(0.06))
            .overlay(alignment: .bottom) {
                Rectangle().fill(Theme.divider).frame(height: 1)
            }
        }
    }
}

struct ComposerBar: View {
    @Binding var text: String
    let isStreaming: Bool
    var sessionId: UUID
    var queueCount: Int = 0
    var hasAttachments: Bool = false
    let onSubmit: () -> Void
    var onQueue: () -> Void = {}
    let onCancel: () -> Void
    var onImageDrop: (([String]) -> Void)? = nil
    var onTextPaste: ((String, ClipboardCapture) -> Bool)? = nil

    /// "Empty" for send-button purposes means no text AND no attachments /
    /// quote / snippets. Having just attachments should still enable send.
    ///
    /// Implemented as a short-circuiting scan instead of
    /// `text.trimmingCharacters(...).isEmpty` because that allocated a fresh
    /// O(n) string copy on every body re-evaluation — a per-keystroke cost
    /// that grew with composer length. The loop below stops at the first
    /// non-whitespace scalar, which is O(1) for any non-blank draft.
    private var isEmpty: Bool {
        if hasAttachments { return false }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D: continue
            default:
                if !Character(scalar).isWhitespace && !Character(scalar).isNewline {
                    return false
                }
            }
        }
        return true
    }

    var body: some View {
        VStack(spacing: 6) {
            DictationListeningBanner(sessionId: sessionId)
            composerRow
        }
        .padding(10)
        .background(Theme.panelBg)
        .animation(.spring(response: 0.35, dampingFraction: 0.75),
                   value: NativeDictation.shared.activeSession == sessionId && NativeDictation.shared.isRecording)
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            MultilineComposer(
                text: $text,
                placeholder: placeholder,
                onSubmit: {
                    if isStreaming { onQueue() }
                    else { onSubmit() }
                },
                onImageDrop: onImageDrop,
                onTextPaste: onTextPaste
            )
            .frame(minHeight: 36, maxHeight: 160)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // Native voice dictation — captures from AirPods / Bluetooth mic
            // and streams into this composer via the same channel the iPhone
            // companion uses.
            DictationMicButton(sessionId: sessionId)

            // Spoken commands — a separate mic so a command phrase is never
            // typed into the draft. Runs the same commands as the iPhone
            // command button (attach screenshot, open most-recent-reply thread).
            CommandMicButton()

            // Queue button — parks the current draft and auto-sends it when
            // the next claude turn finishes. Badge shows how many are queued.
            if !isEmpty || queueCount > 0 {
                Button(action: onQueue) {
                    ZStack(alignment: .topTrailing) {
                        VStack(spacing: 1) {
                            Image(systemName: "tray.and.arrow.down.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text("queue")
                                .font(.system(size: 7, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(Theme.claudeOrange)
                        .frame(width: 40, height: 36)
                        .background(Theme.claudeOrange.opacity(0.12))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.claudeOrange.opacity(0.4), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        if queueCount > 0 {
                            Text("\(queueCount)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Theme.claudeOrange)
                                .clipShape(Capsule())
                                .offset(x: 4, y: -4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isEmpty)
                .opacity(isEmpty ? 0.5 : 1)
                .help(isStreaming
                      ? "Queue this message — sends when claude finishes current turn"
                      : "Queue this message for later — sends after the next turn ends")
            }

            if isStreaming {
                Button(action: onCancel) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Theme.error)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Cancel turn")
            } else {
                Button(action: onSubmit) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(
                            LinearGradient(colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                                          startPoint: .top, endPoint: .bottom)
                        )
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isEmpty)
                .opacity(isEmpty ? 0.4 : 1)
            }
        }
    }

    private var placeholder: String {
        if isStreaming {
            return queueCount > 0
                ? "streaming... ↩ queues (\(queueCount) already queued)"
                : "streaming... ↩ queues this message for after the turn"
        }
        return "Message Claude  (↩ send · ⇧↩ newline · ⌥↩ queue)"
    }
}

// MARK: - Helpers

private func shortTime(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "h:mm a"
    return f.string(from: date)
}

private func firstLine(of text: String) -> String {
    text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
}

/// Adopts a remotely-edited shared draft (from the iPhone) into the composer.
/// Extracted into a ViewModifier so the giant ChatView body stays under the
/// Swift type-checker's expression-complexity limit.
private struct RemoteDraftAdopting: ViewModifier {
    let sessionId: UUID
    @Binding var composerText: String
    /// True while a voice dictation is streaming into this composer. Draft
    /// adoption is a SECOND writer to composerText; when it fires mid-dictation
    /// (the phone echoes the draft back via its HTTP sync while it's also
    /// streaming .remoteVoiceDictation partials) it overwrites the composer,
    /// which makes the dictation handler see composerText != voiceLastSet, latch
    /// voiceEdited=true, and switch to APPEND mode — so every subsequent
    /// cumulative transcript piles onto itself and the text duplicates. While
    /// dictation owns the composer, ignore the echo entirely.
    let voiceActive: Bool

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .remoteDraftUpdated)) { note in
            guard !voiceActive else { return }
            guard let sid = note.userInfo?["sessionId"] as? UUID, sid == sessionId,
                  let text = note.userInfo?["text"] as? String else { return }
            if composerText != text { composerText = text }
        }
    }
}
