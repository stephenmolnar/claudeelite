import SwiftUI
import AppKit

/// Full session configuration panel. Surfaces every CLI flag as a control so
/// the user can set model, effort, permission mode, allowed/disallowed tools,
/// system prompt, etc. without leaving the dashboard. Slides down from the
/// session header when toggled.
struct ConfigurationPanel: View {
    @Bindable var session: ClaudeSession
    @Binding var isOpen: Bool
    @State private var addDirBuffer: String = ""
    @State private var mcpConfigBuffer: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // Model + Effort
                GridRow {
                    ModelPicker(config: $session.config)
                    EffortPicker(effort: $session.config.effort)
                    FallbackModelPicker(fallback: $session.config.fallbackModel)
                }

                // Permission mode + Output style
                GridRow {
                    PermissionModePicker(mode: $session.config.permissionMode)
                    OutputStylePicker(style: $session.config.outputStyle)
                    NameField(name: $session.config.name)
                }

                // Tools
                SectionHeader("Tools")
                ToolsMatrix(
                    allowed: $session.config.allowedTools,
                    disallowed: $session.config.disallowedTools
                )

                // Directories
                SectionHeader("Additional directories (--add-dir)")
                DirsEditor(dirs: $session.config.addDirs, buffer: $addDirBuffer)

                // MCP config + plugin dirs
                SectionHeader("MCP + Plugins")
                HStack {
                    Toggle("--strict-mcp-config", isOn: $session.config.strictMcpConfig)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Spacer()
                }
                HStack {
                    Text("--mcp-config").font(Font2.mono11).foregroundColor(Theme.dimText)
                    NativeTextField(placeholder: "path or JSON string",
                                    text: $session.config.mcpConfigPath.defaulted(""),
                                    monospaced: true)
                        .frame(height: 22)
                        .background(Theme.surfaceBg)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                }
                PluginDirsEditor(dirs: $session.config.pluginDirs)

                // System prompt
                SectionHeader("System prompt")
                SystemPromptEditor(config: $session.config)

                // Flags
                SectionHeader("Flags")
                FlagsMatrix(config: $session.config)

                // Budget
                SectionHeader("Budget")
                BudgetEditor(budget: $session.config.maxBudgetUsd)

                // Debug
                SectionHeader("Debug")
                DebugEditor(config: $session.config)

                // Betas
                SectionHeader("Beta headers")
                BetasEditor(betas: $session.config.betas)

                HStack {
                    Spacer()
                    Button("Done") { isOpen = false }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 420)
        .background(Theme.panelBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
        .onChange(of: session.config) { _, _ in
            SessionStore.shared.ensureSession(session)
        }
    }
}

private struct SectionHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(Theme.claudeOrange)
            .padding(.top, 4)
    }
}

private struct GridRow<C: View>: View {
    @ViewBuilder let content: C
    var body: some View {
        HStack(alignment: .top, spacing: 10) { content }
    }
}

// MARK: - Model picker with rich metadata

struct ModelPicker: View {
    @Binding var config: SessionConfig
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Model").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            Menu {
                ForEach(ClaudeModel.Family.allCases, id: \.rawValue) { family in
                    Section(family.rawValue.capitalized) {
                        ForEach(ClaudeModel.all.filter { $0.family == family }) { m in
                            Button(action: { config.model = m.id }) {
                                HStack {
                                    Text(m.displayName)
                                    if m.is1M { Image(systemName: "infinity") }
                                    Spacer()
                                    if let note = m.note {
                                        Text(note).font(.system(size: 9)).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    let current = ClaudeModel.all.first(where: { $0.id == config.model })
                    Circle().fill(current?.color ?? Theme.claudeOrange).frame(width: 8, height: 8)
                    Text(current?.displayName ?? config.model)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(Theme.text)
                    if current?.is1M == true {
                        Text("1M").font(.system(size: 8, weight: .bold))
                            .padding(.horizontal, 3).padding(.vertical, 1)
                            .background(Theme.claudeOrange.opacity(0.3))
                            .foregroundColor(Theme.claudeOrange)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 160)
    }
}

struct EffortPicker: View {
    @Binding var effort: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Effort").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            Menu {
                ForEach(EffortLevel.allCases) { e in
                    Button { effort = e.rawValue } label: {
                        HStack { Image(systemName: e.systemIcon); Text(e.label) }
                    }
                }
            } label: {
                HStack {
                    let current = EffortLevel(rawValue: effort) ?? .medium
                    Image(systemName: current.systemIcon).foregroundColor(current.color)
                    Text(current.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Theme.text)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 130)
    }
}

struct FallbackModelPicker: View {
    @Binding var fallback: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Fallback").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            Menu {
                Button("(none)") { fallback = "" }
                Divider()
                ForEach(ClaudeModel.all) { m in
                    Button(m.displayName) { fallback = m.id }
                }
            } label: {
                Text(fallback.isEmpty ? "none" : fallback)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 140)
    }
}

struct PermissionModePicker: View {
    @Binding var mode: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Permission").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            Menu {
                ForEach(PermissionMode.allCases) { m in
                    Button { mode = m.rawValue } label: {
                        HStack { Image(systemName: m.icon); Text(m.label) }
                    }
                }
            } label: {
                HStack {
                    let current = PermissionMode(rawValue: mode) ?? .default
                    Image(systemName: current.icon).foregroundColor(current.color)
                    Text(current.rawValue)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(Theme.text)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 170)
    }
}

struct OutputStylePicker: View {
    @Binding var style: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Output Style").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            Menu {
                ForEach(OutputStyle.allCases) { s in
                    Button(s.label) { style = s.rawValue }
                }
            } label: {
                Text(style).font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 140)
    }
}

