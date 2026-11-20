import SwiftUI
import Combine

// MARK: - Thread detail (live transcript + composer)

/// The full chat transcript for one thread — a visual/functional twin of the
/// macOS ClaudeElite chat: live-updating rows, auto-scroll that follows new
/// messages (with a pause-on-scroll-up + jump-to-latest pill), collapsible long
/// bodies, per-tool cards, unified diffs, and a composer with attachments and a
/// send queue.
struct ThreadDetailView: View {
    @Environment(MacLink.self) private var link
    @Environment(\.scenePhase) private var scenePhase
    let thread: ThreadSummary

    @State private var messages: [ChatMessage] = []
    @State private var streaming = false
    @State private var loading = false
    @State private var errorText: String?
    // Set when polls keep failing *after* we already have messages on screen —
    // drives a subtle "not updating" banner + tap-to-retry so a stalled thread
    // is visible and recoverable instead of silently frozen.
    @State private var staleReason: String?
    @State private var pollFailures = 0

    // Scroll behaviour
    @State private var autoScroll = true
    @State private var isNearBottom = true
    @State private var suppressNear = false
    @State private var didInitialScroll = false

    @State private var pollTask: Task<Void, Never>?
    @State private var stopping = false
    @State private var showStop = false
    // The session id this view last loaded. When the focus sync swaps `thread`
    // to a different session, this lets startPolling() tell a real identity
    // change (clear the transcript) from a same-thread resume (keep it).
    @State private var loadedThreadId: String?

    // Backwards pagination. The live poll only ever fetches the NEWEST window
    // (so a push lands instantly and the thread never freezes at the tail);
    // older history is paged in lazily as the user scrolls up, keyed on the
    // oldest-loaded timestamp so nothing is ever lost off either end. `total`
    // is the server's full event count — when we've loaded that many, we're at
    // the very first message.
    @State private var totalEvents = 0
    @State private var hasMoreOlder = false
    @State private var loadingOlder = false
    private let pageSize = 300

    // Model currently driving the thread (from the messages poll) — feeds the
    // toolbar model pill, the twin of the Mac chat header's quick picker.
    @State private var model: String?
    @State private var modelDisplay: String?
    @State private var modelFamily: String?
    @State private var guestModelKey: String?

