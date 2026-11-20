import SwiftUI
import AppKit

/// Replay / raw view for a session's TimelineEvent stream. Displayed as a
/// tab alongside the aggregated summary in SessionsAnalyticsPane.
///
/// - Filter by kind (blockUpdated is typically noisy; hide by default if the
///   user just wants phase-level events)
/// - Group by turn, collapse/expand each turn
/// - Playback mode steps through events at 1x/4x/32x/instant speeds,
///   reconstructing "how the UI evolved" visually
struct TimelineView: View {
    let sessionId: UUID
    @State private var events: [TimelineEvent] = []
    @State private var filter: Set<TimelineEventKind> = []
    @State private var hideDeltas: Bool = true
    @State private var search: String = ""
    @State private var playback: PlaybackState = .idle
    @State private var playbackCursor: Int = 0
    @State private var playbackSpeed: Double = 4
    @State private var playbackTimer: Timer?
    @State private var jsonPeek: TimelineEvent?

    enum PlaybackState { case idle, playing, paused }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            filterBar
            Divider().overlay(Theme.divider)
            if events.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(visibleEvents) { e in
                                TimelineRow(
                                    event: e,
                                    isActive: isCursorAt(e),
                                    onPeek: { jsonPeek = e }
                                )
                                .id(e.id)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: playbackCursor) { _, _ in
                        guard playback == .playing else { return }
                        if let current = currentCursorEvent {
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(current.id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $jsonPeek) { event in
            RawEventPeek(event: event, onClose: { jsonPeek = nil })
        }
        .onAppear { load() }
        .onDisappear { stopPlayback() }
    }

    // MARK: - Header + controls

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg").foregroundColor(Theme.claudeOrange)
            Text("Timeline").font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Text("\(events.count) events · \(turnCount) turns")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Spacer()
            Button { load() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 11))
            }.buttonStyle(.plain).help("Reload from TimelineStore")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    @ViewBuilder private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search text / status / tool",
                                text: $search, monospaced: true).frame(height: 20)
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 5))
            .frame(maxWidth: 280)

            Toggle(isOn: $hideDeltas) {
                Text("hide deltas").font(.system(size: 10))
            }.toggleStyle(.switch).controlSize(.mini)

            Menu {
                Button("All kinds") { filter.removeAll() }
                Divider()
                ForEach(TimelineEventKind.allCases, id: \.rawValue) { k in
                    Button {
                        if filter.contains(k) { filter.remove(k) } else { filter.insert(k) }
                    } label: {
                        HStack {
                            if filter.contains(k) { Image(systemName: "checkmark") }
                            Text(k.label)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 11))
                    Text(filter.isEmpty ? "All kinds" : "\(filter.count) kinds")
                        .font(.system(size: 10, design: .monospaced))
                }.foregroundColor(Theme.dimText)
            }.menuStyle(.borderlessButton).fixedSize()

            Spacer()
            playbackControls
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Theme.panelBg)
    }

    private var playbackControls: some View {
        HStack(spacing: 4) {
            Button {
                playbackCursor = max(0, playbackCursor - 1)
            } label: { Image(systemName: "backward.frame.fill").font(.system(size: 11)) }
                .buttonStyle(.plain).disabled(playbackCursor <= 0)
            Button {
                switch playback {
                case .playing: pausePlayback()
                default: startPlayback()
                }
            } label: {
                Image(systemName: playback == .playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Theme.claudeOrange)
            }.buttonStyle(.plain)
            Button {
                playbackCursor = min(visibleEvents.count - 1, playbackCursor + 1)
            } label: { Image(systemName: "forward.frame.fill").font(.system(size: 11)) }
                .buttonStyle(.plain).disabled(playbackCursor >= visibleEvents.count - 1)
            Divider().frame(height: 16).overlay(Theme.divider)
            Menu {
                ForEach([1.0, 4.0, 16.0, 64.0], id: \.self) { s in
                    Button("\(Int(s))×") { playbackSpeed = s; restartIfPlaying() }
                }
                Button("Instant") { jumpToEnd() }
            } label: {
                Text("\(Int(playbackSpeed))×").font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }.menuStyle(.borderlessButton).fixedSize()
            Button { playbackCursor = 0; stopPlayback() } label: {
                Image(systemName: "arrow.counterclockwise").font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
            }.buttonStyle(.plain).help("Reset playback to start")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path")
                .font(.system(size: 28))
                .foregroundColor(Theme.dimText)
            Text("No timeline events for this session yet.")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Text("Historical sessions ran before the timeline store existed. Any future turns will be fully recorded here.")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Derived

    private var turnCount: Int { Set(events.map(\.turnId)).count }

    private var visibleEvents: [TimelineEvent] {
        var out = events
        if hideDeltas { out = out.filter { $0.kind != .blockUpdated && $0.kind != .toolOutputChunk } }
        if !filter.isEmpty { out = out.filter { filter.contains($0.kind) } }
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            out = out.filter { e in
                (e.text ?? "").lowercased().contains(q)
                    || (e.toolName ?? "").lowercased().contains(q)
                    || (e.statusLabel ?? "").lowercased().contains(q)
                    || e.kind.rawValue.lowercased().contains(q)
            }
        }
        return out
    }

    private var currentCursorEvent: TimelineEvent? {
        let v = visibleEvents
        guard playbackCursor < v.count else { return nil }
        return v[playbackCursor]
    }

    private func isCursorAt(_ event: TimelineEvent) -> Bool {
        playback != .idle && currentCursorEvent?.id == event.id
    }

    // MARK: - Actions

    private func load() {
        events = TimelineStore.shared.events(for: sessionId)
        playbackCursor = 0
        playback = .idle
    }

    private func startPlayback() {
        stopPlayback()
        playback = .playing
        if playbackCursor >= visibleEvents.count - 1 { playbackCursor = 0 }
        let interval = max(0.02, 0.25 / playbackSpeed)
        playbackTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task { @MainActor in advance() }
        }
    }

    private func advance() {
        if playbackCursor >= visibleEvents.count - 1 {
            stopPlayback()
            return
        }
        playbackCursor += 1
    }

    private func pausePlayback() {
        playbackTimer?.invalidate(); playbackTimer = nil
        playback = .paused
    }

    private func stopPlayback() {
        playbackTimer?.invalidate(); playbackTimer = nil
        playback = .idle
    }

    private func restartIfPlaying() {
        if playback == .playing { startPlayback() }
    }

    private func jumpToEnd() {
        playbackCursor = max(0, visibleEvents.count - 1)
    }
}

