import SwiftUI

// The learning loop: a scheduled Opus agent reads the day's dictation the way a
// human would, flags the transcripts that look misrecognized, and proposes fixes
// as action items. Accepting a casing/spelling fix feeds it straight back into
// the live corrector via DictationOverrides.

struct DictationImprovementsTab: View {
    @State private var store = DictationReviewStore.shared
    @State private var showResolved = false
    @State private var showTimeline = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                controlCard
                if store.flaggedCount > 0 { statsStrip }
                if let e = store.lastError { errorBanner(e) }
                openSection
                resolvedSection
                timelineSection
            }
            .padding(20)
            .frame(maxWidth: 940, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Theme.bg)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "sparkles")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Theme.claudeOrange)
                .frame(width: 46, height: 46)
                .background(Theme.claudeOrange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text("Dictation Review").font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text)
                Text("Once a day, Claude Opus reads everything you dictated and flags the transcripts that look misheard or wrong — then proposes fixes you can apply with one click.")
                    .font(.system(size: 12)).foregroundStyle(Theme.dimText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }

    // MARK: Controls

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Toggle(isOn: $store.enabled) {
                    Text("Daily auto-review").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                }
                .toggleStyle(.switch).controlSize(.small).fixedSize()

                if store.enabled {
                    HStack(spacing: 5) {
                        Text("at").font(.system(size: 11)).foregroundStyle(Theme.dimText)
                        Menu {
                            ForEach(0..<24, id: \.self) { h in
                                Button(Self.hourLabel(h)) { store.hourOfDay = h }
                            }
                        } label: {
                            Text(Self.hourLabel(store.hourOfDay))
                                .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Theme.surfaceBg, in: Capsule())
                                .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                }

                Spacer()

                if store.isRunning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small).scaleEffect(0.8)
                        Text(store.lastRunDayLabel.isEmpty ? "Reviewing…" : "Reviewing \(store.lastRunDayLabel)…")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.dimText)
                    }
                } else {
                    HStack(spacing: 6) {
                        runButton("Review today") { store.runReviewToday() }
                        runButton("Yesterday") { store.runReviewYesterday() }
                    }
                }
            }

            if let r = store.latestReview {
                Divider().overlay(Theme.divider)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 11))
                        .foregroundStyle(Theme.success).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.summary.isEmpty ? "Reviewed \(r.dictationCount) dictations." : r.summary)
                            .font(.system(size: 11)).foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(DictationReviewStore.dayFormatter.string(from: r.dayStart)) · \(r.dictationCount) dictations · \(r.flagged) flagged\(r.truncated ? " · capped at 150" : "") · \(Self.rel.localizedString(for: r.ranAt, relativeTo: Date()))")
                            .font(.system(size: 9)).foregroundStyle(Theme.dimText)
                    }
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
    }

    private func runButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.claudeOrange)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.claudeOrange.opacity(0.14), in: Capsule())
        }.buttonStyle(.plain)
    }

    private func errorBanner(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.error)
            Text(msg).font(.system(size: 11)).foregroundStyle(Theme.text)
            Spacer()
        }
        .padding(10)
        .background(Theme.error.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.error.opacity(0.4), lineWidth: 1))
    }

    // MARK: Open items

    private var openSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Action items").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                if !store.openItems.isEmpty {
                    Text("\(store.openItems.count)").font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 1)
                        .background(Theme.claudeOrange, in: Capsule())
                }
                Spacer()
            }
            if store.openItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(Theme.success.opacity(0.7))
                    Text(store.latestReview == nil
                         ? "No review has run yet. It runs automatically each evening, or start one above."
                         : "Nothing flagged — your recent dictation looks clean.")
                        .font(.system(size: 12)).foregroundStyle(Theme.dimText)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 30)
                .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
            } else {
                ForEach(store.openItems) { item in
                    ActionItemCard(item: item,
                                   onAccept: { store.accept(item) },
                                   onDismiss: { store.dismiss(item) },
                                   onReopen: nil)
                }
            }
        }
    }

    // MARK: Resolved

    @ViewBuilder private var resolvedSection: some View {
        if !store.resolvedItems.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Button { withAnimation(.easeInOut(duration: 0.15)) { showResolved.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showResolved ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                        Text("Resolved (\(store.resolvedItems.count))")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Button("Clear") { store.clearResolved() }
                            .font(.system(size: 10)).foregroundStyle(Theme.dimText).buttonStyle(.plain)
                    }
                    .foregroundStyle(Theme.dimText)
                }.buttonStyle(.plain)

                if showResolved {
                    ForEach(store.resolvedItems) { item in
                        ActionItemCard(item: item,
                                       onAccept: nil,
                                       onDismiss: nil,
                                       onReopen: { store.reopen(item) })
                    }
                }
            }
        }
    }

    // MARK: Stats — how much the corrector has learned

    private var statsStrip: some View {
        HStack(spacing: 10) {
            statCard("\(store.correctionsLearnedCount)", "corrections learned", "checkmark.seal.fill", Theme.success)
            statCard("\(store.openItems.count)", "open", "flag.fill", Theme.claudeOrange)
            statCard("\(store.resolvedCount)", "resolved", "tray.full", Theme.info)
            statCard("\(store.flaggedCount)", "flagged all-time", "sparkles", Theme.dimText)
        }
    }

    private func statCard(_ value: String, _ label: String, _ icon: String, _ color: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 13)).foregroundStyle(color)
                .frame(width: 26, height: 26)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 0) {
                Text(value).font(.system(size: 16, weight: .bold, design: .rounded)).foregroundStyle(Theme.text)
                Text(label).font(.system(size: 9)).foregroundStyle(Theme.dimText)
            }
            Spacer(minLength: 0)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
    }

    // MARK: Timeline — the durable record of every discovery and change

    @ViewBuilder private var timelineSection: some View {
        if !store.timeline.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Button { withAnimation(.easeInOut(duration: 0.15)) { showTimeline.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showTimeline ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 11))
                        Text("Timeline (\(store.timeline.count))")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Text("everything discovered & changed")
                            .font(.system(size: 10)).foregroundStyle(Theme.dimText)
                    }
                    .foregroundStyle(Theme.dimText)
                }.buttonStyle(.plain)

                if showTimeline {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(store.timeline.enumerated()), id: \.element.id) { idx, ev in
                            DictationTimelineRow(event: ev, isLast: idx == store.timeline.count - 1)
                        }
                    }
                    .padding(12)
                    .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
                }
            }
        }
    }

    static func hourLabel(_ h: Int) -> String {
        let am = h < 12
        let base = h % 12 == 0 ? 12 : h % 12
        return "\(base):00 \(am ? "AM" : "PM")"
    }
    static let rel = RelativeDateTimeFormatter()
}

