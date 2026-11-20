import SwiftUI
import AppKit

@MainActor
@Observable final class MCPManager {
    static let shared = MCPManager()
    var servers: [MCPServer] = []
    var isRefreshing = false
    var lastError: String = ""

    func refresh() async {
        isRefreshing = true
        // `claude mcp list` reports the real machine's configured servers,
        // which would show up in a demo screenshot. Serve the fictional
        // agency roster instead.
        servers = DemoMode.isActive ? DemoMode.demoMCPServers : await ClaudeCLI.mcpList()
        isRefreshing = false
    }

    func remove(_ name: String) async {
        _ = await ClaudeCLI.mcpRemove(name)
        await refresh()
    }

    /// Launch the CLI's auth flow for a server that needs auth. Best-effort —
    /// we just spawn a fresh `claude --print "authenticate X"` and route its
    /// output back into a one-shot session view.
    func authenticateServer(_ name: String) async -> String {
        let r = try? await ClaudeCLI.run(["mcp", "get", name])
        return r?.stdout ?? ""
    }
}

struct MCPPanel: View {
    @Bindable var mgr = MCPManager.shared
    @State private var showingAdd = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "server.rack").foregroundColor(Theme.claudeOrange)
                Text("MCP servers").font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                if mgr.isRefreshing {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                }
                Button(action: { Task { await mgr.refresh() } }) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }.buttonStyle(.plain)
                Button(action: { showingAdd = true }) {
                    HStack(spacing: 3) { Image(systemName: "plus"); Text("Add") }
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.claudeOrange.opacity(0.18))
                        .foregroundColor(Theme.claudeOrange)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider().overlay(Theme.divider)

            if mgr.servers.isEmpty {
                VStack(spacing: 8) {
                    Text("No MCP servers configured")
                        .foregroundColor(Theme.dimText)
                        .font(.system(size: 11, design: .monospaced))
                    Text("Use `Add` or run `claude mcp add` in a terminal")
                        .foregroundColor(Theme.dimText.opacity(0.7))
                        .font(.system(size: 10))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(mgr.servers) { s in MCPServerRow(server: s) }
                    }.padding(6)
                }
            }
        }
        .background(Theme.bg)
        .task { await mgr.refresh() }
        .sheet(isPresented: $showingAdd) {
            MCPAddSheet(isPresented: $showingAdd)
        }
    }
}

struct MCPServerRow: View {
    let server: MCPServer
    @State private var expanded = false
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { withAnimation { expanded.toggle() } }) {
                HStack(spacing: 8) {
                    Circle().fill(server.status.color).frame(width: 8, height: 8)
                        .shadow(color: server.status.color.opacity(0.6), radius: 3)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(server.name).font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.text)
                            Text(server.transport).font(.system(size: 9))
                                .foregroundColor(Theme.dimText)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Theme.cardBg).clipShape(RoundedRectangle(cornerRadius: 2))
                        }
                        Text(server.url).font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Text(server.status.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(server.status.color)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9)).foregroundColor(Theme.dimText)
                }
                .padding(8)
            }.buttonStyle(.plain)
            .background(hovering ? Theme.cardBg : Theme.surfaceBg)
            .onHover { hovering = $0 }

            if expanded {
                Divider().overlay(Theme.divider)
                HStack(spacing: 6) {
                    if server.status == .needsAuth {
                        Button {
                            if let url = URL(string: server.url.replacingOccurrences(of: "/mcp/v1", with: "")) {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label("Authenticate", systemImage: "key.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Theme.warning.opacity(0.2))
                                .foregroundColor(Theme.warning)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }.buttonStyle(.plain)
                    }
                    Button {
                        Task { _ = await MCPManager.shared.authenticateServer(server.name) }
                    } label: {
                        Label("claude mcp get", systemImage: "info.circle")
                            .font(.system(size: 10))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.cardBg)
                            .foregroundColor(Theme.text)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                    Spacer()
                    Button {
                        Task { await MCPManager.shared.remove(server.name) }
                    } label: {
                        Label("Remove", systemImage: "trash")
                            .font(.system(size: 10))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.error.opacity(0.15))
                            .foregroundColor(Theme.error)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                }
                .padding(8)
                .background(Theme.surfaceBg)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct MCPAddSheet: View {
    @Binding var isPresented: Bool
    @State private var kind: Kind = .http
    @State private var name: String = ""
    @State private var urlStr: String = ""
    @State private var commandStr: String = ""
    @State private var headers: String = ""
    @State private var envPairs: String = ""
    @State private var result: String = ""

    enum Kind: String, CaseIterable, Identifiable { case http, stdio, sse; var id: String { rawValue } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Add MCP server")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                Spacer()
                Button("Close") { isPresented = false }.keyboardShortcut(.escape, modifiers: [])
            }
            Picker("Transport", selection: $kind) {
                ForEach(Kind.allCases) { k in Text(k.rawValue.uppercased()).tag(k) }
            }.pickerStyle(.segmented)

            labeled("Name") {
                NativeTextField(placeholder: "my-server", text: $name, monospaced: true)
                    .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
            }

            if kind == .http || kind == .sse {
                labeled("URL") {
                    NativeTextField(placeholder: "https://mcp.example.com/mcp", text: $urlStr, monospaced: true)
                        .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
                }
                labeled("Headers (one per line)") {
                    MultilineComposer(text: $headers, placeholder: "Authorization: Bearer …", onSubmit: {})
                        .frame(height: 70).background(Theme.surfaceBg)
                }
            } else {
                labeled("Command") {
                    NativeTextField(placeholder: "npx my-mcp-server", text: $commandStr, monospaced: true)
                        .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
                }
                labeled("Env (KEY=VALUE one per line)") {
                    MultilineComposer(text: $envPairs, placeholder: "API_KEY=xxx", onSubmit: {})
                        .frame(height: 60).background(Theme.surfaceBg)
                }
            }

            HStack {
                Spacer()
                Button("Add") { Task { await performAdd() } }
                    .keyboardShortcut(.defaultAction)
            }

            if !result.isEmpty {
                ScrollView {
                    Text(result).font(Font2.mono11).textSelection(.enabled)
                }.frame(maxHeight: 120).background(Theme.surfaceBg)
            }
        }
        .padding(14)
        .frame(width: 560)
        .background(Theme.bg)
    }

    @ViewBuilder private func labeled<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(Font2.mono11).foregroundColor(Theme.dimText)
            content()
        }
    }

    private func performAdd() async {
        var args: [String] = ["mcp", "add"]
        switch kind {
        case .http:
            args += ["--transport", "http"]
            for h in headers.split(separator: "\n") where !h.isEmpty {
                args += ["--header", String(h)]
            }
            args += [name, urlStr]
        case .sse:
            args += ["--transport", "sse"]
            args += [name, urlStr]
        case .stdio:
            for kv in envPairs.split(separator: "\n") where !kv.isEmpty {
                args += ["-e", String(kv)]
            }
            args += [name, "--"]
            args += commandStr.split(separator: " ").map(String.init)
        }
        let r = try? await ClaudeCLI.run(args, timeout: 30)
        result = (r?.stdout ?? "") + "\n" + (r?.stderr ?? "")
        await MCPManager.shared.refresh()
    }
}
