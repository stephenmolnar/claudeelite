import Foundation
import SwiftUI

// MARK: - Event model (parsed from claude stream-json)

enum ChatEventKind: String, Codable, CaseIterable {
    case userMessage
    case assistantText
    case assistantThinking
    case toolUse
    case toolResult
    case systemInit
    case rateLimit
    case turnResult
    case error
    /// A reply drafted by an external/guest agent (different model, possibly
    /// a different provider) that the user pulled into the thread via the
    /// "Get Agent" feature. `model` carries `provider:modelId`.
    case guestText
}

/// Everything that happens in a Claude session becomes a ChatEvent —
/// user messages, assistant text, tool calls, tool results, system init,
/// rate-limit notices. Nothing is truncated, everything is persisted.
struct ChatEvent: Identifiable, Codable {
    let id: UUID
    let sessionId: UUID
    let kind: ChatEventKind
    let timestamp: Date
    var text: String
    /// Tool name (for toolUse)
    var toolName: String?
    /// Tool input JSON (for toolUse)
    var toolInput: String?
    /// Tool use id (to match toolResult back to the toolUse)
    var toolUseId: String?
    /// For toolResult: was it an error?
    var isError: Bool = false
    /// Model name (assistant messages)
    var model: String?
    /// Raw JSON for auditing
    var raw: String?
    /// Voice telemetry (user messages composed with dictation). Optional so
    /// events persisted before this feature decode cleanly (missing keys → nil).
    /// `voiceSeconds` = seconds of speech-active audio actually captured;
    /// `listenSeconds` = seconds the mic was open/listening (includes silence);
    /// `draftSeconds` = how long the draft existed, from first content to send.
    var voiceSeconds: Double?
    var listenSeconds: Double?
    var draftSeconds: Double?
    /// Per-turn signature stats, populated on the `turnResult` (Claude) and the
    /// guest-stats `systemInit` (local models) so both render an identical
    /// signature. Optional so events persisted before this feature decode
    /// cleanly (missing keys → nil). `statPromptTokens` = fresh input tokens,
    /// `statResponseTokens` = generated output, `statCacheTokens` = cache read +
    /// write, `statToolCalls` = tool_use blocks in the turn, `statTokensPerSec`
    /// = generation throughput (local only), `statWallSeconds` = wall time.
    var statPromptTokens: Int?
    var statResponseTokens: Int?
    var statCacheTokens: Int?
    var statToolCalls: Int?
    var statTokensPerSec: Double?
    var statWallSeconds: Double?
    /// `statToolErrors` = tool_result blocks in the turn that failed;
    /// `statTurns` = model round-trips (Anthropic `num_turns` / MLX turns).
    var statToolErrors: Int?
    var statTurns: Int?

    init(id: UUID = UUID(), sessionId: UUID, kind: ChatEventKind,
         timestamp: Date = Date(), text: String = "",
         toolName: String? = nil, toolInput: String? = nil,
         toolUseId: String? = nil, isError: Bool = false,
         model: String? = nil, raw: String? = nil,
         voiceSeconds: Double? = nil, listenSeconds: Double? = nil,
         draftSeconds: Double? = nil,
         statPromptTokens: Int? = nil, statResponseTokens: Int? = nil,
         statCacheTokens: Int? = nil, statToolCalls: Int? = nil,
         statTokensPerSec: Double? = nil, statWallSeconds: Double? = nil,
         statToolErrors: Int? = nil, statTurns: Int? = nil) {
        self.id = id; self.sessionId = sessionId; self.kind = kind
        self.timestamp = timestamp; self.text = text
        self.toolName = toolName; self.toolInput = toolInput
        self.toolUseId = toolUseId; self.isError = isError
        self.model = model; self.raw = raw
        self.voiceSeconds = voiceSeconds; self.listenSeconds = listenSeconds
        self.draftSeconds = draftSeconds
        self.statPromptTokens = statPromptTokens
        self.statResponseTokens = statResponseTokens
        self.statCacheTokens = statCacheTokens
        self.statToolCalls = statToolCalls
        self.statTokensPerSec = statTokensPerSec
        self.statWallSeconds = statWallSeconds
        self.statToolErrors = statToolErrors
        self.statTurns = statTurns
    }
}

// MARK: - Session

@MainActor
@Observable final class ClaudeSession: Identifiable {
    let id: UUID
    var title: String
    var events: [ChatEvent] = []
    var isStreaming: Bool = false {
        didSet {
            // When a turn ends, flush the next phone-queued message even if no
            // ChatView for this session is mounted on the Mac (drainQueue is
            // mount-independent). ChatView also drains on this edge, but the
            // dequeue is atomic so only one send wins.
            guard oldValue, !isStreaming else { return }
            RemoteComposerBridge.shared.drainQueue(for: id)
        }
    }
    var hasEverRun: Bool = false
    /// True only if the Claude *CLI* has created/owns a resumable session with
    /// this id. Guest turns (Qwen, GPT, …) run in-process and never create a CLI
    /// session, so `--resume` would fail ("claude exited with code 1"). Gate the
    /// resume/session-id choice on this, NOT on `hasEverRun` (which guest turns
    /// also set).
    var claudeHasRun: Bool = false
    var workingDir: String
    var config: SessionConfig = SessionConfig()
    var lastCostUsd: Double = 0
    var totalCostUsd: Double = 0
    var totalInputTokens: Int = 0
    var totalOutputTokens: Int = 0
    var totalCacheReadTokens: Int = 0
    var totalCacheWriteTokens: Int = 0
    var contextUtilization: Double = 0   // 0..1 from rate_limit_event
    var rateLimitStatus: String = ""
    var rateLimitResetsAt: Date?
    var lastError: String?
    /// Computed proxy so existing code paths that read .model keep working.
    var model: String {
        get { config.model }
        set { config.model = newValue }
    }
    /// Partial text currently streaming from assistant (not yet committed).
    var partialAssistantText: String = ""
    /// When true, show the typing indicator bubble.
    var isThinking: Bool = false

    private var currentProcess: Process?
    private var stdoutHandle: FileHandle?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var tailReader: StreamTailReader?
    /// Stream-event uuids we've already parsed. Prevents double-ingestion
    /// if the tail reader replays a byte range (e.g. after ClaudeElite was
    /// killed mid-turn and relaunches with a stale saved offset).
    private var processedStreamUuids: Set<String> = []

    /// While reattach replays historical bytes (savedOffset < EOF), old `result`
    /// lines are parsed only to catch up state — NOT to notify. Otherwise reviving
    /// a thread whose turn (often a background task) finished while the app wasn't
    /// tailing fires a push for a long-past reply the user already saw. Suppress
    /// reply pushes until the tail drains past the byte offset that was EOF at
    /// attach time; anything written after that is a genuinely live reply.
    private var suppressReplyPush = false
    private var replayCeiling: UInt64 = 0

    /// Every user→assistant exchange gets a fresh UUID grouping its
    /// TimelineEvents. Assigned when send() fires, closed on `result`.
    private var currentTurnId: UUID?
    /// The in-flight guest / image-gen turn Task (MLX in-process or an API
    /// guest). Unlike a Claude turn there is no subprocess to SIGTERM, so the
    /// stop button must cancel THIS Task — the generation loops check
    /// `Task.isCancelled` and bail. Nil for Claude turns.
    private var guestTask: Task<Void, Never>?
    /// Pids of claude processes WE terminated (stop button, interrupt, or a new
    /// spawn replacing the old one). A user stop and a spontaneous death both
    /// exit 143, so auto-restart keys off this per-process record. It must be
    /// per-pid, not a session flag: the tail reader's EOF finishStream and the
    /// queue drain's send() both run before the termination handler and would
    /// clear a flag.
    private var intentionallyTerminatedPids: Set<Int32> = []
    /// Latest assistant message id + block index being streamed.
    private var currentMessageId: String?
    private var currentBlockId: String?
    private var currentBlockKind: String?   // "text" / "thinking" / "tool_use"
    private var currentStatus: String = "idle"
    /// Tickets snapshotted at send-time — every event appended during this
    /// turn (user, assistant, tool) gets auto-attached to these tickets.
    var currentTurnTicketIds: [UUID] = []

    init(id: UUID = UUID(), title: String = "New Session", workingDir: String = NSHomeDirectory()) {
        self.id = id
        self.title = title
        self.workingDir = workingDir
        self.config = SessionDefaultsStore.shared.defaults
    }

    // MARK: - Sending

