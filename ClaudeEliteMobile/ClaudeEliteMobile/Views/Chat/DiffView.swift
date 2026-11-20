import SwiftUI
import Foundation
import UIKit

// MARK: - DiffView

struct DiffView: View {
    let oldText: String
    let newText: String
    var language: String? = nil

    private func lines(_ text: String) -> [String] {
        var t = text
        if t.hasSuffix("\n") {
            t.removeLast()
        }
        if t.isEmpty {
            return []
        }
        return t.components(separatedBy: "\n")
    }

    private var oldLines: [String] { lines(oldText) }
    private var newLines: [String] { lines(newText) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !oldText.isEmpty {
                ForEach(Array(oldLines.enumerated()), id: \.offset) { _, line in
                    DiffRow(
                        sign: "-",
                        line: line,
                        language: language,
                        signColor: Theme.diffDelText,
                        rowBg: Theme.diffDelBg
                    )
                }
            }
            ForEach(Array(newLines.enumerated()), id: \.offset) { _, line in
                DiffRow(
                    sign: "+",
                    line: line,
                    language: language,
                    signColor: Theme.diffAddText,
                    rowBg: Theme.diffAddBg
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct DiffRow: View {
    let sign: String
    let line: String
    let language: String?
    let signColor: Color
    let rowBg: Color

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(sign)
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(signColor)
                .frame(width: 14, alignment: .leading)
            SyntaxHighlighter.highlight(line, language: language)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBg)
    }
}

// MARK: - CodeBlock

struct CodeBlock: View {
    let code: String
    var language: String? = nil

    @State private var copied = false

    private var codeLines: [String] {
        var t = code
        if t.hasSuffix("\n") {
            t.removeLast()
        }
        return t.components(separatedBy: "\n")
    }

    private var hasLanguage: Bool {
        if let language, !language.isEmpty { return true }
        return false
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(codeLines.enumerated()), id: \.offset) { _, line in
                    SyntaxHighlighter.highlight(line, language: language)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.codeBg)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 8) {
                if hasLanguage {
                    Text(language ?? "")
                        .font(.caption2)
                        .foregroundColor(Theme.textMuted)
                }
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundColor(copied ? Theme.ok : Theme.textMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(8)
        }
    }
}

// MARK: - SyntaxHighlighter

enum SyntaxHighlighter {

    private static let keywords: Set<String> = [
        "func", "var", "let", "if", "else", "for", "while", "return",
        "import", "struct", "class", "enum", "def", "function", "const",
        "async", "await", "public", "private", "true", "false", "null",
        "nil", "None", "True", "False", "from"
    ]

    private static let baseFont: Font = .system(.footnote, design: .monospaced)

    static func highlight(_ line: String, language: String?) -> Text {
        if line.isEmpty {
            return Text(" ").font(baseFont).foregroundColor(Theme.textPrimary)
        }

        var result = Text("")
        let chars = Array(line)
        let n = chars.count
        var i = 0

        func run(_ s: String, _ color: Color, italic: Bool = false, bold: Bool = false) -> Text {
            var t = Text(s).font(baseFont).foregroundColor(color)
            if italic { t = t.italic() }
            if bold { t = t.bold() }
            return t
        }

        while i < n {
            let c = chars[i]

            // Line comment: // or #
            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                let rest = String(chars[i..<n])
                result = result + run(rest, Theme.synComment, italic: true)
                break
            }
            if c == "#" {
                let rest = String(chars[i..<n])
                result = result + run(rest, Theme.synComment, italic: true)
                break
            }

            // String literals: " or '
            if c == "\"" || c == "'" {
                let quote = c
                var j = i + 1
                var str = String(c)
                while j < n {
                    let cj = chars[j]
                    str.append(cj)
                    if cj == "\\" && j + 1 < n {
                        str.append(chars[j + 1])
                        j += 2
                        continue
                    }
                    if cj == quote {
                        j += 1
                        break
                    }
                    j += 1
                }
                result = result + run(str, Theme.synString)
                i = j
                continue
            }

            // Numeric literal
            if c.isNumber {
                var j = i
                var num = ""
                while j < n && (chars[j].isNumber || chars[j] == "." || chars[j] == "_"
                                || chars[j] == "x" || chars[j] == "X"
                                || (chars[j].isLetter && chars[j].isHexDigit)) {
                    num.append(chars[j])
                    j += 1
                }
                result = result + run(num, Theme.synNumber)
                i = j
                continue
            }

            // Identifier / keyword
            if c.isLetter || c == "_" {
                var j = i
                var word = ""
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
                    word.append(chars[j])
                    j += 1
                }
                if keywords.contains(word) {
                    result = result + run(word, Theme.synKeyword, bold: true)
                } else {
                    result = result + run(word, Theme.textPrimary)
                }
                i = j
                continue
            }

            // Any other single character
            result = result + run(String(c), Theme.textPrimary)
            i += 1
        }

        return result
    }
}
