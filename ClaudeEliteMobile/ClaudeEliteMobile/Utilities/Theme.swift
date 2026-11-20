import SwiftUI

/// Palette aligned 1:1 with the macOS ClaudeElite app (Anthropic brand: warm
/// near-black surfaces, cream text, signature Claude orange #D97757). Values are
/// the exact hex used on the Mac side, so the two apps read as one product.
enum Theme {
    // Brand accent (macOS claudeOrange / claudeOrangeDeep)
    static let accent = Color(red: 0.851, green: 0.467, blue: 0.341)        // #D97757
    static let accentBright = Color(red: 0.910, green: 0.557, blue: 0.416)  // lighter crail

    // Surfaces (macOS bg / panelBg / cardBg)
    static let bg = Color(red: 0.102, green: 0.098, blue: 0.094)            // #1A1918
    static let surface = Color(red: 0.133, green: 0.129, blue: 0.125)       // #222120
    static let surfaceRaised = Color(red: 0.169, green: 0.165, blue: 0.157) // #2B2A28

    // Text (macOS cream text / dimText)
    static let textPrimary = Color(red: 0.929, green: 0.894, blue: 0.827)   // #EDE4D3
    static let textSecondary = Color(red: 0.541, green: 0.510, blue: 0.471) // #8A8278
    static let textMuted = Color(red: 0.420, green: 0.396, blue: 0.361)     // #6B655C

    // Bubbles / message surfaces
    static let userBubble = Color(red: 0.169, green: 0.424, blue: 0.690)    // #2B6CB0
    static let assistantBubble = Color(red: 0.125, green: 0.122, blue: 0.114) // #201F1D
    static let toolBubble = Color(red: 0.141, green: 0.129, blue: 0.118)    // #24211E

    // Semantic (macOS success / warning / error)
    static let ok = Color(red: 0.373, green: 0.710, blue: 0.420)            // #5FB56B
    static let warn = Color(red: 0.878, green: 0.659, blue: 0.294)          // #E0A84B
    static let danger = Color(red: 0.886, green: 0.420, blue: 0.420)        // #E26B6B

    // Tool call cards (macOS toolCardBg / toolCardBorder / thinkingBg)
    static let toolCard = Color(red: 0.141, green: 0.129, blue: 0.118)      // #24211E
    static let toolCardBorder = Color(red: 0.227, green: 0.180, blue: 0.149)// #3A2E26
    static let thinkingBg = Color(red: 0.118, green: 0.110, blue: 0.149)    // #1E1C26
    static let codeBg = Color(red: 0.078, green: 0.075, blue: 0.071)        // #141312

    // Unified diff coloring (macOS success/error tones).
    static let diffAddText = Color(red: 0.373, green: 0.710, blue: 0.420)
    static let diffAddBg = Color(red: 0.373, green: 0.710, blue: 0.420).opacity(0.14)
    static let diffDelText = Color(red: 0.886, green: 0.420, blue: 0.420)
    static let diffDelBg = Color(red: 0.886, green: 0.420, blue: 0.420).opacity(0.13)

    // Syntax highlight palette (matches macOS ansi/token colors).
    static let synKeyword = Color(red: 0.776, green: 0.471, blue: 0.867)    // #C678DD
    static let synString = Color(red: 0.898, green: 0.753, blue: 0.482)     // #E5C07B
    static let synComment = Color(red: 0.361, green: 0.388, blue: 0.439)    // #5C6370
    static let synNumber = Color(red: 0.337, green: 0.714, blue: 0.761)     // #56B6C2

    // User bubble gradient (macOS userBubbleGradTop / Bot).
    static let userGradient = LinearGradient(
        colors: [Color(red: 0.243, green: 0.541, blue: 0.906),   // #3E8AE7
                 Color(red: 0.118, green: 0.353, blue: 0.620)],  // #1E5A9E
        startPoint: .top, endPoint: .bottom)
}

extension Date {
    func relativeShort() -> String {
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .abbreviated
        return fmt.localizedString(for: self, relativeTo: Date())
    }
}
