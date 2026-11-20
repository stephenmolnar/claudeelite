import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// The bottom composer for a thread: multiline input, image/file attachments,
/// and a send queue. If a turn is streaming (or the link is down) new messages
/// are held and flushed one-at-a-time once the thread goes idle — a twin of the
/// macOS queued-drafts feature.
struct ChatComposer: View {
    @Environment(MacLink.self) private var link
    let sessionId: String
    let streaming: Bool
    /// Long-press on the draft field while Claude is working requests a stop
    /// (the parent shows the big Stop panel). No-op when idle.
    var onStopRequested: () -> Void = {}
    var onSent: () -> Void

    @State private var text = ""
    @State private var attachments: [OutgoingAttachment] = []
    /// Absolute Mac paths of images attached to the shared draft on the Mac.
    /// Read-only here (rendered from the Mac); merged into the send server-side.
    @State private var remoteAttachmentPaths: [String] = []
    @State private var queue: [QueuedMessage] = []
    @State private var sending = false
    // Number of attachment uploads still in flight to the Mac's shared draft.
    // A send must NOT read+clear the server draft until this hits 0 — otherwise
    // an image still uploading lands in the draft AFTER /send clears it and is
    // orphaned (delivered on the next send, not this one). This was the
    // "only one of two photos got sent, the other stayed in the draft" bug.
    @State private var pendingUploads = 0
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    /// The thread that was on screen when the user tapped Photo/File. The picker
    /// runs async, and a focus-follow swap can repoint this reused composer to a
    /// DIFFERENT thread before the selection comes back (see `ownerSessionId`).
    /// Pinning the target here guarantees the upload lands on the thread the user
    /// was actually attaching to — never the one they were bounced to mid-pick.
    @State private var pendingAttachSession: String?
    @State private var draftGallery: DraftGalleryTarget?
    @FocusState private var focused: Bool

    // On-device dictation straight into this composer — no Voice-tab detour.
    // Dictation is APPEND-ONLY and edit-safe: `dictationBase` holds everything
    // before the segment currently being spoken, and each new segment re-snapshots
    // it from the live field — so if you backspace/retype a word between phrases,
    // the next phrase appends after your edit instead of overwriting it.
    @State private var speech = SpeechController()
    @State private var dictationBase = ""
    // Set after a segment commits: the next segment must freeze the current field
    // (absorbing any manual edits made during the pause) as the new base.
    @State private var awaitingSegment = true
    @State private var micDenied: String?

    // Shared draft sync with the Mac (and any other device on the thread). We
    // track the last value we're in sync with so local edits and remote polls
    // don't clobber each other.
    @State private var lastSyncedDraft = ""
    // The last send-clear timestamp we've acted on. When a poll sees the Mac's
    // clearedAt move past this, the draft was SENT (from the Mac or another
    // device) — authoritative, so we clear our composer and stop the mic even
    // mid-dictation, and record the new value so we only react once per send.
    @State private var lastClearedAt: Double = 0
    // The session id the current local `text`/attachments belong to. SwiftUI can
    // reuse this composer's @State across a thread switch (focus-follow replacing
    // the pushed thread in place). This lets seedDraft detect that the on-screen
    // text is from the PREVIOUS thread and drop it instead of pushing it into the
    // newly opened one — the guarantee that a draft binds to exactly one thread
    // and is never duplicated across two.
    @State private var ownerSessionId: String?
    @State private var draftPushTask: Task<Void, Never>?
    @State private var draftPollTask: Task<Void, Never>?
    // True from the moment a local edit lands until its debounced push actually
    // reaches the Mac. While set, the poll must not adopt a fetched draft — the
    // Mac is still behind us and its value is stale, so adopting it would clobber
    // what's being typed.
    @State private var pendingPush = false

