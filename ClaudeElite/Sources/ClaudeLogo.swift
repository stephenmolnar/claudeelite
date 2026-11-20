import SwiftUI
import AppKit

// MARK: - Claude star glyph (exact SVG path from Anthropic)
// viewBox="0 0 100 100" — provided by the user. This is Claude's canonical mark.
// We parse the SVG path once and render it via SwiftUI's Path, so it scales
// natively, fills with any Color, and animates without rasterization.
struct ClaudeLogo: View {
    var tint: Color = Theme.claudeOrange
    var size: CGFloat = 24
    var shadow: Bool = false

    var body: some View {
        ZStack {
            GeometryReader { geo in
                let s = min(geo.size.width, geo.size.height) / 248.0
                ClaudeStarPath()
                    .fill(tint)
                    .scaleEffect(s, anchor: .topLeading)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .if(shadow) { v in
                        v.shadow(color: tint.opacity(0.7), radius: size * 0.2)
                    }
            }
        }
        .frame(width: size, height: size)
    }
}

/// Exact Claude star path (from SVG path `d=`), rendered via SwiftUI Path.
struct ClaudeStarPath: Shape {
    func path(in rect: CGRect) -> Path {
        // Path expressed in the native 100x100 viewBox. The enclosing view
        // applies a uniform scale so it renders correctly at any size.
        let cmds = parseSVGPath(ClaudeStarPath.pathD)
        var p = Path()
        var cur = CGPoint.zero
        var start = CGPoint.zero
        for cmd in cmds {
            switch cmd.op {
            case "M":
                let pt = CGPoint(x: cmd.args[0], y: cmd.args[1])
                p.move(to: pt); cur = pt; start = pt
            case "m":
                let pt = CGPoint(x: cur.x + cmd.args[0], y: cur.y + cmd.args[1])
                p.move(to: pt); cur = pt; start = pt
            case "L":
                var i = 0
                while i + 1 < cmd.args.count {
                    let pt = CGPoint(x: cmd.args[i], y: cmd.args[i+1])
                    p.addLine(to: pt); cur = pt
                    i += 2
                }
            case "l":
                var i = 0
                while i + 1 < cmd.args.count {
                    let pt = CGPoint(x: cur.x + cmd.args[i], y: cur.y + cmd.args[i+1])
                    p.addLine(to: pt); cur = pt
                    i += 2
                }
            case "H":
                for v in cmd.args { let pt = CGPoint(x: v, y: cur.y); p.addLine(to: pt); cur = pt }
            case "h":
                for v in cmd.args { let pt = CGPoint(x: cur.x + v, y: cur.y); p.addLine(to: pt); cur = pt }
            case "V":
                for v in cmd.args { let pt = CGPoint(x: cur.x, y: v); p.addLine(to: pt); cur = pt }
            case "v":
                for v in cmd.args { let pt = CGPoint(x: cur.x, y: cur.y + v); p.addLine(to: pt); cur = pt }
            case "Z", "z":
                p.addLine(to: start); cur = start
            default: break
            }
        }
        return p
    }

    /// Exact path data from Anthropic's canonical Claude glyph SVG
    /// (viewBox 0 0 248 248, fill #D97757). Rendered natively so it scales,
    /// tints with the LED engine, and glows without rasterization.
    static let pathD = "M52.4285 162.873L98.7844 136.879L99.5485 134.602L98.7844 133.334H96.4921L88.7237 132.862L62.2346 132.153L39.3113 131.207L17.0249 130.026L11.4214 128.844L6.2 121.873L6.7094 118.447L11.4214 115.257L18.171 115.847L33.0711 116.911L55.485 118.447L71.6586 119.392L95.728 121.873H99.5485L100.058 120.337L98.7844 119.392L97.7656 118.447L74.5877 102.732L49.4995 86.1905L36.3823 76.62L29.3779 71.7757L25.8121 67.2858L24.2839 57.3608L30.6515 50.2716L39.3113 50.8623L41.4763 51.4531L50.2636 58.1879L68.9842 72.7209L93.4357 90.6804L97.0015 93.6343L98.4374 92.6652L98.6571 91.9801L97.0015 89.2625L83.757 65.2772L69.621 40.8192L63.2534 30.6579L61.5978 24.632C60.9565 22.1032 60.579 20.0111 60.579 17.4246L67.8381 7.49965L71.9133 6.19995L81.7193 7.49965L85.7946 11.0443L91.9074 24.9865L101.714 46.8451L116.996 76.62L121.453 85.4816L123.873 93.6343L124.764 96.1155H126.292V94.6976L127.566 77.9197L129.858 57.3608L132.15 30.8942L132.915 23.4505L136.608 14.4708L143.994 9.62643L149.725 12.344L154.437 19.0788L153.8 23.4505L150.998 41.6463L145.522 70.1215L141.957 89.2625H143.994L146.414 86.7813L156.093 74.0206L172.266 53.698L179.398 45.6635L187.803 36.802L193.152 32.5484H203.34L210.726 43.6549L207.415 55.1159L196.972 68.3492L188.312 79.5739L175.896 96.2095L168.191 109.585L168.882 110.689L170.738 110.53L198.755 104.504L213.91 101.787L231.994 98.7149L240.144 102.496L241.036 106.395L237.852 114.311L218.495 119.037L195.826 123.645L162.07 131.592L161.696 131.893L162.137 132.547L177.36 133.925L183.855 134.279H199.774L229.447 136.524L237.215 141.605L241.8 147.867L241.036 152.711L229.065 158.737L213.019 154.956L175.45 145.977L162.587 142.787H160.805V143.85L171.502 154.366L191.242 172.089L215.82 195.011L217.094 200.682L213.91 205.172L210.599 204.699L188.949 188.394L180.544 181.069L161.696 165.118H160.422V166.772L164.752 173.152L187.803 207.771L188.949 218.405L187.294 221.832L181.308 223.959L174.813 222.777L161.187 203.754L147.305 182.486L136.098 163.345L134.745 164.2L128.075 235.42L125.019 239.082L117.887 241.8L111.902 237.31L108.718 229.984L111.902 215.452L115.722 196.547L118.779 181.541L121.58 162.873L123.291 156.636L123.14 156.219L121.773 156.449L107.699 175.752L86.304 204.699L69.3663 222.777L65.291 224.431L58.2867 220.768L58.9235 214.27L62.8713 208.46L86.304 178.705L100.44 160.155L109.551 149.507L109.462 147.967L108.959 147.924L46.6977 188.512L35.6182 189.93L30.7788 185.44L31.4156 178.115L33.7079 175.752L52.4285 162.873Z"
}