struct NameField: View {
    @Binding var name: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("--name").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "display name", text: $name, monospaced: true)
                .frame(height: 22)
                .padding(.horizontal, 8)
                .background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}

// MARK: - Tools matrix

struct ToolsMatrix: View {
    @Binding var allowed: [String]
    @Binding var disallowed: [String]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4),
                  alignment: .leading, spacing: 4) {
            ForEach(ClaudeTool.allCases) { tool in
                ToolChip(tool: tool, allowed: $allowed, disallowed: $disallowed)
            }
        }
        HStack {
            Button("Clear allow-list") { allowed.removeAll() }
                .font(.system(size: 10))
            Button("Clear deny-list") { disallowed.removeAll() }
                .font(.system(size: 10))
            Spacer()
        }
    }
}

struct ToolChip: View {
    let tool: ClaudeTool
    @Binding var allowed: [String]
    @Binding var disallowed: [String]

    enum State { case neutral, allow, deny }
    private var state: State {
        if disallowed.contains(tool.rawValue) { return .deny }
        if allowed.contains(tool.rawValue) { return .allow }
        return .neutral
    }

    var body: some View {
        Button(action: cycle) {
            HStack(spacing: 4) {
                Image(systemName: tool.icon)
                    .font(.system(size: 9))
                Text(tool.rawValue)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bgColor)
            .foregroundColor(fgColor)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(borderColor, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(.plain)
    }

    private func cycle() {
        switch state {
        case .neutral: allowed.append(tool.rawValue)
        case .allow:
            allowed.removeAll { $0 == tool.rawValue }
            disallowed.append(tool.rawValue)
        case .deny:
            disallowed.removeAll { $0 == tool.rawValue }
        }
    }

    private var bgColor: Color {
        switch state {
        case .allow: return Theme.success.opacity(0.18)
        case .deny: return Theme.error.opacity(0.18)
        case .neutral: return Theme.surfaceBg
        }
    }
    private var fgColor: Color {
        switch state {
        case .allow: return Theme.success
        case .deny: return Theme.error
        case .neutral: return Theme.dimText
        }
    }
    private var borderColor: Color {
        switch state {
        case .allow: return Theme.success.opacity(0.5)
        case .deny: return Theme.error.opacity(0.5)
        case .neutral: return Theme.border
        }
    }
}

// MARK: - Dirs + plugin dirs editors

struct DirsEditor: View {
    @Binding var dirs: [String]
    @Binding var buffer: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                NativeTextField(placeholder: "path", text: $buffer, monospaced: true)
                    .frame(height: 22)
                    .padding(.horizontal, 6)
                    .background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                Button("Browse…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                    if p.runModal() == .OK, let u = p.url { buffer = u.path }
                }
                Button("Add") {
                    let t = buffer.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty && !dirs.contains(t) { dirs.append(t) }
                    buffer = ""
                }
            }
            FlowChips(items: dirs, onRemove: { i in dirs.remove(at: i) })
        }
    }
}

struct PluginDirsEditor: View {
    @Binding var dirs: [String]
    @State private var buffer: String = ""
    var body: some View {
        HStack {
            Text("--plugin-dir").font(Font2.mono11).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "plugin directory", text: $buffer, monospaced: true)
                .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Button("Add") {
                if !buffer.isEmpty { dirs.append(buffer); buffer = "" }
            }
        }
        FlowChips(items: dirs, onRemove: { i in dirs.remove(at: i) })
    }
}