    private var imageAttachments: [OutgoingAttachment] { attachments.filter { $0.isImage } }
    private var connected: Bool { link.status == .connected }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !trimmed.isEmpty || !attachments.isEmpty || !remoteAttachmentPaths.isEmpty }
    private var willQueue: Bool { streaming || !connected || !queue.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if !queue.isEmpty { queueBar }
            if !attachments.isEmpty || !remoteAttachmentPaths.isEmpty { attachmentStrip }
            Divider().overlay(Theme.surfaceRaised)
            composerBar
        }
        .background(Theme.surface)
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems,
                      maxSelectionCount: 6, matching: .images)
        .onChange(of: photoItems) { _, items in Task { await loadPhotos(items) } }
        .onChange(of: streaming) { _, isStreaming in
            if !isStreaming { Task { await drainQueue() } }
        }
        .task(id: sessionId) { await seedDraft() }
        .onChange(of: text) { _, newVal in
            scheduleDraftPush(newVal)
            updateComposerBusy()
        }
        .onChange(of: focused) { _, _ in updateComposerBusy() }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            handleFiles(result)
        }
        .onDisappear {
            if speech.isListening { stopDictation() }
            draftPollTask?.cancel()
            draftPushTask?.cancel()
            link.composerBusy = false
        }
        .alert("Voice input unavailable", isPresented: micDeniedBinding) {
            Button("OK", role: .cancel) { micDenied = nil }
        } message: {
            Text(micDenied ?? "")
        }
        .fullScreenCover(item: $draftGallery) { target in
            DraftImageGallery(attachments: imageAttachments, startIndex: target.index)
        }
    }

    /// Mid-draft = focused with unsent text. While set, a Mac-driven focus change
    /// shows a "tap to follow" pill instead of navigating away from this draft.
    private func updateComposerBusy() {
        // Any unsent text means this device is actively composing and is the
        // authoritative view of the thread the draft belongs to — so a Mac-driven
        // focus change must NOT yank us away (it stages a tap-to-follow pill
        // instead). Deliberately NOT gated on `focused`: a draft you typed and
        // then looked away from is still yours and still must not be hijacked
        // into another thread.
        link.composerBusy = !trimmed.isEmpty
    }

    private var micDeniedBinding: Binding<Bool> {
        Binding(get: { micDenied != nil }, set: { if !$0 { micDenied = nil } })
    }

    // MARK: Composer bar

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button { pendingAttachSession = sessionId; showPhotoPicker = true } label: { Label("Photo", systemImage: "photo") }
                Button { pendingAttachSession = sessionId; showFileImporter = true } label: { Label("File", systemImage: "doc") }
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.title2).foregroundStyle(Theme.textSecondary)
            }
            .padding(.bottom, 3)

            TextField(speech.isListening ? "Listening…" : "Message…", text: $text, axis: .vertical)
                .lineLimit(1...6)
                .font(.callout)
                .foregroundStyle(Theme.textPrimary)
                .focused($focused)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 18))
                // Long-press the draft field while Claude is working to bring up
                // the centered Stop menu. High-priority + guarded on `streaming`
                // so it claims the long-press first (suppressing iOS's own
                // text-edit callout bubble) only while a turn is running; when
                // idle it does nothing, leaving normal typing/selection intact.
                .highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        guard streaming else { return }
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                        onStopRequested()
                    },
                    including: streaming ? .all : .subviews
                )

            DictationMicButton(speech: speech) { toggleDictation() }
                .padding(.bottom, 1)

            Button { send() } label: {
                ZStack {
                    Circle().fill(canSend ? Theme.accent : Theme.surfaceRaised)
                        .frame(width: 34, height: 34)
                    if sending {
                        ProgressView().tint(.white).controlSize(.small)
                    } else {
                        Image(systemName: willQueue && canSend ? "tray.and.arrow.down.fill" : "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(canSend ? .white : Theme.textMuted)
                    }
                }
            }
            .disabled(!canSend || sending)
            .padding(.bottom, 1)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    // MARK: Attachment strip

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Images attached on the Mac (read-only here). Rendered from the
                // Mac so a cross-device draft shows every attachment, not a path.
                ForEach(remoteAttachmentPaths, id: \.self) { path in
                    RemoteDraftThumbnail(sessionId: sessionId, path: path,
                                         onRemove: { removeRemoteAttachment(path) })
                        .environment(link)
                        .padding(.top, 6)
                }
                ForEach(attachments) { att in
                    ZStack(alignment: .topTrailing) {
                        thumbnail(att)
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                            .onTapGesture {
                                guard att.isImage,
                                      let idx = imageAttachments.firstIndex(where: { $0.id == att.id }) else { return }
                                draftGallery = DraftGalleryTarget(index: idx)
                            }
                        Button { attachments.removeAll { $0.id == att.id } } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body).foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .offset(x: 6, y: -6)
                    }
                    .padding(.top, 6)
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func thumbnail(_ att: OutgoingAttachment) -> some View {
        if att.isImage, let ui = UIImage(data: att.data) {
            Image(uiImage: ui).resizable().scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.surfaceRaised, lineWidth: 1))
                .overlay(alignment: .bottomTrailing) { phoneBadge }
        } else {
            VStack(spacing: 4) {
                Image(systemName: "doc.fill").font(.title3).foregroundStyle(Theme.accent)
                Text(att.name).font(.caption2).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle).frame(width: 54)
            }
            .frame(width: 60, height: 60)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) { phoneBadge }
        }
    }

    /// These attachments are held locally on the phone (offline compose), so
    /// they always originate here — badge them with the iPhone glyph to match
    /// the origin badges on shared-draft thumbnails.
    private var phoneBadge: some View {
        Image(systemName: "iphone")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .padding(3)
            .background(Theme.accent, in: Circle())
            .offset(x: 4, y: 4)
    }

    // MARK: Queue bar

    private var queueBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "tray.full.fill").font(.caption2).foregroundStyle(Theme.warn)
                Text("\(queue.count) queued").font(.caption.weight(.semibold)).foregroundStyle(Theme.warn)
                Spacer()
                Text(streaming ? "sending when Claude finishes" : "sending…")
                    .font(.caption2).foregroundStyle(Theme.textMuted)
            }
            ForEach(queue) { q in
                HStack(spacing: 6) {
                    Image(systemName: "arrow.turn.down.right").font(.caption2).foregroundStyle(Theme.textMuted)
                    Text(q.text.isEmpty ? "\(q.attachments.count) attachment(s)" : q.text)
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer()
                    Button { queue.removeAll { $0.id == q.id } } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Theme.warn.opacity(0.06))
    }

    // MARK: Shared draft sync

    /// A fetched draft is safe to apply only if it still belongs to the thread on
    /// screen: the composer's @State tracks the mounted thread in `ownerSessionId`
    /// (which a focus-follow swap re-points), and the Mac stamps each draft with
    /// its own `sessionId`. Both must match `sessionId`; a nil stamp is an older
    /// Mac and falls back to the URL-keyed request.
    private func driftFree(_ d: DraftPayload) -> Bool {
        ownerSessionId == sessionId && (d.sessionId == nil || d.sessionId == sessionId)
    }

    /// Seed the composer from the shared draft when the thread opens, then poll
    /// for changes made on the Mac (typing or dictation) so they appear live.
    private func seedDraft() async {
        draftPollTask?.cancel()
        remoteAttachmentPaths = []
        // Thread-switch guard. This .task re-fires only when sessionId changes.
        // If the reused composer still holds text from the PREVIOUS thread, it
        // must NEVER be pushed into this one — that bound a single draft to two
        // threads (composing in thread A, the Mac jumps to thread B, and A's text
        // lands in B's draft, then shows up duplicated on both devices). Drop the
        // foreign text and adopt this thread's own draft; never push it forward.
        if let owner = ownerSessionId, owner != sessionId {
            draftPushTask?.cancel()
            pendingPush = false
            if speech.isListening { stopDictation() }
            text = ""
            attachments = []
            // Drop any picker selection still pending from the previous thread so
            // its onChange can't fire into this one. The pinned target already
            // routes an in-flight upload to the right thread; this just stops the
            // swapped-in composer from showing the old thread's picked images.
            photoItems = []
            pendingAttachSession = nil
            lastSyncedDraft = ""
        }
        ownerSessionId = sessionId
        if let d = try? await link.fetchDraft(sessionId: sessionId),
           // Hard thread-identity check. The composer's @State is reused across a
           // focus-follow thread swap; if that happened during the await, the
           // draft we fetched is for a thread no longer on screen — drop it. And
           // the Mac stamps every draft with its own sessionId, so a mismatch
           // there is refused too. This is what makes a draft physically unable
           // to land in the wrong thread, rather than relying on value guesses.
           driftFree(d) {
            if trimmed.isEmpty {
                text = d.text                                   // adopt the shared draft
            } else if text != d.text {
                // Local-only text that belongs to THIS thread (typed while
                // offline, same session) — safe to push. Cross-thread text was
                // already dropped above, so this can't duplicate a draft.
                try? await link.putDraft(sessionId: sessionId, text: text)
            }
            remoteAttachmentPaths = d.imagePaths
            lastSyncedDraft = text
            // Anchor the send-clear watermark to what the thread already shows,
            // so a send that happened before we opened this thread isn't
            // replayed as a fresh "clear my composer now" the moment we poll.
            lastClearedAt = d.clearedAt
        }
        // If a focus-follow swap happened during the fetch above, a fresh
        // seedDraft is already running for the new thread — don't install a poll
        // bound to the old one (it would clobber the new poll).
        guard ownerSessionId == sessionId else { return }
        draftPollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                if Task.isCancelled { return }
                guard connected,
                      let d = try? await link.fetchDraft(sessionId: sessionId),
                      // Same thread-identity check as the seed: never adopt a
                      // draft that isn't for the thread currently on screen.
                      !Task.isCancelled, driftFree(d) else { continue }
                // Attachments attached/removed on the Mac aren't tied to our
                // pending text push OR to on-device dictation, so keep them in
                // sync every poll — even while the mic is live. (Text adoption
                // stays gated below so a fetched draft can't clobber what's
                // being typed/spoken.)
                if d.imagePaths != remoteAttachmentPaths { remoteAttachmentPaths = d.imagePaths }
                // Authoritative send-clear. If the Mac's clearedAt moved past
                // what we've seen, this draft was SENT — on the Mac or another
                // device. Whatever we're holding (even a live transcript) was
                // already shipped, so clear it unconditionally: this runs BEFORE
                // the live-input guard below, which is exactly what a running mic
                // used to suppress. Also cancel any pending push so our in-flight
                // debounced write can't re-create the just-sent draft. Skip while
                // a local send is in flight: that send's own clear is echoing back,
                // and drainQueue advances lastClearedAt from its response — wiping
                // here would clobber a draft the user typed right after sending.
                if d.clearedAt > lastClearedAt, !sending {
                    lastClearedAt = d.clearedAt
                    if speech.isListening { stopDictation() }
                    draftPushTask?.cancel()
                    pendingPush = false
                    text = ""
                    attachments = []
                    remoteAttachmentPaths = []
                    lastSyncedDraft = ""
                    continue
                }
                guard !speech.isListening, !pendingPush else { continue }
                // Only adopt a genuinely remote change; our own edits already
                // moved lastSyncedDraft, so they won't bounce back. The
                // !pendingPush guard also blocks adopting the Mac's stale value
                // during the debounce window, which was clobbering live typing.
                // A remote change (deletion on the Mac, or the draft being sent
                // and cleared from the other device) is authoritative: drop any
                // stale queued push so it can't resurrect what was just removed.
                if d.text != lastSyncedDraft, d.text != text {
                    draftPushTask?.cancel()
                    pendingPush = false
                    text = d.text
                    lastSyncedDraft = d.text
                }
            }
        }
    }

    /// Push a local edit to the shared draft (debounced). Sets the sync marker
    /// optimistically so the poll doesn't overwrite what we're typing.
    private func scheduleDraftPush(_ value: String) {
        guard value != lastSyncedDraft else { return }
        lastSyncedDraft = value
        pendingPush = true
        draftPushTask?.cancel()
        let snapshot = value
        draftPushTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
            try? await link.putDraft(sessionId: sessionId, text: snapshot)
            // Clear the guard only if no newer edit superseded us; otherwise the
            // later push (which re-set pendingPush) owns clearing it.
            if snapshot == lastSyncedDraft { pendingPush = false }
        }
    }

    // MARK: Actions

    private func send() {
        if speech.isListening { stopDictation() }
        guard canSend else { return }
        let msg = QueuedMessage(text: trimmed, attachments: attachments)
        text = ""; attachments = []
        queue.append(msg)
        Task { await drainQueue() }
    }

    /// Flush one queued message if the thread is idle and connected. Sequencing
    /// the rest happens on the streaming falling-edge (see onChange) plus a
    /// fallback retry in case a send doesn't produce a streaming turn.
    private func drainQueue() async {
        guard !queue.isEmpty else { return }
        // Let every attachment upload finish landing in the Mac's shared draft
        // before we read+clear it on /send. Without this, a photo still mid-
        // upload appends to the draft AFTER the send clears it and is stranded
        // there — the one-of-two-photos-sent bug. Uploads always settle (the
        // upload call is `try?`, so a failure still decrements), so this can't
        // spin forever.
        while pendingUploads > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        guard connected, !streaming, !sending, let next = queue.first else { return }
        sending = true
        defer { sending = false }
        do {
            let result = try await link.sendMessage(sessionId: sessionId, text: next.text, attachments: next.attachments)
            queue.removeAll { $0.id == next.id }
            // Advance our send-clear watermark to the stamp this send produced, so
            // the poll doesn't replay it as an authoritative "wipe" over a draft
            // the user may start typing right after sending from this device.
            if let ca = result.clearedAt { lastClearedAt = max(lastClearedAt, ca) }
            // The Mac merged any Mac-side draft attachments into this send and
            // cleared the shared draft, so drop our read-only copies too.
            remoteAttachmentPaths = []
            onSent()
            if !queue.isEmpty {
                Task { try? await Task.sleep(for: .seconds(5)); await drainQueue() }
            }
        } catch {
            // Leave it queued; a later streaming edge or retry will pick it up.
        }
    }

    // MARK: Dictation

    private func toggleDictation() {
        if speech.isListening { stopDictation() } else { startDictation() }
    }

    private func startDictation() {
        Task {
            guard await speech.requestAuthorization() else {
                if case let .denied(msg) = speech.state { micDenied = msg }
                else { micDenied = "Microphone or speech permission was denied." }
                return
            }
            // Preserve anything already typed; append dictation after it. Each new
            // segment re-snapshots the base from the current field, so manual edits
            // made between phrases are kept, not clobbered by the next phrase.
            dictationBase = text
            awaitingSegment = true
            speech.onSegment = { seg in
                let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
                if awaitingSegment {
                    // Wait for real speech before freezing the base — so edits made
                    // during the pause (right up until you speak) are absorbed.
                    guard !s.isEmpty else { return }
                    dictationBase = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    awaitingSegment = false
                }
                text = dictationBase.isEmpty ? s
                     : (s.isEmpty ? dictationBase : dictationBase + " " + s)
            }
            speech.onCommit = { awaitingSegment = true }
            do {
                try speech.start()
                focused = true
            } catch {
                micDenied = "Couldn't start the microphone: \(error.localizedDescription)"
            }
        }
    }

    private func stopDictation() {
        _ = speech.stop()
        speech.reset()
    }

    // MARK: Attachment loading

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        // Pinned at button-tap; falls back to the current thread if unset.
        let target = pendingAttachSession ?? sessionId
        pendingAttachSession = nil
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty {
                let name = "image-\(String(UUID().uuidString.prefix(6))).jpg"
                await attach(name: name, data: data, isImage: true, target: target)
            }
        }
        photoItems = []
    }

    private func handleFiles(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        let target = pendingAttachSession ?? sessionId
        pendingAttachSession = nil
        var pending: [(String, Data, Bool)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 25_000_000 else { continue }
            let isImage = ["png", "jpg", "jpeg", "gif", "heic", "webp"].contains(url.pathExtension.lowercased())
            pending.append((url.lastPathComponent, data, isImage))
        }
        Task { for (n, d, img) in pending { await attach(name: n, data: d, isImage: img, target: target) } }
    }

    /// Attach a file. When the Mac is reachable, push it into the SHARED draft
    /// so it appears in the Mac composer right away and merges on send from
    /// either device. Offline, hold it locally and ship it when the message
    /// goes out.
    private func attach(name: String, data: Data, isImage: Bool, target: String) async {
        if connected {
            // Count this upload as in-flight so a concurrent send waits for it to
            // land in the shared draft before reading+clearing it (see drainQueue).
            pendingUploads += 1
            let paths = try? await link.uploadDraftAttachment(sessionId: target, name: name, data: data)
            pendingUploads -= 1
            if let paths {
                // Upload always lands on `target` (the thread the user attached to). Only
                // reflect it in THIS composer if it still shows that thread — a mid-pick
                // focus-follow swap means these paths belong to another thread now, and
                // showing them here is exactly the "attachment on the wrong draft" bug.
                if target == sessionId { remoteAttachmentPaths = paths }
                return
            }
        }
        // Offline hold: only stash into the visible composer when it's still the
        // thread we're attaching to (otherwise it would ride along the wrong send).
        if target == sessionId {
            attachments.append(OutgoingAttachment(name: name, data: data, isImage: isImage))
        }
    }

    private func removeRemoteAttachment(_ path: String) {
        // Optimistic: drop it locally now, reconcile with the Mac's response.
        let target = sessionId
        remoteAttachmentPaths.removeAll { $0 == path }
        Task {
            if let paths = try? await link.removeDraftAttachment(sessionId: target, path: path),
               target == sessionId {
                remoteAttachmentPaths = paths
            }
        }
    }
}