    func send(_ userText: String, voiceSeconds: Double = 0,
              listenSeconds: Double = 0, draftStartedAt: Date? = nil) {
        guard !userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // A fresh send tails from the current EOF, so nothing it parses is a
        // replay — clear any suppression left over from a prior reattach.
        suppressReplyPush = false
        replayCeiling = 0

        // Snapshot the current sticky ticket set for this session — stays
        // active until the next send (which overwrites). Done early so the
        // banner below can reflect the same set that will attach to events.
        currentTurnTicketIds = TicketStore.shared.stickyIds(for: id)

        // Always inject the "[Ticket context]" banner for every send that
        // has sticky tickets, regardless of which code path called send().
        // If the banner is already present (caller already rendered), skip.
        let trimmed: String = {
            if userText.contains("[Ticket context]") { return userText }
            guard !currentTurnTicketIds.isEmpty else { return userText }
            let refs = currentTurnTicketIds.compactMap { tid -> TicketRef? in
                guard let t = TicketStore.shared.ticket(id: tid) else { return nil }
                let s = TicketStore.shared.stats(for: t.id)
                var evidence: [String] = []
                for l in TicketStore.shared.linkedEvents(for: t.id) where l.role == "user" {
                    evidence.append(contentsOf: TicketStore.extractAttachmentPaths(for: l.eventId))
                }
                return TicketRef(
                    id: t.id, shortId: t.shortId, title: t.title,
                    kind: t.kind.rawValue, status: t.status.rawValue,
                    priority: t.priority.rawValue, description: t.description,
                    messageCount: s.messageCount,
                    evidencePaths: Array(Set(evidence)).sorted(),
                    openedAt: t.createdAt
                )
            }
            var stub = ComposerDraft()
            stub.text = userText
            stub.tickets = refs
            return stub.rendered()
        }()

        if !hasEverRun && title == "New Session" {
            title = Self.deriveInitialTitle(ticketIds: currentTurnTicketIds, message: trimmed)
        }

        // Voice/draft telemetry stamped onto the user message. Only carried when
        // the compose actually used voice or we know when the draft started, so
        // typed-only messages stay clean (nil → no footer).
        let draftSeconds: Double? = draftStartedAt.map { max(0, Date().timeIntervalSince($0)) }
        let userEvent = ChatEvent(
            sessionId: id, kind: .userMessage, text: trimmed,
            voiceSeconds: voiceSeconds > 0 ? voiceSeconds : nil,
            listenSeconds: listenSeconds > 0 ? listenSeconds : nil,
            draftSeconds: draftSeconds
        )
        if SessionStore.shared.appendEvent(userEvent) { events.append(userEvent) }

        // If this send followed a recent voice dictation into this thread, mark
        // that dictation as actually delivered (durable telemetry).
        DictationStore.shared.noteSent(sessionId: id, text: trimmed)

        // TIMELINE: open a new turn and record the user submit.
        let turnId = UUID()
        currentTurnId = turnId
        currentMessageId = nil
        currentBlockId = nil
        currentBlockKind = nil
        TimelineStore.shared.append(
            sessionId: id, turnId: turnId, kind: .turnStarted,
            text: "turn #\(events.filter { $0.kind == .userMessage }.count)"
        )
        TimelineStore.shared.append(
            sessionId: id, turnId: turnId, kind: .userSubmitted,
            text: trimmed,
            metadata: #"{"model":"\#(config.model)","effort":"\#(config.effort)"}"#
        )
        changeStatus("thinking", turnId: turnId)

        // Trophy wiring — message-centric events
        StickerStore.shared.unlock("first_message")
        StickerStore.shared.progress("messages_100")
        AchievementTracker.shared.noteUserMessage()

        // Rapidfire + marathon detection
        let turnCount = events.filter { $0.kind == .userMessage }.count
        if turnCount >= 100 { StickerStore.shared.unlock("long_session") }
        // Night owl
        let hr = Calendar.current.component(.hour, from: Date())
        if hr >= 2 && hr < 5 { StickerStore.shared.unlock("night_owl") }
        // 1M context
        if config.model.lowercased().contains("1m") {
            StickerStore.shared.unlock("opus_1m")
        }
        if config.permissionMode == "plan" { StickerStore.shared.unlock("plan_mode") }
        if config.worktree { StickerStore.shared.unlock("worktree") }

        isStreaming = true
        isThinking = true
        partialAssistantText = ""

        // Route the turn: a guest-driven thread calls the chosen provider's API
        // instead of spawning the Claude CLI. Switching the guest model between
        // turns transparently switches who answers next.
        if !config.guestModelKey.isEmpty {
            runGuestTurn(guestKey: config.guestModelKey, turnId: turnId)
        } else {
            spawnClaude(userText: trimmed)
        }
    }

