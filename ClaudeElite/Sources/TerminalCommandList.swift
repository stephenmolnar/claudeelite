import SwiftUI
import AppKit

/// Terminal-style slash-command picker that matches the real Claude Code
/// terminal look: black bg, `> /<filter>` prompt line with a blinking
/// block cursor, dashed dividers, monospaced rows with orange command on
/// the left and dim description on the right. Selected row highlights.
///
/// Use it two ways:
///  * inline inside the composer when the user types `/` — as a dropdown
///  * full-screen on the empty-state view, above the mascot, as the
///    "pick a command to kick off your session" launcher.
struct TerminalCommandList: View {
    @Binding var filter: String
    @Binding var selection: Int
    let commands: [SlashCommand]
    let onPick: (SlashCommand) -> Void
    /// When true, render compact — no mascot, smaller, fits inside a composer dropdown.
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top dashed divider
            DashedRow()

            // Prompt line: `> /<filter>` with blinking cursor
            HStack(spacing: 6) {
                Text(">")
                    .font(Font2.mono13)
                    .foregroundColor(Theme.dimText)
                Text("/\(filter)")
                    .font(Font2.mono13)
                    .foregroundColor(Theme.text)
                BlinkingBlockCursor()
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            DashedRow()

            // Rows
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if commands.isEmpty {
                            HStack {
                                Text("no matches")
                                    .font(Font2.mono12)
                                    .foregroundColor(Theme.dimText)
                                    .padding(10)
                                Spacer()
                            }
                        }
                        ForEach(Array(commands.enumerated()), id: \.offset) { i, cmd in
                            TerminalCommandRow(
                                command: cmd,
                                selected: i == selection,
                                compact: compact
                            )
                            .id(i)
                            .contentShape(Rectangle())
                            .onTapGesture { onPick(cmd) }
                        }
                    }
                }
                .onChange(of: selection) { _, v in
                    withAnimation(.easeOut(duration: 0.08)) { proxy.scrollTo(v, anchor: .center) }
                }
            }

            DashedRow()
        }
        .background(Theme.terminalBg)
        .font(Font2.mono12)
    }
}

/// Single row — `/name` left column, description right column.
/// Selected row highlights the command name in orange-bold (matching the
/// `/chrome` / `/doctor` highlight from the real terminal screenshots).
struct TerminalCommandRow: View {
    let command: SlashCommand
    let selected: Bool
    let compact: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(command.name)
                .font(.system(size: compact ? 11 : 12, weight: selected ? .bold : .regular, design: .monospaced))
                .foregroundColor(selected ? Theme.claudeOrange : Theme.claudeOrangeDeep)
                .frame(width: compact ? 150 : 200, alignment: .leading)
            Text(command.description)
                .font(.system(size: compact ? 10 : 12, design: .monospaced))
                .foregroundColor(selected ? Theme.text : Theme.dimText)
                .lineLimit(1)
                .truncationMode(.tail)
            if command.isUser {
                Text("user")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: "9C7DEB"))
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(Color(hex: "9C7DEB").opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 2))
            } else if command.isPlugin {
                Text("plugin")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.success)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(Theme.success.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 2))
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, compact ? 2 : 3)
        .background(selected ? Theme.claudeOrange.opacity(0.08) : Color.clear)
        .overlay(alignment: .leading) {
            if selected {
                Rectangle().fill(Theme.claudeOrange).frame(width: 2)
            }
        }
    }
}

