import AppKit
import Foundation

/// Lightweight Markdown → NSAttributedString renderer tuned for chat bubbles.
/// Supports headers, bold, italic, inline code, fenced code blocks (with
/// diff highlighting for ```diff), bullet/numbered lists, blockquotes, and
/// links. Deliberately minimal — we're not building a full CommonMark parser,
/// just what assistant messages actually contain.
enum MarkdownRenderer {

    /// Render `text` into an NSAttributedString using `baseFont` for body
    /// copy and `baseColor` for unstyled characters.
    static func render(_ text: String, baseFont: NSFont, baseColor: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = text.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]

            // Fenced code block
            if line.hasPrefix("```") {
                let language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()
                var j = i + 1
                var body: [String] = []
                while j < lines.count, !lines[j].hasPrefix("```") {
                    body.append(lines[j])
                    j += 1
                }
                out.append(renderCodeBlock(body, language: language))
                i = (j < lines.count) ? j + 1 : j
                continue
            }

            // Header
            if line.hasPrefix("# ") {
                out.append(renderHeader(String(line.dropFirst(2)), level: 1, baseFont: baseFont, baseColor: baseColor))
                out.append(NSAttributedString(string: "\n"))
                i += 1; continue
            }
            if line.hasPrefix("## ") {
                out.append(renderHeader(String(line.dropFirst(3)), level: 2, baseFont: baseFont, baseColor: baseColor))
                out.append(NSAttributedString(string: "\n"))
                i += 1; continue
            }
            if line.hasPrefix("### ") {
                out.append(renderHeader(String(line.dropFirst(4)), level: 3, baseFont: baseFont, baseColor: baseColor))
                out.append(NSAttributedString(string: "\n"))
                i += 1; continue
            }

