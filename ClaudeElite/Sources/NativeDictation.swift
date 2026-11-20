import Foundation
import AVFoundation
import Speech
import CoreAudio
import AudioToolbox
import CEObjC
import AppKit
import os

private let dictLog = Logger(subsystem: "com.claudeelite.app", category: "dictation")

/// Pauses/resumes system media so AirPods can leave A2DP (music) and open their
/// HFP mic link. While anything is playing OUT to the AirPods, macOS keeps them
/// in high-quality A2DP and only exposes a SILENT 48 kHz "phantom" input — the
/// real 24 kHz mic never engages. Pausing playback frees the codec so the mic
/// comes up; we resume playback when dictation ends.
enum SystemMedia {
    /// Apps we can positively query for real playback state — and command
    /// directly — via AppleScript. Order = priority when more than one is up.
    private static let controllable = ["Music", "Spotify"]

    /// The name of the app that is ACTUALLY playing audio right now, or nil.
    ///
    /// Why this replaced the old CoreAudio heuristic: that check keyed on
    /// `kAudioProcessPropertyIsRunningOutput`, which means "this process has a
    /// live output IO cycle" — NOT "this process is emitting sound." A media app
    /// that is resident but PAUSED (a browser holding a YouTube tab, or Apple
    /// Music sitting paused) keeps its output IOProc warm, so it still reported
    /// running-output with a real bundle ID. A silent mic press then fired the
    /// blind global Play/Pause key and RESUMED that paused app — the "it starts
    /// a random YouTube video / Apple Music" bug. There is no public per-process
    /// "is producing non-silent audio" property to salvage that approach.
    ///
    /// Instead we ask the only apps that can answer truthfully. `player state`
    /// distinguishes playing/paused/stopped exactly, and we guard every query
    /// behind a running-process check so we NEVER launch an app just to ask.
    /// Nothing playing → nil → we never touch media, and we can only ever pause
    /// the specific app we confirmed is playing, so a random app can't start.
    static func activePlayer() -> String? {
        let src = """
        tell application "System Events" to set procs to name of processes
        set out to ""
        repeat with appName in {"Music", "Spotify"}
            if out is "" and procs contains (appName as string) then
                tell application (appName as string)
                    if player state is playing then set out to (appName as string)
                end tell
            end if
        end repeat
        return out
        """
        let r = runAppleScript(src)
        return r.isEmpty ? nil : r
    }

    /// Pause a specific, already-confirmed-playing app. Targeted, so it can only
    /// ever silence what we meant to silence.
    static func pause(_ app: String) {
        _ = runAppleScript("tell application \"\(app)\" to pause")
    }

    /// Resume a specific app we previously paused.
    static func resume(_ app: String) {
        _ = runAppleScript("tell application \"\(app)\" to play")
    }

    /// Run an AppleScript source and return its string result (empty on error).
    /// NSAppleScript is not thread-safe; force it onto the main thread.
    @discardableResult
    private static func runAppleScript(_ src: String) -> String {
        func exec() -> String {
            var err: NSDictionary?
            let out = NSAppleScript(source: src)?.executeAndReturnError(&err)
            if let err { dictLog.error("applescript error: \(err, privacy: .public)") }
            return out?.stringValue ?? ""
        }
        return Thread.isMainThread ? exec() : DispatchQueue.main.sync(execute: exec)
    }
}

/// Native, on-Mac voice dictation that streams speech straight into the
/// focused thread's composer — the same channel the iPhone companion uses.
///
/// Split in two on purpose:
///  • `NativeDictation` (this type) is `@MainActor @Observable`, exactly like
///    every other UI-observed singleton in the app (LEDModeEngine,
///    ChangelogStore…). SwiftUI's button dispatch and `@Bindable` REQUIRE main
///    -actor isolation — a plain `@Observable` here segfaults in
///    `swift_task_isCurrentExecutor` the instant the mic button is tapped.
///  • `DictationEngine` holds all the AVAudioEngine / CoreAudio / Speech work
///    and runs it on its own serial queue, so the (slow, blocking) AirPods
///    A2DP→HFP Bluetooth handshake never freezes the UI. It reports back to
///    the main actor through `onEvent`.
@MainActor
@Observable
final class NativeDictation {
    static let shared = NativeDictation()

    private(set) var isRecording = false
    private(set) var activeSession: UUID?
    private(set) var lastError: String?
    private(set) var inputDeviceName: String = ""
    private(set) var micLevel: Float = 0
    /// True during the brief AirPods HFP handshake before audio flows.
    private(set) var isWarmingUp = false
    /// True while listening for a spoken COMMAND (not dictation). In this mode
    /// the recognized phrase is dispatched to `VoiceCommandHandler` instead of
    /// being typed into a composer — so a command can never leak into the draft.
    private(set) var commandMode = false
    /// Live transcript shown while a command is being spoken.
    private(set) var commandPartial = ""

    private let engine = DictationEngine()
    private var meterTimer: Timer?

    /// Per-session voice telemetry accumulated while dictating into that
    /// session's composer. `listen` counts every metered tick (mic open, incl.
    /// silence); `voice` counts only ticks whose raw level clears the speech
    /// floor (actual audio captured). Read + cleared at send time via
    /// `consumeVoiceTelemetry`, so time spans every dictation cycle that fed the
    /// same draft and resets cleanly for the next message. Command-mode ticks
    /// are excluded — a spoken command isn't part of a prompt.
    private var voiceSecondsBySession: [UUID: Double] = [:]
    private var listenSecondsBySession: [UUID: Double] = [:]
    /// Meter cadence (15 Hz) — each tick is worth this many seconds.
    private static let meterTick: Double = 1.0 / 15.0
    /// Raw RMS floor separating speech from ambient silence. The meter scales
    /// currentLevel × 14 for display, so this is a low, forgiving voice gate.
    private static let voiceActivityFloor: Float = 0.012