/// Isolated so the audio-rate `speech.level` updates invalidate ONLY this button
/// — not the whole composer (and, through it, the sibling transcript). The pulse
/// is a `scaleEffect` (a render transform), so it never changes the button's
/// layout footprint and can't oscillate the composer's height while dictating.
private struct DictationMicButton: View {
    var speech: SpeechController
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if speech.isListening {
                    Circle()
                        .stroke(Theme.danger.opacity(0.5), lineWidth: 2)
                        .frame(width: 34, height: 34)
                        .scaleEffect(1 + CGFloat(speech.level) * 0.5)
                        .animation(.easeOut(duration: 0.12), value: speech.level)
                }
                Circle()
                    .fill(speech.isListening ? Theme.danger : Theme.surfaceRaised)
                    .frame(width: 34, height: 34)
                Image(systemName: speech.isListening ? "stop.fill" : "mic.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(speech.isListening ? .white : Theme.textSecondary)
            }
            .frame(width: 34, height: 34)
        }
    }
}

/// A read-only thumbnail for an image in the shared draft, fetched by path from
/// the Mac (which only serves paths present in the draft). The shared draft
/// holds attachments from BOTH devices, so it badges each one with the device
/// it was actually attached from (see `fromPhone`).
private struct RemoteDraftThumbnail: View {
    @Environment(MacLink.self) private var link
    let sessionId: String
    let path: String
    var onRemove: () -> Void = {}