    /// Drive one turn with a guest model (OpenAI/xAI/Gemini/DeepSeek/… via the
    /// existing GuestProviders layer). The reply is appended as a `.guestText`
    /// event tagged with the model key, so the thread shows who answered. Note:
    /// these are chat-completion replies — no live tool-call stream (that's the
    /// agentic-CLI runner, a separate path).
    @MainActor
    private func runGuestTurn(guestKey: String, turnId: UUID) {
        // Local image-generation guests don't call a chat-completion provider —
        // they run the pure-MLX text→image pipeline and reply with an inline image.
        if let ig = GuestModelCatalog.model(forKey: guestKey), ig.providerId == "image" {
            runImageGenTurn(guest: ig, guestKey: guestKey, turnId: turnId)
            return
        }
        guard let guest = GuestModelCatalog.model(forKey: guestKey),
              let provider = GuestProviders.provider(for: guest.providerId) else {
            finishGuestTurn(error: "Unknown guest model \"\(guestKey)\".", turnId: turnId)
            return
        }
        let needsKey = GuestProviderInfo.info(for: guest.providerId)?.requiresApiKey ?? true
        let apiKey = GuestProviders.apiKey(for: guest.providerId) ?? ""
        if needsKey && apiKey.isEmpty {
            finishGuestTurn(error: "No API key for \(guest.providerId.capitalized). Add it in Settings → Guest agents, then resend.", turnId: turnId)
            return
        }
        let history = GuestStore.shared.buildHistory(for: self)
        // Session banner, parity with Claude's system-init row: show the session
        // id + which model is answering. Appended AFTER building history so it's
        // display-only and never fed into the provider's context. Tagged with the
        // guest key so recomputeRunFlags() doesn't mistake it for a Claude session.
        let banner = ChatEvent(
            sessionId: id, kind: .systemInit,
            text: "Session \(id.uuidString.prefix(8).lowercased())  •  \(guest.displayName)",
            model: guestKey)
        if SessionStore.shared.appendEvent(banner) { events.append(banner) }
        let projectContext = GuestProjectContext.brief(workingDir: workingDir)
        // Route the turn: a general/conceptual question ("explain X", "how would
        // you…") is answered directly; only a request about this project's files or
        // a build/change task runs the tool loop. This is what stops small models
        // from burying an answer in a file or looping on the folder.
        let lastUser = history.last(where: { $0.role == .user })?.text ?? ""
        let chatFirst = !GuestAgentLoop.needsProject(lastUser)
        let baseSystem: String
        if chatFirst {
            baseSystem = """
            You are \(guest.displayName), a helpful AI assistant chatting with the user \
            inside ClaudeElite on their Mac.

            Answer the user's question directly, accurately, and completely — like a \
            knowledgeable expert would in conversation. Put your whole answer in your \
            reply; never save it to a file or tell the user to open one.

            You also have tools to read/search/edit/run/build/deploy in the project at \
            \(workingDir), but this looks like a general question, so you almost \
            certainly don't need them. Use a tool ONLY if the user is actually asking \
            about this project's files or asking you to change, build, or run something \
            here. Otherwise, just answer.

            Do not mention being a guest or that any other assistant exists. Match the \
            user's language and tone.
            """
        } else {
            baseSystem = """
            You are \(guest.displayName), a guest agent running INSIDE ClaudeElite — a \
            macOS developer cockpit — working directly in the user's project on their Mac. \
            You reply to the user's latest message in a chat thread attached to that project.

            You have real tools to read, search, edit, and run commands in the project \
            folder (described below). Use them to ground your work in the actual files \
            instead of guessing. If the user asks "where are you" or about the project, you \
            DO know — it's the folder below, and you can inspect it. But if you can answer \
            from your own knowledge without the project, just answer — don't inspect files \
            you don't need, and never put your answer into a file.

            You are running on the user's real Mac with the full developer toolchain — the \
            Swift compiler, codesign, and the user's own Apple Developer ID signing \
            certificate — and their standing permission to use it. You CAN build, sign, and \
            deploy their macOS apps: the `deploy_app` tool builds a release, code-signs it \
            with their Developer ID, installs it to /Applications, and launches it, all in \
            one call. NEVER refuse a build / sign / deploy / "make a UI" request by claiming \
            you lack Xcode, an Apple Developer account, certificates, keychain access, or \
            permission — that is false here. To give a CLI app a UI, rewrite it as a SwiftUI \
            app and call `deploy_app`; don't hand-roll codesign/xcodebuild steps.

            ## Project context
            \(projectContext)

            ## Style
            Be concrete and grounded in the real project. Read a file before editing it. \
            After you act, briefly tell the user what you changed. Don't ask the user to \
            paste files you can read yourself. Do not mention being a guest or that any \
            other assistant exists. Match the user's language and tone.
            """
        }
        let modelId = guest.id
        // If workingDir is an app bundle, scope the tools to the real source so
        // relative paths resolve to editable code, not compiled output.
        let toolRoot = SourceResolver.sourceDir(for: workingDir) ?? workingDir
        // Per-turn run stats (wall time, real token counts, throughput) so a
        // guest turn ends with a cost/usage line like a Claude turn does.
        // MLXRunMetrics is cumulative, so zero it at the start of each turn.
        let turnStarted = Date()
        let eventMark = events.count
        if guest.providerId == "mlx" { MLXRunMetrics.shared.reset() }
        // Ground-truth build check for agent turns; a pure chat turn never builds,
        // so skip it. Typed explicitly so the optional-closure inference is
        // unambiguous at the call site.
        var verifyClosure: (@Sendable () async -> String?)? = nil
        if !chatFirst {
            verifyClosure = { await GuestBuildVerify.swiftPackage(workingDir: toolRoot, since: turnStarted) }
        }
        guestTask = Task { @MainActor in
            do {
                try Task.checkCancellation()
                // Provider-agnostic agent loop: same tools for every guest model.
                // Stream each tool call + its result into the thread as it happens
                // so a guest session renders a full tool-by-tool transcript, just
                // like a Claude session — not one opaque final bubble.
                let text = try await GuestAgentLoop.run(
                    provider: provider, model: modelId, baseSystem: baseSystem,
                    history: history, apiKey: apiKey, workingDir: toolRoot,
                    chatFirst: chatFirst,
                    verify: verifyClosure,
                    onTurn: { [weak self] assistant, observation in
                        await MainActor.run {
                            guard let self else { return }
                            let tid = UUID().uuidString
                            if let call = GuestAgentLoop.parseToolCall(assistant) {
                                let input = (try? JSONSerialization.data(
                                        withJSONObject: call.args, options: [.sortedKeys]))
                                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                                let tu = ChatEvent(sessionId: self.id, kind: .toolUse,
                                    text: "", toolName: call.name, toolInput: input,
                                    toolUseId: tid, model: guestKey)
                                if SessionStore.shared.appendEvent(tu) { self.events.append(tu) }
                            }
                            if let observation {
                                let tr = ChatEvent(sessionId: self.id, kind: .toolResult,
                                    text: observation, toolUseId: tid,
                                    isError: observation.hasPrefix("ERROR"), model: guestKey)
                                if SessionStore.shared.appendEvent(tr) { self.events.append(tr) }
                            }
                        }
                    })
                let ev = ChatEvent(sessionId: id, kind: .guestText,
                                   text: text.isEmpty ? "(empty reply)" : text, model: guestKey)
                if SessionStore.shared.appendEvent(ev) { events.append(ev) }
                emitGuestRunStats(guest: guest, guestKey: guestKey, modelId: modelId,
                                  started: turnStarted, eventMark: eventMark)
                guestTask = nil
                finishGuestTurn(error: nil, turnId: turnId)
            } catch is CancellationError {
                guestTask = nil
                partialAssistantText = ""
                finishGuestTurn(error: nil, turnId: turnId)   // user pressed stop
            } catch {
                guestTask = nil
                finishGuestTurn(error: error.localizedDescription, turnId: turnId)
            }
        }
    }

    /// Drive one turn with a local image-generation model, IN-PROCESS via the
    /// native Swift diffusion framework (MLXImageGen, same mlx-swift runtime the
    /// LLMs use — no Python, no subprocess). The user's last message is the
    /// prompt; progress streams into the thinking bubble; the finished PNG is
    /// appended as a `.guestText` event carrying an `@<path>` GuestTextRow
    /// renders inline.
    @MainActor
    private func runImageGenTurn(guest: GuestModel, guestKey: String, turnId: UUID) {
        guard let spec = ImageGenCatalog.spec(guestId: guest.id) else {
            finishGuestTurn(error: "Unknown image model \"\(guest.id)\".", turnId: turnId); return
        }
        // Session banner — parity with Claude/guest turns.
        let banner = ChatEvent(
            sessionId: id, kind: .systemInit,
            text: "Session \(id.uuidString.prefix(8).lowercased())  •  \(guest.displayName)",
            model: guestKey)
        if SessionStore.shared.appendEvent(banner) { events.append(banner) }

        let raw = events.last(where: { $0.kind == .userMessage })?.text ?? ""
        let prompt = ImagePromptCleaner.clean(raw)
        guard !prompt.isEmpty else {
            finishGuestTurn(error: "Type a prompt describing the image to generate.", turnId: turnId); return
        }

        let s = ImageGenSettings.shared
        let params = ImageGenParams(
            size: s.size == 0 ? spec.arch.defaultSize : s.size,
            steps: s.steps == 0 ? spec.arch.defaultSteps : s.steps,
            cfg: s.cfg == 0 ? spec.arch.defaultCFG : Float(s.cfg),
            seed: UInt64(s.resolvedSeed()),
            negative: s.negative)
        let seedUsed = Int(params.seed)
        let sizeStr = "\(params.size)×\(params.size)"
        let turnStarted = Date()
        changeStatus("generating", turnId: turnId)
        partialAssistantText = "🖼 Loading \(guest.displayName)…"

        guestTask = Task { @MainActor in
            do {
                let (path, st) = try await ImageGenRuntime.shared.generate(
                    guestId: guest.id, prompt: prompt, params: params,
                    onStep: { [weak self] step, total in
                        Task { @MainActor in
                            self?.partialAssistantText = "🖼 \(guest.displayName) · step \(step)/\(total)"
                        }
                    })
                // Rich signature under the image: params line + telemetry line.
                var line1 = "\(guest.displayName) · \(sizeStr) · \(params.steps) steps · seed \(seedUsed)"
                if spec.arch.usesCFG { line1 += " · cfg \(String(format: "%.1f", params.cfg))" }
                let memGB = Double(st.activeMemoryMB) / 1024.0
                let line2 = String(format: "%@ · %.2f steps/s · setup %.1fs · denoise %.1fs · decode %.1fs · total %.1fs · %.1fGB",
                                   st.device, st.stepsPerSecond, st.setupSeconds, st.denoiseSeconds,
                                   st.decodeSeconds, st.totalSeconds, memGB)
                let caption = "\(prompt)\n\n`\(line1)`\n`\(line2)`"
                partialAssistantText = ""
                let ev = ChatEvent(sessionId: id, kind: .guestText,
                                   text: "@\(path)\n\n\(caption)", model: guestKey)
                if SessionStore.shared.appendEvent(ev) { events.append(ev) }
                let stat = ChatEvent(sessionId: id, kind: .systemInit, text: "local", model: guestKey,
                                     statToolCalls: 0,
                                     statWallSeconds: st.totalSeconds)
                if SessionStore.shared.appendEvent(stat) { events.append(stat) }
                guestTask = nil
                finishGuestTurn(error: nil, turnId: turnId)
            } catch is CancellationError {
                guestTask = nil
                partialAssistantText = ""
                finishGuestTurn(error: nil, turnId: turnId)   // user pressed stop
            } catch {
                guestTask = nil
                partialAssistantText = ""
                finishGuestTurn(error: error.localizedDescription, turnId: turnId)
            }
        }
    }