struct DashedRow: View {
    var body: some View {
        GeometryReader { geo in
            Path { p in
                let y = geo.size.height / 2
                p.move(to: CGPoint(x: 0, y: y))
                p.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(Theme.dimText.opacity(0.4),
                    style: StrokeStyle(lineWidth: 1, dash: [1, 1]))
        }
        .frame(height: 2)
    }
}

struct BlinkingBlockCursor: View {
    @State private var on = true
    var body: some View {
        Rectangle()
            .fill(Theme.claudeOrange.opacity(on ? 0.9 : 0.2))
            .frame(width: 8, height: 14)
            .onAppear {
                Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { _ in
                    on.toggle()
                }
            }
    }
}

// MARK: - Launcher surface used in the empty state

/// Full terminal launcher with mascot on top. Used before any session has
/// been started. Looks like a real Claude Code terminal boot screen.
struct TerminalLauncher: View {
    @Binding var query: String
    let onPick: (SlashCommand) -> Void
    let onStartFresh: () -> Void
    @State private var selection: Int = 0
    @FocusState private var fieldFocused: Bool

    private var commands: [SlashCommand] {
        SlashCommands.filtered(query)
    }

    var body: some View {
        VStack(spacing: 14) {
            // Mascot hero — big and friendly
            VStack(spacing: 6) {
                Mascot(size: 128)
                Text("Claude Code")
                    .font(.system(size: 22, weight: .heavy, design: .monospaced))
                    .foregroundColor(Theme.text)
                HStack(spacing: 6) {
                    Text("v2.1.116")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                    Text("·").foregroundColor(Theme.dimText)
                    Text("Opus 5 (1M context)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                    Text("·").foregroundColor(Theme.dimText)
                    Text(DemoMode.displayHome)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
            }
            .padding(.top, 20)

            // Terminal command list
            TerminalCommandList(
                filter: $query,
                selection: $selection,
                commands: commands,
                onPick: { cmd in
                    query = ""; selection = 0
                    onPick(cmd)
                }
            )
            .frame(maxWidth: 900, minHeight: 360, maxHeight: 520)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Theme.claudeOrange.opacity(0.3), lineWidth: 1)
            )
            .shadow(color: Theme.claudeOrange.opacity(0.18), radius: 20)

            HStack(spacing: 14) {
                Button {
                    query = ""; onStartFresh()
                } label: {
                    HStack {
                        Image(systemName: "plus.bubble.fill")
                        Text("New empty session").font(.system(size: 11, weight: .semibold))
                        Text("⌘N").font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(LinearGradient(
                        colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                        startPoint: .top, endPoint: .bottom))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)

                Text("or type any prompt above to start")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            // Subtle vignette that feels terminal-like
            RadialGradient(
                colors: [Theme.terminalBg, Theme.surfaceBg],
                center: .center, startRadius: 100, endRadius: 600)
        )
        .background(KeyCaptureForLauncher(
            selection: $selection,
            count: commands.count,
            onEnter: {
                if !commands.isEmpty, selection < commands.count {
                    let cmd = commands[selection]
                    query = ""; selection = 0
                    onPick(cmd)
                }
            }))
        .onAppear { StickerStore.shared.unlock("clawd_seen") }
    }
}

/// Key handling for the launcher: ↑/↓ move selection, Enter picks, / focuses filter.
struct KeyCaptureForLauncher: NSViewRepresentable {
    @Binding var selection: Int
    let count: Int
    let onEnter: () -> Void

    func makeNSView(context: Context) -> LauncherKeyView {
        let v = LauncherKeyView()
        v.onKey = { key in
            switch key {
            case .up:    selection = max(0, selection - 1)
            case .down:  selection = min(max(0, count - 1), selection + 1)
            case .enter: onEnter()
            case .other: break
            }
        }
        return v
    }
    func updateNSView(_ nsView: LauncherKeyView, context: Context) {
        nsView.count = count
    }
}

final class LauncherKeyView: NSView {
    enum Key { case up, down, enter, other }
    var onKey: ((Key) -> Void)?
    var count: Int = 0
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        DispatchQueue.main.async { [weak self] in
            self?.window?.makeFirstResponder(self)
        }
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126: onKey?(.up)
        case 125: onKey?(.down)
        case 36:  onKey?(.enter)
        default:  super.keyDown(with: event)
        }
    }
}
