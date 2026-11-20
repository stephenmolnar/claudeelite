import SwiftUI

/// Renders a string with basic ANSI escape sequences (colors, bold) as a styled
/// SwiftUI Text. Unknown/complex sequences (cursor moves, etc.) are dropped so
/// the terminal output still reads cleanly in-line.
struct AnsiText: View {
    let raw: String
    init(_ s: String) { self.raw = s }

    var body: some View {
        buildText()
            .textSelection(.enabled)
    }

    private func buildText() -> Text {
        let segments = parseAnsi(raw)
        var out = Text("")
        for seg in segments {
            var t = Text(seg.text)
            if seg.bold { t = t.bold() }
            if seg.italic { t = t.italic() }
            if let c = seg.color { t = t.foregroundColor(c) }
            out = out + t
        }
        return out
    }
}

private struct AnsiSegment {
    var text: String
    var color: Color?
    var bold: Bool
    var italic: Bool
    var underline: Bool
}

private func parseAnsi(_ input: String) -> [AnsiSegment] {
    var result: [AnsiSegment] = []
    var current = AnsiSegment(text: "", color: nil, bold: false, italic: false, underline: false)

    var i = input.startIndex
    while i < input.endIndex {
        let c = input[i]
        if c == "\u{001B}" {  // ESC
            let next = input.index(after: i)
            if next < input.endIndex && input[next] == "[" {
                // Find the terminating letter
                var j = input.index(after: next)
                while j < input.endIndex && !input[j].isLetter { j = input.index(after: j) }
                if j < input.endIndex {
                    let params = String(input[input.index(after: next)..<j])
                    let terminator = input[j]
                    if terminator == "m" {
                        // SGR — update current style
                        if !current.text.isEmpty {
                            result.append(current)
                            current.text = ""
                        }
                        applySGR(params: params, seg: &current)
                    }
                    // Skip the whole sequence (including non-m sequences like cursor moves)
                    i = input.index(after: j)
                    continue
                }
            }
        }
        // Drop control chars like BEL / carriage return without newline
        if c == "\r" || c == "\u{0007}" {
            i = input.index(after: i)
            continue
        }
        current.text.append(c)
        i = input.index(after: i)
    }
    if !current.text.isEmpty { result.append(current) }
    return result
}

private func applySGR(params: String, seg: inout AnsiSegment) {
    let parts = params.isEmpty ? ["0"] : params.split(separator: ";").map(String.init)
    var idx = 0
    while idx < parts.count {
        let code = Int(parts[idx]) ?? 0
        switch code {
        case 0:
            seg.color = nil; seg.bold = false; seg.italic = false; seg.underline = false
        case 1: seg.bold = true
        case 3: seg.italic = true
        case 4: seg.underline = true
        case 22: seg.bold = false
        case 23: seg.italic = false
        case 24: seg.underline = false
        case 30: seg.color = Theme.ansiGray
        case 31: seg.color = Theme.ansiRed
        case 32: seg.color = Theme.ansiGreen
        case 33: seg.color = Theme.ansiYellow
        case 34: seg.color = Theme.ansiBlue
        case 35: seg.color = Theme.ansiMag
        case 36: seg.color = Theme.ansiCyan
        case 37: seg.color = Theme.ansiWhite
        case 39: seg.color = nil
        case 90: seg.color = Theme.ansiGray
        case 91: seg.color = Theme.ansiRed
        case 92: seg.color = Theme.ansiGreen
        case 93: seg.color = Theme.ansiYellow
        case 94: seg.color = Theme.ansiBlue
        case 95: seg.color = Theme.ansiMag
        case 96: seg.color = Theme.ansiCyan
        case 97: seg.color = .white
        case 38:
            // Extended color: 38;5;N or 38;2;R;G;B
            if idx + 1 < parts.count {
                let mode = Int(parts[idx+1]) ?? 0
                if mode == 5, idx + 2 < parts.count,
                   let n = Int(parts[idx+2]) {
                    seg.color = xtermPalette(n)
                    idx += 2
                } else if mode == 2, idx + 4 < parts.count,
                          let r = Int(parts[idx+2]),
                          let g = Int(parts[idx+3]),
                          let b = Int(parts[idx+4]) {
                    seg.color = Color(.sRGB, red: Double(r)/255, green: Double(g)/255, blue: Double(b)/255)
                    idx += 4
                }
            }
        default: break
        }
        idx += 1
    }
}

private func xtermPalette(_ n: Int) -> Color {
    // 0..15 standard ANSI
    let std: [Color] = [
        Theme.ansiGray, Theme.ansiRed, Theme.ansiGreen, Theme.ansiYellow,
        Theme.ansiBlue, Theme.ansiMag, Theme.ansiCyan, Theme.ansiWhite,
        Theme.dimText, .red, .green, .yellow, .blue, .purple, .cyan, .white,
    ]
    if n < 16 { return std[n] }
    if n >= 232 {
        let g = Double(n - 232) / 23.0
        return Color(.sRGB, red: g, green: g, blue: g)
    }
    // 6x6x6 cube: 16..231
    let c = n - 16
    let r = (c / 36) % 6
    let g = (c / 6) % 6
    let b = c % 6
    return Color(.sRGB,
                 red: Double(r) / 5.0,
                 green: Double(g) / 5.0,
                 blue: Double(b) / 5.0)
}