    @State private var image: UIImage?
    @State private var failed = false

    private var filename: String { (path as NSString).lastPathComponent }
    private var isImage: Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp"].contains((path as NSString).pathExtension.lowercased())
    }
    /// Remote uploads (from THIS phone) land in a per-session subfolder named
    /// by the session UUID; images attached on the Mac sit flat in
    /// `attachments/`. So a UUID parent dir ⇒ it came from the iPhone.
    private var fromPhone: Bool {
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return UUID(uuidString: parent) != nil
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            thumbnail
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body).foregroundStyle(.white, .black.opacity(0.6))
            }
            .offset(x: 6, y: -6)
        }
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if failed || !isImage {
                    VStack(spacing: 4) {
                        Image(systemName: isImage ? "photo" : "doc.fill")
                            .font(.title3).foregroundStyle(Theme.accent)
                        Text(filename).font(.caption2).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle).frame(width: 54)
                    }
                } else {
                    ProgressView().tint(Theme.accent)
                }
            }
            .frame(width: 60, height: 60)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.surfaceRaised, lineWidth: 1))

            Image(systemName: fromPhone ? "iphone" : "desktopcomputer")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(3)
                .background(Theme.accent, in: Circle())
                .offset(x: 4, y: 4)
        }
        .task(id: path) {
            guard isImage, image == nil else { return }
            if let data = try? await link.fetchDraftAttachment(sessionId: sessionId, path: path),
               let ui = UIImage(data: data) {
                image = ui
            } else {
                failed = true
            }
        }
    }
}

