import SwiftUI

// MARK: - Two stacked, independently collapsible sidebars
//
// The left column holds the session list on top and the live project tree
// underneath. Each half collapses on its own via a hover-revealed chevron, the
// divider between them drags, and collapsing both shrinks the whole column to
// a thin icon rail so the chat gets the width.

struct StackedSidebarColumn<Top: View, Bottom: View>: View {
    @Binding var topCollapsed: Bool
    @Binding var bottomCollapsed: Bool
    /// Share of the column height given to the top panel when both are open.
    @Binding var splitFraction: Double

    let width: CGFloat
    let topTitle: String
    let topIcon: String
    let bottomTitle: String
    let bottomIcon: String
    @ViewBuilder var top: () -> Top
    @ViewBuilder var bottom: () -> Bottom

    @State private var dragOffset: CGFloat = 0

    private let stripHeight: CGFloat = 26
    private let railWidth: CGFloat = 30

    var body: some View {
        if topCollapsed && bottomCollapsed {
            rail
        } else {
            GeometryReader { geo in
                let available = geo.size.height
                VStack(spacing: 0) {
                    if topCollapsed {
                        CollapsedStrip(title: topTitle, icon: topIcon, chevron: "chevron.down") {
                            setTop(collapsed: false)
                        }
                        .frame(height: stripHeight)
                        Divider().overlay(Theme.divider)
                        panel(bottom(), collapse: { setBottom(collapsed: true) })
                    } else if bottomCollapsed {
                        panel(top(), collapse: { setTop(collapsed: true) })
                        Divider().overlay(Theme.divider)
                        CollapsedStrip(title: bottomTitle, icon: bottomIcon, chevron: "chevron.up") {
                            setBottom(collapsed: false)
                        }
                        .frame(height: stripHeight)
                    } else {
                        let topHeight = clampedTopHeight(available: available)
                        panel(top(), collapse: { setTop(collapsed: true) })
                            .frame(height: topHeight)
                        splitHandle(available: available)
                        panel(bottom(), collapse: { setBottom(collapsed: true) })
                    }
                }
            }
            .frame(width: width)
        }
    }

    // MARK: Pieces

    private func panel<C: View>(_ content: C, collapse: @escaping () -> Void) -> some View {
        HoverCollapsePanel(onCollapse: collapse) { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func clampedTopHeight(available: CGFloat) -> CGFloat {
        let raw = available * splitFraction + dragOffset
        return min(max(120, raw), max(120, available - 140))
    }

    private func splitHandle(available: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Theme.divider).frame(height: 1)
            RoundedRectangle(cornerRadius: 2)
                .fill(Theme.dimText.opacity(0.45))
                .frame(width: 26, height: 3)
        }
        .frame(height: 9)
        .contentShape(Rectangle())
        .background(Theme.panelBg)
        .gesture(
            DragGesture()
                .onChanged { dragOffset = $0.translation.height }
                .onEnded { _ in
                    splitFraction = Double(clampedTopHeight(available: available) / max(1, available))
                    dragOffset = 0
                }
        )
        .onHover { NSCursor.resizeUpDown.set(); if !$0 { NSCursor.arrow.set() } }
    }

    private var rail: some View {
        VStack(spacing: 10) {
            RailButton(icon: topIcon, help: "Show \(topTitle)") { setTop(collapsed: false) }
            RailButton(icon: bottomIcon, help: "Show \(bottomTitle)") { setBottom(collapsed: false) }
            Spacer()
        }
        .padding(.top, 10)
        .frame(width: railWidth)
        .frame(maxHeight: .infinity)
        .background(Theme.panelBg)
    }

    // MARK: Mutation

    private func setTop(collapsed: Bool) {
        withAnimation(.easeInOut(duration: 0.18)) { topCollapsed = collapsed }
    }

    private func setBottom(collapsed: Bool) {
        withAnimation(.easeInOut(duration: 0.18)) { bottomCollapsed = collapsed }
    }
}

/// Wraps a stacked panel and floats a collapse chevron on its top-right while
/// hovered — same contract as `CollapsibleSidebar`, but collapsing vertically.
private struct HoverCollapsePanel<Content: View>: View {
    let onCollapse: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var hovering = false

    var body: some View {
        content()
            .overlay(alignment: .topTrailing) {
                Button(action: onCollapse) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.dimText)
                        .frame(width: 20, height: 18)
                        .background(Theme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(5)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .help("Collapse")
            }
            .onHover { hovering = $0 }
    }
}

private struct CollapsedStrip: View {
    let title: String
    let icon: String
    let chevron: String
    let onExpand: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 9))
                Text(title).font(.system(size: 10, weight: .semibold))
                Spacer()
                Image(systemName: chevron).font(.system(size: 8, weight: .semibold))
            }
            .foregroundColor(hovering ? Theme.text : Theme.dimText)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(hovering ? Theme.cardBg : Theme.panelBg)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct RailButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(hovering ? Theme.claudeOrange : Theme.dimText)
                .frame(width: 24, height: 24)
                .background(hovering ? Theme.cardBg : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}
