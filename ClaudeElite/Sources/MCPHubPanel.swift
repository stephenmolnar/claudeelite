import SwiftUI
import AppKit

/// The "Guests" nav pane: a live console for ClaudeElite's MCP server.
///   • Guests   — cards for every agent that introduced itself, updating live.
///   • Telemetry — a searchable DB viewer over every MCP action.
///   • Setup    — copy-paste config to connect Cursor / Claude Code / etc.
struct MCPHubPanel: View {
    @Bindable var hub = MCPHub.shared
    @Bindable var server = MCPHubServer.shared
    @State private var tab: Tab = .guests

    enum Tab: String, CaseIterable, Identifiable {
        case install, guests, telemetry, setup
        var id: String { rawValue }
        var label: String {
            switch self {
            case .install: return "Install"
            case .guests: return "Guests"
            case .telemetry: return "Telemetry"
            case .setup: return "Setup"
            }
        }
        var icon: String {
            switch self {
            case .install: return "shippingbox.fill"
            case .guests: return "person.wave.2.fill"
            case .telemetry: return "list.bullet.rectangle"
            case .setup: return "link.badge.plus"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            switch tab {
            case .install:   AgentLaunchpadView()
            case .guests:    GuestsTab(hub: hub)
            case .telemetry: TelemetryTab(hub: hub)
            case .setup:     SetupTab(server: server)
            }
        }
        .background(Theme.bg)
        .onAppear { hub.reload() }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundColor(Theme.claudeOrange)
                Text("Agent Hub").font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                // Server status pill
                HStack(spacing: 4) {
                    Circle().fill(server.isRunning ? Color(hex: "5FB56B") : Theme.error)
                        .frame(width: 7, height: 7)
                        .shadow(color: (server.isRunning ? Color(hex: "5FB56B") : Theme.error).opacity(0.6), radius: 3)
                    Text(server.isRunning ? "MCP :\(server.port)" : "stopped")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Theme.surfaceBg).clipShape(Capsule())

                Spacer()

                stat("\(hub.guests.count)", "guests")
                stat("\(server.connectedClients.count)", "live")
                stat("\(hub.totalActions)", "actions")

                Button { copy(server.baseURL) } label: {
                    HStack(spacing: 3) { Image(systemName: "doc.on.doc"); Text("URL") }
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Theme.claudeOrange.opacity(0.16))
                        .foregroundColor(Theme.claudeOrange)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }

            // Sub-tabs
            HStack(spacing: 4) {
                ForEach(Tab.allCases) { t in
                    Button { tab = t } label: {
                        HStack(spacing: 4) {
                            Image(systemName: t.icon).font(.system(size: 10))
                            Text(t.label).font(.system(size: 11, weight: .semibold))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(tab == t ? Theme.claudeOrange.opacity(0.18) : Theme.surfaceBg)
                        .foregroundColor(tab == t ? Theme.claudeOrange : Theme.dimText)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 0) {
            Text(value).font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Text(label).font(.system(size: 8)).foregroundColor(Theme.dimText)
        }
        .padding(.horizontal, 6)
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

// MARK: - Guests

private struct GuestsTab: View {
    @Bindable var hub: MCPHub
    private let cols = [GridItem(.adaptive(minimum: 240, maximum: 360), spacing: 10)]

    var body: some View {
        if hub.guests.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "person.wave.2")
                    .font(.system(size: 34)).foregroundColor(Theme.dimText.opacity(0.5))
                Text("No guest agents yet")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.dimText)
                Text("Connect an MCP client (Cursor, Claude Code…) and have it call\n`introduce_guest`. It appears here live.")
                    .font(.system(size: 11, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .foregroundColor(Theme.dimText.opacity(0.7))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(hub.guests) { g in GuestCard(guest: g, hub: hub) }
                }
                .padding(12)
            }
        }
    }
}

private struct GuestCard: View {
    let guest: MCPHub.Guest
    @Bindable var hub: MCPHub
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(guest.emoji.isEmpty ? "🤖" : guest.emoji)
                    .font(.system(size: 24))
                    .frame(width: 34, height: 34)
                    .background(guest.color.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    Text(guest.name).font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.text).lineLimit(1)
                    let sub = [guest.vendor, guest.model].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !sub.isEmpty {
                        Text(sub).font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText).lineLimit(1)
                    }
                }
                Spacer()
                statusBadge
            }

            if !guest.kind.isEmpty {
                Text(guest.kind).font(.system(size: 10, weight: .semibold))
                    .foregroundColor(guest.color)
            }
            if !guest.intro.isEmpty {
                Text(guest.intro).font(.system(size: 11))
                    .foregroundColor(Theme.dimText).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !guest.capabilities.isEmpty {
                MCPFlowChips(items: guest.capabilities, color: guest.color)
            }

            HStack(spacing: 10) {
                Label("\(guest.actionCount)", systemImage: "bolt.fill")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Label(guest.client, systemImage: "app.connected.to.app.below.fill")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText).lineLimit(1)
                Spacer()
                Text(mcpRelativeTime(guest.lastSeen))
                    .font(.system(size: 9)).foregroundColor(Theme.dimText.opacity(0.7))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(guest.color.opacity(hovering ? 0.5 : 0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Mark idle") { hub.setStatus(guestId: guest.id, status: "idle") }
            Button("Mark left") { hub.setStatus(guestId: guest.id, status: "left") }
            Divider()
            Button("Remove guest", role: .destructive) { hub.deleteGuest(guest.id) }
        }
    }

    private var statusBadge: some View {
        let (c, label): (Color, String) = {
            switch guest.status {
            case "arriving": return (Color(hex: "E0A84B"), "handshaking")
            case "working":  return (Color(hex: "E0A84B"), "working")
            case "idle":     return (Theme.dimText, "idle")
            case "left":     return (Theme.dimText.opacity(0.6), "left")
            default:          return (Color(hex: "5FB56B"), "active")
            }
        }()
        return HStack(spacing: 3) {
            Circle().fill(c).frame(width: 6, height: 6)
            Text(label).font(.system(size: 9, weight: .semibold))
        }
        .foregroundColor(c)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(c.opacity(0.12)).clipShape(Capsule())
    }
}