// MARK: - Action item card

private struct ActionItemCard: View {
    let item: DictationActionItem
    let onAccept: (() -> Void)?
    let onDismiss: (() -> Void)?
    let onReopen: (() -> Void)?

    private var tint: Color {
        switch item.severity {
        case .high: return Theme.error
        case .medium: return Theme.warning
        case .low: return Theme.info
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(item.category.label, systemImage: item.category.icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.claudeOrange)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Theme.claudeOrange.opacity(0.12), in: Capsule())
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(item.severity.rawValue.capitalized).font(Font2.label).foregroundStyle(tint)
                Spacer()
                if item.status == .accepted {
                    statusPill("Accepted", Theme.success, "checkmark")
                } else if item.status == .dismissed {
                    statusPill("Dismissed", Theme.dimText, "xmark")
                }
            }

            if !item.excerpt.isEmpty {
                Text("“\(item.excerpt)”")
                    .font(Font2.mono12).foregroundStyle(Theme.text)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceBg, in: RoundedRectangle(cornerRadius: 8))
                    .textSelection(.enabled)
            }

            if !item.issue.isEmpty {
                Text(item.issue).font(.system(size: 12)).foregroundStyle(Theme.dimText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !item.suggestion.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "arrow.turn.down.right").font(.system(size: 10)).foregroundStyle(Theme.success)
                    Text(item.suggestion).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if item.isApplicable, let s = item.spokenForm, let c = item.correctedForm {
                HStack(spacing: 8) {
                    Text(s).font(Font2.mono11).foregroundStyle(Theme.dimText)
                    Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(Theme.claudeOrange.opacity(0.6))
                    Text(c).font(Font2.mono11.weight(.semibold)).foregroundStyle(Theme.claudeOrange)
                    Text("· applies to the corrector").font(.system(size: 9)).foregroundStyle(Theme.dimText)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Theme.claudeOrange.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.claudeOrange.opacity(0.25), lineWidth: 1))
            }

            // Exactly what accepting will do — shown before you decide, so the
            // outcome of Accept & apply is never a surprise.
            if item.status == .open { plannedEffectRow }

            // The exact decision that was reached, once resolved.
            if let r = item.resolution { resolutionRow(r) }

            HStack(spacing: 8) {
                Spacer()
                if let onReopen {
                    Button(action: onReopen) {
                        Label("Reopen", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.dimText)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                    }.buttonStyle(.plain)
                }
                if let onDismiss {
                    Button(action: onDismiss) {
                        Text("Dismiss").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.dimText)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                    }.buttonStyle(.plain)
                }
                if let onAccept {
                    Button(action: onAccept) {
                        Label(item.isApplicable ? "Accept & apply" : "Accept",
                              systemImage: "checkmark")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(Theme.claudeOrange, in: Capsule())
                    }.buttonStyle(.plain)
                    .help(item.isApplicable ? "Mark done and add this correction to the live corrector" : "Mark this action item done")
                }
            }
        }
        .padding(14)
        .background(Theme.panelBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
        .opacity(item.status == .open ? 1 : 0.6)
    }

    private var plannedEffectRow: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: item.isApplicable ? "bolt.fill" : "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(item.isApplicable ? Theme.claudeOrange : Theme.dimText)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.isApplicable ? "On accept & apply" : "On accept")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.dimText)
                    .textCase(.uppercase)
                Text(item.plannedEffect).font(.system(size: 11)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceBg.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private func resolutionRow(_ r: DictationActionItem.Resolution) -> some View {
        let color = resolutionColor(r.kind)
        let stamp = DictationImprovementsTab.rel.localizedString(for: r.decidedAt, relativeTo: Date())
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: resolutionIcon(r.kind)).font(.system(size: 10))
                .foregroundStyle(color).padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text("Decision · \(stamp)")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.dimText).textCase(.uppercase)
                Text(r.detail).font(.system(size: 11)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer()
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func resolutionColor(_ k: DictationActionItem.Resolution.Kind) -> Color {
        switch k {
        case .applied:      return Theme.success
        case .acknowledged: return Theme.info
        case .dismissed:    return Theme.dimText
        }
    }
    private func resolutionIcon(_ k: DictationActionItem.Resolution.Kind) -> String {
        switch k {
        case .applied:      return "checkmark.seal.fill"
        case .acknowledged: return "checkmark.circle"
        case .dismissed:    return "xmark.circle"
        }
    }

    private func statusPill(_ text: String, _ color: Color, _ icon: String) -> some View {
        Label(text, systemImage: icon).font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }
}

