import Foundation

// MARK: - Line diff
//
// The chat view's DiffView renders "all old lines, then all new lines" — fine
// for a 3-line Edit payload, useless for a 400-line file snapshot. The file
// activity inspector diffs whole-file revisions, so it needs a real alignment:
// unchanged lines shown once, changes grouped into hunks with context.
//
// Histogram/Myers would be nicer on pathological inputs; plain LCS is O(n·m)
// which is fine after we strip the common prefix/suffix (the dominant case for
// an agent edit: two nearly identical files differing in one region).

enum DiffOp: String {
    case equal, insert, delete
}

/// A run within a changed line, flagged as the part that actually differs
/// from its counterpart. Nil segments mean "no counterpart was paired" —
/// the whole line is the change.
struct DiffSegment: Hashable {
    let text: String
    let changed: Bool
}

struct DiffLineItem: Identifiable {
    let id = UUID()
    let op: DiffOp
    let text: String
    /// 1-based line number in the old file (nil for inserts).
    let oldLine: Int?
    /// 1-based line number in the new file (nil for deletes).
    let newLine: Int?
    /// Intra-line word diff against the paired line, when one was found.
    var segments: [DiffSegment]?
}

/// A contiguous run of changed lines plus surrounding context.
struct DiffHunk: Identifiable {
    let id = UUID()
    let oldStart: Int
    let newStart: Int
    let lines: [DiffLineItem]

    var added: Int { lines.filter { $0.op == .insert }.count }
    var removed: Int { lines.filter { $0.op == .delete }.count }

    var header: String {
        let oldCount = lines.filter { $0.op != .insert }.count
        let newCount = lines.filter { $0.op != .delete }.count
        return "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"
    }
}

struct DiffResult {
    let lines: [DiffLineItem]
    let hunks: [DiffHunk]
    let added: Int
    let removed: Int
    /// True when the inputs are byte-identical.
    var isEmpty: Bool { added == 0 && removed == 0 }
    /// Lines elided because they fell outside every hunk's context window.
    let elidedLines: Int
}

enum DiffEngine {
    /// Cap on either side before we stop trying to align and just report a
    /// wholesale replacement. 20k lines squared is 400M cells — far past the
    /// point where a human reads the diff anyway.
    private static let alignmentLimit = 6000

    static func diff(old: String, new: String, context: Int = 3) -> DiffResult {
        let oldLines = splitLines(old)
        let newLines = splitLines(new)
        var items = align(oldLines, newLines)
        refineWordLevel(&items)
        let hunks = hunkify(items, context: context)
        let added = items.filter { $0.op == .insert }.count
        let removed = items.filter { $0.op == .delete }.count
        let shown = hunks.reduce(0) { $0 + $1.lines.count }
        return DiffResult(lines: items, hunks: hunks, added: added, removed: removed,
                          elidedLines: max(0, items.count - shown))
    }

    /// Line counts only — used for badges where rendering the hunks would be
    /// wasted work.
    static func stat(old: String, new: String) -> (added: Int, removed: Int) {
        let items = align(splitLines(old), splitLines(new))
        return (items.filter { $0.op == .insert }.count,
                items.filter { $0.op == .delete }.count)
    }

    private static func splitLines(_ s: String) -> [String] {
        if s.isEmpty { return [] }
        var lines = s.components(separatedBy: "\n")
        // A trailing newline produces a phantom empty last element.
        if lines.count > 1 && lines.last == "" { lines.removeLast() }
        return lines
    }

    // MARK: Alignment

    private static func align(_ a: [String], _ b: [String]) -> [DiffLineItem] {
        var out: [DiffLineItem] = []

        // Common prefix.
        var lo = 0
        while lo < a.count && lo < b.count && a[lo] == b[lo] {
            out.append(DiffLineItem(op: .equal, text: a[lo], oldLine: lo + 1, newLine: lo + 1))
            lo += 1
        }
        // Common suffix.
        var hiA = a.count, hiB = b.count
        while hiA > lo && hiB > lo && a[hiA - 1] == b[hiB - 1] {
            hiA -= 1; hiB -= 1
        }

        let midA = Array(a[lo..<hiA])
        let midB = Array(b[lo..<hiB])

        if midA.count > alignmentLimit || midB.count > alignmentLimit {
            for (i, l) in midA.enumerated() {
                out.append(DiffLineItem(op: .delete, text: l, oldLine: lo + i + 1, newLine: nil))
            }
            for (i, l) in midB.enumerated() {
                out.append(DiffLineItem(op: .insert, text: l, oldLine: nil, newLine: lo + i + 1))
            }
        } else {
            out.append(contentsOf: lcsAlign(midA, midB, oldOffset: lo, newOffset: lo))
        }

        // Suffix.
        var oi = hiA, ni = hiB
        while oi < a.count {
            out.append(DiffLineItem(op: .equal, text: a[oi], oldLine: oi + 1, newLine: ni + 1))
            oi += 1; ni += 1
        }
        return out
    }

