import SwiftUI

/// All the fun, reactive chrome for native voice dictation:
///   • a mic button that breathes, pulses halo rings, and glows to your voice
///   • a "listening" banner with a live waveform that dances to the mic level
///   • an animated equalizer + the AirPods/device name it's capturing from
///
/// Everything reads `NativeDictation.shared.micLevel` (0…1, updated per audio
/// buffer) so the motion tracks your actual voice, not a canned loop.

// MARK: - Mic button

/// The composer's dictation toggle. Idle it's a calm mic; live it becomes a
/// glowing orb with expanding halo rings and a level-reactive pulse.
struct DictationMicButton: View {
    let sessionId: UUID
    @Bindable private var dictation = NativeDictation.shared

    @State private var breathe = false
    @State private var haloPhase: CGFloat = 0

    private var isLive: Bool {
        dictation.isRecording && dictation.activeSession == sessionId
    }
    private var level: CGFloat { CGFloat(dictation.micLevel) }

    var body: some View {
        Button(action: { dictation.toggle(session: sessionId) }) {
            ZStack {
                if isLive {
                    // Expanding halo rings — two, offset in phase, so it
                    // always looks like something is radiating outward.
                    ForEach(0..<2, id: \.self) { i in
                        let p = (haloPhase + CGFloat(i) * 0.5).truncatingRemainder(dividingBy: 1)
                        Circle()
                            .stroke(Theme.claudeOrange.opacity(Double(0.5 * (1 - p))), lineWidth: 2)
                            .frame(width: 36 + p * 34, height: 36 + p * 34)
                    }
                    // Soft voice-reactive glow.
                    Circle()
                        .fill(Theme.claudeOrange.opacity(0.25 + Double(level) * 0.5))
                        .frame(width: 36, height: 36)
                        .blur(radius: 8)
                        .scaleEffect(1 + level * 0.5)
                }

                Circle()
                    .fill(
                        isLive
                        ? LinearGradient(colors: [Color(hex: "FF6B4A"), Theme.claudeOrangeDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
                        : LinearGradient(colors: [Theme.cardBg, Theme.surfaceBg],
                                         startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: 36, height: 36)
                    .overlay(
                        Circle().stroke(isLive ? Theme.claudeOrange.opacity(0.7) : Theme.border,
                                        lineWidth: 1)
                    )
                    .scaleEffect(isLive ? 1 + level * 0.14 + (breathe ? 0.04 : 0) : 1)
                    .shadow(color: isLive ? Theme.claudeOrange.opacity(0.6) : .clear,
                            radius: isLive ? 8 + level * 10 : 0)

                Image(systemName: isLive ? "waveform" : "mic.fill")
                    .font(.system(size: isLive ? 15 : 13, weight: .bold))
                    .foregroundColor(isLive ? .white : Theme.dimText)
                    .scaleEffect(isLive ? 1 + level * 0.12 : 1)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: isLive)
            }
            .frame(width: 40, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("dictationMicButton")
        .accessibilityLabel(isLive ? "Stop dictation" : "Start dictation")
        .help(isLive
              ? "Stop dictation — capturing from \(dictation.inputDeviceName.isEmpty ? "microphone" : dictation.inputDeviceName)"
              : "Dictate with your voice (⌥Space) — prefers AirPods / Bluetooth mic")
        .keyboardShortcut(.space, modifiers: .option)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { breathe = true }
            withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { haloPhase = 1 }
        }
    }
}

// MARK: - Command mic button

/// The composer's spoken-COMMAND toggle. A deliberately separate control from
/// the dictation mic so a command ("attach the most recent screenshot") can
/// never be mistaken for words to type. Idle it's a wand; live it glows violet
/// and shows the command being heard as a tooltip.
struct CommandMicButton: View {
    @Bindable private var dictation = NativeDictation.shared

    @State private var haloPhase: CGFloat = 0

    private var isLive: Bool { dictation.isRecording && dictation.commandMode }
    private var level: CGFloat { CGFloat(dictation.micLevel) }
    private let violet = Color(hex: "8B5CF6")

    var body: some View {
        Button(action: { dictation.toggleCommand() }) {
            ZStack {
                if isLive {
                    ForEach(0..<2, id: \.self) { i in
                        let p = (haloPhase + CGFloat(i) * 0.5).truncatingRemainder(dividingBy: 1)
                        Circle()
                            .stroke(violet.opacity(Double(0.5 * (1 - p))), lineWidth: 2)
                            .frame(width: 36 + p * 34, height: 36 + p * 34)
                    }
                    Circle()
                        .fill(violet.opacity(0.25 + Double(level) * 0.5))
                        .frame(width: 36, height: 36)
                        .blur(radius: 8)
                        .scaleEffect(1 + level * 0.5)
                }

                Circle()
                    .fill(
                        isLive
                        ? LinearGradient(colors: [Color(hex: "A78BFA"), violet],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
                        : LinearGradient(colors: [Theme.cardBg, Theme.surfaceBg],
                                         startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: 36, height: 36)
                    .overlay(
                        Circle().stroke(isLive ? violet.opacity(0.7) : Theme.border, lineWidth: 1)
                    )
                    .scaleEffect(isLive ? 1 + level * 0.14 : 1)
                    .shadow(color: isLive ? violet.opacity(0.6) : .clear,
                            radius: isLive ? 8 + level * 10 : 0)

                Image(systemName: isLive ? "waveform.badge.magnifyingglass" : "wand.and.stars")
                    .font(.system(size: isLive ? 14 : 13, weight: .bold))
                    .foregroundColor(isLive ? .white : Theme.dimText)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: isLive)
            }
            .frame(width: 40, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("commandMicButton")
        .accessibilityLabel(isLive ? "Stop listening for a command" : "Speak a command")
        .help(isLive
              ? (dictation.commandPartial.isEmpty
                 ? "Listening for a command…"
                 : "Command: “\(dictation.commandPartial)”")
              : "Speak a command (⌥⇧Space) — e.g. “attach the most recent screenshot”")
        .keyboardShortcut(.space, modifiers: [.option, .shift])
        .onAppear {
            withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { haloPhase = 1 }
        }
    }
}

// MARK: - Listening banner

/// Sits just above the composer while dictation is live: a live waveform,
/// the device it's hearing you through, and a stop button. Slides + fades in.
struct DictationListeningBanner: View {
    let sessionId: UUID
    @Bindable private var dictation = NativeDictation.shared
    @State private var appeared = false

    private var isLive: Bool {
        dictation.isRecording && dictation.activeSession == sessionId
    }

    var body: some View {
        Group {
            if isLive {
                HStack(spacing: 10) {
                    // Pulsing "REC" dot.
                    RecDot()

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(dictation.isWarmingUp ? "Connecting" : "Listening")
                                .font(.system(size: 11, weight: .heavy, design: .rounded))
                                .foregroundColor(Theme.text)
                            Text(dictation.isWarmingUp ? "" : "· speak now")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(Theme.dimText)
                        }
                        HStack(spacing: 4) {
                            Image(systemName: deviceIcon)
                                .font(.system(size: 8, weight: .bold))
                            Text(dictation.inputDeviceName.isEmpty ? "Microphone" : dictation.inputDeviceName)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        }
                        .foregroundColor(Theme.claudeOrange)
                    }

                    Spacer(minLength: 8)

                    LiveWaveform(level: CGFloat(dictation.micLevel))
                        .frame(width: 120, height: 24)

                    Button(action: { dictation.stop(commit: true) }) {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill").font(.system(size: 9, weight: .black))
                            Text("Done").font(.system(size: 10, weight: .bold, design: .rounded))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Theme.claudeOrange))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(Theme.panelBg)
                        RoundedRectangle(cornerRadius: 12)
                            .fill(
                                LinearGradient(colors: [Theme.claudeOrange.opacity(0.14), .clear],
                                               startPoint: .leading, endPoint: .trailing)
                            )
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Theme.claudeOrange.opacity(0.45), lineWidth: 1)
                    }
                )
                .padding(.horizontal, 10)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 10)
                .onAppear { withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { appeared = true } }
                .onDisappear { appeared = false }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var deviceIcon: String {
        let n = dictation.inputDeviceName.lowercased()
        if n.contains("airpod") { return "airpodspro" }
        if n.contains("beats") || n.contains("bluetooth") || n.contains("headphone") { return "headphones" }
        return "mic.fill"
    }
}

// MARK: - Pieces

/// A blinking record indicator with a soft outer halo.
private struct RecDot: View {
    @State private var on = false
    var body: some View {
        ZStack {
            Circle().fill(Theme.error.opacity(0.3)).frame(width: 16, height: 16)
                .scaleEffect(on ? 1.4 : 0.9)
            Circle().fill(Theme.error).frame(width: 8, height: 8)
        }
        .opacity(on ? 1 : 0.5)
        .onAppear { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { on = true } }
    }
}

/// A mirrored bar waveform. Each bar has its own resting height and springs
/// upward with the live mic level plus a traveling wobble, so quiet moments
/// still shimmer and loud syllables punch.
private struct LiveWaveform: View {
    let level: CGFloat
    private let bars = 22
    @State private var phase: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width / CGFloat(bars)
            let h = geo.size.height
            HStack(alignment: .center, spacing: max(1, w * 0.35)) {
                ForEach(0..<bars, id: \.self) { i in
                    Capsule()
                        .fill(
                            LinearGradient(colors: [Color(hex: "FFB199"), Theme.claudeOrange],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .frame(width: max(1.5, w * 0.6), height: barHeight(i, maxH: h))
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .onAppear {
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { phase = .pi * 2 }
        }
        .animation(.spring(response: 0.18, dampingFraction: 0.55), value: level)
    }

    private func barHeight(_ i: CGFloat, maxH: CGFloat) -> CGFloat {
        // Center bars taller; add a traveling sine so it's alive even in silence.
        let center = 1 - abs(CGFloat(i) - CGFloat(bars) / 2) / (CGFloat(bars) / 2)
        let wobble = (sin(phase + CGFloat(i) * 0.55) + 1) / 2
        let base: CGFloat = 0.12 + 0.10 * wobble * center
        let voice = level * (0.5 + 0.9 * center) * (0.6 + 0.6 * wobble)
        return max(2, min(maxH, maxH * (base + voice)))
    }

    private func barHeight(_ i: Int, maxH: CGFloat) -> CGFloat { barHeight(CGFloat(i), maxH: maxH) }
}

// MARK: - Voice command toast

/// Slides down from the top when a spoken command runs — from the phone or the
/// Mac's own command mic — so there's always a clear confirmation of what the
/// command did (or why it couldn't).
struct VoiceCommandToast: View {
    let message: String
    let ok: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(ok ? Color(hex: "8B5CF6") : Theme.claudeOrange)
            Text(message)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.text)
                .lineLimit(2)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Theme.panelBg)
                RoundedRectangle(cornerRadius: 12)
                    .stroke((ok ? Color(hex: "8B5CF6") : Theme.claudeOrange).opacity(0.5), lineWidth: 1)
            }
        )
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }
}
