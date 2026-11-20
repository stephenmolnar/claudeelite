import SwiftUI
import AppKit

/// Manages floating NSPanel "terminal" windows. Each one hosts a full Claude
/// session with the chat UI inside. Borderless, always-on-top, draggable by
/// background, LED-glowing border, traffic-light-like close button on hover.
@MainActor
final class ClaudeWindowManager {
    static let shared = ClaudeWindowManager()

    private var panels: [UUID: TerminalPanel] = [:]
    private var mainWindow: NSWindow? {
        NSApp.windows.first { !($0 is NSPanel) && $0.isVisible }
    }

    func openTerminal(for session: ClaudeSession, size: CGSize = CGSize(width: 720, height: 540)) {
        if let existing = panels[session.id] {
            existing.orderFront(nil)
            existing.makeKey()
            return
        }

        let panel = TerminalPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.minSize = NSSize(width: 420, height: 300)
        panel.maxSize = NSSize(width: 2400, height: 2000)
        panel.animationBehavior = .utilityWindow
        panel.sessionId = session.id

        let root = TerminalPanelView(session: session, onClose: { [weak self] in
            self?.close(sessionId: session.id)
        })
        panel.contentView = NSHostingView(rootView: root)

        // Cascade position
        if let main = mainWindow {
            let existing = panels.count
            let mf = main.frame
            let offsetX = CGFloat(30 + existing * 40)
            let offsetY = CGFloat(30 + existing * 40)
            panel.setFrameOrigin(CGPoint(x: mf.maxX - size.width - offsetX,
                                          y: mf.maxY - size.height - offsetY))
        } else {
            if let screen = NSScreen.main {
                let sf = screen.visibleFrame
                let x = sf.midX - size.width / 2 + CGFloat(panels.count) * 40
                let y = sf.midY - size.height / 2 - CGFloat(panels.count) * 40
                panel.setFrameOrigin(CGPoint(x: x, y: y))
            }
        }

        panel.onClose = { [weak self] sid in
            self?.panels.removeValue(forKey: sid)
        }
        panels[session.id] = panel
        panel.orderFront(nil)
        panel.makeKey()
        AchievementTracker.shared.noteFloatingCount(panels.count)
    }

    func close(sessionId: UUID) {
        if let p = panels.removeValue(forKey: sessionId) {
            p.onClose = nil
            p.close()
        }
    }

    func closeAll() {
        for (_, p) in panels { p.onClose = nil; p.close() }
        panels.removeAll()
    }

    var openCount: Int { panels.count }
}

final class TerminalPanel: NSPanel {
    var sessionId: UUID = UUID()
    var onClose: ((UUID) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func close() {
        onClose?(sessionId)
        super.close()
    }
}