    private let bottomID = "__transcript_bottom__"

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                transcript
                if let staleReason { staleBanner(staleReason) }
                else if link.showingCached { OfflineCacheBanner() }
                ChatComposer(sessionId: thread.id, streaming: streaming,
                             onStopRequested: { presentStop() }) {
                    Task { await poll(reveal: true) }
                }
            }
        }
        .alert("Stop Claude?", isPresented: $showStop) {
            Button("Stop Claude", role: .destructive) { stop() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Cancel Claude's current turn.")
        }
        .onChange(of: streaming) { _, isStreaming in
            if !isStreaming { dismissStop() }
        }
        .navigationTitle(thread.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ModelPickerMenu(sessionId: thread.id, model: model,
                                modelDisplay: modelDisplay, modelFamily: modelFamily,
                                guestModelKey: guestModelKey) { result in
                    model = result.model
                    modelDisplay = result.modelDisplay
                    modelFamily = result.modelFamily
                    guestModelKey = result.guestModelKey
                }
                Button {
                    autoScroll.toggle()
                    if autoScroll { scrollRequest = .init() }
                } label: {
                    Image(systemName: autoScroll ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .foregroundStyle(autoScroll ? Theme.accent : Theme.textMuted)
                }
            }
        }
        .task(id: thread.id) { await startPolling() }
        .onAppear {
            // Register this as the device's open thread and tell the Mac so it
            // (and any other companion) mirrors our view.
            link.currentOpenThreadId = thread.id
            Task { await link.reportFocus(sessionId: thread.id, projectId: thread.projectId) }
        }
        .onChange(of: scenePhase) { _, phase in
            // Returning from the background: the poll loop may have been torn
            // down (or its LAN socket dropped) while we were away — restart it so
            // the transcript catches up instead of sitting frozen. The Mac keeps
            // streaming into the thread the whole time, so without this the view
            // can be hours stale even though the thread row shows a fresh time.
            if phase == .active {
                Task { await startPolling() }
                // Any scroll issued while we were backgrounded was dropped by
                // the OS; re-pin to the bottom now (no-op if the user scrolled
                // up, since settleToBottom is gated on autoScroll).
                scrollRequest = .init()
            }
        }
        .onChange(of: link.status) { _, s in
            // The user opened this view while the Mac was still unreachable
            // (e.g. after a Wi-Fi handoff). The health poll just confirmed a
            // working base — retry the first load automatically so they don't
            // have to tap the error-state Retry button.
            if s == .connected && messages.isEmpty && !loading {
                Task { await poll(reveal: true) }
            }
        }
        .onDisappear {
            pollTask?.cancel()
            // Only clear if we're still the current thread — navigating A→B sets
            // B's id in onAppear before A's onDisappear runs, so guard on identity.
            if link.currentOpenThreadId == thread.id { link.currentOpenThreadId = nil }
        }
    }

    // A nonce we bump to explicitly request a scroll-to-bottom.
    @State private var scrollRequest = ScrollNonce()
    private struct ScrollNonce: Equatable { let id = UUID() }

    // MARK: Transcript

    @ViewBuilder
    private var transcript: some View {
        if loading && messages.isEmpty {
            Spacer(); ProgressView().tint(Theme.accent); Spacer()
        } else if let errorText, messages.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(Theme.warn)
                Text(errorText).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                Button("Retry") { Task { await poll(reveal: true) } }.buttonStyle(SecondaryButtonStyle())
            }.padding()
            Spacer()
        } else {
            GeometryReader { outer in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if hasMoreOlder {
                                loadOlderHeader
                                    .id("__load_older__")
                                    .onAppear { Task { await loadOlder(proxy) } }
                            }
                            ForEach(messages) { msg in
                                MessageRow(message: msg)
                                    .id(msg.id)
                            }
                            if streaming {
                                StreamingIndicator(
                                    modelName: modelDisplay ?? model,
                                    guestKey: guestModelKey,
                                    family: modelFamily)
                                    .padding(.horizontal, 14).padding(.vertical, 6)
                            }
                            if let qr = quickReplyText {
                                QuickReplyStack(assistantText: qr) { text in
                                    Task { await sendQuick(text) }
                                }
                                .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 6)
                            }
                            Color.clear.frame(height: 1).id(bottomID)
                                .background(GeometryReader { g in
                                    Color.clear.preference(
                                        key: BottomOffsetKey.self,
                                        value: g.frame(in: .named("celscroll")).minY)
                                })
                        }
                        .padding(.vertical, 8)
                    }
                    .defaultScrollAnchor(.bottom)
                    .coordinateSpace(name: "celscroll")
                    .scrollDismissesKeyboard(.interactively)
                    .onPreferenceChange(BottomOffsetKey.self) { minY in
                        let near = minY <= outer.size.height + 140
                        isNearBottom = near
                        if suppressNear { return }
                        if near { autoScroll = true }
                        else if autoScroll { autoScroll = false }   // user scrolled up → pause
                    }
                    .onChange(of: messages.last?.id) { _, _ in maybeAutoScroll(proxy) }
                    .onChange(of: messages.last?.fullLength) { _, _ in maybeAutoScroll(proxy) }
                    .onChange(of: streaming) { _, _ in maybeAutoScroll(proxy) }
                    .onChange(of: scrollRequest) { _, _ in settleToBottom(proxy) }
                    .onChange(of: messages.isEmpty) { _, empty in
                        if !empty && !didInitialScroll {
                            didInitialScroll = true
                            settleToBottom(proxy)
                        }
                    }
                    // Re-pin to the bottom once the scroll view actually has a
                    // real height. When the focus sync opens a thread while its
                    // tab is still off-screen, the initial layout can happen at
                    // zero/placeholder height and the one-shot anchor lands wrong
                    // (blank transcript); this fires when it becomes visible.
                    .onChange(of: outer.size.height) { _, h in
                        if h > 1 { settleToBottom(proxy) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !isNearBottom { jumpButton(proxy) }
                    }
                }
            }
        }
    }

    private func staleBanner(_ reason: String) -> some View {
        Button {
            pollFailures = 0
            Task { await poll(reveal: false) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark").font(.caption)
                Text("Thread not updating — tap to refresh")
                    .font(.caption.weight(.semibold))
                Spacer()
                Image(systemName: "arrow.clockwise").font(.caption)
            }
            .foregroundStyle(Theme.warn)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Theme.warn.opacity(0.10))
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func presentStop() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { showStop = true }
    }

    private func dismissStop() {
        guard showStop else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { showStop = false }
    }

    private func jumpButton(_ proxy: ScrollViewProxy) -> some View {
        Button {
            autoScroll = true
            scrollToBottom(proxy, animated: true)
        } label: {
            Image(systemName: "chevron.down")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(12)
                .background(Theme.accent, in: Circle())
                .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
        }
        .padding(.trailing, 16)
        .padding(.bottom, 12)
        .transition(.scale.combined(with: .opacity))
    }

    private func maybeAutoScroll(_ proxy: ScrollViewProxy) {
        guard autoScroll else { return }
        scrollToBottom(proxy, animated: true)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        suppressNear = true
        let scroll = { proxy.scrollTo(bottomID, anchor: .bottom) }
        if animated { withAnimation(.easeOut(duration: 0.18)) { scroll() } } else { scroll() }
        Task {
            try? await Task.sleep(for: .milliseconds(animated ? 260 : 60))
            suppressNear = false
        }
    }

    /// Scroll to the bottom and re-assert it a few times as the LazyVStack
    /// finishes measuring rows. A single scroll right after a whole thread loads
    /// at once — or when the view was laid out while its tab was still off-screen
    /// (as happens when the cross-device focus sync opens a thread) — can land in
    /// an un-measured region and paint blank; the retries correct it once heights
    /// settle. Gated on `autoScroll`, so a user who scrolled up isn't yanked down.
    private func settleToBottom(_ proxy: ScrollViewProxy) {
        guard autoScroll, !messages.isEmpty else { return }
        // Hold near-bottom detection off for the whole settle window. A scroll
        // that momentarily lands wrong (lazy rows not yet measured, or issued
        // while the tab was off-screen) would otherwise register as "user
        // scrolled up", flip autoScroll off, and strand the transcript blank
        // before the retries land — the exact trap behind the "Jump to latest"
        // pill over an empty transcript.
        suppressNear = true
        proxy.scrollTo(bottomID, anchor: .bottom)
        for delay in [80, 200, 450, 800, 1150] {
            Task {
                try? await Task.sleep(for: .milliseconds(delay))
                guard autoScroll, !messages.isEmpty else { return }
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        }
        Task {
            try? await Task.sleep(for: .milliseconds(1300))
            suppressNear = false
        }
    }

    private var loadOlderHeader: some View {
        HStack {
            Spacer()
            if loadingOlder {
                ProgressView().tint(Theme.accent)
            } else {
                Label("Earlier messages", systemImage: "arrow.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textMuted)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    // MARK: Pagination

    /// Upsert a fetched window into `messages` without ever dropping already
    /// loaded events. Keyed by id so a streaming reply that grew since the last
    /// poll replaces its stale copy, and older pages prepend cleanly. Kept in
    /// timestamp order (the server's native order) so rows never shuffle.
    private func merge(_ incoming: [ChatMessage], total: Int?) {
        var byId: [String: ChatMessage] = Dictionary(minimumCapacity: messages.count + incoming.count)
        for m in messages { byId[m.id] = m }
        for m in incoming { byId[m.id] = m }
        messages = byId.values.sorted { ($0.timestamp ?? 0) < ($1.timestamp ?? 0) }
        if let total { totalEvents = total }
        hasMoreOlder = messages.count < totalEvents
    }

    /// Cursor for the next incremental poll: the newest timestamp we already
    /// hold. Re-fetching that exact instant is intentional — ties are deduped by
    /// id in `merge`, and it means an event sharing a timestamp with the tail
    /// can't slip through the gap.
    private var pollCursor: Double? { messages.last?.timestamp }

    /// Page one window of older history in, anchored so the viewport doesn't
    /// jump. Uses the oldest-loaded timestamp as the cursor; if a page fails to
    /// grow the transcript (e.g. a burst of identical timestamps at the seam),
    /// we stop to avoid looping.
    private func loadOlder(_ proxy: ScrollViewProxy) async {
        guard hasMoreOlder, !loadingOlder,
              let cursor = messages.first?.timestamp else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        let anchorId = messages.first?.id
        let before = messages.count
        do {
            let resp = try await link.fetchMessages(sessionId: thread.id,
                                                    limit: pageSize, full: true, until: cursor)
            merge(resp.messages, total: resp.total)
            if messages.count <= before { hasMoreOlder = false }   // no progress → at the seam
            // Restore the previous top row so prepended content grows upward
            // instead of yanking the user's place in the thread.
            if let anchorId { proxy.scrollTo(anchorId, anchor: .top) }
        } catch {
            // Leave the header in place; scrolling up again retries.
        }
    }

    // MARK: Live polling

    private func startPolling() async {
        pollTask?.cancel()
        // If this view was swapped to a DIFFERENT session (the cross-device
        // focus sync does this when the Mac opens/creates a thread — e.g. a
        // bake-off session), drop the previous thread's transcript first.
        // Otherwise merge() folds the new session's events into the old ones
        // and the two threads render concatenated. Only clear on a real
        // identity change, never on a same-thread scene resume (that flashes blank).
        if loadedThreadId != thread.id {
            messages = []
            totalEvents = 0
            hasMoreOlder = false
            didInitialScroll = false
            loadedThreadId = thread.id
        }
        pollFailures = 0
        staleReason = nil
        let firstLoad = messages.isEmpty
        await poll(reveal: true)
        // Genuine first load of this thread (typically opened by the cross-device
        // focus sync): force a snap to the bottom even if a mislanded early
        // scroll flipped autoScroll off, so it never opens parked in the blank
        // region. Not done on foreground re-polls, which preserve scroll place.
        if firstLoad && !messages.isEmpty {
            autoScroll = true
            didInitialScroll = true
            scrollRequest = .init()
        }
        pollTask = Task {
            while !Task.isCancelled {
                let delay = streaming ? 1_400 : 4_000
                try? await Task.sleep(for: .milliseconds(delay))
                if Task.isCancelled { return }
                await poll(reveal: false)
            }
        }
    }

    /// Text of the latest assistant reply to offer quick-reply chips for —
    /// nil while streaming or once the user has already replied after it.
    private var quickReplyText: String? {
        guard !streaming else { return nil }
        guard let lastAssistant = messages.last(where: { $0.kind == "assistantText" && !$0.text.isEmpty }) else { return nil }
        if let idx = messages.firstIndex(of: lastAssistant) {
            let after = messages[messages.index(after: idx)...]
            if after.contains(where: { $0.roleEnum == .user }) { return nil }
        }
        return lastAssistant.text
    }

    /// Send a tapped quick-reply into the thread, then refresh immediately.
    private func sendQuick(_ text: String) async {
        do {
            autoScroll = true
            try await link.sendMessage(sessionId: thread.id, text: text)
            scrollRequest = .init()
            await poll(reveal: true)
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Emergency stop — cancel Claude's current turn on the Mac, then refresh so
    /// the streaming indicator clears immediately.
    private func stop() {
        guard !stopping else { return }
        stopping = true
        Task {
            defer { stopping = false }
            _ = try? await link.stopThread(sessionId: thread.id)
            streaming = false
            dismissStop()
            await poll(reveal: false)
        }
    }

    private func poll(reveal: Bool) async {
        if reveal && messages.isEmpty { loading = true }
        defer { loading = false }
        do {
            // After the first load, ask only for what landed since the newest
            // event we hold. A steady-state poll is then a few hundred bytes
            // rather than the whole 300-message window re-sent every 1.4s —
            // which is what pushed slow links past the request timeout.
            let cursor = messages.isEmpty ? nil : pollCursor
            let resp = try await link.fetchMessages(sessionId: thread.id, limit: pageSize,
                                                    full: true, since: cursor)
            // `total` is scoped to the since-window; `sessionTotal` counts the
            // whole thread, which is what drives "load earlier".
            merge(resp.messages, total: cursor == nil ? resp.total : (resp.sessionTotal ?? totalEvents))
            streaming = resp.streaming ?? false
            if let m = resp.model {
                model = m
                modelDisplay = resp.modelDisplay
                modelFamily = resp.modelFamily
                guestModelKey = resp.guestModelKey
            }
            errorText = nil
            pollFailures = 0
            staleReason = nil
        } catch {
            pollFailures += 1
            NSLog("CEL_DIAG transcript poll failed (\(pollFailures)) for \(thread.id): \(error.localizedDescription)")
            if messages.isEmpty {
                errorText = error.localizedDescription
            } else if pollFailures >= 2 {
                // Two misses in a row while a transcript is on screen: tell the
                // user it's not live rather than leaving them staring at a frozen
                // thread. Polling keeps running underneath and clears this on the
                // next success.
                staleReason = error.localizedDescription
            }
        }
    }

}

private struct BottomOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// MARK: - Streaming indicator (three pulsing dots)

extension ModelBrand {
    /// Short family name for the working indicator ("Qwen is working…"). nil for
    /// brands with no clean family word, so the caller can fall back to the id.
    var spokenName: String? {
        switch self {
        case .qwen:      return "Qwen"
        case .meta:      return "Llama"
        case .mistral:   return "Mistral"
        case .deepseek:  return "DeepSeek"
        case .gemma:     return "Gemma"
        case .anthropic: return "Claude"
        case .xai:       return "Grok"
        case .ollama, .openrouter, .huggingface, .none: return nil
        }
    }
}

private struct StreamingIndicator: View {
    /// Display name of whatever model is actually driving this turn — a Claude
    /// model, or a guest agent (local MLX, cloud). Nil falls back to "Claude".
    var modelName: String?
    var guestKey: String?
    var family: String?

    @State private var phase = 0
    private let timer = Timer.publish(every: 0.32, on: .main, in: .common).autoconnect()

    /// "<Family> is working…" — the family/brand name, not the full model
    /// string: "Claude" for any Claude model, "Qwen" for any Qwen, etc.
    /// Hardcoding "Claude" was wrong whenever a guest model was answering.
    private var label: String {
        let isGuest = guestKey?.isEmpty == false
        let name: String
        if !isGuest {
            name = "Claude"                                   // any Claude model
        } else {
            name = brand.spokenName                           // Qwen / Llama / …
                ?? leadingLetters(modelName)                  // GLM, etc.
                ?? "Agent"
        }
        return "\(name) is working…"
    }

    /// Leading run of letters as a family word ("GLM-4 9B" → "GLM").
    private func leadingLetters(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        let run = s.prefix { $0.isLetter }
        return run.isEmpty ? nil : String(run)
    }
    private var brand: ModelBrand {
        ModelBrand.detect(providerId: guestKey?.components(separatedBy: ":").first ?? "",
                          modelId: guestKey ?? modelName ?? "")
    }
    private var tint: Color {
        // Match the model pill: brand color for guests, family color for Claude.
        if guestKey?.isEmpty == false, brand.pathD != nil { return brand.brandColor }
        return modelFamilyColor(family)
    }

    var body: some View {
        HStack(spacing: 6) {
            ModelBrandLogo(brand: brand, fallbackSymbol: "sparkles",
                           accent: tint, size: 13)
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(tint)
                        .frame(width: 6, height: 6)
                        .opacity(phase == i ? 1 : 0.3)
                }
            }
            Text(label).font(.caption2).foregroundStyle(Theme.textMuted).lineLimit(1)
            Spacer()
        }
        .onReceive(timer) { _ in phase = (phase + 1) % 3 }
    }
}

// MARK: - Message row dispatch

struct MessageRow: View {
    let message: ChatMessage

    var body: some View {
        switch message.kind {
        case "toolUse":
            ToolCallCard(message: message)
                .padding(.horizontal, 12).padding(.vertical, 3)
        case "toolResult":
            ToolResultRow(message: message)
                .padding(.horizontal, 12).padding(.vertical, 3)
        case "assistantThinking":
            ThinkingRow(message: message)
                .padding(.horizontal, 12).padding(.vertical, 3)
        case "systemInit", "turnResult", "rateLimit":
            SystemRow(message: message)
                .padding(.horizontal, 12).padding(.vertical, 3)
        case "error":
            ErrorRow(message: message)
                .padding(.horizontal, 12).padding(.vertical, 3)
        default:
            if message.roleEnum == .user {
                UserBubbleRow(message: message)
                    .padding(.horizontal, 12).padding(.vertical, 3)
            } else {
                AssistantRow(message: message)
                    .padding(.horizontal, 12).padding(.vertical, 3)
            }
        }
    }
}

// MARK: - Collapsible body

/// Shows the first `collapsedLines` lines of a body with a "Show more" toggle;
/// used for long assistant/user/tool bodies so the transcript stays scannable.
struct CollapsibleBody: View {
    let text: String
    var markdown: Bool = false
    var mono: Bool = false
    var font: Font = .callout
    var color: Color = Theme.textPrimary
    var collapsedLines = 16
    var collapsedChars = 1100

    @State private var expanded = false

    private var lineCount: Int { text.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) } + 1 }
    private var isLong: Bool { lineCount > collapsedLines || text.count > collapsedChars }

    private var shown: String {
        if expanded || !isLong { return text }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(collapsedLines).joined(separator: "\n")
        if lines.count > collapsedChars { lines = String(lines.prefix(collapsedChars)) }
        return lines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            body(for: shown)
            if isLong {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    Label(expanded ? "Show less" : "Show more · \(lineCount) lines",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func body(for s: String) -> some View {
        if markdown {
            ChatMarkdownText(text: s, font: font, color: color)
        } else {
            Text(s)
                .font(mono ? .system(.footnote, design: .monospaced) : font)
                .foregroundStyle(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Row header

private struct RowHeader: View {
    let icon: String
    let label: String
    let tint: Color
    var model: String? = nil
    var date: Date? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption2).foregroundStyle(tint)
            Text(label).font(.caption.weight(.bold)).foregroundStyle(tint)
            Spacer()
            if let model, !model.isEmpty {
                Text(model).font(.caption2).foregroundStyle(Theme.textMuted).lineLimit(1)
            }
            if let date {
                Text(date.relativeShort()).font(.caption2).foregroundStyle(Theme.textMuted)
            }
        }
    }
}

// MARK: - Assistant text

private struct AssistantRow: View {
    let message: ChatMessage
    var body: some View {
        railCard(rail: Theme.accent, bg: Theme.assistantBubble) {
            RowHeader(icon: "sparkles", label: message.model?.contains(":") == true ? "Agent" : "Claude",
                      tint: Theme.accent, model: message.model, date: message.date)
            if !message.text.isEmpty {
                CollapsibleBody(text: message.text, markdown: true)
            }
            truncationHint(message)
        }
    }
}

// MARK: - User bubble (right-aligned gradient, macOS twin)

private struct UserBubbleRow: View {
    let message: ChatMessage

    private var attachments: [MessageAttachment] {
        message.attachmentPaths.map { MessageAttachment(path: $0) }
    }
    private var bodyText: String { message.displayText }

    var body: some View {
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 6) {
                if !attachments.isEmpty {
                    MessageAttachmentsView(sessionId: message.sessionId, attachments: attachments, date: message.date)
                }
                if !bodyText.isEmpty {
                    VStack(alignment: .trailing, spacing: 4) {
                        CollapsibleBody(text: bodyText, markdown: false, font: .callout, color: .white)
                        if let d = message.date {
                            Text(d.relativeShort()).font(.caption2).foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Theme.userGradient, in: RoundedRectangle(cornerRadius: 16))
                } else if let d = message.date {
                    Text(d.relativeShort()).font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
            .frame(maxWidth: 320, alignment: .trailing)
        }
    }
}

// MARK: - Thinking

private struct ThinkingRow: View {
    let message: ChatMessage
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain").font(.caption2).foregroundStyle(Theme.textMuted)
                    Text("Thinking").font(.caption.weight(.bold)).foregroundStyle(Theme.textMuted)
                    Text("\(message.fullLength ?? message.text.count) chars")
                        .font(.caption2).foregroundStyle(Theme.textMuted.opacity(0.7))
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
            .buttonStyle(.plain)
            if expanded && !message.text.isEmpty {
                Text(message.text)
                    .font(.footnote).italic()
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Theme.thinkingBg, in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Tool result

private struct ToolResultRow: View {
    let message: ChatMessage
    @State private var expanded = false
    private var isError: Bool { message.isError ?? false }
    private var firstLine: String {
        message.text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: isError ? "xmark.octagon.fill" : "arrow.down.right.circle")
                        .font(.caption2).foregroundStyle(isError ? Theme.danger : Theme.textSecondary)
                    Text(isError ? "Error" : "Result")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(isError ? Theme.danger : Theme.textSecondary)
                    Text(firstLine).font(.caption2).foregroundStyle(Theme.textMuted)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("\(message.fullLength ?? message.text.count) B")
                        .font(.caption2).foregroundStyle(Theme.textMuted)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
            .buttonStyle(.plain)
            if expanded && !message.text.isEmpty {
                CollapsibleBody(text: message.text, mono: true,
                                color: isError ? Theme.danger : Theme.textSecondary,
                                collapsedLines: 40, collapsedChars: 4000)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isError ? Theme.danger.opacity(0.08) : Theme.toolBubble)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isError ? Theme.danger.opacity(0.3) : Color.clear, lineWidth: 1)
        )
    }
}

// MARK: - System + error

private struct SystemRow: View {
    let message: ChatMessage
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "gearshape.fill").font(.caption2).foregroundStyle(Theme.textMuted)
            Text(message.text.isEmpty ? label : message.text)
                .font(.caption).foregroundStyle(Theme.textMuted)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let d = message.date {
                Text(d.relativeShort()).font(.caption2).foregroundStyle(Theme.textMuted)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
    private var label: String {
        switch message.kind {
        case "systemInit": return "Session started"
        case "turnResult": return "Turn complete"
        case "rateLimit": return "Rate limited"
        default: return "System"
        }
    }
}

private struct ErrorRow: View {
    let message: ChatMessage
    var body: some View {
        railCard(rail: Theme.danger, bg: Theme.danger.opacity(0.08)) {
            RowHeader(icon: "exclamationmark.triangle.fill", label: "Error", tint: Theme.danger, date: message.date)
            if !message.text.isEmpty {
                CollapsibleBody(text: message.text, mono: true, color: Theme.danger)
            }
        }
    }
}

private struct truncationHint: View {
    let message: ChatMessage
    init(_ message: ChatMessage) { self.message = message }
    var body: some View {
        if message.isTruncated {
            Text("…(\(message.fullLength ?? 0) chars — open on Mac for the rest)")
                .font(.caption2).foregroundStyle(Theme.textMuted)
        }
    }
}

// MARK: - Rail card wrapper

@ViewBuilder
private func railCard<Content: View>(rail: Color, bg: Color, @ViewBuilder _ content: () -> Content) -> some View {
    HStack(alignment: .top, spacing: 0) {
        RoundedRectangle(cornerRadius: 2).fill(rail).frame(width: 3)
        VStack(alignment: .leading, spacing: 6) { content() }
            .padding(.leading, 12).padding(.vertical, 10).padding(.trailing, 12)
    }
    .background(RoundedRectangle(cornerRadius: 10).fill(bg))
}

/// Shown while transcripts/threads are being served from the on-device
/// ConversationCache because the Mac can't be reached.
struct OfflineCacheBanner: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "icloud.slash").font(.caption)
            Text("Offline — showing saved copy").font(.caption.weight(.semibold))
            Spacer()
        }
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Theme.surfaceRaised.opacity(0.6))
    }
}