// MARK: - Rows

struct TimelineRow: View {
    let event: TimelineEvent
    let isActive: Bool
    let onPeek: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Seq gutter
            Text("\(event.seq)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(Theme.dimText.opacity(0.6))
                .frame(width: 36, alignment: .trailing)

            // Timestamp gutter — monotonic, colliding seqs don't reorder
            Text(microTime(event.timestamp))
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(Theme.dimText)
                .frame(width: 92, alignment: .leading)

            // Kind chip
            Text(event.kind.label.uppercased())
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(event.kind.color.opacity(0.18))
                .foregroundColor(event.kind.color)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .frame(width: 100, alignment: .leading)

            // Body
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let s = event.statusLabel {
                        Text(s).font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(Theme.warning)
                    }
                    if let t = event.toolName {
                        Text(t).font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(hex: "9C7DEB"))
                    }
                    if let bid = event.blockId {
                        Text(bid).font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText.opacity(0.6))
                    }
                }
                if let body = event.text, !body.isEmpty {
                    Text(body.prefix(240))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .lineLimit(3)
                }
            }

            Spacer(minLength: 4)
            if hovering {
                Button(action: onPeek) {
                    Image(systemName: "curlybraces.square")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                }.buttonStyle(.plain).help("Raw payload")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 3)
        .background(isActive ? Theme.claudeOrange.opacity(0.12) : Color.clear)
        .overlay(alignment: .leading) {
            if isActive { Rectangle().fill(Theme.claudeOrange).frame(width: 2) }
        }
        .onHover { hovering = $0 }
    }

    private func microTime(_ d: Date) -> String {
        let secs = d.timeIntervalSince1970
        let ms = Int((secs - floor(secs)) * 1000)
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return "\(f.string(from: d)).\(String(format: "%03d", ms))"
    }
}

// MARK: - Raw peek sheet

struct RawEventPeek: View {
    let event: TimelineEvent
    let onClose: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Event \(event.seq) · \(event.kind.label)")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                Spacer()
                Button("Close") { onClose() }.keyboardShortcut(.escape, modifiers: [])
            }
            ScrollView {
                Text(jsonDump)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 260, maxHeight: 420)
            .background(Theme.surfaceBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .padding(18)
        .frame(width: 620)
        .background(Theme.bg)
    }

    private var jsonDump: String {
        let dict: [String: Any?] = [
            "seq": event.seq,
            "timestamp": ISO8601DateFormatter().string(from: event.timestamp),
            "kind": event.kind.rawValue,
            "turnId": event.turnId.uuidString,
            "messageId": event.messageId as Any,
            "blockId": event.blockId as Any,
            "statusLabel": event.statusLabel as Any,
            "toolName": event.toolName as Any,
            "toolUseId": event.toolUseId as Any,
            "text": event.text as Any,
            "metadata": event.metadata as Any,
        ].compactMapValues { $0 }
        if let d = try? JSONSerialization.data(
            withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: d, encoding: .utf8) { return s }
        return "\(dict)"
    }
}