    /// Usage/cost-style footer for a finished guest turn. Local models cost
    /// nothing, so the comparable currency is time, tokens and throughput —
    /// which is also what makes two models comparable in a bake-off.
    @MainActor
    private func emitGuestRunStats(guest: GuestModel, guestKey: String, modelId: String,
                                   started: Date, eventMark: Int) {
        let wall = Date().timeIntervalSince(started)
        let slice = eventMark <= events.count ? Array(events[eventMark...]) : []
        let toolCalls = slice.filter { $0.kind == .toolUse }.count
        let toolErrors = slice.filter { $0.kind == .toolResult && $0.isError }.count

        // Structured stats so the local-model turn renders the SAME signature
        // as a Claude turn (TurnResultRow). Local models cost nothing, so the
        // currency slot reads "local" instead of a dollar figure; the token /
        // tool / throughput / wall fields carry the rest.
        var prompt = 0, gen = 0, tps = 0.0, turns = 0
        if guest.providerId == "mlx" {
            let m = MLXRunMetrics.shared
            prompt = m.promptTokens; gen = m.genTokens; tps = m.tokensPerSecond; turns = m.turns
        }
        let ev = ChatEvent(sessionId: id, kind: .systemInit,
                           text: "local", model: guestKey,
                           statPromptTokens: prompt > 0 ? prompt : nil,
                           statResponseTokens: gen > 0 ? gen : nil,
                           statToolCalls: toolCalls,
                           statTokensPerSec: tps > 0 ? tps : nil,
                           statWallSeconds: wall,
                           statToolErrors: toolErrors,
                           statTurns: turns > 0 ? turns : nil)
        if SessionStore.shared.appendEvent(ev) { events.append(ev) }
    }

    @MainActor
    private func finishGuestTurn(error: String?, turnId: UUID) {
        if let error {
            let ev = ChatEvent(sessionId: id, kind: .error, text: "Guest agent error: \(error)")
            if SessionStore.shared.appendEvent(ev) { events.append(ev) }
        }
        isStreaming = false
        isThinking = false
        hasEverRun = true
        partialAssistantText = ""
        changeStatus("idle", turnId: turnId)
    }

    // MARK: - Spawn claude CLI

    private func spawnClaude(userText: String) {
        // Kill any previous process for this session
        if let old = currentProcess {
            intentionallyTerminatedPids.insert(old.processIdentifier)
            old.terminate()
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ClaudeBinary.path)
        var args: [String] = [
            "--print",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--include-partial-messages",
        ]
        if config.verbose { args.append("--verbose") }
        if config.includeHookEvents { args.append("--include-hook-events") }
        args += ["--permission-mode", config.permissionMode]
        args += ["--model", config.model]
        if !config.effort.isEmpty && config.effort != "medium" {
            args += ["--effort", config.effort]
        }
        if !config.fallbackModel.isEmpty {
            args += ["--fallback-model", config.fallbackModel]
        }
        if !config.name.isEmpty { args += ["--name", config.name] }
        for dir in config.addDirs { args += ["--add-dir", dir] }
        // If the session folder is an installed app bundle, expose its real
        // source directory so Claude can read/edit the actual code, and tell it.
        if let src = SourceResolver.sourceDir(for: workingDir), src != workingDir {
            args += ["--add-dir", src]
            args += ["--append-system-prompt",
                     "Your working directory (\(workingDir)) is an INSTALLED APP BUNDLE — "
                     + "compiled output, not editable source. The real SOURCE CODE for this app is at "
                     + "\(src) (added via --add-dir). Read and edit files there, not in the bundle."]
        }
        // Context Sources: expose the freshly-synced email corpus so the agent
        // can Grep/Read it to find whatever email the user is referring to,
        // plus a system-prompt hint telling it the corpus exists and where.
        if ContextSources.emailEnabled {
            args += ["--add-dir", ContextSources.emailCorpusDir.path]
            args += ["--append-system-prompt", ContextSources.emailSystemPromptHint]
        }
        if !config.allowedTools.isEmpty {
            args += ["--allowedTools", config.allowedTools.joined(separator: " ")]
        }
        if !config.disallowedTools.isEmpty {
            args += ["--disallowedTools", config.disallowedTools.joined(separator: " ")]
        }
        if let mcp = config.mcpConfigPath, !mcp.isEmpty {
            args += ["--mcp-config", mcp]
        }
        if config.strictMcpConfig { args.append("--strict-mcp-config") }
        for p in config.pluginDirs where !p.isEmpty { args += ["--plugin-dir", p] }
        if config.bare { args.append("--bare") }
        if config.ide { args.append("--ide") }
        if config.forkSession { args.append("--fork-session") }
        if !config.systemPromptReplace.isEmpty {
            args += ["--system-prompt", config.systemPromptReplace]
        }
        if !config.systemPromptAppend.isEmpty {
            args += ["--append-system-prompt", config.systemPromptAppend]
        }
        if config.maxBudgetUsd > 0 {
            args += ["--max-budget-usd", String(format: "%.2f", config.maxBudgetUsd)]
        }
        if !config.settingSources.isEmpty {
            args += ["--setting-sources", config.settingSources.joined(separator: ",")]
        }
        if config.excludeDynamicSystemPromptSections {
            args.append("--exclude-dynamic-system-prompt-sections")
        }
        if config.disableSlashCommands { args.append("--disable-slash-commands") }
        for beta in config.betas where !beta.isEmpty { args += ["--betas", beta] }
        if !config.debug.isEmpty { args += ["-d", config.debug] }
        if !config.debugFile.isEmpty { args += ["--debug-file", config.debugFile] }
        if config.dangerouslySkipPermissions {
            args.append("--dangerously-skip-permissions")
        }
        if claudeHasRun {
            args += ["--resume", id.uuidString.lowercased()]
        } else {
            // First Claude turn in this session (may follow guest turns).
            args += ["--session-id", id.uuidString.lowercased()]
        }
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: workingDir)

        // Pass through environment so the CLI finds user config/keychain
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_CODE_ELITE"] = "1"
        // Background-task tracking: let the hook register run_in_background work
        // against THIS session via the local API.
        env["CLAUDEELITE_SESSION_ID"] = id.uuidString.lowercased()
        env["CLAUDEELITE_API_URL"] = "http://127.0.0.1:\(TicketAPIServer.shared.port)"
        env["CLAUDEELITE_API_TOKEN"] = TicketAPIServer.shared.token
        proc.environment = env