/// Identifies which draft photo the gallery should open on.
private struct DraftGalleryTarget: Identifiable {
    let index: Int
    var id: Int { index }
}

/// Full-screen, swipeable lightbox for the in-memory draft attachments — the
/// same experience as tapping a photo on a sent message, but reading straight
/// from the attachment's bytes instead of fetching from the Mac.
private struct DraftImageGallery: View {
    @Environment(\.dismiss) private var dismiss
    let attachments: [OutgoingAttachment]

    @State private var index: Int
    @State private var chrome = true

    init(attachments: [OutgoingAttachment], startIndex: Int) {
        self.attachments = attachments
        self._index = State(initialValue: max(0, min(startIndex, attachments.count - 1)))
    }

    private var current: OutgoingAttachment? {
        guard attachments.indices.contains(index) else { return nil }
        return attachments[index]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(Array(attachments.enumerated()), id: \.element.id) { i, att in
                    ZoomableDraftImage(data: att.data)
                        .tag(i)
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if chrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if let current { metadataPanel(current) }
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden()
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36).background(.black.opacity(0.4), in: Circle())
            }
            Spacer()
            if attachments.count > 1 {
                Text("\(index + 1) of \(attachments.count)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.4), in: Capsule())
            }
            Spacer()
            Color.clear.frame(width: 36, height: 36)   // balance the close button
        }
        .padding(.horizontal, 14).padding(.top, 8)
        .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
    }

    private func metadataPanel(_ att: OutgoingAttachment) -> some View {
        let ui = UIImage(data: att.data)
        return VStack(alignment: .leading, spacing: 10) {
            Text(att.name)
                .font(.callout.weight(.semibold)).foregroundStyle(.white)
                .lineLimit(2).truncationMode(.middle)

            HStack(spacing: 18) {
                if let ui {
                    metaItem("Dimensions", "\(Int(ui.size.width * ui.scale)) × \(Int(ui.size.height * ui.scale))")
                }
                metaItem("Size", ByteCountFormatter.string(fromByteCount: Int64(att.data.count), countStyle: .file))
            }
            metaItem("Type", (att.name as NSString).pathExtension.uppercased())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).padding(.bottom, 24)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
    }

    private func metaItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
        }
    }
}

/// One gallery page for a draft photo: decodes the bytes on-device and supports
/// pinch / double-tap zoom.
private struct ZoomableDraftImage: View {
    let data: Data

    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable().aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { v in scale = max(1, min(5, lastScale * v)) }
                                .onEnded { _ in lastScale = scale }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                scale = scale > 1 ? 1 : 2.5
                                lastScale = scale
                            }
                        }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task { if image == nil { image = UIImage(data: data) } }
    }
}
