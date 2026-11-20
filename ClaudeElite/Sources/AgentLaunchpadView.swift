import SwiftUI
import AppKit

/// The "Install" sub-tab — a reusable catalog of installable CLI agents.
/// Built-ins are seeds; the operator can add/edit/duplicate/remove any agent.
struct AgentLaunchpadView: View {
    @Bindable var pad = AgentLaunchpad.shared
    @State private var editing: AgentLaunchpad.CatalogAgent?
    private let cols = [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 12)]

    var body: some View {
        ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Install any CLI agent, then connect it over MCP — no terminal required.")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                        Spacer()
                        if pad.detecting { ProgressView().controlSize(.small).scaleEffect(0.7) }
                        Button { editing = pad.newDraft() } label: {
                            HStack(spacing: 3) { Image(systemName: "plus"); Text("Add Agent") }
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Theme.claudeOrange.opacity(0.18))
                                .foregroundColor(Theme.claudeOrange)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain)
                        Button { Task { await pad.detectAll() } } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 11))
                        }.buttonStyle(.plain)
                    }
                    LazyVGrid(columns: cols, spacing: 12) {
                        ForEach(pad.agents) { a in
                            AgentLaunchCard(agent: a, pad: pad, onEdit: { editing = $0 })
                        }
                    }
                }
                .padding(14)
            }

            if pad.consoleAgentId != nil {
                InstallConsole(pad: pad).transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: pad.consoleAgentId)
        .sheet(item: $editing) { a in
            AgentEditorSheet(draft: a, pad: pad) { editing = nil }
        }
    }
}

private struct AgentLaunchCard: View {
    let agent: AgentLaunchpad.CatalogAgent
    @Bindable var pad: AgentLaunchpad
    var onEdit: (AgentLaunchpad.CatalogAgent) -> Void
    @State private var hovering = false