// MARK: - Timeline row

private struct DictationTimelineRow: View {
    let event: DictationReviewEvent
    let isLast: Bool

    private var color: Color {
        switch event.kind {
        case .applied:      return Theme.success
        case .flagged:      return Theme.claudeOrange
        case .reviewRan:    return Theme.info
        case .acknowledged: return Theme.info
        case .dismissed:    return Theme.dimText
        case .reopened:     return Theme.warning
        case .cleared:      return Theme.dimText
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 0) {
                Image(systemName: event.kind.icon)
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(color)
                    .frame(width: 22, height: 22)
                    .background(color.opacity(0.14), in: Circle())
                    .overlay(Circle().stroke(color.opacity(0.35), lineWidth: 1))
                if !isLast {
                    Rectangle().fill(Theme.divider).frame(width: 1).frame(maxHeight: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(event.kind.label).font(.system(size: 9, weight: .bold))
                        .foregroundStyle(color).textCase(.uppercase)
                    if let sev = event.severity {
                        Text(sev).font(.system(size: 9)).foregroundStyle(Theme.dimText)
                    }
                    Spacer()
                    Text(Self.stamp.string(from: event.at))
                        .font(.system(size: 9)).foregroundStyle(Theme.dimText)
                }
                Text(event.summary).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let d = event.detail, !d.isEmpty {
                    Text(d).font(.system(size: 10)).foregroundStyle(Theme.dimText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, isLast ? 0 : 12)
        }
    }

    static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d, HH:mm"; return f
    }()
}
