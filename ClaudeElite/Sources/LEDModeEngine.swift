import SwiftUI

/// Free-running LED engine — drives pulsing borders on Claude terminal windows.
/// No audio input; beat is simulated so the widgets feel alive while Claude is thinking.
@MainActor
@Observable final class LEDModeEngine {
    static let shared = LEDModeEngine()

    enum Mode: String, CaseIterable, Identifiable {
        case off = "Off"
        case pulse = "Pulse"
        case claude = "Claude"
        case rgb = "RGB Cycle"
        case vaporwave = "Vaporwave"
        case aurora = "Aurora"
        case fire = "Fire"
        case ocean = "Ocean"
        case neon = "Neon"
        case matrix = "Matrix"
        var id: String { rawValue }
    }

    var mode: Mode = .claude {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "led_mode")
            AchievementTracker.shared.noteLEDMode(mode)
        }
    }
    var intensity: CGFloat = 0.9 {
        didSet { UserDefaults.standard.set(Double(intensity), forKey: "led_intensity") }
    }
    var reactivity: CGFloat = 0.55 {
        didSet { UserDefaults.standard.set(Double(reactivity), forKey: "led_reactivity") }
    }
    /// Boosted when any Claude session is streaming — "the beat" is the code flowing in.
    var sessionActivity: CGFloat = 0

    private(set) var energy: CGFloat = 0
    private(set) var phase: CGFloat = 0
    private(set) var beat: CGFloat = 0

    private var timer: Timer?
    private var lastBeatTime: Date = .distantPast
    private var bpm: CGFloat = 118
    private var tick: UInt64 = 0

    init() {
        if let raw = UserDefaults.standard.string(forKey: "led_mode"),
           let m = Mode(rawValue: raw) { mode = m }
        if let v = UserDefaults.standard.object(forKey: "led_intensity") as? Double { intensity = CGFloat(v) }
        if let v = UserDefaults.standard.object(forKey: "led_reactivity") as? Double { reactivity = CGFloat(v) }
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        energy = 0; beat = 0
    }

    private func update() {
        guard mode != .off else { energy = 0; beat = 0; return }
        tick += 1

        let decay = 0.04 + reactivity * 0.18
        let now = Date()

        // Simulate beat — faster BPM when a session is actively streaming
        let liveBpm = bpm + sessionActivity * 60
        let beatInterval = 60.0 / max(liveBpm, 60)
        if now.timeIntervalSince(lastBeatTime) >= Double(beatInterval) {
            lastBeatTime = now
            let hit = 0.75 + CGFloat.random(in: 0...0.25) + sessionActivity * 0.2
            beat = min(1.0, hit)
            bpm = CGFloat.random(in: 100...140)
        } else {
            beat = max(0, beat - decay)
        }
        let sine = (sin(CGFloat(tick) * 0.05) + 1) / 2 * 0.25
        energy = min(1, (beat * 0.7 + sine + 0.08 + sessionActivity * 0.3) * intensity)
        sessionActivity = max(0, sessionActivity - 0.015)

        let speed: CGFloat = mode == .rgb || mode == .neon ? 0.004 : 0.0025
        phase = (phase + speed * (0.5 + intensity)).truncatingRemainder(dividingBy: 1.0)
    }

    func noteSessionActivity() { sessionActivity = min(1, sessionActivity + 0.25) }

    // MARK: - Color output

    func modulatedAccent(base: Color = Theme.claudeOrange) -> Color {
        switch mode {
        case .off: return base
        case .pulse:
            return base.opacity(0.30 + Double(energy) * 0.70)
        case .claude:
            // Stays in the Claude warm palette — amber ↔ terracotta ↔ peach
            let colors: [(CGFloat, CGFloat, CGFloat)] = [
                (0.85, 0.46, 0.34),    // claude orange
                (0.95, 0.62, 0.35),    // peach
                (0.72, 0.34, 0.22),    // burnt sienna
                (0.90, 0.55, 0.30),    // amber
            ]
            return interp(colors)
        case .rgb:
            return Color(hue: Double(phase), saturation: 0.92, brightness: 0.50 + Double(energy) * 0.50)
        case .vaporwave:
            return interp([(1.0, 0.4, 0.8), (0.7, 0.3, 1.0), (0.4, 0.8, 1.0), (0.9, 0.5, 0.9)])
        case .aurora:
            return interp([(0.1, 0.9, 0.4), (0.2, 0.7, 0.9), (0.5, 0.3, 0.9), (0.1, 0.8, 0.6)])
        case .fire:
            return interp([(1.0, 0.2, 0.0), (1.0, 0.5, 0.0), (1.0, 0.8, 0.1), (0.9, 0.3, 0.1)])
        case .ocean:
            return interp([(0.0, 0.3, 0.8), (0.0, 0.6, 0.7), (0.0, 0.8, 0.9), (0.1, 0.4, 0.9)])
        case .neon:
            let hue = phase + beat * 0.1
            return Color(hue: Double(hue.truncatingRemainder(dividingBy: 1.0)),
                         saturation: 1.0, brightness: 0.75 + Double(energy) * 0.25)
        case .matrix:
            return Color(hue: 0.33, saturation: 0.9, brightness: 0.4 + Double(energy) * 0.6)
        }
    }

    /// Glow strength 0..1 for border shadow radius modulation
    var glowIntensity: CGFloat { energy }

    private func interp(_ colors: [(CGFloat, CGFloat, CGFloat)]) -> Color {
        let scaled = phase * CGFloat(colors.count)
        let i = Int(scaled) % colors.count
        let j = (i + 1) % colors.count
        let t = scaled - CGFloat(Int(scaled))
        let a = colors[i], b = colors[j]
        let r = a.0 + (b.0 - a.0) * t
        let g = a.1 + (b.1 - a.1) * t
        let bl = a.2 + (b.2 - a.2) * t
        let brightness = 0.5 + Double(energy) * 0.5
        return Color(red: Double(r) * brightness,
                     green: Double(g) * brightness,
                     blue: Double(bl) * brightness)
    }
}