    private init() {
        engine.onEvent = { [weak self] event in
            self?.handle(event)
        }
        // Compile (or load the cached) custom language model now, at launch —
        // long before any dictation — so it's a ready, resident reference by the
        // time the user speaks and never compiles during a live session.
        engine.warmLanguageModel()
    }

    // MARK: - Public control (main actor)

    func toggle(session: UUID) {
        if isRecording && activeSession == session {
            stop(commit: true)
        } else {
            start(session: session)
        }
    }

    func start(session: UUID) {
        dictLog.notice("start(session:) called sid=\(session.uuidString, privacy: .public) isRecording=\(self.isRecording) available=\(self.engine.isAvailable)")
        guard !isRecording else { return }
        guard engine.isAvailable else {
            lastError = "Speech recognition is unavailable right now."
            dictLog.error("BLOCKED: recognizer not available")
            return
        }
        lastError = nil
        commandMode = false
        activeSession = session
        isRecording = true
        isWarmingUp = true   // cleared on the engine's .warmedUp once the mic is truly live
        micLevel = 0
        startMeter()
        engine.start()
    }

    // MARK: - Command mode (Mac-local voice commands)

    /// Toggle listening for a spoken command using the Mac's own microphone.
    /// Reuses the proven CoreAudio dictation path; only the routing of the
    /// recognized text differs (dispatched, not typed).
    func toggleCommand() {
        if isRecording && commandMode {
            stopCommand()
        } else if !isRecording {
            startCommand()
        }
    }

    func startCommand() {
        guard !isRecording else { return }
        guard engine.isAvailable else {
            lastError = "Speech recognition is unavailable right now."
            return
        }
        lastError = nil
        commandMode = true
        commandPartial = ""
        activeSession = nil
        isRecording = true
        isWarmingUp = true
        micLevel = 0
        startMeter()
        engine.start()
    }

    /// Stop command listening and dispatch whatever was heard. The final phase
    /// arrives asynchronously from the engine and is routed in `handle`.
    func stopCommand() {
        guard isRecording, commandMode else { return }
        isRecording = false
        isWarmingUp = false
        micLevel = 0
        stopMeter()
        engine.stop(commit: true)
    }

    func cancelCommand() {
        guard commandMode else { return }
        isRecording = false
        isWarmingUp = false
        micLevel = 0
        commandMode = false
        commandPartial = ""
        stopMeter()
        engine.stop(commit: false)
    }

    /// The user sent the dictated text while still recording ("Send to Claude").
    /// Drop the transcript captured so far so the sent words don't reappear on a
    /// later partial or the final flush when Stop is pressed. Recording keeps
    /// going; new speech starts a fresh message.
    func resetTranscriptForSend() {
        guard isRecording else { return }
        engine.resetTranscript()
    }

    func stop(commit: Bool) {
        guard isRecording else { return }
        isRecording = false
        isWarmingUp = false
        micLevel = 0
        stopMeter()
        engine.stop(commit: commit)
        if !commit { activeSession = nil }
    }

    // MARK: - Engine events

    private func handle(_ event: DictationEngine.Event) {
        switch event {
        case .warmedUp:
            isWarmingUp = false
        case .device(let name):
            inputDeviceName = name
        case .error(let message):
            lastError = message
            // Durability: an engine error tears the cycle down without a normal
            // final/cancel. Flush the buffered draft to disk BEFORE we drop the
            // session, so the words dictated so far are never lost.
            if let sid = activeSession, !commandMode {
                DictationStore.shared.flushLive(sessionId: sid, reason: "error")
            }
            isRecording = false
            isWarmingUp = false
            activeSession = nil
            commandMode = false
            commandPartial = ""
            stopMeter()
        case .phase(let phase, let text):
            if commandMode {
                handleCommandPhase(phase: phase, text: text)
            } else {
                postComposer(phase: phase, text: text)
                if phase == "final" && !isRecording { activeSession = nil }
            }
        case .duplicateSuppressed:
            DictationStore.shared.noteDuplicateSuppressed(sessionId: activeSession)
        }
    }

