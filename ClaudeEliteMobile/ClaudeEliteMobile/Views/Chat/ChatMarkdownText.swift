import SwiftUI
import Foundation

struct ChatMarkdownText: View {
    let text: String
    var font: Font = .callout
    var color: Color = Theme.textPrimary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(parseBlocks(text).enumerated()), id: \.offset) { _, block in
                render(block)
            }
        }
    }

    // MARK: - Block model

    private enum Block {
        case code(String, String?)
        case header(String, Int)
        case quote(String)
        case bullet(String)
        case ordered(String, String) // number, content
        case paragraph(String)
    }

    // MARK: - Rendering

    @ViewBuilder
    private func render(_ block: Block) -> some View {
        switch block {
        case let .code(code, language):
            CodeBlock(code: code, language: language)

        case let .header(content, level):
            inlineText(content)
                .font(headerFont(level).bold())
                .foregroundStyle(color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case let .quote(content):
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(Theme.accent)
                    .frame(width: 3)
                inlineText(content)
                    .font(font)
                    .italic()
                    .foregroundStyle(color.opacity(0.8))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case let .bullet(content):
            HStack(alignment: .top, spacing: 0) {
                Text("•  ")
                    .font(font)
                    .foregroundStyle(color)
                inlineText(content)
                    .font(font)
                    .foregroundStyle(color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 8)

        case let .ordered(number, content):
            HStack(alignment: .top, spacing: 6) {
                Text("\(number).")
                    .font(font)
                    .foregroundStyle(color)
                inlineText(content)
                    .font(font)
                    .foregroundStyle(color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 8)

        case let .paragraph(content):
            inlineText(content)
                .font(font)
                .foregroundStyle(color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func headerFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3
        case 2: return .headline
        default: return .subheadline
        }
    }

    private func inlineText(_ string: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: string,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return Text(attributed)
        }
        return Text(string)
    }

    // MARK: - Parsing

    private func parseBlocks(_ input: String) -> [Block] {
        var blocks: [Block] = []
        let lines = input.components(separatedBy: "\n")

        var paragraphBuffer: [String] = []

        func flushParagraph() {
            if !paragraphBuffer.isEmpty {
                let joined = paragraphBuffer.joined(separator: "\n")
                if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(.paragraph(joined))
                }
                paragraphBuffer.removeAll()
            }
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let hint = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let language = hint.isEmpty ? nil : hint
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    let inner = lines[i]
                    if inner.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1 // consume closing fence
                        break
                    }
                    codeLines.append(inner)
                    i += 1
                }
                // If loop ended due to EOF (unterminated), codeLines already holds the rest.
                blocks.append(.code(codeLines.joined(separator: "\n"), language))
                continue
            }

            // Headers
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.header(String(trimmed.dropFirst(4)), 3))
                i += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.header(String(trimmed.dropFirst(3)), 2))
                i += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.header(String(trimmed.dropFirst(2)), 1))
                i += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix("> ") {
                flushParagraph()
                blocks.append(.quote(String(trimmed.dropFirst(2))))
                i += 1
                continue
            }
            if trimmed == ">" {
                flushParagraph()
                blocks.append(.quote(""))
                i += 1
                continue
            }

            // Unordered list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                blocks.append(.bullet(String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            // Ordered list
            if let (number, content) = matchOrdered(trimmed) {
                flushParagraph()
                blocks.append(.ordered(number, content))
                i += 1
                continue
            }

            // Blank line separates paragraphs
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // Default: accumulate into paragraph
            paragraphBuffer.append(line)
            i += 1
        }

        flushParagraph()
        return blocks
    }

    private func matchOrdered(_ line: String) -> (String, String)? {
        var digits = ""
        var index = line.startIndex
        while index < line.endIndex, line[index].isNumber {
            digits.append(line[index])
            index = line.index(after: index)
        }
        guard !digits.isEmpty else { return nil }
        guard index < line.endIndex, line[index] == "." else { return nil }
        index = line.index(after: index)
        guard index < line.endIndex, line[index] == " " else { return nil }
        index = line.index(after: index)
        return (digits, String(line[index...]))
    }
}
