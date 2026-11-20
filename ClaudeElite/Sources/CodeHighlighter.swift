import SwiftUI
import AppKit

// MARK: - Attributed code rendering
//
// The chat view's diff renderer chains `Text` segments, which can carry a
// foreground colour but not a per-run background — and a word-level diff needs
// exactly that: syntax colour on the whole line, plus a highlight band on just
// the tokens that moved. AttributedString does both in one pass, so the
// revision inspector renders through here.
//
// Deliberately not an AST: one line at a time, no cross-line string or comment
// state. That's the same trade the chat renderer makes, and for a diff view
// it's the right one.

enum CodeHighlighter {

    enum TokenKind {
        case plain, keyword, string, comment, number, type
    }

    private static let keywords: [String: Set<String>] = [
        "swift": [
            "import","func","let","var","if","else","guard","return","for","while","in","do","try","catch","throws",
            "throw","switch","case","default","break","continue","struct","class","enum","protocol","extension",
            "init","self","true","false","nil","as","is","where","public","private","internal","fileprivate","static",
            "final","async","await","mutating","inout","some","any","actor","defer","lazy","subscript","typealias",
            "associatedtype","repeat","fallthrough","indirect","convenience","required","override","open","nonisolated"
        ],
        "js": ["import","from","export","default","const","let","var","function","return","if","else","for","while","do",
               "switch","case","break","continue","class","extends","new","this","true","false","null","undefined",
               "async","await","try","catch","finally","throw","typeof","instanceof","of","in","delete","void","yield"],
        "ts": ["import","from","export","default","const","let","var","function","return","if","else","for","while","do",
               "switch","case","break","continue","class","extends","new","this","true","false","null","undefined",
               "async","await","try","catch","finally","throw","typeof","instanceof","interface","type","enum",
               "readonly","public","private","protected","implements","declare","namespace","as","satisfies"],
        "py": ["def","class","import","from","as","return","if","elif","else","for","while","break","continue","try",
               "except","finally","raise","with","pass","None","True","False","and","or","not","in","is","lambda",
               "yield","global","nonlocal","async","await","assert","del","match","case"],
        "go": ["package","import","func","return","if","else","for","range","switch","case","default","break","continue",
               "struct","interface","type","var","const","map","chan","go","defer","nil","true","false","select","fallthrough"],
        "rs": ["fn","let","mut","if","else","for","while","loop","match","return","struct","enum","trait","impl","use",
               "pub","crate","mod","self","Self","true","false","async","await","move","ref","as","where","dyn","unsafe","const","static"],
        "sh": ["if","then","else","elif","fi","for","while","do","done","case","esac","function","return","local",
               "export","source","echo","set","cd","exit","trap"],
        "rb": ["def","class","module","end","if","elsif","else","unless","while","until","for","do","return","break",
               "next","begin","rescue","ensure","raise","yield","require","self","nil","true","false","and","or","not"],
    ]

    static func langKey(for ext: String) -> String {
        switch ext.lowercased() {
        case "swift": return "swift"
        case "js", "jsx", "mjs", "cjs": return "js"
        case "ts", "tsx": return "ts"
        case "py": return "py"
        case "go": return "go"
        case "rs": return "rs"
        case "rb": return "rb"
        case "sh", "zsh", "bash": return "sh"
        default: return ""
        }
    }

    static let keywordColor = Color(red: 0.85, green: 0.55, blue: 1.00)
    static let stringColor  = Color(red: 0.98, green: 0.76, blue: 0.32)
    static let commentColor = Color(red: 0.55, green: 0.55, blue: 0.55)
    static let numberColor  = Color(red: 0.36, green: 0.82, blue: 0.98)
    static let typeColor    = Color(red: 0.42, green: 0.85, blue: 0.78)

    /// One line, syntax coloured, with `changed` segments given a highlight
    /// band. `segments` comes from the word-level diff; nil means uniform.
    static func attributed(_ line: String, ext: String, baseColor: Color,
                           segments: [DiffSegment]?, highlight: Color?) -> AttributedString {
        let text = line.isEmpty ? " " : line
        let kinds = classify(text, lang: langKey(for: ext))
        let chars = Array(text)

        // Character offsets where a word-diff run begins, so styling can split
        // on both token and segment boundaries.
        var changedAt = [Bool](repeating: false, count: chars.count)
        if let segments, let highlight {
            _ = highlight
            var pos = 0
            for seg in segments {
                let len = seg.text.count
                if seg.changed {
                    for i in pos..<min(pos + len, chars.count) { changedAt[i] = true }
                }
                pos += len
                if pos >= chars.count { break }
            }
        }

        var out = AttributedString()
        var i = 0
        while i < chars.count {
            let kind = kinds[i]
            let changed = changedAt[i]
            var j = i + 1
            while j < chars.count && kinds[j] == kind && changedAt[j] == changed { j += 1 }

            var run = AttributedString(String(chars[i..<j]))
            run.foregroundColor = color(kind, base: baseColor)
            if kind == .comment { run.font = .system(size: 11, design: .monospaced).italic() }
            else if kind == .keyword { run.font = .system(size: 11, weight: .bold, design: .monospaced) }
            else { run.font = .system(size: 11, design: .monospaced) }
            if changed, let highlight { run.backgroundColor = highlight }
            out.append(run)
            i = j
        }
        return out
    }

