import SwiftUI

// Visualizes the content-aware dictation vocabulary — every phrase the voice
// model has been taught about THIS user's codebase. Reads directly from
// GeneratedVocabulary (mined by _dictation-vocab/scan.mjs) and the live
// DictationCorrector so the "try it" box shows the real correction pipeline.

// MARK: - Category model

private enum VocabCategory: String, CaseIterable, Identifiable {
    case casing, bias, phrases, classes, pronunciations
    var id: String { rawValue }
    var title: String {
        switch self {
        case .casing:         return "Casing map"
        case .bias:           return "Bias terms"
        case .phrases:        return "Weighted phrases"
        case .classes:        return "Entity classes"
        case .pronunciations: return "Pronunciations"
        }
    }
    var icon: String {
        switch self {
        case .casing:         return "textformat.abc"
        case .bias:           return "scope"
        case .phrases:        return "chart.bar.fill"
        case .classes:        return "square.grid.2x2.fill"
        case .pronunciations: return "waveform"
        }
    }
    var blurb: String {
        switch self {
        case .casing:         return "Spoken words → exact identifier casing. The layer that turns \u{201C}get token accounts by owner\u{201D} into getTokenAccountsByOwner."
        case .bias:           return "Canonical spellings handed to the recognizer as context so it hears your project names right."
        case .phrases:        return "Terms weighted by how often they appear in your source — the on-device language model learns these frequencies."
        case .classes:        return "Named-entity templates. The model learns how these are spoken (\u{201C}open ClaudeElite\u{201D}, \u{201C}buy Solana\u{201D})."
        case .pronunciations: return "Genuinely unusual tokens taught phoneme-by-phoneme so the recognizer can hear them at all."
        }
    }
    var count: Int {
        switch self {
        case .casing:         return GeneratedVocabulary.casing.count
        case .bias:           return GeneratedVocabulary.contextualStrings.count
        case .phrases:        return GeneratedVocabulary.phraseCounts.count
        case .classes:        return GeneratedVocabulary.classes.reduce(0) { $0 + $1.value.count }
        case .pronunciations: return GeneratedVocabulary.pronunciations.count
        }
    }
}

// MARK: - Tabbed container

/// The Voice tab: three sub-tabs — the mined vocabulary browser, a searchable
/// history of every dictation, and the scheduled review that surfaces likely
/// misrecognitions as action items.
struct VocabularyPanel: View {
    enum Tab: String, CaseIterable, Identifiable {
        case vocabulary, history, improvements
        var id: String { rawValue }
        var title: String {
            switch self {
            case .vocabulary:   return "Vocabulary"
            case .history:      return "History"
            case .improvements: return "Improvements"
            }
        }
        var icon: String {
            switch self {
            case .vocabulary:   return "textformat.abc"
            case .history:      return "clock.arrow.circlepath"
            case .improvements: return "sparkles"
            }
        }
    }