            // Blockquote
            if line.hasPrefix("> ") {
                let inner = renderInline(String(line.dropFirst(2)), baseFont: baseFont, baseColor: baseColor.withAlphaComponent(0.7))
                let quoteAttrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: baseColor.withAlphaComponent(0.7),
                ]
                let prefix = NSAttributedString(string: "┃  ", attributes: [
                    .font: baseFont,
                    .foregroundColor: NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.26, alpha: 0.8),
                ])
                out.append(prefix)
                out.append(inner)
                out.append(NSAttributedString(string: "\n", attributes: quoteAttrs))
                i += 1; continue
            }

            // Bullet list (`-` or `*`)
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                let bullet = NSMutableAttributedString(string: "• ", attributes: [
                    .font: baseFont,
                    .foregroundColor: baseColor,
                ])
                bullet.append(renderInline(String(line.dropFirst(2)), baseFont: baseFont, baseColor: baseColor))
                bullet.append(NSAttributedString(string: "\n"))
                out.append(bullet)
                i += 1; continue
            }

            // Numbered list
            if let match = numberListMatch(line) {
                let bullet = NSMutableAttributedString(string: "\(match.num). ", attributes: [
                    .font: baseFont,
                    .foregroundColor: baseColor,
                ])
                bullet.append(renderInline(match.rest, baseFont: baseFont, baseColor: baseColor))
                bullet.append(NSAttributedString(string: "\n"))
                out.append(bullet)
                i += 1; continue
            }

            // Regular paragraph line
            out.append(renderInline(line, baseFont: baseFont, baseColor: baseColor))
            if i < lines.count - 1 { out.append(NSAttributedString(string: "\n")) }
            i += 1
        }
        return out
    }

    // MARK: - Inline (bold / italic / code / links)

    private static func renderInline(_ text: String, baseFont: NSFont, baseColor: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var i = text.startIndex
        let end = text.endIndex

        func appendRun(_ s: String, font: NSFont? = nil, color: NSColor? = nil, bg: NSColor? = nil, underline: Bool = false) {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? baseFont,
                .foregroundColor: color ?? baseColor,
            ]
            if let bg = bg { attrs[.backgroundColor] = bg }
            if underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: s, attributes: attrs))
        }

        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let boldItalicFont = NSFontManager.shared.convert(boldFont, toHaveTrait: .italicFontMask)
        let codeFont = NSFont.monospacedSystemFont(ofSize: baseFont.pointSize - 1, weight: .regular)
        let codeBg = NSColor.gray.withAlphaComponent(0.18)
        let linkColor = NSColor(calibratedRed: 0.35, green: 0.65, blue: 1.0, alpha: 1)

        var plainRun = ""
        func flushPlain() {
            if !plainRun.isEmpty {
                appendRun(plainRun)
                plainRun = ""
            }
        }

        while i < end {
            let c = text[i]
            let rem = text[i..<end]

            // Link `[text](url)` — keep it first so brackets in normal prose still work.
            if c == "[", let close = rem.firstIndex(of: "]"),
               text.index(after: close) < end,
               text[text.index(after: close)] == "(",
               let parenClose = text[text.index(after: close)..<end].firstIndex(of: ")") {
                flushPlain()
                let label = String(text[text.index(after: i)..<close])
                let url = String(text[text.index(close, offsetBy: 2)..<parenClose])
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                ]
                if let u = URL(string: url) { attrs[.link] = u }
                out.append(NSAttributedString(string: label, attributes: attrs))
                i = text.index(after: parenClose)
                continue
            }

            // Bold+italic `***text***`
            if rem.hasPrefix("***"), let close = findMarker(in: text, after: text.index(i, offsetBy: 3), marker: "***") {
                flushPlain()
                appendRun(String(text[text.index(i, offsetBy: 3)..<close]), font: boldItalicFont)
                i = text.index(close, offsetBy: 3)
                continue
            }
            // Bold `**text**`
            if rem.hasPrefix("**"), let close = findMarker(in: text, after: text.index(i, offsetBy: 2), marker: "**") {
                flushPlain()
                appendRun(String(text[text.index(i, offsetBy: 2)..<close]), font: boldFont)
                i = text.index(close, offsetBy: 2)
                continue
            }
            // Italic `*text*`
            if c == "*",
               let close = findMarker(in: text, after: text.index(after: i), marker: "*"),
               text.index(after: i) < close {
                flushPlain()
                appendRun(String(text[text.index(after: i)..<close]), font: italicFont)
                i = text.index(after: close)
                continue
            }
            // Inline code `code`
            if c == "`",
               let close = findMarker(in: text, after: text.index(after: i), marker: "`") {
                flushPlain()
                appendRun(" " + String(text[text.index(after: i)..<close]) + " ",
                          font: codeFont, bg: codeBg)
                i = text.index(after: close)
                continue
            }

            plainRun.append(c)
            i = text.index(after: i)
        }
        flushPlain()
        return out
    }

    // MARK: - Helpers

    private static func findMarker(in s: String, after start: String.Index, marker: String) -> String.Index? {
        guard start < s.endIndex else { return nil }
        let slice = s[start...]
        return slice.range(of: marker)?.lowerBound
    }

    private static func numberListMatch(_ line: String) -> (num: Int, rest: String)? {
        guard let re = try? NSRegularExpression(pattern: #"^(\d+)\. (.*)$"#) else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let m = re.firstMatch(in: line, range: range),
              let numR = Range(m.range(at: 1), in: line),
              let restR = Range(m.range(at: 2), in: line),
              let n = Int(line[numR]) else { return nil }
        return (n, String(line[restR]))
    }

    // MARK: - Headers

    private static func renderHeader(_ text: String, level: Int, baseFont: NSFont, baseColor: NSColor) -> NSAttributedString {
        let size: CGFloat
        switch level {
        case 1: size = baseFont.pointSize + 6
        case 2: size = baseFont.pointSize + 4
        default: size = baseFont.pointSize + 2
        }
        let font = NSFont.boldSystemFont(ofSize: size)
        return renderInline(text, baseFont: font, baseColor: baseColor)
    }

    // MARK: - Code blocks

    private static let codeBlockBg = NSColor.black.withAlphaComponent(0.18)
    private static let diffAddColor = NSColor(calibratedRed: 0.36, green: 0.80, blue: 0.42, alpha: 1.0)
    private static let diffRemoveColor = NSColor(calibratedRed: 0.94, green: 0.42, blue: 0.42, alpha: 1.0)
    private static let diffHunkColor = NSColor(calibratedRed: 0.6, green: 0.6, blue: 0.9, alpha: 1.0)

    private static func renderCodeBlock(_ lines: [String], language: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let codeFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let isDiff = language == "diff" || lines.contains(where: { $0.hasPrefix("@@ ") || $0.hasPrefix("+++ ") || $0.hasPrefix("--- ") })

        for (idx, raw) in lines.enumerated() {
            var color: NSColor = NSColor.labelColor
            var lineBg: NSColor? = codeBlockBg
            if isDiff {
                if raw.hasPrefix("+") && !raw.hasPrefix("+++") {
                    color = diffAddColor
                    lineBg = diffAddColor.withAlphaComponent(0.10)
                } else if raw.hasPrefix("-") && !raw.hasPrefix("---") {
                    color = diffRemoveColor
                    lineBg = diffRemoveColor.withAlphaComponent(0.10)
                } else if raw.hasPrefix("@@") {
                    color = diffHunkColor
                }
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: codeFont,
                .foregroundColor: color,
            ]
            if let bg = lineBg { attrs[.backgroundColor] = bg }
            out.append(NSAttributedString(string: raw, attributes: attrs))
            if idx < lines.count - 1 {
                out.append(NSAttributedString(string: "\n"))
            }
        }
        return out
    }
}
