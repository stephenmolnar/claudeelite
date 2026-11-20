import SwiftUI

struct VoiceView: View {
    @Environment(MacLink.self) private var link
    @State private var speech = SpeechController()

    @State private var active: VoiceActive?
    @State private var activePollTask: Task<Void, Never>?
    @State private var partialDebounce: Task<Void, Never>?
    @State private var sendCommandTask: Task<Void, Never>?
    @State private var lastSentText = ""
    @State private var statusMessage: String?
    @State private var sending = false
    @State private var showingTargetPicker = false
    @State private var showingNewSession = false
    @State private var retargeting = false
    @State private var stopping = false
    @State private var showStreamingChoice = false
    /// Set when the user starts a brand-new session from this tab, so the first
    /// send into it jumps over to History to watch Claude reply.
    @State private var startedNewSession = false
    /// True while capturing a spoken COMMAND (not dictation). Kept separate so a
    /// command phrase is dispatched to the Mac's command handler and never typed
    /// into the composer.
    @State private var commandListening = false
    @State private var runningCommand = false

    private let sendPhrases = ["send message", "send it", "send that", "send the message"]

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 14) {
                    activeHeader
                    transcriptArea
                    VoiceWaveform(level: speech.level, active: speech.isListening)
                    micArea
                    controlButtons
                    Spacer().frame(height: 8)
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingNewSession = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .foregroundStyle(Theme.accent)
                    .disabled(link.status != .connected)
                    .help("Start a new session to dictate into")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 6) {
                        StatusDot(status: link.status)
                        Text(link.status.label).font(.caption2).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .onAppear { startActivePoll() }
        .onDisappear {
            activePollTask?.cancel()
            if speech.isListening { cancelDictation() }
        }
        .sheet(isPresented: $showingTargetPicker) {
            ThreadTargetPicker(currentSessionId: active?.sessionId) { thread in
                applyTarget(thread)
            }
            .environment(link)
        }
        .sheet(isPresented: $showingNewSession) {
            NewSessionView(onStarted: {
                showingNewSession = false
                startedNewSession = true
                // A brand-new thread must start with a blank draft — drop any
                // transcript left over from the previous target so it doesn't
                // bleed into the new session.
                resetComposerState()
                statusMessage = "New session started — dictate away."
                // The Mac makes the new session the voice target; pull it in
                // immediately rather than waiting for the 2s poll.
                Task { active = try? await link.voiceActive() }
            })
            .environment(link)
        }
        .confirmationDialog("Claude is still working",
                            isPresented: $showStreamingChoice,
                            titleVisibility: .visible) {
            Button("Queue message") { Task { await performSend(interrupt: false) } }
            Button("Stop Claude & send now", role: .destructive) {
                Task { await performSend(interrupt: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Queue this to send when the current turn finishes, or stop Claude and send it right now.")
        }
    }

    // MARK: Active header

    private var activeHeader: some View {
        VStack(spacing: 8) {
            targetCard
            // Model pill for the target thread — lives outside the card button
            // so the menu gets the tap. Twin of the Mac chat header's picker.
            if let active, active.active, let sid = active.sessionId {
                HStack(spacing: 8) {
                    Text("Model").font(.caption2).foregroundStyle(Theme.textSecondary)
                    ModelPickerMenu(sessionId: sid, model: active.model,
                                    modelDisplay: active.modelDisplay,
                                    modelFamily: active.modelFamily,
                                    guestModelKey: active.guestModelKey)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    private var targetCard: some View {
        Button {
            guard link.status == .connected else { return }
            showingTargetPicker = true
        } label: {
            Group {
                if let active, active.active {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: "scope").foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Dictating into")
                                    .font(.caption2).foregroundStyle(Theme.textSecondary)
                                Text(active.title?.isEmpty == false ? active.title! : "Focused chat")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            changeAffordance
                        }
                        targetMeta(active)
                    }
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: "scope").foregroundStyle(Theme.warn)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No thread targeted")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            Text("Tap to choose which chat to dictate into.")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        changeAffordance
                    }
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(link.status != .connected)
        .padding(.top, 8)
    }

    private var changeAffordance: some View {
        Group {
            if retargeting {
                ProgressView().tint(Theme.accent)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "list.bullet")
                    Text("Change")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
            }
        }
    }

    /// Extra context about the targeted thread: which project folder it lives
    /// in, its short id, and when it was started / last replied — so there's
    /// more to go on than the first few words of the title.
    @ViewBuilder
    private func targetMeta(_ active: VoiceActive) -> some View {
        let hasIdentity = active.folderLabel != nil || active.shortSessionId != nil
        let hasTimes = active.createdDate != nil || active.lastReplyDate != nil
        if hasIdentity || hasTimes {
            VStack(alignment: .leading, spacing: 5) {
                Divider().overlay(Theme.textMuted.opacity(0.25))
                if hasIdentity {
                    HStack(spacing: 12) {
                        if let folder = active.folderLabel {
                            HStack(spacing: 5) {
                                if let pid = active.projectId {
                                    ProjectIconView(projectId: pid, colorHex: nil,
                                                    name: folder, size: 20)
                                } else {
                                    Image(systemName: "folder.fill").font(.system(size: 11))
                                }
                                Text(folder).lineLimit(1)
                            }
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                        }
                        if let sid = active.shortSessionId {
                            metaChip("number", sid, monospaced: true)
                        }
                        Spacer(minLength: 0)
                    }
                }
                if hasTimes {
                    HStack(spacing: 12) {
                        if let started = active.createdDate {
                            metaChip("flag.fill", "Started \(started.dictationStamp)")
                        }
                        if let reply = active.lastReplyDate {
                            metaChip("arrowshape.turn.up.left.fill", "Reply \(reply.dictationStamp)")
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private func metaChip(_ icon: String, _ text: String, monospaced: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9))
            Text(text)
                .font(monospaced ? .caption2.monospaced() : .caption2)
                .lineLimit(1)
        }
        .foregroundStyle(Theme.textSecondary)
    }

    private func applyTarget(_ thread: ThreadSummary) {
        showingTargetPicker = false
        // Switching to an existing thread means this is no longer the fresh
        // session we'd auto-open in History.
        startedNewSession = false
        // Entering a different thread starts a fresh draft — clear the previous
        // target's transcript so it doesn't carry over.
        resetComposerState()
        retargeting = true
        Task {
            defer { retargeting = false }
            do {
                let result = try await link.voiceTarget(sessionId: thread.id)
                active = result
                statusMessage = "Now dictating into “\(thread.displayTitle)”."
            } catch {
                statusMessage = "Couldn't switch thread: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Transcript

    private var transcriptArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(speech.transcript.isEmpty ? "Tap the mic and start talking…" : speech.transcript)
                    .font(.title3)
                    .foregroundStyle(speech.transcript.isEmpty ? Theme.textMuted : Theme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .padding(.vertical, 4)
                // Invisible anchor we keep scrolled into view so the newest words are
                // always visible no matter how long the message gets.
                Color.clear.frame(height: 1).id("transcriptBottom")
            }
            .onChange(of: speech.transcript) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("transcriptBottom", anchor: .bottom)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 4)
    }

    // MARK: Mic + waveform

    private var micArea: some View {
        // "Dictating" excludes command capture so the dictation mic stays calm
        // (accent, not red) while a command is being spoken.
        let dictating = speech.isListening && !commandListening
        let tint = dictating ? Theme.danger : Theme.accent
        return ZStack {
            // Soft glow that breathes with the mic level — sits behind the button only,
            // so it never covers the waveform strip above.
            Circle()
                .fill(RadialGradient(colors: [tint.opacity(0.38), tint.opacity(0.0)],
                                     center: .center, startRadius: 12, endRadius: 88))
                .frame(width: 190, height: 190)
                .scaleEffect(1.0 + CGFloat(speech.level) * 0.45)
                .opacity(dictating ? 1 : 0.45)
                .animation(.easeOut(duration: 0.12), value: speech.level)

            Button {
                dictating ? finishDictation(autoSend: false) : startDictation()
            } label: {
                ZStack {
                    Circle()
                        .fill(tint)
                        .frame(width: 96, height: 96)
                        .shadow(color: tint.opacity(0.6), radius: 16)
                    Image(systemName: dictating ? "stop.fill" : "mic.fill")
                        .font(.system(size: 36, weight: .bold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            // Disabled while a command is being spoken so dictation and command
            // capture can never fight over the same microphone.
            .disabled((link.status != .connected && !speech.isListening) || commandListening)
        }
        .frame(height: 150)
    }

    // MARK: Controls

    private var controlButtons: some View {
        VStack(spacing: 12) {
            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            commandButton

            HStack(spacing: 12) {
                Button { finishDictation(autoSend: false) } label: {
                    Label("Done", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!speech.isListening && speech.transcript.isEmpty)

                Button { cancelDictation() } label: {
                    Label("Cancel", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!speech.isListening && speech.transcript.isEmpty)
            }

            if active?.streaming == true {
                Button(role: .destructive) { stopClaude() } label: {
                    if stopping { ProgressView().frame(maxWidth: .infinity) }
                    else { Label("Stop Claude", systemImage: "stop.circle.fill").frame(maxWidth: .infinity) }
                }
                .buttonStyle(StopButtonStyle())
                .disabled(stopping || link.status != .connected)
            }

            Button { sendMessage() } label: {
                if sending { ProgressView().frame(maxWidth: .infinity) }
                else { Label("Send to Claude", systemImage: "paperplane.fill").frame(maxWidth: .infinity) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(sending || link.status != .connected)
        }
    }

    /// A deliberately separate button from the mic: tap to speak a COMMAND
    /// ("attach the most recent screenshot", "open thread with most recent
    /// reply"). Kept apart from dictation so a command is never mistaken for
    /// words to type into the message.
    private var commandButton: some View {
        Button {
            commandListening ? finishCommandListening() : startCommandListening()
        } label: {
            if runningCommand {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Label(commandListening ? "Stop & run command" : "Speak a command",
                      systemImage: commandListening ? "stop.circle.fill" : "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(SecondaryButtonStyle())
        .tint(.purple)
        // Available whenever connected and not mid-dictation; while a command is
        // being spoken it stays enabled so it can be tapped to stop & run.
        .disabled(runningCommand
                  || (link.status != .connected && !commandListening)
                  || (speech.isListening && !commandListening))
    }

    /// Emergency stop for the focused voice-target session — cancels Claude's
    /// current turn on the Mac, then refreshes the active state so the button
    /// disappears once the turn is actually gone.
    private func stopClaude() {
        guard !stopping else { return }
        stopping = true
        Task {
            defer { stopping = false }
            do {
                _ = try await link.voiceStop()
                statusMessage = "Stopped Claude."
            } catch {
                statusMessage = "Couldn't stop: \(error.localizedDescription)"
            }
            active = (try? await link.voiceActive()) ?? active
        }
    }

    // MARK: Active polling

    private func startActivePoll() {
        activePollTask?.cancel()
        activePollTask = Task {
            while !Task.isCancelled {
                if link.status == .connected {
                    active = try? await link.voiceActive()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Dictation flow

    private func startDictation() {
        statusMessage = nil
        Task {
            guard await speech.requestAuthorization() else {
                statusMessage = speechDeniedMessage()
                return
            }
            do {
                try? await link.voiceBegin()
                lastSentText = ""
                speech.onPartial = { text in handlePartial(text) }
                try speech.start()
            } catch {
                statusMessage = "Couldn't start the microphone: \(error.localizedDescription)"
            }
        }
    }

    private func handlePartial(_ text: String) {
        // Voice command detection for auto-send. Firing the instant a partial
        // ends with a trigger phrase mis-sends: a natural sentence like
        // "…send the message to Bob" momentarily settles on "…send the message"
        // during a pause before the next words arrive, and a bare "send the
        // message" strips to empty. So only commit the send if the phrase is
        // STILL the tail after a short silence AND there's real text in front of
        // it — any newer partial cancels the pending command.
        if let stripped = strippedForSend(text), !stripped.isEmpty {
            partialDebounce?.cancel()
            sendCommandTask?.cancel()
            sendCommandTask = Task {
                try? await Task.sleep(for: .milliseconds(1000))
                guard !Task.isCancelled else { return }
                guard let confirmed = strippedForSend(speech.transcript),
                      !confirmed.isEmpty else { return }
                finishDictation(autoSend: true, overrideText: confirmed)
            }
            return
        }
        // A fresh, non-command partial means the user kept talking — void any
        // auto-send that was waiting on a pause.
        sendCommandTask?.cancel()
        partialDebounce?.cancel()
        partialDebounce = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            guard text != lastSentText else { return }
            lastSentText = text
            try? await link.voicePartial(text)
        }
    }

    private func finishDictation(autoSend: Bool, overrideText: String? = nil) {
        partialDebounce?.cancel()
        sendCommandTask?.cancel()
        let captured = speech.stop()
        let finalText = overrideText ?? captured
        Task {
            try? await link.voiceFinal(finalText)
            // Voice-command auto-send ("send it") can't surface a choice mid-
            // speech, so it takes the safe default: queue if Claude is busy.
            if autoSend { await performSend(interrupt: false) }
        }
    }

    private func cancelDictation() {
        partialDebounce?.cancel()
        sendCommandTask?.cancel()
        _ = speech.stop()
        speech.reset()
        Task { try? await link.voiceCancel() }
        statusMessage = "Dictation cancelled."
    }

    /// Wipe all local composing state so the next thread/session starts from a
    /// blank draft. Used when starting a new session or switching targets — the
    /// transcript is what the view shows, so a stale one reads as "it kept my
    /// old draft." Also drops any in-flight dictation on the Mac's old target.
    private func resetComposerState() {
        partialDebounce?.cancel()
        sendCommandTask?.cancel()
        if speech.isListening { _ = speech.stop() }
        speech.reset()
        lastSentText = ""
        Task { try? await link.voiceCancel() }
    }

    // MARK: Command flow

    /// Start listening for a spoken command. Unlike dictation this does NOT open
    /// a voice session on the Mac or stream partials into the composer — the
    /// phrase is read from the recognizer on stop and dispatched as a command.
    private func startCommandListening() {
        statusMessage = nil
        Task {
            guard await speech.requestAuthorization() else {
                statusMessage = speechDeniedMessage()
                return
            }
            do {
                speech.onPartial = { _ in }   // no streaming — command is read on stop
                try speech.start()
                commandListening = true
                statusMessage = "Listening for a command…"
            } catch {
                statusMessage = "Couldn't start the microphone: \(error.localizedDescription)"
            }
        }
    }

    private func finishCommandListening() {
        let captured = speech.stop()
        speech.reset()
        commandListening = false
        let phrase = captured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else {
            statusMessage = "No command heard."
            return
        }
        runningCommand = true
        Task {
            defer { runningCommand = false }
            do {
                let outcome = try await link.voiceCommand(phrase)
                if let msg = outcome.message, !msg.isEmpty {
                    statusMessage = msg
                } else if outcome.ok {
                    statusMessage = "Command run."
                } else {
                    statusMessage = "Didn't recognize “\(phrase)”."
                }
            } catch {
                statusMessage = "Command failed: \(error.localizedDescription)"
            }
        }
    }

    private func sendMessage() {
        partialDebounce?.cancel()
        sendCommandTask?.cancel()
        if speech.isListening {
            let captured = speech.stop()
            Task {
                try? await link.voiceFinal(captured)
                await routeSend()
            }
        } else {
            Task { await routeSend() }
        }
    }

    /// Decide how the tapped Send should behave. If the target session is mid-
    /// turn, offer the queue-vs-interrupt choice; otherwise send straight away.
    private func routeSend() async {
        // Refresh streaming state right before deciding so we don't act on a
        // stale 2s poll.
        active = (try? await link.voiceActive()) ?? active
        if active?.streaming == true {
            showStreamingChoice = true
        } else {
            await performSend(interrupt: false)
        }
    }

    private func performSend(interrupt: Bool = false) async {
        sending = true
        defer { sending = false }
        do {
            let result = try await link.voiceSend(interrupt: interrupt)
            if result.didQueue {
                if let pos = result.queuePosition, pos > 0 {
                    statusMessage = "Queued (#\(pos)) — sends when Claude finishes."
                } else {
                    statusMessage = "Queued — sends when Claude finishes."
                }
            } else if result.didInterrupt {
                statusMessage = "Stopped Claude and sent."
            } else {
                statusMessage = "Sent to Claude."
            }
            speech.reset()
            // If this was the first send into a session started from here, jump
            // to History and open its transcript so Claude's reply is visible.
            if startedNewSession {
                startedNewSession = false
                openNewSessionInHistory()
            }
        } catch {
            statusMessage = "Send failed: \(error.localizedDescription)"
        }
    }

    /// Build a minimal `ThreadSummary` from the active voice target and hand it
    /// to History via `.celOpenThread` (RootView switches the tab, HistoryView
    /// pushes the detail). ThreadDetailView fetches by session id, so it doesn't
    /// need the thread to be in the list yet.
    private func openNewSessionInHistory() {
        guard let sid = active?.sessionId, !sid.isEmpty else { return }
        let thread = ThreadSummary(
            id: sid,
            title: active?.title,
            workingDir: active?.workingDir,
            updatedAt: active?.updatedAt,
            totalCost: nil,
            projectId: active?.projectId
        )
        NotificationCenter.default.post(name: .celOpenThread,
                                        object: nil,
                                        userInfo: ["thread": thread])
    }

    // MARK: Helpers

    private func strippedForSend(_ text: String) -> String? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for phrase in sendPhrases {
            if lower.hasSuffix(phrase) {
                let cut = String(text.dropLast(phrase.count))
                return cut.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            }
        }
        return nil
    }

    private func speechDeniedMessage() -> String {
        if case let .denied(msg) = speech.state { return msg }
        return "Microphone or speech permission was denied."
    }
}

// MARK: - Waveform

/// A live, full-width equalizer that continuously animates while listening. Each bar
/// has its own speed/phase so the whole strip ripples organically, and the overall
/// amplitude tracks the mic `level`. Idle, it settles into a gentle shimmer.
struct VoiceWaveform: View {
    var level: Float
    var active: Bool

    private let barCount = 29

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let spacing: CGFloat = 3
                let barW = max(2, (geo.size.width - spacing * CGFloat(barCount - 1)) / CGFloat(barCount))
                HStack(alignment: .center, spacing: spacing) {
                    ForEach(0..<barCount, id: \.self) { i in
                        Capsule()
                            .fill(
                                LinearGradient(colors: [Theme.accent, Theme.accentBright],
                                               startPoint: .bottom, endPoint: .top)
                            )
                            .frame(width: barW, height: barHeight(i, t: t, maxH: geo.size.height))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                .opacity(active ? 1.0 : 0.5)
            }
        }
        .frame(height: 58)
    }

    private func barHeight(_ i: Int, t: TimeInterval, maxH: CGFloat) -> CGFloat {
        let center = Double(barCount - 1) / 2.0
        let dist = abs(Double(i) - center) / center            // 0 center .. 1 edge
        let envelope = pow(1.0 - dist, 0.7)                    // taller toward the middle
        // Per-bar oscillation — varied speeds/phases give an organic ripple.
        let speed = 5.0 + Double(i % 6) * 1.3
        let phase = Double(i) * 0.6
        let osc = 0.5 + 0.5 * sin(t * speed + phase)
        let lvl = Double(level)
        let idle = active ? 0.05 : 0.03
        let amp = active ? (0.12 + lvl * 1.4) : 0.02
        let h = idle + amp * envelope * osc
        return maxH * CGFloat(min(1.0, max(0.04, h)))
    }
}

extension Date {
    /// Compact, glanceable stamp for the dictation header: time-only if today,
    /// "Yesterday h:mm a" if yesterday, otherwise "MMM d, h:mm a".
    var dictationStamp: String {
        let cal = Calendar.current
        let time = DateFormatter()
        time.dateFormat = "h:mm a"
        if cal.isDateInToday(self) { return time.string(from: self) }
        if cal.isDateInYesterday(self) { return "Yesterday " + time.string(from: self) }
        let full = DateFormatter()
        full.dateFormat = "MMM d, h:mm a"
        return full.string(from: self)
    }
}

/// A filled, alarming button for the emergency stop control.
struct StopButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.white)
            .padding(.vertical, 14)
            .background(Theme.danger.opacity(configuration.isPressed ? 0.7 : 1.0),
                        in: RoundedRectangle(cornerRadius: 12))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.textPrimary)
            .padding(.vertical, 12)
            .background(Theme.surfaceRaised.opacity(configuration.isPressed ? 0.6 : 1.0),
                        in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Thread target picker

/// Sheet that lists Mac threads so the user can pick which one voice dictation
/// lands in. Selecting a thread focuses it on the Mac (via /v1/voice/target).
/// Threads are grouped by project folder into collapsible sections, mirroring
/// the History tab's grouped list; search falls back to a flat list.
struct ThreadTargetPicker: View {
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss

    let currentSessionId: String?
    let onSelect: (ThreadSummary) -> Void

    @State private var threads: [ThreadSummary] = []
    @State private var projects: [ProjectSummary] = []
    @State private var query = ""
    @State private var loading = false
    @State private var errorText: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var collapsed: Set<String> = []

    /// A project bucket of threads, mirroring the History tab's grouped list.
    private struct TargetGroup: Identifiable {
        let id: String
        let name: String
        let colorHex: String?
        let subtitle: String?
        let threads: [ThreadSummary]
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if loading && threads.isEmpty {
                    ProgressView().tint(Theme.accent)
                } else if let errorText, threads.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(Theme.warn)
                        Text(errorText).font(.callout).foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        Button("Retry") { Task { await load() } }.buttonStyle(SecondaryButtonStyle())
                    }
                } else if query.isEmpty {
                    groupedList
                } else {
                    flatList
                }
            }
            .navigationTitle("Dictate into…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.foregroundStyle(Theme.accent)
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .searchable(text: $query, prompt: "Search threads")
        .onChange(of: query) { _, _ in scheduleSearch() }
        .task { await load() }
    }

    private var flatList: some View {
        List {
            ForEach(threads) { thread in
                threadButton(thread)
            }
        }
        .scrollContentBackground(.hidden)
        .listStyle(.plain)
    }

    private var groupedList: some View {
        List {
            ForEach(orderedGroups()) { group in
                Section {
                    if !collapsed.contains(group.id) {
                        ForEach(group.threads) { thread in
                            threadButton(thread)
                        }
                    }
                } header: {
                    groupHeader(group)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .listStyle(.plain)
    }

    private func threadButton(_ thread: ThreadSummary) -> some View {
        Button { onSelect(thread) } label: {
            HStack(spacing: 10) {
                ThreadRow(thread: thread)
                Spacer()
                if thread.id == currentSessionId {
                    Image(systemName: "scope").foregroundStyle(Theme.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .listRowBackground(Theme.surface)
        .listRowSeparatorTint(Theme.surfaceRaised)
    }

    private func groupHeader(_ group: TargetGroup) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                if collapsed.contains(group.id) { collapsed.remove(group.id) }
                else { collapsed.insert(group.id) }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: collapsed.contains(group.id) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 10)
                ProjectIconView(projectId: group.id, colorHex: group.colorHex,
                                name: group.name, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(group.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if let subtitle = group.subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Text("\(group.threads.count)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(accent(group.colorHex))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(accent(group.colorHex).opacity(0.15), in: Capsule())
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 12))
        .listRowBackground(Theme.bg)
    }

    private func accent(_ hex: String?) -> Color {
        guard let hex else { return Theme.accent }
        return Color(hex: hex) ?? Theme.accent
    }

    /// Bucket threads by project, sort groups by most recent activity, and
    /// sort threads within each group newest-first.
    private func orderedGroups() -> [TargetGroup] {
        var byId: [String: [ThreadSummary]] = [:]
        for t in threads {
            byId[t.projectId ?? "__ungrouped__", default: []].append(t)
        }
        var groups: [TargetGroup] = []
        for (pid, list) in byId {
            let sorted = list.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
            let project = projects.first { $0.id == pid }
            let name = project?.name ?? (pid == "__ungrouped__" ? "Ungrouped" : shortDirName(sorted.first?.workingDir))
            let subtitle = project?.primaryPath.map(shortPath)
                ?? sorted.first?.workingDir.map(shortPath)
            groups.append(TargetGroup(id: pid, name: name, colorHex: project?.colorHex,
                                      subtitle: subtitle, threads: sorted))
        }
        return groups.sorted {
            ($0.threads.first?.updatedAt ?? 0) > ($1.threads.first?.updatedAt ?? 0)
        }
    }

    private func shortPath(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : s
    }

    private func shortDirName(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "Ungrouped" }
        return s.split(separator: "/").last.map(String.init) ?? "Ungrouped"
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            async let threadsResult = link.fetchThreads(limit: 200, query: query)
            async let projectsResult = try? link.fetchProjects()
            threads = try await threadsResult
            projects = await projectsResult ?? projects
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }
}
