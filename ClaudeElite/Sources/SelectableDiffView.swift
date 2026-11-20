import SwiftUI
import AppKit

// MARK: - Selectable diff
//
// The first cut rendered each diff line as its own SwiftUI `Text` with
// `.textSelection(.enabled)`. That makes a line individually selectable and
// nothing more: SwiftUI selection cannot cross view boundaries, so dragging
// across several lines selects nothing and ⌘C copies nothing. Which is exactly
// the thing you want from a diff.
//
// One NSTextView holding the whole diff as a single attributed string fixes it
// properly — native drag-select across lines, ⌘A, ⌘C, and ⌘F all come free.

struct SelectableDiffView: NSViewRepresentable {
    let hunks: [DiffHunk]
    let ext: String
    /// Hunk headers are noise when the whole file is on screen.
    var showHunkHeaders: Bool = true
    var fontSize: CGFloat = 11

    private static let addedColor = NSColor(red: 0.36, green: 0.80, blue: 0.42, alpha: 1)
    private static let removedColor = NSColor(red: 0.94, green: 0.42, blue: 0.42, alpha: 1)
    private static let contextColor = NSColor(red: 0.93, green: 0.89, blue: 0.83, alpha: 0.68)
    private static let gutterColor = NSColor(white: 0.54, alpha: 0.75)
    private static let headerColor = NSColor(red: 0.34, green: 0.71, blue: 0.76, alpha: 1)

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = false
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(Theme.surfaceBg)

        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = true
        text.backgroundColor = NSColor(Theme.surfaceBg)
        text.textContainerInset = NSSize(width: 10, height: 8)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        // No wrapping: a diff line that wraps stops lining up with its gutter.
        text.isHorizontallyResizable = true
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                   height: CGFloat.greatestFiniteMagnitude)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                              height: CGFloat.greatestFiniteMagnitude)
        text.selectedTextAttributes = [
            .backgroundColor: NSColor(Theme.claudeOrange).withAlphaComponent(0.35)
        ]
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        let built = attributedDiff()
        // Rebuilding blows away the selection, so skip identical content —
        // `updateNSView` fires on unrelated state changes (hover, toasts).
        if text.attributedString().isEqual(to: built) { return }
        text.textStorage?.setAttributedString(built)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.scroll(NSPoint(x: 0, y: 0))
    }

    /// Plain text of the current diff, for the Copy button.
    func plainText() -> String { attributedDiff().string }

    private func attributedDiff() -> NSAttributedString {
        let mono = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let out = NSMutableAttributedString()

        for hunk in hunks {
            if showHunkHeaders {
                out.append(NSAttributedString(string: hunk.header + "\n", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: fontSize - 1, weight: .semibold),
                    .foregroundColor: Self.headerColor,
                ]))
            }
            for line in hunk.lines {
                let base: NSColor
                let sign: String
                switch line.op {
                case .insert: base = Self.addedColor;   sign = "+"
                case .delete: base = Self.removedColor; sign = "\u{2212}"
                case .equal:  base = Self.contextColor; sign = " "
                }
                let highlight: NSColor? = line.segments == nil ? nil
                    : (line.op == .insert ? Self.addedColor.withAlphaComponent(0.28)
                       : line.op == .delete ? Self.removedColor.withAlphaComponent(0.28) : nil)

                // Gutter is part of the same string so a selection that spans
                // lines still reads as a diff when pasted.
                let old = line.oldLine.map(String.init) ?? ""
                let new = line.newLine.map(String.init) ?? ""
                let gutter = String(repeating: " ", count: max(0, 5 - old.count)) + old
                    + String(repeating: " ", count: max(0, 6 - new.count)) + new + "  "
                out.append(NSAttributedString(string: gutter, attributes: [
                    .font: mono, .foregroundColor: Self.gutterColor,
                ]))
                out.append(NSAttributedString(string: sign + " ", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: base,
                ]))
                out.append(CodeHighlighter.nsAttributed(
                    line.text, ext: ext, baseColor: base,
                    segments: line.segments, highlight: highlight, font: mono))
                out.append(NSAttributedString(string: "\n"))
            }
        }
        return out
    }
}