    @State private var tab: Tab = .vocabulary
    @State private var reviewStore = DictationReviewStore.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(Tab.allCases) { t in
                    Button { withAnimation(.easeInOut(duration: 0.15)) { tab = t } } label: {
                        HStack(spacing: 5) {
                            Image(systemName: t.icon).font(.system(size: 11, weight: .semibold))
                            Text(t.title).font(.system(size: 12, weight: .semibold))
                            if t == .improvements, reviewStore.openItems.count > 0 {
                                Text("\(reviewStore.openItems.count)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Theme.claudeOrange, in: Capsule())
                            }
                        }
                        .foregroundStyle(tab == t ? Theme.text : Theme.dimText)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(tab == t ? Theme.cardBg : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .stroke(tab == t ? Theme.border : .clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Theme.panelBg)
            Divider().overlay(Theme.divider)

            switch tab {
            case .vocabulary:   VocabularyBrowserTab()
            case .history:      DictationHistoryTab()
            case .improvements: DictationImprovementsTab()
            }
        }
        .background(Theme.bg)
    }
}

// MARK: - Vocabulary browser

struct VocabularyBrowserTab: View {
    @State private var category: VocabCategory = .casing
    @State private var search = ""
    @State private var tryText = "get token accounts by owner and check the rpc hub balance in lamports"

    private var maxPhraseCount: Int {
        GeneratedVocabulary.phraseCounts.map(\.1).max() ?? 1
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                statsRow
                tryBox
                pipeline
                browser
            }
            .padding(22)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Theme.bg)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Theme.claudeOrange)
                .frame(width: 46, height: 46)
                .background(Theme.claudeOrange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text("Voice Vocabulary")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Theme.text)
                Text("Everything the dictation model has learned about your codebase. Mined from your source trees and shared by the Mac + iPhone apps.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.dimText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("VOCAB VERSION").font(Font2.label).foregroundStyle(Theme.dimText)
                Text(GeneratedVocabulary.version)
                    .font(Font2.mono11).foregroundStyle(Theme.claudeOrange)
            }
        }
    }

    // MARK: Stats

    private var statsRow: some View {
        HStack(spacing: 10) {
            ForEach(VocabCategory.allCases) { c in
                Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { category = c; search = "" } } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Image(systemName: c.icon)
                            .font(.system(size: 14))
                            .foregroundStyle(category == c ? Theme.claudeOrange : Theme.dimText)
                        Text(c.count.formatted())
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.text)
                        Text(c.title.uppercased())
                            .font(Font2.label)
                            .foregroundStyle(Theme.dimText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Theme.cardBg, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(category == c ? Theme.claudeOrange.opacity(0.7) : Theme.border, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Live corrector

    private var tryBox: some View {
        let corrected = DictationCorrector.apply(to: tryText)
        let changed = corrected != tryText
        return VStack(alignment: .leading, spacing: 10) {
            Label("Try the corrector", systemImage: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("Type words the way you'd speak them — see the exact casing the deterministic layer restores in real time.")
                .font(.system(size: 11)).foregroundStyle(Theme.dimText)

            TextField("say something…", text: $tryText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Font2.mono13)
                .foregroundStyle(Theme.text)
                .lineLimit(1...3)
                .padding(10)
                .background(Theme.surfaceBg, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.border, lineWidth: 1))

            HStack(spacing: 8) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.dimText)
                Text(changed ? "corrected" : "no changes")
                    .font(Font2.label)
                    .foregroundStyle(changed ? Theme.success : Theme.dimText)
            }

            CorrectedText(spoken: tryText, corrected: corrected)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((changed ? Theme.success : Theme.dimText).opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .stroke((changed ? Theme.success : Theme.border).opacity(0.5), lineWidth: 1))
        }
        .padding(14)
        .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
    }

    // MARK: Pipeline diagram

    private var pipeline: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("How dictation understands your code")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            HStack(spacing: 8) {
                pipeStage("1", "Bias", "Canonical spellings\nsteer recognition", "scope")
                pipeArrow
                pipeStage("2", "Language model", "On-device model built\nfrom your phrases", "cpu")
                pipeArrow
                pipeStage("3", "Corrector", "Deterministic casing\nrestore (camelCase)", "textformat.abc")
                pipeArrow
                pipeStage("4", "Polish", "Opt-in Claude\ncleanup pass", "sparkles")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
    }

    private func pipeStage(_ n: String, _ title: String, _ sub: String, _ icon: String) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                Text(n).font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.bg)
                    .frame(width: 16, height: 16)
                    .background(Theme.claudeOrange, in: Circle())
                Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Theme.claudeOrange)
            }
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text)
            Text(sub).font(.system(size: 9)).foregroundStyle(Theme.dimText)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Theme.cardBg, in: RoundedRectangle(cornerRadius: 10))
    }

    private var pipeArrow: some View {
        Image(systemName: "chevron.compact.right")
            .font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.dimText)
    }

    // MARK: Browser

    private var browser: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(category.title, systemImage: category.icon)
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.dimText)
                    TextField("filter", text: $search)
                        .textFieldStyle(.plain).font(Font2.mono12).foregroundStyle(Theme.text)
                        .frame(width: 180)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(Theme.dimText)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.surfaceBg, in: Capsule())
                .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
            }
            Text(category.blurb)
                .font(.system(size: 11)).foregroundStyle(Theme.dimText)
                .fixedSize(horizontal: false, vertical: true)

            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
    }

    @ViewBuilder
    private var content: some View {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        switch category {
        case .casing:
            let rows = GeneratedVocabulary.casing.filter {
                q.isEmpty || $0.0.lowercased().contains(q) || $0.1.lowercased().contains(q)
            }
            resultCount(rows.count)
            LazyVStack(spacing: 0) {
                ForEach(Array(rows.prefix(600).enumerated()), id: \.offset) { i, pair in
                    HStack(spacing: 10) {
                        Text(pair.0)
                            .font(Font2.mono12).foregroundStyle(Theme.dimText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(Theme.claudeOrange.opacity(0.6))
                        Text(pair.1)
                            .font(Font2.mono12.weight(.semibold)).foregroundStyle(Theme.claudeOrange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .background(i % 2 == 0 ? Color.clear : Theme.cardBg.opacity(0.4))
                }
            }
            truncatedNote(rows.count, 600)

        case .bias:
            let rows = GeneratedVocabulary.contextualStrings.filter { q.isEmpty || $0.lowercased().contains(q) }
            resultCount(rows.count)
            VocabChips(items: Array(rows.prefix(600)))
            truncatedNote(rows.count, 600)

        case .phrases:
            let rows = GeneratedVocabulary.phraseCounts
                .filter { q.isEmpty || $0.0.lowercased().contains(q) }
                .sorted { $0.1 > $1.1 }
            resultCount(rows.count)
            LazyVStack(spacing: 3) {
                ForEach(Array(rows.prefix(400).enumerated()), id: \.offset) { _, pair in
                    HStack(spacing: 10) {
                        Text(pair.0).font(Font2.mono12).foregroundStyle(Theme.text)
                            .lineLimit(1).frame(width: 260, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.cardBg)
                                Capsule().fill(Theme.claudeOrange.opacity(0.55))
                                    .frame(width: max(4, geo.size.width * CGFloat(pair.1) / CGFloat(maxPhraseCount)))
                            }
                        }
                        .frame(height: 10)
                        Text("\(pair.1)").font(Font2.mono11).foregroundStyle(Theme.dimText)
                            .frame(width: 44, alignment: .trailing)
                    }
                    .padding(.vertical, 3)
                }
            }
            truncatedNote(rows.count, 400)

        case .classes:
            resultCount(GeneratedVocabulary.classes.reduce(0) { $0 + $1.value.count })
            VStack(alignment: .leading, spacing: 14) {
                ForEach(GeneratedVocabulary.classes.sorted(by: { $0.key < $1.key }), id: \.key) { key, members in
                    let shown = members.filter { q.isEmpty || $0.lowercased().contains(q) }
                    if !shown.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("<\(key)>")
                                .font(Font2.mono12.weight(.bold)).foregroundStyle(Theme.claudeOrange)
                            VocabChips(items: shown)
                        }
                    }
                }
            }

        case .pronunciations:
            let rows = GeneratedVocabulary.pronunciations.filter { q.isEmpty || $0.0.lowercased().contains(q) }
            resultCount(rows.count)
            LazyVStack(spacing: 3) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, pair in
                    HStack(spacing: 10) {
                        Text(pair.0).font(Font2.mono12.weight(.semibold)).foregroundStyle(Theme.text)
                            .frame(width: 160, alignment: .leading)
                        Text(pair.1.joined(separator: " · "))
                            .font(Font2.mono12).foregroundStyle(Theme.info)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4).padding(.horizontal, 8)
                    .background(Theme.cardBg.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func resultCount(_ n: Int) -> some View {
        Text("\(n.formatted()) \(n == 1 ? "entry" : "entries")")
            .font(Font2.label).foregroundStyle(Theme.dimText)
    }

    @ViewBuilder
    private func truncatedNote(_ total: Int, _ shown: Int) -> some View {
        if total > shown {
            Text("Showing first \(shown.formatted()) of \(total.formatted()) — refine the filter to see more.")
                .font(.system(size: 10)).foregroundStyle(Theme.dimText).padding(.top, 4)
        }
    }
}

// MARK: - Before/after transcript with changed tokens highlighted

private struct CorrectedText: View {
    let spoken: String
    let corrected: String

    var body: some View {
        let inWords = spoken.split(separator: " ").map(String.init)
        let outWords = corrected.split(separator: " ").map(String.init)
        return Text(attributed(inWords, outWords))
            .font(Font2.mono13)
            .textSelection(.enabled)
    }

    private func attributed(_ inWords: [String], _ outWords: [String]) -> AttributedString {
        var result = AttributedString()
        for (i, w) in outWords.enumerated() {
            var piece = AttributedString(w)
            let changed = i >= inWords.count || inWords[i] != w
            piece.foregroundColor = changed ? Theme.success : Theme.text
            if changed { piece.inlinePresentationIntent = .stronglyEmphasized }
            result += piece
            if i < outWords.count - 1 { result += AttributedString(" ") }
        }
        return result
    }
}

// MARK: - Simple wrapping chip layout

private struct VocabChips: View {
    let items: [String]

    var body: some View {
        VocabFlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, s in
                Text(s)
                    .font(Font2.mono11)
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.cardBg, in: Capsule())
                    .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                    .textSelection(.enabled)
            }
        }
    }
}

/// Minimal flow layout — wraps children onto new lines when they run out of width.
private struct VocabFlowLayout: Layout {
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
        var x: CGFloat = bounds.minX, y: CGFloat = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.minX + maxWidth, x > bounds.minX { x = bounds.minX; y += rowH + lineSpacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}