    private static func lcsAlign(_ a: [String], _ b: [String],
                                 oldOffset: Int, newOffset: Int) -> [DiffLineItem] {
        let n = a.count, m = b.count
        if n == 0 && m == 0 { return [] }
        if n == 0 {
            return b.enumerated().map {
                DiffLineItem(op: .insert, text: $1, oldLine: nil, newLine: newOffset + $0 + 1)
            }
        }
        if m == 0 {
            return a.enumerated().map {
                DiffLineItem(op: .delete, text: $1, oldLine: oldOffset + $0 + 1, newLine: nil)
            }
        }

        // Hash once — string compares in the inner loop are the hot cost.
        let ha = a.map { $0.hashValue }, hb = b.map { $0.hashValue }

        var table = [Int](repeating: 0, count: (n + 1) * (m + 1))
        let stride = m + 1
        for i in stride_(n) {
            for j in stride_(m) {
                let ri = n - 1 - i, rj = m - 1 - j
                if ha[ri] == hb[rj] && a[ri] == b[rj] {
                    table[ri * stride + rj] = table[(ri + 1) * stride + (rj + 1)] + 1
                } else {
                    table[ri * stride + rj] = max(table[(ri + 1) * stride + rj],
                                                  table[ri * stride + (rj + 1)])
                }
            }
        }

        var out: [DiffLineItem] = []
        var i = 0, j = 0
        while i < n && j < m {
            if ha[i] == hb[j] && a[i] == b[j] {
                out.append(DiffLineItem(op: .equal, text: a[i],
                                        oldLine: oldOffset + i + 1, newLine: newOffset + j + 1))
                i += 1; j += 1
            } else if table[(i + 1) * stride + j] >= table[i * stride + (j + 1)] {
                out.append(DiffLineItem(op: .delete, text: a[i],
                                        oldLine: oldOffset + i + 1, newLine: nil))
                i += 1
            } else {
                out.append(DiffLineItem(op: .insert, text: b[j],
                                        oldLine: nil, newLine: newOffset + j + 1))
                j += 1
            }
        }
        while i < n {
            out.append(DiffLineItem(op: .delete, text: a[i], oldLine: oldOffset + i + 1, newLine: nil))
            i += 1
        }
        while j < m {
            out.append(DiffLineItem(op: .insert, text: b[j], oldLine: nil, newLine: newOffset + j + 1))
            j += 1
        }
        return out
    }

    private static func stride_(_ count: Int) -> StrideTo<Int> { Swift.stride(from: 0, to: count, by: 1) }

    // MARK: Word level
    //
    // A one-character rename shows up as a whole line deleted and a whole line
    // added, which buries the actual change. Pairing the delete/insert runs and
    // diffing them by token surfaces just the part that moved.

    /// Below this ratio of shared *significant* tokens, two lines are treated
    /// as unrelated and left whole — highlighting every token as "changed" is
    /// noise, not signal. Whitespace is excluded from the score: two lines that
    /// share nothing but indentation are not similar.
    private static let pairingThreshold = 0.3

    /// Beyond this many lines on either side of a change block, scoring every
    /// combination costs more than the result is worth, so pairing falls back
    /// to positional (still score-gated).
    private static let maxPairingCandidates = 12

    private static func refineWordLevel(_ items: inout [DiffLineItem]) {
        var i = 0
        while i < items.count {
            guard items[i].op == .delete else { i += 1; continue }
            var d = i
            while d < items.count && items[d].op == .delete { d += 1 }
            var n = d
            while n < items.count && items[n].op == .insert { n += 1 }
            if d < n { pairRun(&items, deletes: Array(i..<d), inserts: Array(d..<n)) }
            i = max(n, i + 1)
        }
    }

    /// Matches each removed line to the added line it most resembles, best
    /// score first, one-to-one. Positional pairing gets this wrong whenever a
    /// turn adds a line above the one it edits.
    private static func pairRun(_ items: inout [DiffLineItem], deletes: [Int], inserts: [Int]) {
        guard deletes.count <= maxPairingCandidates, inserts.count <= maxPairingCandidates else {
            for k in 0..<min(deletes.count, inserts.count) {
                applyPair(&items, deletes[k], inserts[k])
            }
            return
        }

        var candidates: [(score: Double, del: Int, ins: Int)] = []
        var tokens: [Int: [String]] = [:]
        for idx in deletes + inserts { tokens[idx] = tokenizeWords(items[idx].text) }
        for di in deletes {
            for ii in inserts {
                guard let (score, _) = pairing(tokens[di] ?? [], tokens[ii] ?? []) else { continue }
                candidates.append((score, di, ii))
            }
        }
        candidates.sort { $0.score > $1.score }

        var usedDeletes: Set<Int> = [], usedInserts: Set<Int> = []
        for c in candidates {
            guard !usedDeletes.contains(c.del), !usedInserts.contains(c.ins) else { continue }
            usedDeletes.insert(c.del)
            usedInserts.insert(c.ins)
            applyPair(&items, c.del, c.ins)
        }
    }