// MARK: - SVG mini-parser (handles the subset used by Claude's mark)

struct SVGPathCmd { var op: Character; var args: [CGFloat] }

func parseSVGPath(_ d: String) -> [SVGPathCmd] {
    var out: [SVGPathCmd] = []
    var i = d.startIndex
    var currentOp: Character = "M"
    while i < d.endIndex {
        let c = d[i]
        if c.isLetter {
            currentOp = c
            i = d.index(after: i)
            // Z/z take no args — emit immediately when we see them.
            if currentOp == "Z" || currentOp == "z" {
                out.append(SVGPathCmd(op: currentOp, args: []))
            }
            continue
        }
        if c.isWhitespace || c == "," {
            i = d.index(after: i)
            continue
        }
        // Read a run of numeric args — how many depends on the op.
        let need = argsNeeded(for: currentOp)
        var args: [CGFloat] = []
        if need == 0 {
            // Defensive — non-letter, zero-arg op: just advance.
            i = d.index(after: i)
            continue
        }
        while args.count < need {
            // skip separators
            while i < d.endIndex && (d[i].isWhitespace || d[i] == ",") {
                i = d.index(after: i)
            }
            guard i < d.endIndex, !d[i].isLetter else { break }
            // Parse number: optional sign, digits, optional . and digits, optional e[+-]digits
            let start = i
            if d[i] == "+" || d[i] == "-" { i = d.index(after: i) }
            while i < d.endIndex, d[i].isNumber || d[i] == "." || d[i] == "e" || d[i] == "E" ||
                  ((d[i] == "-" || d[i] == "+") && d[d.index(before: i)].lowercased() == "e") {
                i = d.index(after: i)
            }
            let tok = String(d[start..<i])
            if let v = Double(tok) { args.append(CGFloat(v)) }
            else { break }
        }
        if !args.isEmpty {
            out.append(SVGPathCmd(op: currentOp, args: args))
            // After M/m the implicit next command is L/l (per SVG spec).
            if currentOp == "M" { currentOp = "L" }
            else if currentOp == "m" { currentOp = "l" }
        } else {
            // Couldn't parse further numeric args — advance to avoid infinite loop.
            if i < d.endIndex { i = d.index(after: i) }
        }
    }
    return out
}

private func argsNeeded(for op: Character) -> Int {
    switch op {
    case "M", "m", "L", "l", "T", "t": return 2
    case "H", "h", "V", "v": return 1
    case "C", "c": return 6
    case "S", "s", "Q", "q": return 4
    case "A", "a": return 7
    case "Z", "z": return 0
    default: return 0
    }
}

// MARK: - Convenience wrappers used throughout the app

/// Compact alias — keeps existing call sites readable.
struct ClaudeGhost: View {
    var tint: Color = Theme.claudeOrange
    var size: CGFloat = 18
    var body: some View { ClaudeLogo(tint: tint, size: size) }
}

// (Buddy system now lives in Buddy.swift — full 18 species, 6 eyes, 8 hats.)

// MARK: - small helpers

extension View {
    @ViewBuilder func `if`<Content: View>(_ condition: Bool, transform: (Self) -> Content) -> some View {
        if condition { transform(self) } else { self }
    }
}