struct FlowChips: View {
    let items: [String]
    let onRemove: (Int) -> Void
    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                HStack(spacing: 3) {
                    Text(item).font(Font2.mono11).foregroundColor(Theme.text)
                    Button(action: { onRemove(i) }) {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
    }
}

/// Simple flow layout for chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, maxX: CGFloat = 0
        for sv in subviews {
            let sz = sv.sizeThatFits(.unspecified)
            if x + sz.width > width { x = 0; y += lineH + spacing; lineH = 0 }
            x += sz.width + spacing
            lineH = max(lineH, sz.height)
            maxX = max(maxX, x)
        }
        return CGSize(width: min(width, maxX), height: y + lineH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = bounds.minX, y: CGFloat = bounds.minY, lineH: CGFloat = 0
        for sv in subviews {
            let sz = sv.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX { x = bounds.minX; y += lineH + spacing; lineH = 0 }
            sv.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            lineH = max(lineH, sz.height)
        }
    }
}

struct SystemPromptEditor: View {
    @Binding var config: SessionConfig
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("--system-prompt (replace)").font(Font2.mono11).foregroundColor(Theme.dimText)
            MultilineComposer(text: $config.systemPromptReplace,
                              placeholder: "replace default system prompt",
                              onSubmit: {})
                .frame(height: 60)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            Text("--append-system-prompt").font(Font2.mono11).foregroundColor(Theme.dimText)
            MultilineComposer(text: $config.systemPromptAppend,
                              placeholder: "appended to default system prompt",
                              onSubmit: {})
                .frame(height: 60)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
        }
    }
}

struct FlagsMatrix: View {
    @Binding var config: SessionConfig
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 2), alignment: .leading, spacing: 4) {
            flagToggle("--ide", $config.ide)
            flagToggle("--bare", $config.bare)
            flagToggle("--worktree", $config.worktree)
            flagToggle("--fork-session", $config.forkSession)
            flagToggle("--tmux", $config.tmux)
            flagToggle("--no-chrome", Binding(
                get: { !config.chrome }, set: { config.chrome = !$0 }))
            flagToggle("--exclude-dynamic-system-prompt-sections", $config.excludeDynamicSystemPromptSections)
            flagToggle("--disable-slash-commands", $config.disableSlashCommands)
            flagToggle("--include-hook-events", $config.includeHookEvents)
            flagToggle("--verbose", $config.verbose)
            flagToggle("--dangerously-skip-permissions", $config.dangerouslySkipPermissions)
        }
    }

    @ViewBuilder func flagToggle(_ label: String, _ b: Binding<Bool>) -> some View {
        HStack(spacing: 4) {
            Toggle(isOn: b) { Text(label).font(Font2.mono11) }
                .toggleStyle(.switch).controlSize(.mini)
            Spacer()
        }
    }
}

struct BudgetEditor: View {
    @Binding var budget: Double
    var body: some View {
        HStack {
            Text("--max-budget-usd").font(Font2.mono11).foregroundColor(Theme.dimText)
            Slider(value: $budget, in: 0...25, step: 0.50)
                .frame(width: 200)
            Text(budget > 0 ? String(format: "$%.2f", budget) : "unlimited")
                .font(Font2.mono11).foregroundColor(budget > 0 ? Theme.warning : Theme.dimText)
            Spacer()
        }
    }
}

struct DebugEditor: View {
    @Binding var config: SessionConfig
    var body: some View {
        HStack {
            Text("-d").font(Font2.mono11).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "filter (e.g. api,hooks)", text: $config.debug, monospaced: true)
                .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Text("--debug-file").font(Font2.mono11).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "/tmp/debug.log", text: $config.debugFile, monospaced: true)
                .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
}

struct BetasEditor: View {
    @Binding var betas: [String]
    @State private var buffer: String = ""
    var body: some View {
        HStack {
            NativeTextField(placeholder: "beta header", text: $buffer, monospaced: true)
                .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Button("Add") {
                let t = buffer.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { betas.append(t); buffer = "" }
            }
        }
        FlowChips(items: betas, onRemove: { i in betas.remove(at: i) })
    }
}

// MARK: - Binding<String?> defaulted helper

extension Binding where Value == String? {
    func defaulted(_ fallback: String) -> Binding<String> {
        Binding<String>(
            get: { self.wrappedValue ?? fallback },
            set: { self.wrappedValue = $0.isEmpty ? nil : $0 }
        )
    }
}