    /// Route a recognized command phrase. Partials only update the on-screen
    /// preview; the final phrase is corrected (same identifier fix-ups as
    /// dictation) and handed to `VoiceCommandHandler` to actually run.
    private func handleCommandPhase(phase: String, text: String) {
        switch phase {
        case "begin":
            commandPartial = ""
        case "partial":
            commandPartial = text
        case "final":
            let corrected = text.isEmpty ? text : DictationCorrector.apply(to: text)
            commandMode = false
            commandPartial = ""
            let trimmed = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                VoiceCommandHandler.shared.run(trimmed)
            }
        case "cancel":
            commandMode = false
            commandPartial = ""
        default:
            break
        }
    }

    /// Bridge to ChatView's composer via the same notification the iPhone
    /// companion uses (begin / partial / final / cancel).
    private func postComposer(phase: String, text: String) {
        guard let sid = activeSession else {
            dictLog.error("postComposer no active session phase=\(phase, privacy: .public) — journaling as orphan (not dropped)")
            // No composer to type into, but the recognized words must not vanish.
            // Journal them append-only so they're still recoverable with a stamp.
            let corrected = text.isEmpty ? text : DictationCorrector.apply(to: text)
            DictationStore.shared.journalOrphan(phase: phase, text: corrected, source: "native")
            return
        }
        // Restore exact identifier casing/joining the recognizer can't emit
        // ("get token accounts by owner" -> "getTokenAccountsByOwner"). This runs
        // AFTER the recognizer, on the text it already produced — it is off the
        // audio/recognition path and cannot affect transcription latency.
        let corrected = text.isEmpty ? text : DictationCorrector.apply(to: text)
        dictLog.notice("postComposer phase=\(phase, privacy: .public) sid=\(sid.uuidString, privacy: .public) textLen=\(corrected.count)")
        DictationStore.shared.record(phase: phase, text: corrected, sessionId: sid, source: "native")
        NotificationCenter.default.post(
            name: .remoteVoiceDictation,
            object: nil,
            userInfo: ["sessionId": sid, "phase": phase, "text": corrected]
        )
    }

    // MARK: - Meter (main-thread timer polls the engine's latest level)

    private func startMeter() {
        stopMeter()
        let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            // Timer added to RunLoop.main fires on the main thread.
            MainActor.assumeIsolated {
                guard let self else { return }
                let raw = self.engine.currentLevel()
                let target = min(1, max(0, raw * 14))
                // Fast attack, slow release — a natural-looking meter.
                self.micLevel = target > self.micLevel
                    ? target
                    : self.micLevel * 0.82 + target * 0.18
                // Accumulate voice telemetry for the composed prompt. Only
                // dictation (not command mode) into a real session counts.
                if !self.commandMode, let sid = self.activeSession {
                    self.listenSecondsBySession[sid, default: 0] += Self.meterTick
                    if raw > Self.voiceActivityFloor {
                        self.voiceSecondsBySession[sid, default: 0] += Self.meterTick
                    }
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        meterTimer = t
    }

    private func stopMeter() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    /// Read and clear the voice telemetry accrued for `session` since the last
    /// send. Called by the composer at send time so the seconds attach to the
    /// message they composed; clearing resets the count for the next prompt
    /// (supports "send while still recording" — continued speech starts fresh).
    /// Returns seconds of actual speech captured and total mic-open listening.
    func consumeVoiceTelemetry(for session: UUID) -> (voice: Double, listen: Double) {
        let voice = voiceSecondsBySession.removeValue(forKey: session) ?? 0
        let listen = listenSecondsBySession.removeValue(forKey: session) ?? 0
        return (voice, listen)
    }
}

// MARK: - Audio engine (NOT main-actor; confined to its own serial queue)

/// CoreAudio input IOProc — a plain C callback fired on the realtime audio
/// thread. `inClientData` carries the DictationEngine; we hand each input buffer
/// straight to it. Must be a free function so it bridges to a @convention(c)
/// pointer (a capturing closure cannot).
private func dictationIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let ctx = inClientData else { return noErr }
    Unmanaged<DictationEngine>.fromOpaque(ctx).takeUnretainedValue().ingest(inInputData)
    return noErr
}

/// Owns the Speech recognizer and a direct CoreAudio input IOProc.
/// Every mutating operation runs on `queue`; results are marshalled back to the
/// main actor through `onEvent`.
final class DictationEngine {
    enum Event {
        case warmedUp
        case device(String)
        case error(String)
        case phase(String, String)   // begin / partial / final / cancel, text
        case duplicateSuppressed     // stale-tail re-recognition dropped (telemetry)
    }

    /// Called on the main actor.
    var onEvent: (@MainActor (Event) -> Void)?

    var isAvailable: Bool { recognizer?.isAvailable ?? false }

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let queue = DispatchQueue(label: "com.claudeelite.dictation.audio")
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    // The compiled custom language model holding the user's full project
    // vocabulary. Compiled once at launch (cached on disk), then attached to every
    // request as a resident file reference — never rebuilt during a session.
    private var lmConfig: SFSpeechLanguageModel.Configuration?
    private var wantsContinuous = false
    // Continuous dictation accumulates across the per-utterance request restarts:
    // `committedText` is everything finalized so far this session; `requestText`
    // is the live transcript of the CURRENT request only. The text handed to the
    // composer is always their join, so a pause (which ends one request and starts
    // a fresh one) appends instead of overwriting what came before.
    private var committedText = ""
    private var requestText = ""
    private var stableCount = 0     // consecutive identical results for requestText
    private var lastChangeAt = Date()   // when requestText last actually changed
    // AirPods pause-duplication guard: the last fragment folded into
    // committedText and when. A fresh chunk arriving within `dupWindow` of that
    // fold is the restart re-recognizing the headset's re-delivered tail audio,
    // so its overlap with the committed tail is stripped (see commitChunk).
    private var lastCommittedChunk = ""
    private var lastCommitAt = Date.distantPast
    private let dupWindow: TimeInterval = 2.0
    private var loggedPeak: Float = 0
    private var startFailures = 0
    private var pausedPlayer: String? = nil
    private var bufferCount = 0

    // Direct CoreAudio input capture (replaces AVAudioEngine — see startAudio).
    private var deviceID = AudioDeviceID(0)
    private var ioProcID: AudioDeviceIOProcID?
    private var captureFormat: AVAudioFormat?
    private var capturing = false
    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    private var announcedReady = false   // have we told the UI the mic is truly live?
    private var finishing = false        // stop(commit:) is waiting for the final flush
    // Bumped on every startRecognition. The recognition task's completion block
    // captures the epoch it was created under and ignores its callbacks once the
    // epoch has moved on, so cancelling a LIVE task mid-session (resetTranscript,
    // after the user sends the dictated text) can't have a stray final/partial
    // land on the fresh request and re-commit already-sent words.
    private var recognitionEpoch = 0

    private let rmsLock = NSLock()
    private var latestRMS: Float = 0

    func currentLevel() -> Float {
        rmsLock.lock(); defer { rmsLock.unlock() }
        return latestRMS
    }

    // MARK: Control