    private static func applyPair(_ items: inout [DiffLineItem], _ oldIndex: Int, _ newIndex: Int) {
        let a = tokenizeWords(items[oldIndex].text)
        let b = tokenizeWords(items[newIndex].text)
        guard let (_, ops) = pairing(a, b) else { return }

        items[oldIndex].segments = collapse(ops.compactMap { tok, _, op in
            op == .insert ? nil : DiffSegment(text: tok, changed: op == .delete)
        })
        items[newIndex].segments = collapse(ops.compactMap { tok, _, op in
            op == .delete ? nil : DiffSegment(text: tok, changed: op == .insert)
        })
    }

    /// Token overlap of two lines, counting only non-whitespace tokens.
    /// Returns nil when the pair falls below the threshold.
    private static func pairing(_ a: [String], _ b: [String]) -> (Double, [(String, Int, DiffOp)])? {
        guard !a.isEmpty, !b.isEmpty else { return nil }
        let significantA = a.filter(isSignificant).count
        let significantB = b.filter(isSignificant).count
        guard significantA > 0, significantB > 0 else { return nil }

        let ops = tokenAlign(a, b)
        let kept = ops.filter { $0.2 == .equal && isSignificant($0.0) }.count
        guard kept > 0 else { return nil }

        let ratio = Double(kept * 2) / Double(significantA + significantB)
        guard ratio >= pairingThreshold else { return nil }
        return (ratio, ops)
    }

    private static func isSignificant(_ token: String) -> Bool {
        !token.allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// Merges neighbouring segments with the same flag so the renderer emits
    /// one styled run per change instead of one per token.
    private static func collapse(_ segments: [DiffSegment]) -> [DiffSegment] {
        var out: [DiffSegment] = []
        for seg in segments {
            if let last = out.last, last.changed == seg.changed {
                out[out.count - 1] = DiffSegment(text: last.text + seg.text, changed: seg.changed)
            } else {
                out.append(seg)
            }
        }
        return out
    }

    /// Identifier runs, whitespace runs, and single punctuation characters.
    private static func tokenizeWords(_ line: String) -> [String] {
        var out: [String] = []
        var buf = ""
        var bufKind = 0   // 0 none, 1 word, 2 space
        func flush() { if !buf.isEmpty { out.append(buf); buf = "" } }
        for ch in line {
            let kind: Int = ch.isLetter || ch.isNumber || ch == "_" ? 1 : (ch == " " || ch == "\t" ? 2 : 0)
            if kind == 0 { flush(); bufKind = 0; out.append(String(ch)); continue }
            if kind != bufKind { flush(); bufKind = kind }
            buf.append(ch)
        }
        flush()
        return out
    }

    private static func tokenAlign(_ a: [String], _ b: [String]) -> [(String, Int, DiffOp)] {
        let n = a.count, m = b.count
        // Token counts are line-sized; no need for the prefix/suffix trimming
        // the line-level path does.
        var table = [Int](repeating: 0, count: (n + 1) * (m + 1))
        let stride = m + 1
        for i in Swift.stride(from: n - 1, through: 0, by: -1) {
            for j in Swift.stride(from: m - 1, through: 0, by: -1) {
                table[i * stride + j] = a[i] == b[j]
                    ? table[(i + 1) * stride + (j + 1)] + 1
                    : max(table[(i + 1) * stride + j], table[i * stride + (j + 1)])
            }
        }
        var out: [(String, Int, DiffOp)] = []
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] { out.append((a[i], i, .equal)); i += 1; j += 1 }
            else if table[(i + 1) * stride + j] >= table[i * stride + (j + 1)] {
                out.append((a[i], i, .delete)); i += 1
            } else {
                out.append((b[j], j, .insert)); j += 1
            }
        }
        while i < n { out.append((a[i], i, .delete)); i += 1 }
        while j < m { out.append((b[j], j, .insert)); j += 1 }
        return out
    }

    // MARK: Hunks

    private static func hunkify(_ items: [DiffLineItem], context: Int) -> [DiffHunk] {
        let changed = items.indices.filter { items[$0].op != .equal }
        guard !changed.isEmpty else { return [] }

        var ranges: [(Int, Int)] = []
        var start = max(0, changed[0] - context)
        var end = min(items.count - 1, changed[0] + context)
        for idx in changed.dropFirst() {
            let lo = max(0, idx - context)
            if lo <= end + 1 {
                end = min(items.count - 1, idx + context)
            } else {
                ranges.append((start, end))
                start = lo
                end = min(items.count - 1, idx + context)
            }
        }
        ranges.append((start, end))

        return ranges.map { (lo, hi) in
            let slice = Array(items[lo...hi])
            let oldStart = slice.first(where: { $0.oldLine != nil })?.oldLine ?? 0
            let newStart = slice.first(where: { $0.newLine != nil })?.newLine ?? 0
            return DiffHunk(oldStart: oldStart, newStart: newStart, lines: slice)
        }
    }
}