    private var state: AgentLaunchpad.InstallState { pad.states[agent.id] ?? .init() }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 9) {
                Text(agent.emoji.isEmpty ? "🤖" : agent.emoji).font(.system(size: 26))
                    .frame(width: 38, height: 38)
                    .background(agent.color.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.name.isEmpty ? "(unnamed)" : agent.name)
                        .font(.system(size: 14, weight: .bold)).foregroundColor(Theme.text)
                    Text(agent.vendor.isEmpty ? (agent.builtin ? "built-in" : "custom") : agent.vendor)
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.dimText)
                }
                Spacer()
                installBadge
            }

            if !agent.blurb.isEmpty {
                Text(agent.blurb).font(.system(size: 11)).foregroundColor(Theme.dimText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                Text("$").font(.system(size: 10, design: .monospaced)).foregroundColor(agent.color)
                Text(agent.installCommand.isEmpty ? "no install command" : agent.installCommand)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.bg).clipShape(RoundedRectangle(cornerRadius: 5))

            HStack(spacing: 6) {
                Button { pad.install(agent) } label: {
                    Label(state.installed ? "Reinstall" : "Install", systemImage: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(agent.color.opacity(0.18)).foregroundColor(agent.color)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }.buttonStyle(.plain).disabled(pad.isRunning || agent.installCommand.isEmpty)

                Button { pad.connect(agent) } label: {
                    Label(state.connected ? "Reconnect" : "Connect MCP",
                          systemImage: state.connected ? "checkmark.circle.fill" : "link")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(state.connected ? Color(hex: "5FB56B").opacity(0.18) : Theme.surfaceBg)
                        .foregroundColor(state.connected ? Color(hex: "5FB56B") : Theme.text)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }.buttonStyle(.plain).disabled(!state.installed || pad.isRunning)

                Spacer()

                Menu {
                    Button("Edit") { onEdit(agent) }
                    Button("Duplicate") { onEdit(pad.duplicate(agent)) }
                    if !agent.docsURL.isEmpty { Button("Open docs") { pad.openAgent(agent) } }
                    if agent.builtin {
                        Button("Reset to default") { pad.resetBuiltin(agent) }
                    } else {
                        Divider()
                        Button("Delete", role: .destructive) { pad.delete(agent) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 13)).foregroundColor(Theme.dimText)
                }.buttonStyle(.plain).frame(width: 22)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(agent.color.opacity(hovering ? 0.5 : 0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .onHover { hovering = $0 }
    }

    private var installBadge: some View {
        Group {
            if state.installed {
                badge(Color(hex: "5FB56B"), "checkmark.seal.fill", state.version.isEmpty ? "installed" : state.version)
            } else {
                badge(Theme.dimText, "circle.dashed", "not installed")
            }
        }
    }

    private func badge(_ c: Color, _ icon: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text(label).font(.system(size: 9, weight: .semibold)).lineLimit(1)
        }
        .foregroundColor(c)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(c.opacity(0.12)).clipShape(Capsule())
    }
}

// MARK: - Editor sheet (add / edit any agent)

private struct AgentEditorSheet: View {
    @State var draft: AgentLaunchpad.CatalogAgent
    @Bindable var pad: AgentLaunchpad
    var onClose: () -> Void

    private let kinds = ["file", "command", "copy"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(draft.builtin ? "Edit \(draft.name)" : (draft.name.isEmpty ? "Add Agent" : "Edit \(draft.name)"))
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                Spacer()
                Button("Cancel") { onClose() }.keyboardShortcut(.escape, modifiers: [])
            }
            .padding(14)
            Divider().overlay(Theme.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        field("Name", $draft.name, "Cursor")
                        field("Emoji", $draft.emoji, "🤖", fixed: 64)
                    }
                    HStack(spacing: 10) {
                        field("Vendor", $draft.vendor, "Cursor")
                        field("Accent hex", $draft.colorHex, "3B82F6", mono: true)
                    }
                    field("Blurb", $draft.blurb, "One-line description")

                    group("Install") {
                        field("Install command (shell)", $draft.installCommand,
                              "curl https://example.com/install | bash", mono: true)
                    }

                    group("Detect") {
                        HStack(spacing: 10) {
                            field("Binary (command -v)", $draft.bin, "agent-cli", mono: true)
                            field("Version flag", $draft.versionFlag, "--version", mono: true)
                        }
                        field("App path (optional)", Binding(
                            get: { draft.appPath ?? "" },
                            set: { draft.appPath = $0.isEmpty ? nil : $0 }),
                              "/Applications/Foo.app", mono: true)
                    }

                    group("Connect to MCP") {
                        Picker("Method", selection: $draft.connectKind) {
                            Text("Write config file").tag("file")
                            Text("Run command").tag("command")
                            Text("Copy config").tag("copy")
                        }.pickerStyle(.segmented).labelsHidden()

                        if draft.connectKind == "file" {
                            field("Config file path", Binding(
                                get: { draft.connectFile ?? "" },
                                set: { draft.connectFile = $0 }),
                                  "~/.cursor/mcp.json", mono: true)
                            HStack(spacing: 8) {
                                Text("URL key").font(Font2.mono11).foregroundColor(Theme.dimText)
                                Picker("", selection: Binding(
                                    get: { draft.connectKey ?? "url" },
                                    set: { draft.connectKey = $0 })) {
                                    Text("url").tag("url")
                                    Text("httpUrl").tag("httpUrl")
                                }.pickerStyle(.segmented).labelsHidden().frame(width: 160)
                            }
                            Text("Merges `mcpServers.claudeelite` into the file (creates it if missing).")
                                .font(.system(size: 9)).foregroundColor(Theme.dimText)
                        } else if draft.connectKind == "command" {
                            field("Connect command", Binding(
                                get: { draft.connectCommand ?? "" },
                                set: { draft.connectCommand = $0 }),
                                  "agent mcp add claudeelite {{url}}", mono: true)
                            Text("Templated: `{{url}}` → \(pad.serverURL), `{{token}}` → the bearer token.")
                                .font(.system(size: 9)).foregroundColor(Theme.dimText)
                        } else {
                            Text("Copies the JSON config block to the clipboard for manual paste.")
                                .font(.system(size: 9)).foregroundColor(Theme.dimText)
                        }
                    }

                    field("Docs URL (optional)", $draft.docsURL, "https://…", mono: true)
                }
                .padding(14)
            }

            Divider().overlay(Theme.divider)
            HStack {
                if !draft.builtin && pad.agent(draft.id) != nil {
                    Button(role: .destructive) { pad.delete(draft); onClose() } label: {
                        Label("Delete", systemImage: "trash").foregroundColor(Theme.error)
                    }.buttonStyle(.plain)
                }
                Spacer()
                Button("Save") {
                    var a = draft
                    if a.name.trimmingCharacters(in: .whitespaces).isEmpty { a.name = "Untitled agent" }
                    pad.addOrUpdate(a)
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.installCommand.isEmpty && draft.bin.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 620, height: 640)
        .background(Theme.bg)
    }

    @ViewBuilder
    private func field(_ label: String, _ text: Binding<String>, _ placeholder: String,
                       fixed: CGFloat? = nil, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(Font2.mono11).foregroundColor(Theme.dimText).lineLimit(1)
            NativeTextField(placeholder: placeholder, text: text, monospaced: mono)
                .frame(height: 24).frame(maxWidth: .infinity)
                .padding(.horizontal, 6).background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .frame(maxWidth: fixed ?? .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func group<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.system(size: 9, weight: .bold)).foregroundColor(Theme.claudeOrange.opacity(0.8))
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceBg.opacity(0.4))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Streaming install console

private struct InstallConsole: View {
    @Bindable var pad: AgentLaunchpad

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(Color(hex: "FF5F56")).frame(width: 11, height: 11)
                Circle().fill(Color(hex: "FFBD2E")).frame(width: 11, height: 11)
                Circle().fill(Color(hex: "27C93F")).frame(width: 11, height: 11)
                Text(pad.consoleTitle)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: "9FEFA0")).padding(.leading, 6)
                Spacer()
                if pad.isRunning {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                    Text("running…").font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.dimText)
                } else if let code = pad.lastExit {
                    Text(code == 0 ? "✓ done" : "exit \(code)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(code == 0 ? Color(hex: "27C93F") : Color(hex: "FF5F56"))
                }
                Button { pad.dismissConsole() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundColor(Theme.dimText)
                }.buttonStyle(.plain)
            }
            .padding(10).background(Color(hex: "1A1B1E"))

            ScrollViewReader { proxy in
                ScrollView {
                    Text(pad.consoleText.isEmpty ? " " : pad.consoleText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(hex: "C8F7C5"))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).id("end")
                }
                .background(Color(hex: "0C0D0F"))
                .onChange(of: pad.consoleText) { _, _ in
                    withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .frame(width: 720, height: 440)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 30)
    }
}