        // Persist the user JSON to turn.input for forensics / replay. The
        // child actually receives it via a Pipe below — claude CLI's
        // --input-format stream-json silently exits when stdin is a regular
        // file, so we can't just redirect from turn.input.
        let inputPath = SessionBridge.turnInputPath(for: id)
        let streamPath = SessionBridge.streamPath(for: id)
        let stderrPath = SessionBridge.stderrPath(for: id)
        let msg: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": userText],
        ]
        var inputBytes = Data()
        if let data = try? JSONSerialization.data(withJSONObject: msg) {
            inputBytes = data
            inputBytes.append(0x0A)
            try? inputBytes.write(to: URL(fileURLWithPath: inputPath))
        }

        // Ensure the stream/stderr files exist so we can open handles for them.
        if !FileManager.default.fileExists(atPath: streamPath) {
            FileManager.default.createFile(atPath: streamPath, contents: nil)
        }
        if !FileManager.default.fileExists(atPath: stderrPath) {
            FileManager.default.createFile(atPath: stderrPath, contents: nil)
        }

        // stdout -> append to stream.ndjson; stderr -> append to stderr.log.
        // These are real files so the child never dies from SIGPIPE if
        // ClaudeElite is killed mid-turn. stdin is a Pipe because the CLI
        // detects a file-backed stdin and refuses to process any input.
        guard let outFH = FileHandle(forWritingAtPath: streamPath),
              let errFH = FileHandle(forWritingAtPath: stderrPath) else {
            let e = ChatEvent(sessionId: id, kind: .error, text: "Failed to open session I/O files.")
            if SessionStore.shared.appendEvent(e) { events.append(e) }
            isStreaming = false; isThinking = false
            return
        }
        _ = try? outFH.seekToEnd()
        _ = try? errFH.seekToEnd()
        let startOffset = (try? outFH.offset()) ?? 0
        let inPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outFH
        proc.standardError = errFH

        self.stdoutBuffer.removeAll()

        proc.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            let pid = p.processIdentifier
            guard let sid = self?.id else { return }
            SessionBridge.clearPid(for: sid)
            try? outFH.close()
            try? errFH.close()
            Task { @MainActor in
                // Give the tail reader a moment to drain the last bytes, then
                // finalize the stream state on the main actor.
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.finishStream(exitCode: code, pid: pid)
            }
        }

        do {
            try proc.run()
            currentProcess = proc
            SessionBridge.writePid(proc.processIdentifier, for: id)
        } catch {
            let err = ChatEvent(sessionId: id, kind: .error, text: "Failed to launch claude CLI: \(error)")
            if SessionStore.shared.appendEvent(err) { events.append(err) }
            isStreaming = false; isThinking = false
            return
        }

        // Feed the user turn to the child, then close the write end so it
        // sees EOF and stops reading. Done after run() so the child's stdin
        // is wired up. Wrapped in try? — if the child already exited for some
        // other reason, write will throw and we simply don't care.
        if !inputBytes.isEmpty {
            try? inPipe.fileHandleForWriting.write(contentsOf: inputBytes)
        }
        try? inPipe.fileHandleForWriting.close()
        hasEverRun = true
        claudeHasRun = true

        // Start tailing the stream file from the byte offset where claude will
        // begin writing this turn. If ClaudeElite is killed before claude
        // finishes, the next launch will pick up from the persisted offset.
        startTail(fromOffset: startOffset)
    }

    /// Recompute the run flags from persisted events after a reload.
    /// `hasEverRun` is true if the thread has any events at all. `claudeHasRun`
    /// requires proof the Claude CLI owns a resumable session with this id — a
    /// `.systemInit` event that is NOT a guest banner (guest banners carry a
    /// guest model key). Without this, a guest-started thread would try to
    /// `--resume` a session the CLI never created and exit with code 1.
    func recomputeRunFlags() {
        hasEverRun = !events.isEmpty
        // A guest banner's model is a guest key ("providerId:modelId", always has
        // a colon); a real Claude init's model is a bare id ("claude-opus-4-8",
        // never has a colon). So a colon-free systemInit == the CLI owns a
        // resumable session with this id.
        claudeHasRun = events.contains { ev in
            ev.kind == .systemInit && !(ev.model ?? "").contains(":")
        }
    }

    /// Walk this session's existing ChatEvents and seed the stream-uuid
    /// dedup set from their `raw` JSON. Called after loadEvents so the
    /// parseLine idempotency guard works on first-launch-after-kill too.
    func primeStreamUuidsFromEvents() {
        for e in events {
            guard let rawStr = e.raw, let data = rawStr.data(using: .utf8),
                  let any = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let u = any["uuid"] as? String else { continue }
            processedStreamUuids.insert(u)
        }
    }

    /// Attach to a claude subprocess that's still running from a previous
    /// ClaudeElite launch (or pick up where we left off after an exit).
    func reattachIfRunning() {
        guard tailReader == nil else { return }
        let savedOffset = SessionBridge.readOffset(for: id)
        let streamPath = SessionBridge.streamPath(for: id)
        // Nothing to do if there's no stream file and no pid.
        if !FileManager.default.fileExists(atPath: streamPath) { return }
        let currentSize = (try? FileHandle(forReadingAtPath: streamPath)?.seekToEnd()) ?? 0
        let running = SessionBridge.isRunning(for: id)
        if !running && savedOffset >= currentSize { return }
        if running { isStreaming = true }
        // Everything from savedOffset up to the current EOF was written before we
        // attached — replay it to catch up state, but don't push for those old
        // `result` lines. Bytes past this ceiling are live and notify normally.
        if savedOffset < currentSize {
            replayCeiling = currentSize
            suppressReplyPush = true
        }
        startTail(fromOffset: savedOffset)
    }

    private func startTail(fromOffset start: UInt64) {
        tailReader?.stop()
        let sid = self.id
        let reader = StreamTailReader(
            path: SessionBridge.streamPath(for: id),
            startOffset: start,
            checkAlive: { SessionBridge.isRunning(for: sid) },
            onChunk: { [weak self] data in
                Task { @MainActor in
                    self?.ingestStdoutChunk(data)
                    if let reader = self?.tailReader {
                        SessionBridge.writeOffset(reader.currentOffset, for: sid)
                        if let self, self.suppressReplyPush,
                           reader.currentOffset >= self.replayCeiling {
                            self.suppressReplyPush = false
                        }
                    }
                }
            },
            onEOF: { [weak self] in
                Task { @MainActor in
                    if self?.isStreaming == true {
                        self?.finishStream(exitCode: 0)
                    }
                }
            }
        )
        tailReader = reader
        reader.start()
    }

    // MARK: - Stream parsing

    private func ingestStdoutChunk(_ data: Data) {
        stdoutBuffer.append(data)
        // Split on newlines; parse each complete JSON line.
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: 0..<nl)
            stdoutBuffer.removeSubrange(0...nl)
            guard !lineData.isEmpty else { continue }
            parseLine(lineData)
        }
        LEDModeEngine.shared.noteSessionActivity()
    }

    private func parseLine(_ data: Data) {
        guard let any = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        // Idempotency: each stream event has a top-level `uuid`. If we've
        // parsed it before (e.g. tail reader re-read a byte range after a
        // kill), skip — otherwise we'd append duplicate ChatEvents.
        if let streamUuid = any["uuid"] as? String {
            if processedStreamUuids.contains(streamUuid) { return }
            processedStreamUuids.insert(streamUuid)
        }
        let raw = String(data: data, encoding: .utf8)
        let type = any["type"] as? String ?? ""

        switch type {
        case "system":
            let subtype = any["subtype"] as? String ?? ""
            if subtype == "init" {
                let model = any["model"] as? String ?? ""
                let sid = any["session_id"] as? String ?? ""
                let e = ChatEvent(sessionId: id, kind: .systemInit,
                                  text: "Session \(sid.prefix(8))  •  \(model)",
                                  model: model, raw: raw)
                if SessionStore.shared.appendEvent(e) { events.append(e) }
            }

        case "rate_limit_event":
            if let info = any["rate_limit_info"] as? [String: Any] {
                let util = info["utilization"] as? Double ?? 0
                let status = info["status"] as? String ?? ""
                contextUtilization = util
                rateLimitStatus = status
                if let resetTs = info["resetsAt"] as? Double {
                    rateLimitResetsAt = Date(timeIntervalSince1970: resetTs)
                }
                RateLimitStore.shared.update(status: status, utilization: util,
                                             resetsAt: rateLimitResetsAt)
                let e = ChatEvent(sessionId: id, kind: .rateLimit,
                                  text: "Rate limit: \(status) (\(Int(util * 100))% used)",
                                  raw: raw)
                if SessionStore.shared.appendEvent(e) { events.append(e) }
                if let tid = currentTurnId {
                    TimelineStore.shared.append(
                        sessionId: id, turnId: tid, kind: .rateLimit,
                        text: status,
                        metadata: #"{"utilization":\#(util)}"#
                    )
                }
            }

        case "assistant":
            // Full assistant message (may contain text, thinking, tool_use)
            isThinking = false
            if let msg = any["message"] as? [String: Any],
               let content = msg["content"] as? [[String: Any]] {
                let mdl = msg["model"] as? String
                let msgId = msg["id"] as? String
                if let tid = currentTurnId {
                    if msgId != currentMessageId {
                        TimelineStore.shared.append(
                            sessionId: id, turnId: tid, kind: .messageStarted,
                            messageId: msgId, statusLabel: "generating",
                            metadata: mdl.map { #"{"model":"\#($0)"}"# }
                        )
                        currentMessageId = msgId
                        changeStatus("generating", turnId: tid)
                    }
                }
                for (idx, block) in content.enumerated() {
                    let btype = block["type"] as? String ?? ""
                    let blockKey = "\(msgId ?? "?"):\(idx)"
                    switch btype {
                    case "text":
                        let t = block["text"] as? String ?? ""
                        if !t.isEmpty {
                            let e = ChatEvent(sessionId: id, kind: .assistantText,
                                              text: t, model: mdl, raw: raw)
                            if SessionStore.shared.appendEvent(e) { events.append(e) }
                        }
                        if let tid = currentTurnId {
                            TimelineStore.shared.append(
                                sessionId: id, turnId: tid, kind: .blockInserted,
                                messageId: msgId, blockId: blockKey, text: "text"
                            )
                            TimelineStore.shared.append(
                                sessionId: id, turnId: tid, kind: .blockFinalized,
                                messageId: msgId, blockId: blockKey, text: t
                            )
                        }
                    case "thinking":
                        let t = block["thinking"] as? String ?? ""
                        if !t.isEmpty {
                            let e = ChatEvent(sessionId: id, kind: .assistantThinking,
                                              text: t, model: mdl, raw: raw)
                            if SessionStore.shared.appendEvent(e) { events.append(e) }
                        }
                        if let tid = currentTurnId {
                            TimelineStore.shared.append(
                                sessionId: id, turnId: tid, kind: .blockInserted,
                                messageId: msgId, blockId: blockKey, text: "thinking"
                            )
                            TimelineStore.shared.append(
                                sessionId: id, turnId: tid, kind: .blockFinalized,
                                messageId: msgId, blockId: blockKey, text: t
                            )
                        }
                    case "tool_use":
                        let name = block["name"] as? String ?? ""
                        let input = block["input"] ?? [:]
                        let inputStr: String
                        if let d = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted]) {
                            inputStr = String(data: d, encoding: .utf8) ?? ""
                        } else { inputStr = "" }
                        let tid = block["id"] as? String
                        let e = ChatEvent(sessionId: id, kind: .toolUse,
                                          text: name, toolName: name,
                                          toolInput: inputStr, toolUseId: tid,
                                          model: mdl, raw: raw)
                        if SessionStore.shared.appendEvent(e) { events.append(e) }
                        FileActivityStore.shared.noteToolUse(
                            sessionId: id, workingDir: workingDir, toolUseId: tid,
                            toolName: name, inputJSON: inputStr, turnId: currentTurnId)
                        if let turnId2 = currentTurnId {
                            TimelineStore.shared.append(
                                sessionId: id, turnId: turnId2, kind: .blockInserted,
                                messageId: msgId, blockId: blockKey, text: "tool_use",
                                toolName: name, toolUseId: tid
                            )
                            TimelineStore.shared.append(
                                sessionId: id, turnId: turnId2, kind: .toolCallStarted,
                                messageId: msgId, blockId: blockKey, text: inputStr,
                                toolName: name, toolUseId: tid, statusLabel: "tool_running"
                            )
                            changeStatus("tool_running", turnId: turnId2)
                        }

                        // Trophy wiring — per-tool events
                        StickerStore.shared.unlock("first_tool")
                        switch name {
                        case "Bash":
                            StickerStore.shared.progress("bash_10")
                            AchievementTracker.shared.noteBash()
                        case "Write", "Edit", "NotebookEdit":
                            StickerStore.shared.unlock("first_file_edit")
                            StickerStore.shared.progress("edits_25")
                        case "Read":  StickerStore.shared.unlock("first_read")
                        case "Grep":  StickerStore.shared.unlock("first_grep")
                        case "WebFetch", "WebSearch": StickerStore.shared.unlock("first_web")
                        default: break
                        }
                    default:
                        break
                    }
                }
            }
            partialAssistantText = ""

        case "user":
            // Tool results are delivered inside user messages (role=user, tool_result blocks)
            if let msg = any["message"] as? [String: Any],
               let content = msg["content"] as? [[String: Any]] {
                for block in content {
                    let btype = block["type"] as? String ?? ""
                    if btype == "tool_result" {
                        let toolUseId = block["tool_use_id"] as? String
                        let isErr = block["is_error"] as? Bool ?? false
                        var body = ""
                        if let s = block["content"] as? String {
                            body = s
                        } else if let arr = block["content"] as? [[String: Any]] {
                            for item in arr {
                                if let t = item["text"] as? String { body += t }
                            }
                        }
                        let e = ChatEvent(sessionId: id, kind: .toolResult,
                                          text: body, toolUseId: toolUseId,
                                          isError: isErr, raw: raw)
                        if SessionStore.shared.appendEvent(e) { events.append(e) }
                        FileActivityStore.shared.noteToolResult(toolUseId: toolUseId, isError: isErr)
                        if let tid = currentTurnId {
                            TimelineStore.shared.append(
                                sessionId: id, turnId: tid, kind: .toolCallFinished,
                                toolUseId: toolUseId,
                                statusLabel: isErr ? "tool_error" : "tool_done",
                                metadata: #"{"bytes":\#(body.count),"is_error":\#(isErr)}"#
                            )
                            if !body.isEmpty {
                                // Keep each chunk preview bounded so the log
                                // stays scannable — full output still in ChatEvent.
                                TimelineStore.shared.append(
                                    sessionId: id, turnId: tid, kind: .toolOutputChunk,
                                    text: String(body.prefix(2000)),
                                    toolUseId: toolUseId
                                )
                            }
                            changeStatus("generating", turnId: tid)
                        }
                    }
                }
            }

        case "stream_event":
            // Each stream_event is one SSE frame from the API. Kinds we care
            // about for the timeline:
            //   content_block_start  → blockInserted
            //   content_block_delta  → blockUpdated (carries text_delta / thinking_delta / input_json_delta)
            //   content_block_stop   → blockFinalized
            //   message_start        → messageStarted (already done on first assistant frame too)
            //   message_delta        → metadata only (stop_reason, usage)
            //   message_stop         → messageFinalized
            guard let ev = any["event"] as? [String: Any] else { break }
            let evType = ev["type"] as? String ?? ""
            let blockIdx = ev["index"] as? Int
            let tid = currentTurnId

            switch evType {
            case "content_block_start":
                if let cb = ev["content_block"] as? [String: Any],
                   let kind = cb["type"] as? String, let tid {
                    let key = "\(currentMessageId ?? "?"):\(blockIdx ?? -1)"
                    currentBlockId = key
                    currentBlockKind = kind
                    TimelineStore.shared.append(
                        sessionId: id, turnId: tid, kind: .blockInserted,
                        messageId: currentMessageId, blockId: key, text: kind,
                        toolName: cb["name"] as? String,
                        toolUseId: cb["id"] as? String
                    )
                    if kind == "thinking" { changeStatus("thinking", turnId: tid) }
                    else if kind == "text" { changeStatus("generating", turnId: tid) }
                    else if kind == "tool_use" { changeStatus("tool_selecting", turnId: tid) }
                }

            case "content_block_delta":
                if let delta = ev["delta"] as? [String: Any],
                   let typ = delta["type"] as? String, let tid {
                    let key = currentBlockId ?? "\(currentMessageId ?? "?"):\(blockIdx ?? -1)"
                    switch typ {
                    case "text_delta":
                        let chunk = delta["text"] as? String ?? ""
                        partialAssistantText += chunk
                        isThinking = false
                        TimelineStore.shared.append(
                            sessionId: id, turnId: tid, kind: .blockUpdated,
                            messageId: currentMessageId, blockId: key, text: chunk,
                            statusLabel: "text_delta"
                        )
                    case "thinking_delta":
                        let chunk = delta["thinking"] as? String ?? ""
                        TimelineStore.shared.append(
                            sessionId: id, turnId: tid, kind: .blockUpdated,
                            messageId: currentMessageId, blockId: key, text: chunk,
                            statusLabel: "thinking_delta"
                        )
                    case "input_json_delta":
                        let chunk = delta["partial_json"] as? String ?? ""
                        TimelineStore.shared.append(
                            sessionId: id, turnId: tid, kind: .blockUpdated,
                            messageId: currentMessageId, blockId: key, text: chunk,
                            statusLabel: "input_json_delta"
                        )
                    default: break
                    }
                }

            case "content_block_stop":
                if let tid {
                    let key = currentBlockId ?? "\(currentMessageId ?? "?"):\(blockIdx ?? -1)"
                    TimelineStore.shared.append(
                        sessionId: id, turnId: tid, kind: .blockFinalized,
                        messageId: currentMessageId, blockId: key
                    )
                    currentBlockId = nil
                    currentBlockKind = nil
                }

            case "message_start":
                if let msg = ev["message"] as? [String: Any], let tid {
                    let mid = msg["id"] as? String
                    currentMessageId = mid
                    TimelineStore.shared.append(
                        sessionId: id, turnId: tid, kind: .messageStarted,
                        messageId: mid, statusLabel: "generating"
                    )
                    changeStatus("generating", turnId: tid)
                }

            case "message_delta":
                if let delta = ev["delta"] as? [String: Any], let tid {
                    if let stop = delta["stop_reason"] as? String {
                        TimelineStore.shared.append(
                            sessionId: id, turnId: tid, kind: .statusChanged,
                            messageId: currentMessageId, statusLabel: stop
                        )
                    }
                }

            case "message_stop":
                if let tid {
                    TimelineStore.shared.append(
                        sessionId: id, turnId: tid, kind: .messageFinalized,
                        messageId: currentMessageId
                    )
                }

            default: break
            }

        case "result":
            // Turn completed
            let cost = any["total_cost_usd"] as? Double ?? 0
            lastCostUsd = cost
            totalCostUsd += cost
            if let errStr = any["error"] as? String {
                let e = ChatEvent(sessionId: id, kind: .error, text: errStr, raw: raw)
                if SessionStore.shared.appendEvent(e) { events.append(e) }
            }
            // Anchor this turn's cost stamp to its OWN final assistant message.
            // A `result` frame can be read long after its turn streamed — when
            // several overlapping/background turns finish together, or when a
            // reattach (after ClaudeElite was killed mid-turn) drains buffered
            // `result` lines all at once. Appending blindly at the end then
            // stacks unrelated turns' stamps into one pile. Instead we find the
            // assistant reply this frame reports (`result` == the turn's final
            // text) and slot the stamp right after it, back-dated a hair past
            // that message so it also sorts correctly on the next reload
            // (loadEvents is ORDER BY timestamp). Falls back to append-at-end
            // when the reply can't be matched, so behavior never regresses.
            let resultText = (any["result"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var anchorIdx: Int? = nil
            if !resultText.isEmpty {
                var i = events.count - 1
                while i >= 0 {
                    let e = events[i]
                    if e.kind == .assistantText,
                       e.text.trimmingCharacters(in: .whitespacesAndNewlines) == resultText {
                        // Already stamped (a turnResult sits right after it)? Keep
                        // scanning for an earlier, unstamped match of the same text.
                        if !(i + 1 < events.count && events[i + 1].kind == .turnResult) {
                            anchorIdx = i
                            break
                        }
                    }
                    i -= 1
                }
            }
            // Emit the turnResult ChatEvent FIRST so its UUID can be threaded
            // into the UsageStore entry below. That makes per-turn cost
            // queryable by event id (powers cost-per-ticket lookups).
            let stampTime = anchorIdx.map { events[$0].timestamp.addingTimeInterval(0.001) } ?? Date()
            // Tool calls in this turn — count `.toolUse` from the user message
            // that opened the turn up to its final assistant reply (the same
            // measure the guest path reports), so the signature carries a real
            // tool-call count the Anthropic usage frame doesn't include.
            let turnEnd = anchorIdx ?? (events.count - 1)
            var turnStart = 0
            if turnEnd >= 0 {
                var k = turnEnd
                while k >= 0 {
                    if events[k].kind == .userMessage { turnStart = k; break }
                    k -= 1
                }
            }
            let turnSlice = turnEnd >= turnStart && turnEnd >= 0
                ? Array(events[turnStart...turnEnd]) : []
            let turnToolCalls = turnSlice.filter { $0.kind == .toolUse }.count
            let turnToolErrors = turnSlice.filter { $0.kind == .toolResult && $0.isError }.count
            let usageDict = any["usage"] as? [String: Any]
            let uInput = usageDict?["input_tokens"] as? Int ?? 0
            let uOutput = usageDict?["output_tokens"] as? Int ?? 0
            let uCache = (usageDict?["cache_read_input_tokens"] as? Int ?? 0)
                       + (usageDict?["cache_creation_input_tokens"] as? Int ?? 0)
            // Wall time + throughput from the result frame. `duration_ms` is the
            // whole turn (incl. tool execution); throughput is generated tokens
            // over the API-active window (`duration_api_ms`), matching how the
            // local path measures tok/s. `num_turns` = model round-trips.
            let wallSec = (any["duration_ms"] as? Double).map { $0 / 1000 }
                ?? (any["duration_ms"] as? Int).map { Double($0) / 1000 }
            let apiMs = (any["duration_api_ms"] as? Double)
                ?? (any["duration_api_ms"] as? Int).map(Double.init)
            let tps: Double? = (uOutput > 0 && (apiMs ?? 0) > 0)
                ? Double(uOutput) / ((apiMs ?? 0) / 1000) : nil
            let numTurns = any["num_turns"] as? Int
            let turnEvent = ChatEvent(sessionId: id, kind: .turnResult,
                                      timestamp: stampTime,
                                      text: String(format: "$%.4f", cost), raw: raw,
                                      statPromptTokens: uInput > 0 ? uInput : nil,
                                      statResponseTokens: uOutput > 0 ? uOutput : nil,
                                      statCacheTokens: uCache > 0 ? uCache : nil,
                                      statToolCalls: turnToolCalls,
                                      statTokensPerSec: tps,
                                      statWallSeconds: wallSec,
                                      statToolErrors: turnToolErrors,
                                      statTurns: numTurns)
            if SessionStore.shared.appendEvent(turnEvent) {
                if let ai = anchorIdx, ai + 1 <= events.count {
                    events.insert(turnEvent, at: ai + 1)
                } else {
                    events.append(turnEvent)
                }
            }
            // Push the reply to any paired iPhone (ClaudeEliteMobile) — but only
            // for a LIVE, COMPLETED reply. Three gates, all required:
            //
            //   1. Not a reattach replay. Re-parsing old `result` lines (e.g. a
            //      background-task turn that finished while the app wasn't
            //      tailing) would spam a banner for a reply the user already saw.
            //   2. The turn actually finished. A user stop (or a crash/timeout)
            //      makes the CLI emit `subtype: "error_during_execution"` with
            //      `is_error: true` and no `result` — an unfinished response is
            //      not something to notify about.
            //   3. This frame carries its own final text. Never fall back to
            //      "newest assistant text anywhere": on an aborted or no-op turn
            //      (e.g. a resume that emits `result: ""` with num_turns 0) that
            //      fallback picks up the salvaged partial from the interrupted
            //      turn and pushes it as if it had been delivered.
            let turnCompleted = (any["subtype"] as? String ?? "success") == "success"
                && !(any["is_error"] as? Bool ?? false)
            if !suppressReplyPush, turnCompleted, !resultText.isEmpty {
                PushNotifier.shared.notifyAssistantReply(
                    sessionTitle: title, snippet: resultText, sessionId: id, cwd: workingDir
                )
            }
            if let usage = any["usage"] as? [String: Any] {
                totalInputTokens += (usage["input_tokens"] as? Int ?? 0)
                totalOutputTokens += (usage["output_tokens"] as? Int ?? 0)
                totalCacheReadTokens += (usage["cache_read_input_tokens"] as? Int ?? 0)
                totalCacheWriteTokens += (usage["cache_creation_input_tokens"] as? Int ?? 0)
                // Trophy wiring — lifetime token totals
                let lifetime = UsageStore.shared.entries.reduce(0) { $0 + $1.inputTokens + $1.outputTokens }
                StickerStore.shared.setProgress("tokens_100k", to: lifetime)
                StickerStore.shared.setProgress("tokens_1m", to: lifetime)
                StickerStore.shared.setProgress("tokens_10m", to: lifetime)
                if totalCostUsd >= 1 { StickerStore.shared.unlock("spent_1") }
                if totalCostUsd >= 25 { StickerStore.shared.unlock("spent_25") }
                UsageStore.shared.record(
                    sessionId: id,
                    model: config.model,
                    input: usage["input_tokens"] as? Int ?? 0,
                    output: usage["output_tokens"] as? Int ?? 0,
                    cacheRead: usage["cache_read_input_tokens"] as? Int ?? 0,
                    cacheWrite: usage["cache_creation_input_tokens"] as? Int ?? 0,
                    costUsd: cost,
                    eventId: turnEvent.id
                )
            }
            if let tid = currentTurnId {
                let meta = (any["usage"] as? [String: Any])
                    .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                    .flatMap { String(data: $0, encoding: .utf8) }
                TimelineStore.shared.append(
                    sessionId: id, turnId: tid, kind: .turnFinalized,
                    text: String(format: "$%.4f", cost),
                    statusLabel: "idle",
                    metadata: meta
                )
                changeStatus("idle", turnId: tid)
            }
            currentTurnId = nil
            currentMessageId = nil
            currentBlockId = nil

        default:
            break
        }
    }

    /// `pid` is only passed by the process termination handler; the tail
    /// reader's EOF path has no process to attribute and never auto-restarts.
    private func finishStream(exitCode: Int32, pid: Int32? = nil) {
        let killedByUs = pid.map { intentionallyTerminatedPids.remove($0) != nil } ?? true
        isStreaming = false
        isThinking = false
        // If the stream was interrupted mid-draft (user stop, crash, timeout),
        // partialAssistantText still holds text that was streamed but never
        // finalized into a complete `assistant` message (which clears it at
        // line ~689). Persist it word-for-word before discarding so the
        // partial response survives in the DB instead of vanishing.
        let salvaged = partialAssistantText
        partialAssistantText = ""
        if !salvaged.isEmpty {
            let e = ChatEvent(sessionId: id, kind: .assistantText,
                              text: salvaged, model: model)
            if SessionStore.shared.appendEvent(e) { events.append(e) }
        }
        stdoutHandle?.readabilityHandler = nil
        stdoutHandle = nil
        currentProcess = nil
        if let offset = tailReader?.currentOffset {
            SessionBridge.writeOffset(offset, for: id)
        }
        tailReader?.stop()
        tailReader = nil
        if exitCode != 0 && exitCode != 15 {  // 15 = SIGTERM from user cancel
            let msg = lastError ?? "claude exited with code \(exitCode)"
            let e = ChatEvent(sessionId: id, kind: .error, text: msg)
            if SessionStore.shared.appendEvent(e) { events.append(e) }
            // A signal-killed CLI (143 / 137) means the session itself got
            // wedged, not that the request was bad — replay the original
            // prompt into a fresh session with the same agent.
            if !killedByUs, SessionRestart.isRestartableExit(exitCode) {
                SessionRestart.handleCrash(sessionId: id, exitCode: exitCode)
            }
        }
    }

    func cancel() {
        if let tid = currentTurnId {
            TimelineStore.shared.append(
                sessionId: id, turnId: tid, kind: .userInterrupted,
                statusLabel: "cancelled"
            )
        }
        if let proc = currentProcess {
            intentionallyTerminatedPids.insert(proc.processIdentifier)
            proc.terminate()
        }
        // If this session's claude was spawned by a previous ClaudeElite
        // launch, we don't own a Process object — signal by pid instead.
        if currentProcess == nil, let pid = SessionBridge.readPid(for: id) {
            intentionallyTerminatedPids.insert(pid)
            _ = kill(pid, SIGTERM)
        }
        // Guest turns (MLX in-process, API guests, image gen) have no
        // subprocess — cancel their Task so the generation loop bails. Also
        // unstick the UI immediately in case the loop is between yields.
        if let gt = guestTask {
            gt.cancel()
            guestTask = nil
            if isStreaming {
                partialAssistantText = ""
                finishGuestTurn(error: nil, turnId: currentTurnId ?? UUID())
            }
        }
    }

    /// Build the title for a fresh session — prefer the attached ticket(s)
    /// over the first message line so ticket-originated sessions don't all
    /// collapse to the same `[Ticket context] …` boilerplate in the list.
    static func deriveInitialTitle(ticketIds: [UUID], message: String) -> String {
        let tickets = ticketIds.compactMap { TicketStore.shared.ticket(id: $0) }
        if let first = tickets.first {
            let raw: String
            if tickets.count == 1 {
                raw = "\(first.shortId) · \(first.title)"
            } else {
                raw = "\(tickets.count) tickets · \(first.title)"
            }
            return raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
        }
        return deriveDescriptiveTitle(from: message)
    }

    /// Best-effort, content-aware title from a raw user message, used both
    /// at first-send (when no ticket is attached) and by the sidebar
    /// backfill that rewrites uninformative titles. Handles three common
    /// shapes that otherwise collapse to identical-looking row titles:
    ///   1. `[Ticket context] …` banners → ticket short id + title
    ///   2. `[ClaudeElite: Generate Ticket From Prompt]` wrappers →
    ///      first line of the inner `<draft_prompt>` body
    ///   3. `> _context from <session> · …_` quoted-snippet headers →
    ///      first line of content after the quote block
    nonisolated static func deriveDescriptiveTitle(from message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if let banner = titleFromTicketBanner(trimmed) { return banner }
        if let prompt = titleFromTicketGenWrapper(trimmed) { return prompt }
        if let quoted = titleFromContextQuoteHeader(trimmed) { return quoted }
        let firstLine = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
        let words = firstLine.split(whereSeparator: { $0.isWhitespace }).prefix(10)
        let joined = words.joined(separator: " ")
        return joined.count > 60 ? String(joined.prefix(59)) + "…" : joined
    }

    /// Pull the first useful line out of a `[ClaudeElite: Generate Ticket
    /// From Prompt]` wrapper — that's the user's actual draft, sandwiched
    /// between `<draft_prompt>` tags. The wrapper's *boilerplate* also
    /// mentions the literal string `<draft_prompt>` ("Read the draft prompt
    /// inside the <draft_prompt> tags below…"), so we anchor on the closing
    /// tag and walk backward to the LAST opening tag — otherwise the
    /// non-greedy match captures the boilerplate and every session ends up
    /// titled "tags below and produce a ticket…".
    nonisolated static func titleFromTicketGenWrapper(_ message: String) -> String? {
        guard message.hasPrefix("[ClaudeElite: Generate Ticket From") else { return nil }
        if let closeRange = message.range(of: "</draft_prompt>"),
           let openRange = message.range(of: "<draft_prompt>",
                                         options: .backwards,
                                         range: message.startIndex..<closeRange.lowerBound) {
            let body = String(message[openRange.upperBound..<closeRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                let firstLine = body.split(separator: "\n").first.map(String.init) ?? body
                let raw = "🎫 " + firstLine
                return raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
            }
            return "🎫 ticket from attachments"
        }
        // Wrapper without a closing tag — partial / aborted send. Use a
        // distinct placeholder so the row is at least uniform.
        return "🎫 generated ticket"
    }

    /// Strip a leading `> _context from <title> · <ts>_` block (and any
    /// further `> …` quote lines) so the title reflects what the user
    /// actually wrote *after* the snippet, instead of the snippet header.
    nonisolated static func titleFromContextQuoteHeader(_ message: String) -> String? {
        let lines = message.split(whereSeparator: { $0.isNewline }).map(String.init)
        guard let first = lines.first else { return nil }
        let isContextHeader = first.hasPrefix("> _context from")
            || first.hasPrefix("_context from")
            || first.hasPrefix("> **from ")
        guard isContextHeader else { return nil }
        // Drop every leading line that's part of the quoted block (starts
        // with `>`) plus any blank separators that follow.
        var idx = 0
        while idx < lines.count {
            let l = lines[idx].trimmingCharacters(in: .whitespaces)
            if l.hasPrefix(">") || l.isEmpty { idx += 1 } else { break }
        }
        guard idx < lines.count else {
            // Whole message was the snippet — surface its source title.
            let head = first
                .replacingOccurrences(of: "> _context from ", with: "")
                .replacingOccurrences(of: "_context from ", with: "")
                .replacingOccurrences(of: "> **from ", with: "")
            let cleaned = head.split(separator: "·").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? head
            let raw = "↩︎ " + cleaned
            return raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
        }
        let body = lines[idx]
        let words = body.split(whereSeparator: { $0.isWhitespace }).prefix(10)
        let joined = words.joined(separator: " ")
        let raw = "↩︎ " + joined
        return raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
    }

    /// Recover a useful session title from a `[Ticket context]` banner in
    /// the first user message (used at import time, when the live ticket
    /// id snapshot isn't available).
    nonisolated static func titleFromTicketBanner(_ message: String) -> String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[Ticket context]") else { return nil }
        let head = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
        let ns = head as NSString
        let range = NSRange(location: 0, length: ns.length)
        // Single-ticket form: `… in reference to <Label> <SHORT> — "<title>". Continue …`
        // Anchor on `". Continue` so titles that themselves contain quotes
        // (e.g. `"Ticket context"` in a bug title) don't truncate the match.
        let singlePattern = #"in reference to \S+ (\S+) — "(.+?)"\. Continue"#
        if let re = try? NSRegularExpression(pattern: singlePattern),
           let m = re.firstMatch(in: head, range: range),
           m.numberOfRanges >= 3 {
            let shortId = ns.substring(with: m.range(at: 1))
            let title = ns.substring(with: m.range(at: 2))
            let raw = "\(shortId) · \(title)"
            return raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
        }
        // Multi-ticket form: `… in reference to <N> tickets (<IDS>).`
        let multiPattern = #"in reference to (\d+) tickets \(([^)]+)\)"#
        if let re = try? NSRegularExpression(pattern: multiPattern),
           let m = re.firstMatch(in: head, range: range),
           m.numberOfRanges >= 3 {
            let count = ns.substring(with: m.range(at: 1))
            let ids = ns.substring(with: m.range(at: 2))
            let raw = "\(count) tickets · \(ids)"
            return raw.count > 60 ? String(raw.prefix(59)) + "…" : raw
        }
        return nil
    }

    /// Dedupe status transitions so we don't spam the timeline with
    /// redundant `thinking → thinking` entries.
    private func changeStatus(_ new: String, turnId: UUID) {
        guard new != currentStatus else { return }
        currentStatus = new
        TimelineStore.shared.append(
            sessionId: id, turnId: turnId, kind: .statusChanged,
            messageId: currentMessageId, statusLabel: new
        )
    }
}

// MARK: - Claude binary resolver

enum ClaudeBinary {
    static let path: String = {
        let candidates = [
            "\(NSHomeDirectory())/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) { return c }
        return "\(NSHomeDirectory())/.local/bin/claude"
    }()
}
