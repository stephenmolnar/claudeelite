import SwiftUI
import AppKit

// MARK: - Claude brand palette
// Pulled from Anthropic's actual site + Claude.ai product UI.
// Base warm cream/tan, with the signature "Claude orange" accent (#D97757 / "crail")
// and a darker burnt-sienna for tool-call surfaces. Terminal windows use near-black
// so they read as real terminals; the app chrome uses the cream-and-orange brand.
enum Theme {
    // Brand
    static let claudeOrange   = Color(hex: "D97757")   // primary accent / bubbles / LEDs
    static let claudeOrangeDeep = Color(hex: "B8653F")
    static let claudeCream    = Color(hex: "F5F0E8")   // Anthropic.com body cream
    static let claudeCreamDeep = Color(hex: "EDE4D3")
    static let claudePaper    = Color(hex: "FAF7F2")
    static let claudeInk      = Color(hex: "1F1E1D")   // near-black text

    // Chat surfaces
    static let bg         = Color(hex: "1A1918")       // main app bg
    static let panelBg    = Color(hex: "222120")       // sidebars
    static let cardBg     = Color(hex: "2B2A28")       // cards
    static let surfaceBg  = Color(hex: "141312")       // deepest
    static let terminalBg = Color(hex: "0D0C0B")       // terminal window body
    static let text       = Color(hex: "EDE4D3")       // cream text on dark
    static let dimText    = Color(hex: "8A8278")
    static let divider    = Color(hex: "3A3835")
    static let border     = Color(hex: "2F2D2B")

    // Semantic
    static let accent     = claudeOrange                // primary tint
    static let userBubble = Color(hex: "2B6CB0")        // iMessage blue
    static let userBubbleGradTop = Color(hex: "3E8AE7")
    static let userBubbleGradBot = Color(hex: "1E5A9E")
    static let assistantSurface = Color(hex: "1A1918")
    static let toolCardBg = Color(hex: "24211E")
    static let toolCardBorder = Color(hex: "3A2E26")
    static let thinkingBg = Color(hex: "1E1C26")
    static let success    = Color(hex: "5FB56B")
    static let warning    = Color(hex: "E0A84B")
    static let error      = Color(hex: "E26B6B")
    static let info       = Color(hex: "6BA3E0")

    // ANSI colors (for rendered terminal output)
    static let ansiRed    = Color(hex: "E06C75")
    static let ansiGreen  = Color(hex: "98C379")
    static let ansiYellow = Color(hex: "E5C07B")
    static let ansiBlue   = Color(hex: "61AFEF")
    static let ansiMag    = Color(hex: "C678DD")
    static let ansiCyan   = Color(hex: "56B6C2")
    static let ansiGray   = Color(hex: "5C6370")
    static let ansiWhite  = Color(hex: "ABB2BF")
}

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r, g, b, a: Double
        switch hex.count {
        case 8:
            a = Double((int >> 24) & 0xFF) / 255
            r = Double((int >> 16) & 0xFF) / 255
            g = Double((int >> 8) & 0xFF) / 255
            b = Double(int & 0xFF) / 255
        case 6:
            a = 1
            r = Double((int >> 16) & 0xFF) / 255
            g = Double((int >> 8) & 0xFF) / 255
            b = Double(int & 0xFF) / 255
        default:
            a = 1; r = 0; g = 0; b = 0
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    var hexString: String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? .white
        let r = Int((ns.redComponent * 255).rounded())
        let g = Int((ns.greenComponent * 255).rounded())
        let b = Int((ns.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// MARK: - Typography
enum Font2 {
    static let mono11 = Font.system(size: 11, design: .monospaced)
    static let mono12 = Font.system(size: 12, design: .monospaced)
    static let mono13 = Font.system(size: 13, design: .monospaced)
    static let mono14 = Font.system(size: 14, design: .monospaced)
    static let body   = Font.system(size: 13)
    static let small  = Font.system(size: 11)
    static let label  = Font.system(size: 10, weight: .semibold)
}

// MARK: - Native focusable text field
class FocusableTextField: NSTextField {
    override func mouseDown(with event: NSEvent) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        super.mouseDown(with: event)
        window?.makeFirstResponder(self)
    }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
}

struct NativeTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var onSubmit: (() -> Void)? = nil
    var monospaced: Bool = false
    var fontSize: CGFloat = 12
    var autoFocus: Bool = false

    func makeNSView(context: Context) -> FocusableTextField {
        let field = FocusableTextField()
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            : NSFont.systemFont(ofSize: fontSize)
        field.textColor = NSColor(Theme.text)
        field.delegate = context.coordinator
        field.cell?.lineBreakMode = .byTruncatingTail
        if autoFocus {
            DispatchQueue.main.async { [weak field] in
                guard let field = field else { return }
                field.window?.makeFirstResponder(field)
            }
        }
        return field
    }

    func updateNSView(_ nsView: FocusableTextField, context: Context) {
        if nsView.stringValue != text { nsView.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSubmit: onSubmit) }

    class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: (() -> Void)?
        init(text: Binding<String>, onSubmit: (() -> Void)?) { self.text = text; self.onSubmit = onSubmit }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit?()
                return true
            }
            return false
        }
    }
}

