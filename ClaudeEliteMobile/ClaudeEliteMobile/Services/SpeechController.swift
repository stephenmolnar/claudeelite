import Foundation
import AVFoundation
import Speech

@MainActor
@Observable
final class SpeechController {
    enum State: Equatable {
        case idle
        case authorizing
        case listening
        case denied(String)
        case error(String)
    }

    private(set) var state: State = .idle
    private(set) var transcript: String = ""
    private(set) var level: Float = 0   // 0...1 RMS amplitude for the waveform

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    // Compiled on-device custom language model for the user's project vocabulary,
    // filled asynchronously and attached to each request once ready.
    private var lmConfig: SFSpeechLanguageModel.Configuration?

    // Continuous dictation: `committed` holds every finalized segment; `currentSegment`
    // is the segment being spoken right now. The live transcript is their join. When a
    // segment finalizes (a pause) or the recognizer errors / hits its duration limit, we
    // roll the segment into `committed` and start a fresh recognition request WITHOUT
    // stopping the audio engine — so pauses and message length never end the session.
    private var committed: String = ""
    private var currentSegment: String = ""
    private var stableCount = 0     // consecutive identical results for currentSegment
    private var isStopping = false
    private var generation = 0
    // AirPods pause-duplication guard (mirrors the Mac NativeDictation fix): when
    // a segment is committed and the recognizer restarts, Bluetooth re-delivers
    // the tail audio of the just-finished segment, so the SAME words get
    // transcribed again and were blindly appended ("line one line one…"). When a
    // fold lands within `dupWindow` of the previous one, strip the leading
    // word-run that repeats the committed tail. Speech after a real pause isn't
    // "recent", so deliberate repeats survive.
    private var lastCommitAt = Date.distantPast
    private let dupWindow: TimeInterval = 2.0

    // Silence-based segment rollover. SFSpeech frequently keeps a single request
    // open across a pause and then, when you resume, returns a NEW utterance that
    // no longer shares a prefix with what came before — which used to overwrite
    // everything already spoken. We watch the mic level and, after a short pause,
    // lock the current segment into `committed` so nothing can clobber it.
    private var lastVoiceAt = Date()
    private var lastChangeAt = Date()   // when the recognizer's text last changed
    private var silenceTimer: Timer?
    private let silenceRollover: TimeInterval = 0.7
    private let settleRollover: TimeInterval = 0.7   // recognizer text unchanged this long = a pause
    private let voiceLevelThreshold: Float = 0.06

    var onPartial: ((String) -> Void)?
    // Incremental dictation for editable fields (the chat composer). `onSegment`
    // fires with ONLY the current in-flight segment's deduped text — not the whole
    // cumulative transcript — so a consumer can keep its own base (including manual
    // edits) and only replace the spoken tail. `onCommit` fires when a segment
    // finalizes into `committed`, signalling the consumer to freeze its base and
    // re-snapshot from the current (possibly hand-edited) field on the next segment.
    var onSegment: ((String) -> Void)?
    var onCommit: (() -> Void)?
    var isListening: Bool { if case .listening = state { return true }; return false }

    // MARK: Authorization