    /// Compile (or load the disk-cached) custom language model once and hold its
    /// configuration for attaching to requests, plus warm the casing table. Both
    /// are one-time and off the dictation path; safe to call at launch.
    func warmLanguageModel() {
        DictationCorrector.warm()
        Task { [weak self] in
            let cfg = await DictationLanguageModel.shared.configuration()
            self?.queue.async { [weak self] in self?.lmConfig = cfg }
        }
    }

    func start() {
        queue.async {
            self.wantsContinuous = true
            self.startFailures = 0
            self.announcedReady = false
            self.finishing = false
            self.committedText = ""
            self.requestText = ""
            self.stableCount = 0
            self.lastChangeAt = Date()
            self.lastCommittedChunk = ""
            self.lastCommitAt = Date.distantPast
            self.flog("=== START SESSION ===", reset: true)
        }
        requestPermissions { [weak self] granted, reason in
            guard let self else { return }
            dictLog.notice("permissions callback granted=\(granted) reason=\(reason ?? "nil", privacy: .public)")
            self.queue.async {
                guard self.wantsContinuous else { return }
                guard granted else {
                    self.emit(.error(reason ?? "Microphone unavailable."))
                    self.wantsContinuous = false
                    return
                }
                // If a media app is genuinely PLAYING (positively confirmed via
                // player state — never a warm-but-paused app), pause that exact
                // app so AirPods can drop A2DP and open their mic, and so the
                // user doesn't hear themselves over the backing audio. We resume
                // the same app on stop. Nothing playing → we never touch media.
                if let player = SystemMedia.activePlayer() {
                    dictLog.notice("\(player, privacy: .public) is playing — pausing it for dictation")
                    SystemMedia.pause(player)
                    self.pausedPlayer = player
                    self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.wantsContinuous else { return }
                        self.startAudio()
                    }
                } else {
                    self.startAudio()
                }
            }
        }
    }

    func stop(commit: Bool) {
        queue.async {
            self.wantsContinuous = false
            // Release the mic IO immediately so there's no lingering open-mic
            // feedback while the recognizer finishes up.
            self.stopCaptureIO()
            if commit {
                // Flush the final transcript, but DON'T cancel the task yet —
                // cancelling races endAudio() and yields an EMPTY final that
                // wipes the composer. Let the real final arrive; a fallback
                // timer finalizes if it doesn't.
                self.finishing = true
                self.request?.endAudio()
                self.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, self.finishing else { return }
                    dictLog.notice("final-flush fallback fired — finalizing")
                    // The real final never arrived; fold the last live text and emit
                    // the complete transcript so the last utterance isn't dropped.
                    if !self.requestText.isEmpty {
                        self.commitChunk(self.requestText)
                        self.requestText = ""
                    }
                    self.emit(.phase("final", self.committedText))
                    self.finalizeRecognition()
                }
            } else {
                self.emit(.phase("cancel", ""))
                self.finalizeRecognition()
            }
            // Resume media after a beat so the AirPods first drop back to A2DP —
            // resuming while still in HFP is the echo/blip the user heard.
            self.queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.resumeMediaIfNeeded()
            }
        }
    }

    /// Drop everything transcribed so far and start a fresh utterance WITHOUT
    /// stopping capture. Called when the user sends the dictated text mid-session
    /// ("Send to Claude"): the just-sent words must not reappear in the next
    /// partial or in the final flush when the user presses Stop. We clear the
    /// accumulated transcript and restart the recognition request from empty so
    /// the recognizer's own cumulative transcript is cleared too; the epoch guard
    /// in the completion block swallows the cancelled task's trailing callbacks.
    func resetTranscript() {
        queue.async {
            guard self.wantsContinuous else { return }
            self.committedText = ""
            self.requestText = ""
            self.lastCommittedChunk = ""
            self.lastCommitAt = Date.distantPast
            self.stableCount = 0
            self.lastChangeAt = Date()
            self.flog("↺ RESET TRANSCRIPT (post-send) — restarting request")
            self.startRecognition()
        }
    }

    /// Resume whatever we paused when dictation began. Safe to call anywhere we
    /// stop — only toggles if WE were the one that paused.
    private func resumeMediaIfNeeded() {
        guard let player = pausedPlayer else { return }
        pausedPlayer = nil
        dictLog.notice("resuming previously-paused \(player, privacy: .public)")
        SystemMedia.resume(player)
    }

    // MARK: Direct CoreAudio input capture (queue only)

    /// Capture the mic with a raw CoreAudio IOProc on the default INPUT device —
    /// NOT AVAudioEngine. AVAudioEngine couples input to an output render graph;
    /// on AirPods, using the mic flips the headset into HFP mode where the SAME
    /// device serves input and output at 24 kHz, and AVAudioEngine then refuses
    /// to start with -10868 (kAudioUnitErr_FormatNotSupported) — it only ever
    /// started on the SILENT 48 kHz A2DP "phantom" input. A device IOProc has no
    /// output graph, so there's nothing to reconcile: `AudioDeviceStart` drives
    /// the device straight into HFP and hands us real 24 kHz mic buffers, and
    /// `AudioDeviceStop` releases it cleanly (no lingering open-mic feedback).
    private func startAudio() {
        guard wantsContinuous, recognizer != nil, ioProcID == nil else { return }

        let (inCount, inName) = defaultInputStatus()
        emit(.device(inName))
        dictLog.notice("startAudio: default input='\(inName, privacy: .public)' channels=\(inCount)")

        guard let dev = defaultInputDeviceID(), dev != 0 else {
            return retryStart(reason: "no default input device", fatalAfter: 12, inName: inName, inCount: inCount)
        }
        deviceID = dev

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        var pid: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(dev, dictationIOProc, ctx, &pid)
        guard createStatus == noErr, let pid else {
            return retryStart(reason: "CreateIOProcID failed \(createStatus)", fatalAfter: 8, inName: inName, inCount: inCount)
        }
        ioProcID = pid

        // Starting the device IO is what drives AirPods A2DP → HFP.
        let startStatus = AudioDeviceStart(dev, pid)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(dev, pid); ioProcID = nil
            return retryStart(reason: "AudioDeviceStart failed \(startStatus)", fatalAfter: 8, inName: inName, inCount: inCount)
        }
        startFailures = 0
        dictLog.notice("startAudio: AudioDeviceStart OK on dev=\(dev) — HFP engaging")
        installSampleRateListener()

        // Give the A2DP→HFP handoff a beat to settle, then lock in the device's
        // real format and begin feeding the recognizer.
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.wantsContinuous, self.ioProcID != nil else { return }
            self.captureFormat = self.currentInputFormat()
            dictLog.notice("startAudio: capture format sr=\(self.captureFormat?.sampleRate ?? 0) ch=\(self.captureFormat?.channelCount ?? 0)")
            self.capturing = true
            self.announcedReady = false
            // Snapshot the composer base now, but keep the UI in the "connecting"
            // state until REAL audio arrives. The AirPods HFP mic delivers ~2-3 s
            // of pure silence after AudioDeviceStart while the link warms up; if
            // we said "speak now" immediately the user's first words hit a dead
            // mic and were lost. `announceReady()` fires the instant a non-silent
            // buffer lands (see measure), so "speak now" == mic actually live.
            self.emit(.phase("begin", ""))
            self.startRecognition()
            // Fallback: if the noise floor never crosses the threshold (very
            // quiet room), announce ready anyway so we never hang in "connecting".
            self.queue.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self, self.wantsContinuous else { return }
                self.announceReady()
            }
        }
    }

    /// Tell the UI the mic is genuinely live (drops the "connecting" state).
    private func announceReady() {
        guard !announcedReady else { return }
        announcedReady = true
        dictLog.notice("mic live — announcing ready")
        emit(.warmedUp)
    }

    /// Shared bounded-retry / give-up path for the start sequence.
    private func retryStart(reason: String, fatalAfter: Int, inName: String, inCount: Int) {
        startFailures += 1
        dictLog.error("startAudio: \(reason, privacy: .public) — attempt \(self.startFailures)")
        if startFailures >= fatalAfter {
            wantsContinuous = false
            let msg = inCount == 0
                ? "No microphone is available. On this Mac your AirPods are the only mic — put them in your ears and make sure they're connected, then try again."
                : "Couldn't start the microphone (\(inName)). Take your AirPods out of the case and put them in, or pick another input in System Settings › Sound › Input, then try again."
            emit(.error(msg))
            teardownAudio()
            resumeMediaIfNeeded()
            return
        }
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.wantsContinuous else { return }
            self.startAudio()
        }
    }

    /// Feed one CoreAudio input buffer to the recognizer. Runs on the realtime
    /// IO thread — keep it allocation-light and lock-free where possible.
    fileprivate func ingest(_ ablPtr: UnsafePointer<AudioBufferList>) {
        guard capturing, let fmt = captureFormat else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: ablPtr))
        guard let b0 = list.first, let data = b0.mData, b0.mDataByteSize > 0 else { return }
        let bpf = fmt.streamDescription.pointee.mBytesPerFrame
        guard bpf > 0 else { return }
        let frames = AVAudioFrameCount(b0.mDataByteSize / bpf)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        pcm.frameLength = frames
        memcpy(pcm.audioBufferList.pointee.mBuffers.mData, data, Int(b0.mDataByteSize))
        request?.append(pcm)
        measure(pcm)
    }

    /// Create a fresh recognition request + task against the ALREADY-RUNNING
    /// engine. Called once per utterance — at session start and whenever the
    /// previous request ends (a final result, or the recognizer's own silence
    /// timeout) — WITHOUT ever touching the engine or the tap.
    private func startRecognition() {
        guard wantsContinuous, let recognizer else { return }
        task?.cancel()
        recognitionEpoch += 1
        let epoch = recognitionEpoch

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        // Attach the compiled vocabulary model (a resident file reference, O(1));
        // nil until the launch-time compile finishes, in which case this is stock.
        request.applyClaudeEliteVocabulary(languageModel: lmConfig)
        self.request = request
        self.requestText = ""   // fresh utterance; committedText carries the prior text
        self.stableCount = 0
        self.lastChangeAt = Date()
        flog("▶︎ NEW REQUEST (committed='\(committedText)')")

        dictLog.notice("startRecognition: new request, onDevice=\(request.requiresOnDeviceRecognition)")
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            // Drop callbacks from a task we've since cancelled/replaced (a
            // mid-session restart after the user sent the dictated text). Without
            // this, the cancelled task's trailing final could re-commit the
            // already-sent transcript onto the fresh request.
            if epoch != self.recognitionEpoch { return }
            if let error {
                let ns = error as NSError
                dictLog.error("recognitionTask error: domain=\(ns.domain, privacy: .public) code=\(ns.code) \(error.localizedDescription, privacy: .public)")
                // "Siri and Dictation are disabled" (kAFAssistantErrorDomain 1101)
                // is NOT recoverable by retrying — the OS-level Dictation switch
                // is off. Stop and tell the user exactly what to fix.
                if self.isDictationDisabled(ns) {
                    self.wantsContinuous = false
                    self.emit(.error("macOS Dictation is turned off, so speech can't be transcribed. Turn it on in System Settings › Keyboard › Dictation, then try again."))
                    self.teardownAudio()
                    self.resumeMediaIfNeeded()
                    return
                }
            }
            if let result {
                let text = result.bestTranscription.formattedString
                // The recognizer resets its OWN transcript inside one request on a
                // pause (…'123' held, then 'Four'…) with no final/error. Detect that:
                // if the text had SETTLED (repeated ≥2×) and then diverges — sharing
                // no prefix either way — the prior utterance is finished; fold it into
                // committedText before it's overwritten. Ordinary word rewrites
                // ("One"→"12") never settle first, so they aren't folded. Ignore an
                // empty final (fired on Stop) so it can't wipe the last words.
                if !(result.isFinal && text.isEmpty) {
                    if text == self.requestText {
                        self.stableCount += 1
                    } else if self.requestText.isEmpty || text.hasPrefix(self.requestText) {
                        // Same utterance growing forward (or first text). Accept.
                        self.requestText = text
                        self.stableCount = 1
                        self.lastChangeAt = Date()
                    } else if self.requestText.hasPrefix(text) {
                        // New text is a SHORTER prefix of what we already have — the
                        // recognizer backtracked within the same utterance. A real
                        // utterance only grows; a LARGE shrink means it dropped real
                        // words, and blindly accepting it silently truncates the draft
                        // (the "it overwrote what I dictated" bug). Accept only a small
                        // trailing trim (a mis-heard tail word); otherwise keep the
                        // longer transcript and treat this as a stability tick.
                        if self.requestText.count - text.count <= 12 {
                            self.requestText = text
                        }
                        self.stableCount += 1
                        self.lastChangeAt = Date()
                    } else {
                        // Diverged with no shared prefix. TWO very different things
                        // land here, and the old timing gate (stableFor/stableCount)
                        // confused them — causing both the "overrides everything" and
                        // the "duplicates over and over" bugs:
                        //
                        //  (a) RESET — the recognizer discarded its transcript and
                        //      started a brand-new utterance after a real pause
                        //      (…'…but failed.' → 'Also'). It does this WITHOUT a
                        //      final/error, so we must fold the old text or the next
                        //      utterance overwrites it (the "override" bug).
                        //  (b) REVISION — the recognizer rewrote an earlier word or
                        //      its punctuation mid-utterance (…'spoken. We…' →
                        //      'spoken we…'), which breaks the naive prefix check but is
                        //      the SAME utterance continuing. Folding here commits a
                        //      prefix, then the full utterance is committed again later
                        //      → the whole sentence duplicates (the "duplicate" bug).
                        //
                        // The reliable discriminator is LENGTH, not timing: a reset
                        // restarts from ~zero so the new text is dramatically shorter
                        // than the settled old one; a revision keeps it ~the same
                        // length. Fold on a real shrink OR — the case the raw length
                        // ratio missed (resume speaking in a burst, so the FIRST
                        // post-pause partial is already long) — when the old text had
                        // SETTLED (repeated ≥2×, which is exactly what happens while
                        // the user pauses) and the new text shares NO leading word with
                        // it, so it is a different sentence, not a rewrite of this one.
                        // Requiring zero leading-word overlap keeps a settle-then-revise
                        // ("spoken."→"spoken we", overlap ≥1) from folding and
                        // re-duplicating, which was the old duplicate bug.
                        // "Settled" = the old utterance looks finished. stableCount
                        // (exact repeats) is the clean signal, but LOW VOLUME starves
                        // it: quiet, low-confidence speech makes the recognizer re-word
                        // the same phrase every callback, so it never repeats exactly
                        // and stableCount is pinned at 1. A new sentence after a pause
                        // then fails the settle test and OVERWRITES the draft instead of
                        // folding it — the recurring quiet-speech "override" bug. Wall
                        // clock is the robust fallback: if requestText hasn't changed in
                        // >0.6 s the prior utterance is done regardless of jitter.
                        let old = self.requestText
                        let oldWords = old.split(separator: " ").count
                        let settled = self.stableCount >= 2
                            || Date().timeIntervalSince(self.lastChangeAt) > 0.6
                        let isReset = !old.isEmpty
                            && (text.count * 2 < old.count
                                || (settled && oldWords >= 2 && Self.leadingWordOverlap(old, text) == 0))
                        if isReset { self.commitChunk(old) }
                        self.requestText = text
                        self.stableCount = 1
                        self.lastChangeAt = Date()
                    }
                }
                let live = self.liveText()
                self.flog("● final=\(result.isFinal) sc=\(self.stableCount) req='\(text)' | committed='\(self.committedText)'")
                dictLog.notice("recognitionTask result isFinal=\(result.isFinal) reqLen=\(text.count) committedLen=\(self.committedText.count)")
                if result.isFinal {
                    // Session end: fold the final utterance. Emit "partial" here (UI
                    // sync); the single true "final" is emitted by the finished block.
                    if !self.requestText.isEmpty {
                        self.commitChunk(self.requestText)
                        self.requestText = ""
                    }
                    self.emit(.phase("partial", self.committedText))
                } else {
                    self.emit(.phase("partial", live))
                }
            }
            // A finished request — a final result, or a recoverable error like
            // 1110 "No speech detected" after a pause — normally means: spin up a
            // fresh request on the SAME running IO (continuous dictation). But if
            // we're finishing (user pressed Stop), don't restart — clean up.
            let finished = (result?.isFinal ?? false) || error != nil
            if finished {
                // If the utterance ended WITHOUT a final (pause → 1110, or any other
                // error), fold whatever this request captured so it isn't lost when
                // the next request starts from scratch.
                if !(result?.isFinal ?? false) && !self.requestText.isEmpty {
                    self.commitChunk(self.requestText)
                    self.requestText = ""
                }
                self.flog("⊞ finished isFinal=\(result?.isFinal ?? false) err=\(error != nil) → committed='\(self.committedText)' finishing=\(self.finishing)")
                if self.finishing {
                    self.emit(.phase("final", self.committedText))
                    self.finalizeRecognition()
                } else if self.wantsContinuous {
                    self.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        guard let self, self.wantsContinuous else { return }
                        self.startRecognition()
                    }
                }
            }
        }
    }

    /// True when the recognizer failed because macOS system Dictation is off.
    /// `SFSpeechRecognizer.isAvailable` still reports `true` in this state (the
    /// on-device model is present), so this runtime error is the only signal.
    private func isDictationDisabled(_ error: NSError) -> Bool {
        if error.domain == "kAFAssistantErrorDomain" && error.code == 1101 { return true }
        return error.localizedDescription.range(of: "Dictation are disabled", options: .caseInsensitive) != nil
    }

    /// The device's live input format (Float32, mono, at its current sample
    /// rate). CoreAudio hands IOProcs deinterleaved Float32, so this matches the
    /// buffers we receive and is what we wrap for the recognizer.
    private func currentInputFormat() -> AVAudioFormat? {
        let sr = deviceNominalSampleRate(deviceID)
        guard sr > 0 else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)
    }

    /// AirPods can change sample rate under us (A2DP 48 kHz phantom → HFP 24 kHz
    /// mic, or the reverse if they drop). Re-lock our capture format when the
    /// device rate changes so we never feed the recognizer mislabeled buffers.
    private func installSampleRateListener() {
        guard sampleRateListener == nil, deviceID != 0 else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.queue.async {
                guard self.capturing else { return }
                let newFmt = self.currentInputFormat()
                if let newFmt, newFmt.sampleRate != self.captureFormat?.sampleRate {
                    dictLog.notice("input sample rate changed → \(newFmt.sampleRate)")
                    self.captureFormat = newFmt
                }
            }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block) == noErr {
            sampleRateListener = block
        }
    }

    private func removeSampleRateListener() {
        guard let block = sampleRateListener, deviceID != 0 else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(deviceID, &addr, queue, block)
        sampleRateListener = nil
    }

    /// Stop and release the mic IO immediately — this drops the HFP link so the
    /// AirPods return to A2DP and there's no lingering open-mic feedback.
    private func stopCaptureIO() {
        capturing = false
        removeSampleRateListener()
        if let pid = ioProcID, deviceID != 0 {
            AudioDeviceStop(deviceID, pid)
            AudioDeviceDestroyIOProcID(deviceID, pid)
        }
        ioProcID = nil
        captureFormat = nil
        loggedPeak = 0
        bufferCount = 0
        rmsLock.lock(); latestRMS = 0; rmsLock.unlock()
    }

    /// Cancel the recognition task and drop the request. Call only AFTER any
    /// pending final has been flushed (see stop(commit:)).
    private func finalizeRecognition() {
        finishing = false
        task?.cancel()
        task = nil
        request = nil
    }

    /// Count how many leading words two transcripts share, comparing
    /// case- and punctuation-insensitively ("Spoken." == "spoken"). Zero means
    /// the two texts begin as different sentences — the signal that a settled
    /// utterance was reset (new sentence) rather than revised (same sentence).
    private static func leadingWordOverlap(_ a: String, _ b: String) -> Int {
        func words(_ s: String) -> [Substring] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        let aw = words(a), bw = words(b)
        var i = 0
        while i < aw.count && i < bw.count && aw[i] == bw[i] { i += 1 }
        return i
    }

    /// True when two word sequences are the SAME phrase up to minor recognizer
    /// jitter — the low-volume AirPods pause re-delivery re-transcribes the tail a
    /// word or two differently, so an exact match misses it and the phrase repeats.
    /// Requires similar length and high word overlap so a genuinely different
    /// (deliberate) utterance is never suppressed.
    private static func nearDuplicate(_ a: [String], _ b: [String]) -> Bool {
        if a == b { return true }
        let maxLen = max(a.count, b.count)
        guard maxLen >= 2 else { return false }
        if abs(a.count - b.count) * 4 > maxLen { return false }   // length within ~25%
        let sa = Set(a), sb = Set(b)
        let union = sa.union(sb).count
        guard union > 0 else { return false }
        return Double(sa.intersection(sb).count) / Double(union) >= 0.8
    }

    /// Join two transcript fragments with a single separating space.
    private func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    /// Fold `raw` into `committedText`, defending against the AirPods
    /// pause-duplication. After a pause the recognizer restarts and the headset
    /// re-delivers the tail audio of the just-finished utterance, so the SAME
    /// words get transcribed again and were previously blind-appended ("line one
    /// line one line one…"). When a chunk arrives within `dupWindow` of the last
    /// fold (the restart signature) we strip any leading run of words that merely
    /// repeats the tail already committed; a chunk that fully duplicates is
    /// dropped. Speech resumed after a real pause isn't "recent", so deliberate
    /// repeats survive untouched.
    private func commitChunk(_ raw: String) {
        let chunk = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chunk.isEmpty else { return }
        // ROOT-CAUSE guard for the AirPods pause-repeat runaway. After a pause
        // the headset re-feeds the tail audio of the just-committed utterance, so
        // the recognizer re-emits an IDENTICAL chunk. The merge() dedup below is
        // gated on `recent` (arrived within dupWindow) — but at LOW VOLUME the
        // recognizer is slow, so the re-delivery lands OUTSIDE the window, skips
        // the trim, and the same phrase piles up "over and over". Timing is the
        // exact thing low volume breaks, so gate on CONTENT instead: a chunk that
        // exactly repeats the immediately-preceding committed chunk is never
        // intentional dictation. Drop it no matter how late it arrives.
        func normWords(_ s: String) -> [String] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        // Was an EXACT word match — but at low volume the headset re-feeds the tail
        // quietly and the recognizer transcribes it slightly differently each time
        // (a word or two off), so exact matching misses it and the phrase piles up
        // "over and over". Compare fuzzily: same phrase up to minor jitter.
        if !lastCommittedChunk.isEmpty,
           Self.nearDuplicate(normWords(chunk), normWords(lastCommittedChunk)) {
            flog("⊘ repeat suppressed chunk='\(chunk)'")
            emit(.duplicateSuppressed)
            lastCommitAt = Date()   // keep the window fresh for any trailing re-delivery
            return
        }
        let recent = Date().timeIntervalSince(lastCommitAt) < dupWindow
        let merged = merge(committedText, chunk, recent: recent)
        if merged.count <= committedText.count {
            flog("⊘ dup-suppressed chunk='\(chunk)'")
            emit(.duplicateSuppressed)
        } else {
            committedText = merged
        }
        lastCommittedChunk = chunk
        lastCommitAt = Date()
    }

    /// Append `addition` to `base`, dropping a leading word-run of `addition`
    /// that repeats the tail of `base`. Only trims when `recent` (the
    /// pause-restart window); otherwise it's a plain space-join.
    private func merge(_ base: String, _ addition: String, recent: Bool) -> String {
        if base.isEmpty { return addition }
        if addition.isEmpty { return base }
        guard recent else { return base + " " + addition }
        let baseWords = base.split(separator: " ").map(String.init)
        let addWords = addition.split(separator: " ").map(String.init)
        let maxK = min(baseWords.count, addWords.count)
        var overlap = 0
        var k = maxK
        while k > 0 {
            if baseWords.suffix(k).map({ $0.lowercased() }) == addWords.prefix(k).map({ $0.lowercased() }) {
                overlap = k; break
            }
            k -= 1
        }
        let remaining = addWords.dropFirst(overlap)
        if remaining.isEmpty { return base }
        return base + " " + remaining.joined(separator: " ")
    }

    /// Live composer text: committed + the in-flight request, with the same
    /// overlap trim applied so what's shown matches what will be committed.
    private func liveText() -> String {
        merge(committedText, requestText, recent: Date().timeIntervalSince(lastCommitAt) < dupWindow)
    }

    /// File-based debug trace (os_log wasn't surfacing). Appends to
    /// ~/Library/Application Support/ClaudeElite/dictation-debug.log
    private func flog(_ s: String, reset: Bool = false) {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let url = base.appendingPathComponent("ClaudeElite/dictation-debug.log")
        if reset { try? FileManager.default.removeItem(at: url) }
        guard let data = (s + "\n").data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }; fh.seekToEndOfFile(); fh.write(data)
        } else {
            try? data.write(to: url)
        }
    }

    private func teardownAudio() {
        stopCaptureIO()
        finalizeRecognition()
    }

    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        var sum: Float = 0
        var i = 0
        while i < n { let s = ch[i]; sum += s * s; i += 4 }
        let rms = (sum / Float((n + 3) / 4)).squareRoot()
        rmsLock.lock(); latestRMS = rms; rmsLock.unlock()
        if rms > loggedPeak { loggedPeak = rms }
        // The moment a genuinely non-silent buffer lands, the HFP mic is live —
        // tell the UI to say "speak now". Silence during warmup is exactly 0.0,
        // so any real noise floor clears this threshold.
        if !announcedReady && rms > 0.003 {
            queue.async { [weak self] in self?.announceReady() }
        }
        // Every ~40 buffers, log a hard fact: buffers ARE arriving from the tap,
        // and here's the loudest one so far. peak≈0 across many buffers == the
        // mic is delivering pure silence (not a recognizer problem); peak>0 ==
        // real audio is reaching us and any failure is downstream.
        bufferCount += 1
        if bufferCount % 40 == 0 {
            dictLog.notice("mic buffers=\(self.bufferCount) peakRMS=\(self.loggedPeak) \(self.loggedPeak > 0.004 ? "AUDIO" : "SILENT")")
        }
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [weak self] in
            guard let cb = self?.onEvent else { return }
            MainActor.assumeIsolated { cb(event) }   // safe: we're on the main queue
        }
    }

    // MARK: Permissions

    private func requestPermissions(_ done: @escaping (Bool, String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { speechStatus in
            let speechOK = speechStatus == .authorized
            AVCaptureDevice.requestAccess(for: .audio) { micOK in
                if !speechOK {
                    done(false, "Speech Recognition permission is off — enable it in System Settings › Privacy & Security › Speech Recognition, then try again.")
                } else if !micOK {
                    done(false, "Microphone permission is off — enable it in System Settings › Privacy & Security › Microphone, then try again.")
                } else {
                    done(true, nil)
                }
            }
        }
    }

    // MARK: Default input device (CoreAudio)

    private func defaultInputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        return id
    }

    private func deviceNominalSampleRate(_ id: AudioDeviceID) -> Double {
        guard id != 0 else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var sr: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &sr) == noErr else { return 0 }
        return Double(sr)
    }

    private func deviceHasInput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let bufList = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bufList.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, bufList) == noErr else { return false }
        let abl = UnsafeMutableAudioBufferListPointer(bufList.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private func deviceIsBluetooth(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private func deviceName(_ id: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr,
              let cf = name?.takeRetainedValue() else { return "Input" }
        return cf as String
    }

    private func defaultInputName() -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else {
            return "System Microphone"
        }
        return deviceName(id)
    }

    /// The current default input device's live input-channel count and name.
    /// Channels == 0 (or no device) means there is no usable mic right now — on
    /// AirPods this is the A2DP state before the HFP mic link comes up.
    private func defaultInputStatus() -> (channels: Int, name: String) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return (0, "") }
        return (deviceHasInput(id) ? inputChannelCount(id) : 0, deviceName(id))
    }

    private func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let bufList = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bufList.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, bufList) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(bufList.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