    /// AppKit twin of `attributed`, for the NSTextView-backed diff. SwiftUI's
    /// `Text` can carry colour but selection can't cross view boundaries, so
    /// the inspector renders the whole diff as one NSAttributedString instead.
    static func nsAttributed(_ line: String, ext: String, baseColor: NSColor,
                             segments: [DiffSegment]?, highlight: NSColor?,
                             font: NSFont) -> NSAttributedString {
        let text = line.isEmpty ? " " : line
        let kinds = classify(text, lang: langKey(for: ext))
        let chars = Array(text)

        var changedAt = [Bool](repeating: false, count: chars.count)
        if let segments, highlight != nil {
            var pos = 0
            for seg in segments {
                let len = seg.text.count
                if seg.changed {
                    for i in pos..<min(pos + len, chars.count) { changedAt[i] = true }
                }
                pos += len
                if pos >= chars.count { break }
            }
        }

        let out = NSMutableAttributedString()
        var i = 0
        while i < chars.count {
            let kind = kinds[i]
            let changed = changedAt[i]
            var j = i + 1
            while j < chars.count && kinds[j] == kind && changedAt[j] == changed { j += 1 }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: nsColor(kind, base: baseColor),
            ]
            if changed, let highlight { attrs[.backgroundColor] = highlight }
            out.append(NSAttributedString(string: String(chars[i..<j]), attributes: attrs))
            i = j
        }
        return out
    }

    private static func nsColor(_ kind: TokenKind, base: NSColor) -> NSColor {
        switch kind {
        case .keyword: return NSColor(red: 0.85, green: 0.55, blue: 1.00, alpha: 1)
        case .string:  return NSColor(red: 0.98, green: 0.76, blue: 0.32, alpha: 1)
        case .comment: return NSColor(white: 0.55, alpha: 1)
        case .number:  return NSColor(red: 0.36, green: 0.82, blue: 0.98, alpha: 1)
        case .type:    return NSColor(red: 0.42, green: 0.85, blue: 0.78, alpha: 1)
        case .plain:   return base
        }
    }

    private static func color(_ kind: TokenKind, base: Color) -> Color {
        switch kind {
        case .keyword: return keywordColor
        case .string:  return stringColor
        case .comment: return commentColor
        case .number:  return numberColor
        case .type:    return typeColor
        case .plain:   return base
        }
    }

    // MARK: Classification

    /// Per-character token kind. Character-indexed rather than range-based so
    /// merging with the word-diff mask below is a simple parallel walk.
    private static func classify(_ line: String, lang: String) -> [TokenKind] {
        let chars = Array(line)
        var kinds = [TokenKind](repeating: .plain, count: chars.count)
        guard !lang.isEmpty else { return kinds }
        let kws = keywords[lang] ?? []
        let hashComments = (lang == "py" || lang == "rb" || lang == "sh")

        var i = 0
        while i < chars.count {
            let c = chars[i]

            // Line comment — everything after it, no further tokenizing.
            if hashComments && c == "#" {
                for k in i..<chars.count { kinds[k] = .comment }
                break
            }
            if !hashComments && c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                for k in i..<chars.count { kinds[k] = .comment }
                break
            }

            // Single-line string.
            if c == "\"" || c == "'" || c == "`" {
                let quote = c
                var j = i + 1
                while j < chars.count {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == quote { j += 1; break }
                    j += 1
                }
                for k in i..<min(j, chars.count) { kinds[k] = .string }
                i = max(j, i + 1)
                continue
            }

            // Number.
            if c.isNumber && (i == 0 || !(chars[i - 1].isLetter || chars[i - 1] == "_")) {
                var j = i
                while j < chars.count && (chars[j].isNumber || chars[j] == "." || chars[j] == "_") { j += 1 }
                for k in i..<j { kinds[k] = .number }
                i = j
                continue
            }

            // Identifier — keyword, type (capitalized), or plain.
            if c.isLetter || c == "_" || c == "@" {
                var j = i
                if chars[j] == "@" { j += 1 }
                while j < chars.count && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") { j += 1 }
                let word = String(chars[i..<j])
                let bare = word.hasPrefix("@") ? String(word.dropFirst()) : word
                let kind: TokenKind
                if word.hasPrefix("@") { kind = .keyword }
                else if kws.contains(word) { kind = .keyword }
                else if let f = bare.first, f.isUppercase { kind = .type }
                else { kind = .plain }
                for k in i..<j { kinds[k] = kind }
                i = max(j, i + 1)
                continue
            }

            i += 1
        }
        return kinds
    }
}
