import SwiftUI

/// Collapse / expand affordances for the main window's side panels.
///
/// The design goal: the toggle icon must NOT widen the panel. So on an
/// expanded sidebar the collapse chevron floats in an `.overlay` (excluded
/// from layout) and only fades in while the pointer is over the sidebar.
/// When collapsed, the panel is replaced by a thin hover strip whose expand
/// chevron likewise brightens on hover.
enum SidebarSide {
    case left, right

    /// Chevron shown while the sidebar is open (points the way it collapses).
    var collapseChevron: String { self == .left ? "chevron.left" : "chevron.right" }
    /// Chevron shown on the thin strip while collapsed (points the way it opens).
    var expandChevron: String { self == .left ? "chevron.right" : "chevron.left" }
    /// The corner of the panel the collapse control hugs (its inner edge).
    var overlayAlignment: Alignment { self == .left ? .topTrailing : .topLeading }
    var collapseHelp: String { self == .left ? "Collapse sidebar" : "Collapse panel" }
    var expandHelp: String { self == .left ? "Show sidebar" : "Show panel" }
}

/// Wraps an open sidebar and overlays a hover-revealed collapse chevron on its
/// inner edge. The chevron is hit-testable only while visible so it can't be
/// clicked through when hidden.
struct CollapsibleSidebar<Content: View>: View {
    let side: SidebarSide
    let onCollapse: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var hovering = false

    var body: some View {
        content()
            .overlay(alignment: side.overlayAlignment) {
                Button(action: onCollapse) {
                    Image(systemName: side.collapseChevron)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.dimText)
                        .frame(width: 22, height: 22)
                        .background(Theme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Theme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(6)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .help(side.collapseHelp)
            }
            .onHover { hovering = $0 }
    }
}

/// The thin bar shown in place of a collapsed sidebar. Hovering brightens an
/// expand chevron; clicking anywhere on the strip re-opens the panel.
struct SidebarExpandStrip: View {
    let side: SidebarSide
    let onExpand: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onExpand) {
            Image(systemName: side.expandChevron)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(hovering ? Theme.text : Theme.dimText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(hovering ? 1 : 0.4)
                .background(hovering ? Theme.cardBg : Theme.panelBg)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: 16)
        .frame(maxHeight: .infinity)
        .help(side.expandHelp)
        .onHover { hovering = $0 }
    }
}
