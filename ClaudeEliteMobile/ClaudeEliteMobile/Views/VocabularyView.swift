import SwiftUI

/// Visualizes the content-aware dictation vocabulary — every phrase the voice
/// model has learned about the user's codebase. Reads GeneratedVocabulary
/// (mined by _dictation-vocab/scan.mjs, shared verbatim with the Mac app) and
/// runs the live DictationCorrector so the "try it" box shows the real pipeline.
struct VocabularyView: View {
    var embedded: Bool = false

    @State private var category: VVCategory = .casing
    @State private var search = ""
    @State private var tryText = "get token accounts by owner and check the rpc hub balance in lamports"

    private var maxPhraseCount: Int { GeneratedVocabulary.phraseCounts.map(\.1).max() ?? 1 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                statsGrid
                tryBox
                categoryPicker
                browser
            }
            .padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("Voice Vocabulary")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 42, height: 42)
                .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 3) {
                Text("What your dictation knows")
                    .font(.headline).foregroundStyle(Theme.textPrimary)
                Text("Mined from your source trees. Same vocabulary the Mac app uses.")
                    .font(.caption2).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Stats

    private var statsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            ForEach(VVCategory.allCases) { c in
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { category = c; search = "" }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: c.icon)
                            .font(.system(size: 15))
                            .foregroundStyle(category == c ? Theme.accent : Theme.textSecondary)
                            .frame(width: 30, height: 30)
                            .background((category == c ? Theme.accent : Theme.textSecondary).opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(c.count.formatted())
                                .font(.system(size: 17, weight: .bold, design: .rounded))
                                .foregroundStyle(Theme.textPrimary)
                            Text(c.short).font(.caption2).foregroundStyle(Theme.textSecondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .stroke(category == c ? Theme.accent.opacity(0.7) : Color.clear, lineWidth: 1.5))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Live corrector

    private var tryBox: some View {
        let corrected = DictationCorrector.apply(to: tryText)
        let changed = corrected != tryText
        return VStack(alignment: .leading, spacing: 9) {
            Label("Try the corrector", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            Text("Type words the way you'd speak — see the exact casing restored live.")
                .font(.caption2).foregroundStyle(Theme.textSecondary)

            TextField("say something…", text: $tryText, axis: .vertical)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1...4)
                .padding(10)
                .background(Theme.codeBg, in: RoundedRectangle(cornerRadius: 9))

            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.caption2.weight(.bold)).foregroundStyle(Theme.textSecondary)
                Text(changed ? "corrected" : "no changes")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(changed ? Theme.ok : Theme.textSecondary)
            }

            VVCorrectedText(spoken: tryText, corrected: corrected)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((changed ? Theme.ok : Theme.textSecondary).opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 9))
        }
        .padding(13)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: Category picker

    private var categoryPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(VVCategory.allCases) { c in
                    let on = category == c
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { category = c; search = "" }
                    } label: {
                        Text(c.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(on ? Theme.bg : Theme.textSecondary)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(on ? Theme.accent : Theme.surfaceRaised, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Browser

    private var browser: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(Theme.textSecondary)
                TextField("filter \(category.title.lowercased())", text: $search)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(Theme.surfaceRaised, in: Capsule())

            Text(category.blurb)
                .font(.caption2).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            content
        }
        .padding(13)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private var content: some View {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        switch category {
        case .casing:
            let rows = GeneratedVocabulary.casing.filter {
                q.isEmpty || $0.0.lowercased().contains(q) || $0.1.lowercased().contains(q)
            }
            countLabel(rows.count)
            LazyVStack(spacing: 4) {
                ForEach(Array(rows.prefix(400).enumerated()), id: \.offset) { _, pair in
                    HStack(spacing: 8) {
                        Text(pair.0)
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.right").font(.system(size: 8)).foregroundStyle(Theme.accent.opacity(0.6))
                        Text(pair.1)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .background(Theme.surfaceRaised.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                }
            }
            truncatedNote(rows.count, 400)

        case .bias:
            let rows = GeneratedVocabulary.contextualStrings.filter { q.isEmpty || $0.lowercased().contains(q) }
            countLabel(rows.count)
            VVChips(items: Array(rows.prefix(400)))
            truncatedNote(rows.count, 400)

        case .phrases:
            let rows = GeneratedVocabulary.phraseCounts
                .filter { q.isEmpty || $0.0.lowercased().contains(q) }
                .sorted { $0.1 > $1.1 }
            countLabel(rows.count)
            LazyVStack(spacing: 5) {
                ForEach(Array(rows.prefix(300).enumerated()), id: \.offset) { _, pair in
                    HStack(spacing: 8) {
                        Text(pair.0).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                            .lineLimit(1).frame(width: 130, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.surfaceRaised)
                                Capsule().fill(Theme.accent.opacity(0.55))
                                    .frame(width: max(4, geo.size.width * CGFloat(pair.1) / CGFloat(maxPhraseCount)))
                            }
                        }
                        .frame(height: 9)
                        Text("\(pair.1)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                }
            }
            truncatedNote(rows.count, 300)

        case .classes:
            countLabel(GeneratedVocabulary.classes.reduce(0) { $0 + $1.value.count })
            VStack(alignment: .leading, spacing: 14) {
                ForEach(GeneratedVocabulary.classes.sorted(by: { $0.key < $1.key }), id: \.key) { key, members in
                    let shown = members.filter { q.isEmpty || $0.lowercased().contains(q) }
                    if !shown.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("<\(key)>")
                                .font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(Theme.accent)
                            VVChips(items: shown)
                        }
                    }
                }
            }

        case .pronunciations:
            let rows = GeneratedVocabulary.pronunciations.filter { q.isEmpty || $0.0.lowercased().contains(q) }
            countLabel(rows.count)
            LazyVStack(spacing: 5) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, pair in
                    HStack(alignment: .top, spacing: 8) {
                        Text(pair.0).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                            .frame(width: 100, alignment: .leading)
                        Text(pair.1.joined(separator: " · "))
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.synNumber)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .background(Theme.surfaceRaised.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }

    private func countLabel(_ n: Int) -> some View {
        Text("\(n.formatted()) \(n == 1 ? "entry" : "entries")")
            .font(.caption2.weight(.semibold)).foregroundStyle(Theme.textMuted)
    }

    @ViewBuilder
    private func truncatedNote(_ total: Int, _ shown: Int) -> some View {
        if total > shown {
            Text("Showing first \(shown.formatted()) of \(total.formatted()) — refine the filter for more.")
                .font(.caption2).foregroundStyle(Theme.textMuted).padding(.top, 2)
        }
    }
}

// MARK: - Category model

private enum VVCategory: String, CaseIterable, Identifiable {
    case casing, bias, phrases, classes, pronunciations
    var id: String { rawValue }
    var title: String {
        switch self {
        case .casing: return "Casing"
        case .bias: return "Bias terms"
        case .phrases: return "Phrases"
        case .classes: return "Entities"
        case .pronunciations: return "Sounds"
        }
    }
    var short: String {
        switch self {
        case .casing: return "casing rules"
        case .bias: return "bias terms"
        case .phrases: return "phrases"
        case .classes: return "entity names"
        case .pronunciations: return "pronunciations"
        }
    }
    var icon: String {
        switch self {
        case .casing: return "textformat.abc"
        case .bias: return "scope"
        case .phrases: return "chart.bar.fill"
        case .classes: return "square.grid.2x2.fill"
        case .pronunciations: return "waveform"
        }
    }
    var blurb: String {
        switch self {
        case .casing: return "Spoken words → exact identifier casing. Turns \u{201C}get token accounts by owner\u{201D} into getTokenAccountsByOwner."
        case .bias: return "Canonical spellings that steer the recognizer toward your project names."
        case .phrases: return "Terms weighted by how often they appear in your source; the on-device model learns these."
        case .classes: return "Named-entity templates — how these are spoken (\u{201C}open ClaudeElite\u{201D}, \u{201C}buy Solana\u{201D})."
        case .pronunciations: return "Unusual tokens taught phoneme-by-phoneme so the recognizer can hear them."
        }
    }
    var count: Int {
        switch self {
        case .casing: return GeneratedVocabulary.casing.count
        case .bias: return GeneratedVocabulary.contextualStrings.count
        case .phrases: return GeneratedVocabulary.phraseCounts.count
        case .classes: return GeneratedVocabulary.classes.reduce(0) { $0 + $1.value.count }
        case .pronunciations: return GeneratedVocabulary.pronunciations.count
        }
    }
}

// MARK: - Before/after transcript with changed tokens highlighted

private struct VVCorrectedText: View {
    let spoken: String
    let corrected: String
    var body: some View {
        let inWords = spoken.split(separator: " ").map(String.init)
        let outWords = corrected.split(separator: " ").map(String.init)
        return Text(build(inWords, outWords)).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
    }
    private func build(_ inWords: [String], _ outWords: [String]) -> AttributedString {
        var result = AttributedString()
        for (i, w) in outWords.enumerated() {
            var piece = AttributedString(w)
            let changed = i >= inWords.count || inWords[i] != w
            piece.foregroundColor = changed ? Theme.ok : Theme.textPrimary
            if changed { piece.inlinePresentationIntent = .stronglyEmphasized }
            result += piece
            if i < outWords.count - 1 { result += AttributedString(" ") }
        }
        return result
    }
}

// MARK: - Wrapping chips

private struct VVChips: View {
    let items: [String]
    var body: some View {
        VVFlow(spacing: 6, lineSpacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, s in
                Text(s)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.surfaceRaised, in: Capsule())
                    .textSelection(.enabled)
            }
        }
    }
}

/// Minimal flow layout — wraps children onto new lines.
private struct VVFlow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > maxWidth, x > 0 { x = 0; y += rowH + lineSpacing; rowH = 0 }
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.minX + maxWidth, x > bounds.minX { x = bounds.minX; y += rowH + lineSpacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}