// MARK: - Multi-line composer
class FocusableTextView: NSTextView {
    var onSubmit: (() -> Void)?
    /// Called with file paths for any image files dragged into the composer.
    /// If this callback accepts the drop, the paths are NOT inserted as text.
    var onImageDrop: (([String]) -> Void)?
    /// Called when the user pastes a multi-line text blob that looks like a
    /// log / JSON / stack trace / code dump. Returning `true` means the
    /// paste is being handled as an attachment and should NOT be inserted
    /// inline as text. Second arg is the full clipboard capture — source
    /// URL / page title / source app / capture timestamp — for evidence
    /// and bug-repro provenance.
    var onTextPaste: ((String, ClipboardCapture) -> Bool)?

    override func keyDown(with event: NSEvent) {
        // Return = submit, Shift+Return = newline
        if event.keyCode == 36 && !event.modifierFlags.contains(.shift) {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    /// Intercept both ⌘V and "Paste and Match Style" — NSTextView routes
    /// both through the responder chain as separate selectors.
    override func paste(_ sender: Any?) {
        if tryInterceptPaste() { return }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if tryInterceptPaste() { return }
        super.pasteAsPlainText(sender)
    }

    private func tryInterceptPaste() -> Bool {
        let pb = NSPasteboard.general
        // Only intercept pure-text pastes — images, files, rich content fall through.
        guard let text = pb.string(forType: .string), !text.isEmpty,
              let handler = onTextPaste else { return false }
        // Snapshot evidence metadata at paste time: source URL (Chromium /
        // Safari), page title (from public.html), source app heuristic (UTI
        // prefixes), and the capture timestamp.
        let capture = ClipboardCapture.snapshot(from: pb)
        return handler(text, capture)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pboard = sender.draggingPasteboard
        var filePaths: [String] = []
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            for url in urls where url.isFileURL {
                filePaths.append(url.path)
            }
        }
        if !filePaths.isEmpty, let handler = onImageDrop {
            handler(filePaths)
            return true  // Accept but don't insert as text.
        }
        return super.performDragOperation(sender)
    }
}

struct MultilineComposer: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var onSubmit: () -> Void
    var onImageDrop: (([String]) -> Void)? = nil
    /// Return true from this callback to consume the paste as an attachment
    /// (e.g. log / JSON / stack trace) instead of inserting it as inline text.
    /// The second arg is the source web URL extracted from the pasteboard
    /// (Chromium / Safari leave the originating page URL alongside the text);
    /// `nil` when the source app didn't provide one.
    var onTextPaste: ((String, ClipboardCapture) -> Bool)? = nil

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        // TextKit 2 (macOS 14+) lays out text incrementally and is dramatically
        // faster than the default TextKit 1 NSTextView for long buffers — it
        // was the missing piece behind why typing slowed as the draft grew
        // even after every SwiftUI / Coordinator optimization. Fall back to
        // TextKit 1 on older systems.
        let tv: FocusableTextView
        if #available(macOS 14.0, *) {
            tv = FocusableTextView(usingTextLayoutManager: true)
        } else {
            tv = FocusableTextView()
        }
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.drawsBackground = false
        tv.font = NSFont.systemFont(ofSize: 13)
        tv.textColor = NSColor(Theme.text)
        // iMessage-style autocorrect: inline spelling correction, continuous
        // spell-check underline, and system text replacements (the user's
        // personal shortcuts from System Settings → Keyboard → Text
        // Replacements). Grammar checking stays OFF — its per-keystroke
        // re-scan of the full text was a measurable typing-latency
        // contributor in long drafts, and the underlines it produces are
        // rarely useful for code/prompts. Smart quotes / smart dashes stay
        // off because this composer often contains code and paths where
        // curly quotes would break things.
        // Autocorrect is filtered through SpellingAllowlist so it can't
        // rewrite project jargon and identifiers — "git-lfs" was becoming
        // "git-life" mid-typing with no visible cue.
        tv.isAutomaticSpellingCorrectionEnabled = true
        tv.isContinuousSpellCheckingEnabled = true
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticTextReplacementEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.allowsUndo = true
        tv.isEditable = true
        tv.isSelectable = true
        tv.textContainerInset = NSSize(width: 6, height: 8)
        tv.onSubmit = onSubmit
        tv.onImageDrop = onImageDrop
        tv.onTextPaste = onTextPaste
        tv.string = text
        SpellingAllowlist.shared.apply(to: tv)
        // Register for file URL drags so performDragOperation actually fires.
        tv.registerForDraggedTypes([.fileURL])

        // Placeholder — NSTextView doesn't have one, fake it by overriding draw
        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = nsView.documentView as? FocusableTextView else { return }
        // Skip the O(text.count) string equality check on the typing
        // hot-path. `localGeneration` is bumped inside textDidChange, so
        // when SwiftUI re-renders us in response to our own binding write
        // we can short-circuit without ever comparing strings. We only
        // pay the comparison when the binding changed externally (e.g.
        // session switch reloaded the draft, slash-command rewrote the
        // composer, ticket-mention picker substituted a token).
        let coord = context.coordinator
        if coord.lastAppliedGeneration == coord.localGeneration {
            if tv.string != text { tv.string = text }
        }
        coord.lastAppliedGeneration = coord.localGeneration
        tv.onSubmit = onSubmit
        tv.onImageDrop = onImageDrop
        tv.onTextPaste = onTextPaste
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        fileprivate var inAutoEdit = false
        /// Bumped on every textDidChange so updateNSView can detect that
        /// the SwiftUI body re-render was a downstream effect of our own
        /// binding write rather than an external edit. Lets us skip a
        /// per-keystroke O(N) string equality check.
        var localGeneration: UInt64 = 0
        var lastAppliedGeneration: UInt64 = 0
        /// Set via `CE_BARE_COMPOSER=1` env var to disable our autocap +
        /// binding write. Lets us A/B-test whether our
        /// handlers are the source of typing latency: with this on, typing
        /// is just NSTextView with no SwiftUI bridge at all.
        private static let bareComposer: Bool =
            (ProcessInfo.processInfo.environment["CE_BARE_COMPOSER"] == "1")
        /// Per-keystroke timing instrumentation. NSLog'd to Console.app
        /// (filter on "ClaudeElite-typing"). Lets us actually measure where
        /// keystroke time is spent rather than guessing.
        private static let traceTyping: Bool =
            (ProcessInfo.processInfo.environment["CE_TRACE_TYPING"] == "1")
        init(text: Binding<String>) { self.text = text }

        /// Last line of defence against autocorrect: AppKit hands us the
        /// spell-checker's results before it applies them, so we drop any
        /// correction or misspelling that lands on an allowlisted term or
        /// inside an identifier-shaped token.
        func textView(_ view: NSTextView,
                      didCheckTextIn range: NSRange,
                      types checkingTypes: NSTextCheckingTypes,
                      options: [NSSpellChecker.OptionKey: Any] = [:],
                      results: [NSTextCheckingResult],
                      orthography: NSOrthography,
                      wordCount: Int) -> [NSTextCheckingResult] {
            SpellingAllowlist.shared.filter(results, in: view.string as NSString)
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            if Self.bareComposer {
                // Skip everything — pure NSTextView typing.
                localGeneration &+= 1
                return
            }
            let start = Self.traceTyping ? CFAbsoluteTimeGetCurrent() : 0
            if !inAutoEdit {
                inAutoEdit = true
                applyAutoCapitalize(tv)
                inAutoEdit = false
            }
            let afterHandlers = Self.traceTyping ? CFAbsoluteTimeGetCurrent() : 0
            localGeneration &+= 1
            text.wrappedValue = tv.string
            if Self.traceTyping {
                let end = CFAbsoluteTimeGetCurrent()
                let storageLen = tv.textStorage?.length ?? 0
                let handlerMs = (afterHandlers - start) * 1000
                let bindingMs = (end - afterHandlers) * 1000
                let totalMs = (end - start) * 1000
                NSLog("ClaudeElite-typing len=%d handlers=%.2fms binding=%.2fms total=%.2fms",
                      storageLen, handlerMs, bindingMs, totalMs)
            }
        }

        /// iMessage-style sentence capitalization:
        ///   · first letter of the composer
        ///   · first letter after ". " / "! " / "? " / newline
        ///   · standalone lowercase "i" → "I" once followed by space/apostrophe
        /// Runs only on the most-recently-typed character so older prose
        /// the user deliberately lowercased isn't overwritten.
        private func applyAutoCapitalize(_ tv: NSTextView) {
            let ns = tv.string as NSString
            let cursor = tv.selectedRange().location
            guard cursor > 0, cursor <= ns.length else { return }
            let typedIdx = cursor - 1
            let typedRange = NSRange(location: typedIdx, length: 1)
            let typed = ns.substring(with: typedRange)

            // Sentence-start capitalization — only fire when a LETTER was
            // just typed.
            if isLowerLetter(typed) {
                let shouldCap: Bool = {
                    if typedIdx == 0 { return true }
                    if typedIdx >= 1 {
                        let prev1 = ns.substring(with: NSRange(location: typedIdx - 1, length: 1))
                        if prev1 == "\n" { return true }
                    }
                    if typedIdx >= 2 {
                        let prev2 = ns.substring(with: NSRange(location: typedIdx - 2, length: 2))
                        if prev2 == ". " || prev2 == "! " || prev2 == "? " { return true }
                    }
                    return false
                }()
                if shouldCap {
                    replace(tv, range: typedRange, with: typed.uppercased())
                    return
                }
            }

            // Standalone "i" → "I" when the user types a space or apostrophe
            // right after it.
            if typed == " " || typed == "'" || typed == "\u{2019}" {
                guard typedIdx >= 1 else { return }
                let prevRange = NSRange(location: typedIdx - 1, length: 1)
                let prev = ns.substring(with: prevRange)
                guard prev == "i" else { return }
                // Needs start-of-string or whitespace before the "i".
                let isStandalone: Bool = {
                    if typedIdx - 1 == 0 { return true }
                    let beforeI = ns.substring(with: NSRange(location: typedIdx - 2, length: 1))
                    return beforeI == " " || beforeI == "\n" || beforeI == "\t"
                }()
                if isStandalone {
                    replace(tv, range: prevRange, with: "I")
                }
            }
        }

        private func isLowerLetter(_ s: String) -> Bool {
            guard s.count == 1, let ch = s.unicodeScalars.first else { return false }
            return CharacterSet.lowercaseLetters.contains(ch)
        }

        private func replace(_ tv: NSTextView, range: NSRange, with s: String) {
            guard tv.shouldChangeText(in: range, replacementString: s) else { return }
            tv.textStorage?.replaceCharacters(in: range, with: s)
            tv.didChangeText()
            // Cursor stays put — replaceCharacters doesn't move it for
            // equal-length replacements.
        }
    }
}