private struct MCPFlowChips: View {
    let items: [String]
    let color: Color
    var body: some View {
        // Simple wrapping via lazy hstack rows of up to 3.
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(stride(from: 0, to: items.count, by: 3)), id: \.self) { start in
                HStack(spacing: 4) {
                    ForEach(items[start..<min(start + 3, items.count)], id: \.self) { cap in
                        Text(cap).font(.system(size: 9, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(color.opacity(0.12))
                            .foregroundColor(color)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                }
            }
        }
    }
}

// MARK: - Telemetry (DB viewer)

private struct TelemetryTab: View {
    @Bindable var hub: MCPHub
    @State private var search = ""
    @State private var results: [MCPHub.LogEntry] = []
    @State private var expanded: Set<String> = []

    private var rows: [MCPHub.LogEntry] {
        search.trimmingCharacters(in: .whitespaces).isEmpty ? hub.telemetry : results
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search tool / guest / client / summary / args",
                                text: $search, monospaced: true)
                    .frame(height: 22)
                    .onChange(of: search) { _, q in
                        results = hub.queryTelemetry(search: q, guestId: nil, limit: 500)
                    }
                Text("\(rows.count)").font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Button { hub.reload() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }.buttonStyle(.plain)
                Button(role: .destructive) { hub.clearTelemetry() } label: {
                    Image(systemName: "trash").font(.system(size: 11)).foregroundColor(Theme.error)
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.surfaceBg)
            Divider().overlay(Theme.divider)

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 28)).foregroundColor(Theme.dimText.opacity(0.5))
                    Text("No actions logged yet")
                        .font(.system(size: 12)).foregroundColor(Theme.dimText)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            TelemetryRow(entry: row, expanded: expanded.contains(row.id)) {
                                if expanded.contains(row.id) { expanded.remove(row.id) }
                                else { expanded.insert(row.id) }
                            }
                            Divider().overlay(Theme.divider.opacity(0.5))
                        }
                    }
                }
            }
        }
    }
}

private struct TelemetryRow: View {
    let entry: MCPHub.LogEntry
    let expanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Circle().fill(entry.ok ? Color(hex: "5FB56B") : Theme.error)
                        .frame(width: 6, height: 6)
                    Text(mcpTimeStr(entry.ts))
                        .font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
                        .frame(width: 58, alignment: .leading)
                    Text(entry.tool.isEmpty ? entry.method : entry.tool)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(entry.tool.isEmpty ? Theme.dimText : Theme.claudeOrange)
                        .frame(width: 120, alignment: .leading).lineLimit(1)
                    Text(entry.guestName.isEmpty ? entry.client : entry.guestName)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .frame(width: 110, alignment: .leading).lineLimit(1)
                    Text(entry.summary)
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Text(String(format: "%.0fms", entry.durationMs))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText.opacity(0.7))
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    detail("method", entry.method)
                    if !entry.tool.isEmpty { detail("tool", entry.tool) }
                    detail("client", entry.client)
                    if !entry.guestName.isEmpty { detail("guest", "\(entry.guestName)  (\(entry.guestId))") }
                    if !entry.error.isEmpty { detail("error", entry.error) }
                    Text("arguments").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
                    Text(entry.arguments)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .textSelection(.enabled)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.bg)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
                .background(Theme.surfaceBg)
            }
        }
        .background(expanded ? Theme.surfaceBg : Color.clear)
    }

    private func detail(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(k).font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
                .frame(width: 56, alignment: .leading)
            Text(v).font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.text)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Setup

private struct SetupTab: View {
    @Bindable var server: MCPHubServer

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                block("Endpoint", server.baseURL)
                block("Bearer token (optional on loopback)", server.token)

                section("Cursor — add to ~/.cursor/mcp.json", server.cursorConfigJSON())

                section("Claude Code CLI",
                        "claude mcp add --transport http claudeelite \(server.baseURL) \\\n  --header \"Authorization: Bearer \(server.token)\"")

                section("Smoke test (curl)",
                        """
                        curl -sS \(server.baseURL) \\
                          -H 'Content-Type: application/json' \\
                          -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'
                        """)

                Text("Discovery file: \(DemoMode.displayPath(server.discoveryPath))")
                    .font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func block(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10, weight: .semibold)).foregroundColor(Theme.dimText)
            HStack {
                Text(value).font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer()
                copyBtn(value)
            }
            .padding(8).background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func section(_ label: String, _ code: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.system(size: 10, weight: .semibold)).foregroundColor(Theme.dimText)
                Spacer()
                copyBtn(code)
            }
            Text(code).font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.text).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func copyBtn(_ s: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
        } label: {
            Image(systemName: "doc.on.doc").font(.system(size: 10)).foregroundColor(Theme.claudeOrange)
        }.buttonStyle(.plain)
    }
}

// MARK: - shared

private func mcpRelativeTime(_ date: Date) -> String {
    let s = Date().timeIntervalSince(date)
    if s < 60 { return "just now" }
    if s < 3600 { return "\(Int(s / 60))m ago" }
    if s < 86400 { return "\(Int(s / 3600))h ago" }
    return "\(Int(s / 86400))d ago"
}

private func mcpTimeStr(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: date)
}