    func requestAuthorization() async -> Bool {
        state = .authorizing
        let speechOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
        guard speechOK else {
            state = .denied("Speech recognition permission denied. Enable it in Settings.")
            return false
        }
        let micOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            AVAudioApplication.requestRecordPermission { granted in
                cont.resume(returning: granted)
            }
        }
        guard micOK else {
            state = .denied("Microphone permission denied. Enable it in Settings.")
            return false
        }
        return true
    }

    // MARK: Lifecycle

    func start() throws {
        guard let recognizer, recognizer.isAvailable else {
            state = .error("Speech recognizer unavailable.")
            return
        }
        transcript = ""
        committed = ""
        currentSegment = ""
        stableCount = 0
        isStopping = false
        level = 0
        lastVoiceAt = Date()
        lastChangeAt = Date()
        lastCommitAt = Date.distantPast

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.request?.append(buffer)
            self?.updateLevel(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
        state = .listening
        startSilenceMonitor()

        // Warm up the on-device custom language model (async, cached across launches).
        Task { [weak self] in
            let cfg = await DictationLanguageModel.shared.configuration()
            self?.lmConfig = cfg
        }

        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("speechlog.txt"))
        }
        speechLog("▶︎ start()")
        startRecognition()
    }

    /// Begin (or restart) a recognition request against the already-running audio
    /// engine. Called at start and every time a segment finalizes or the recognizer
    /// gives out, so dictation continues seamlessly across pauses and length limits.
    private func startRecognition() {
        guard let recognizer, !isStopping, audioEngine.isRunning else { return }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        // Bias the recognizer toward the user's project vocabulary and attach the
        // compiled custom language model if it's ready.
        req.applyClaudeEliteVocabulary(languageModel: lmConfig)
        request = req
        currentSegment = ""
        stableCount = 0

        generation += 1
        let gen = generation
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in self.handleResult(result, error: error, gen: gen) }
        }
    }

    @MainActor
    private func handleResult(_ result: SFSpeechRecognitionResult?, error: Error?, gen: Int) {
        // Ignore stragglers from a request we've already rolled over or torn down.
        guard gen == generation, !isStopping else {
            return
        }

        if let result {
            let now = result.bestTranscription.formattedString
            // Segment boundaries are decided ONLY by silence rollover (checkSilence),
            // which commits the current text before the recognizer can wipe it. Within a
            // request we simply take the recognizer's latest hypothesis — it freely
            // rewrites words mid-utterance ("can" → "could"), so any string-diff
            // "new utterance" detection here just double-commits and duplicates text.
            //
            // The one exception: a true hard reset, where the recognizer replaces its
            // whole transcript with a brand-new, far-shorter utterance sharing no prefix.
            // That only happens if it self-resets before our silence timer fires; lock in
            // what we had so it isn't overwritten.
            if !currentSegment.isEmpty,
               !now.hasPrefix(currentSegment), !currentSegment.hasPrefix(now),
               now.count < currentSegment.count / 2 {
                commit(currentSegment)
                speechLog("⇥ hard-reset commit → committed='\(committed)'")
            }
            if now != currentSegment { lastChangeAt = Date() }
            currentSegment = now
            let recent = Date().timeIntervalSince(lastCommitAt) < dupWindow
            let live = merge(committed, currentSegment, recent: recent)
            // Restore exact identifier casing/joining the recognizer can't emit.
            let shown = DictationCorrector.apply(to: live)
            transcript = shown
            onPartial?(shown)
            // Emit just this segment's deduped contribution for incremental consumers.
            let segTail = tailBeyond(committed, live)
            onSegment?(DictationCorrector.apply(to: segTail))
            speechLog("● final=\(result.isFinal) now='\(now)' | committed='\(committed)'")
            if result.isFinal {
                rollOverSegment()
            }
        } else if let error {
            // A pause, the ~1-minute recognition cap, or a transient error ended this
            // segment. Keep whatever it captured and start listening again immediately.
            speechLog("✗ error='\(error.localizedDescription)' cur='\(currentSegment)' committed='\(committed)'")
            rollOverSegment()
        }
    }

    /// Fold the current segment into the committed transcript and start a fresh request.
    private func rollOverSegment() {
        let seg = currentSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !seg.isEmpty {
            commit(seg)
            transcript = DictationCorrector.apply(to: committed)
        }
        speechLog("↻ rollover committed='\(committed)'")
        currentSegment = ""
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        startRecognition()
    }

    /// Fold `seg` into `committed`, dropping any stale-tail re-recognition (see
    /// the dupWindow note). Always stamps `lastCommitAt` so a rapid run of
    /// duplicate folds keeps getting suppressed.
    private func commit(_ seg: String) {
        let recent = Date().timeIntervalSince(lastCommitAt) < dupWindow
        committed = merge(committed, seg, recent: recent)
        lastCommitAt = Date()
        // Tell incremental consumers this segment is final: freeze the base and
        // re-snapshot from the (possibly hand-edited) field on the next segment.
        onCommit?()
    }

    /// The portion of `full` that comes after the `base` prefix — i.e. the current
    /// segment's contribution once prior committed text is stripped. `merge` builds
    /// `base + " " + remaining`, so this is just the deduped remaining words.
    private func tailBeyond(_ base: String, _ full: String) -> String {
        if base.isEmpty { return full }
        if full == base { return "" }
        if full.hasPrefix(base) {
            return String(full.dropFirst(base.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return full
    }

    private func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    /// Append `addition` to `base`, dropping a leading word-run of `addition`
    /// that repeats the tail of `base`. Only trims when `recent`.
    private func merge(_ base: String, _ addition: String, recent: Bool) -> String {
        let add = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return add }
        if add.isEmpty { return base }
        guard recent else { return base + " " + add }
        let baseWords = base.split(separator: " ").map(String.init)
        let addWords = add.split(separator: " ").map(String.init)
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

    // MARK: Silence rollover

    private func startSilenceMonitor() {
        silenceTimer?.invalidate()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            // Fires on the main run loop → main thread.
            MainActor.assumeIsolated { self?.checkSilence() }
        }
        RunLoop.main.add(t, forMode: .common)
        silenceTimer = t
    }

    private func checkSilence() {
        guard case .listening = state, !isStopping else { return }
        // Only roll over when there's something to protect.
        guard !currentSegment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // A pause is best detected by the recognizer's transcript going quiet
        // (settling) — that's mic-independent, unlike an RMS level threshold that
        // AirPods/background noise can defeat. Audio silence is a secondary trigger.
        let settled = Date().timeIntervalSince(lastChangeAt) >= settleRollover
        let quiet = Date().timeIntervalSince(lastVoiceAt) >= silenceRollover
        if settled || quiet {
            speechLog("⏸ rollover settled=\(settled) quiet=\(quiet)")
            rollOverSegment()   // commits currentSegment → committed, starts fresh request
            lastVoiceAt = Date()
            lastChangeAt = Date()
        }
    }

    private func speechLog(_ line: String) {
        NSLog("CEL_SPEECH \(line)")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("speechlog.txt")
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            fh.seekToEndOfFile()
            fh.write(data)
        } else {
            try? data.write(to: url)
        }
    }


    /// Stop listening but keep the full transcript. Returns the final text.
    @discardableResult
    func stop() -> String {
        isStopping = true
        let final = transcript
        teardownEngine()
        state = .idle
        return final
    }

    func reset() {
        transcript = ""
        committed = ""
        currentSegment = ""
        stableCount = 0
        level = 0
        lastCommitAt = Date.distantPast
    }

    private func teardownEngine() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        level = 0
    }

    // MARK: Waveform level

    private func updateLevel(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var sum: Float = 0
        for i in 0..<frames {
            let s = channel[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frames))
        // Map RMS to a perceptual 0...1 with light gain.
        let scaled = min(1.0, max(0.0, rms * 14.0))
        Task { @MainActor in
            // Smooth the level for nicer animation.
            self.level = self.level * 0.6 + scaled * 0.4
            // Track the last moment real voice was present, for silence rollover.
            if scaled > self.voiceLevelThreshold { self.lastVoiceAt = Date() }
        }
    }
}
