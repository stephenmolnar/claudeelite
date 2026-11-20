import SwiftUI
import VaultCore
import AppKit

/// Server tab — live monitoring of the local Unix-domain-socket secret
/// server. Shows socket path, active sessions, total requests + rejections,
/// inventory size, and a live tail of recent vault activity.
struct APIView: View {
    // GUI no longer runs its own server — read the shared instance directly
    // for the inventory hash + counters it still exposes (populated when
    // the GUI did the inventory load, which still happens via VaultStore).
    // The badge in this tab is now driven by VaultHealth (live socket probe).
    @EnvironmentObject var health: VaultHealth
    @StateObject private var server = SocketServer.shared
    @StateObject private var log = AuditLog.shared

    private var serverEntries: [AuditEntry] {
        log.entries.filter {
            $0.action == "read"
            || $0.action == "enroll"
            || $0.action.hasPrefix("reject-")
            || $0.action == "rate-limited"
            || $0.action == "server-started"
            || $0.action == "read-miss"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                serverPanel
                statRow
                sparkline
                actionBreakdown
                liveTail
                clientBreakdown
            }
            .padding(14)
        }
        .background(Theme.bg)
    }

    // MARK: - Server status panel

    private var serverPanel: some View {
        let online = (health.state == .online)
        let degraded: Bool = { if case .degraded = health.state { return true } else { return false } }()
        let statusColor = online ? Theme.success : (degraded ? Theme.warning : Theme.error)
        let statusLabel: String = {
            switch health.state {
            case .online:               return "daemon online"
            case .degraded(let r):      return "daemon degraded — \(r)"
            case .offline(let r):       return "daemon offline — \(r)"
            case .unknown:              return "probing daemon…"
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(statusColor.opacity(0.2))
                    Image(systemName: online ? "bolt.fill" : "bolt.slash.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(statusColor)
                }
                .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Vault Secret Server")
                        .font(.system(size: 14, weight: .bold)).foregroundColor(Theme.text)
                    HStack(spacing: 6) {
                        Text(statusLabel)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(statusColor)
                        Text("·").foregroundColor(Theme.dimText)
                        Text(server.socketPath)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1).truncationMode(.head)
                    }
                    if !server.inventoryHashHex.isEmpty {
                        HStack(spacing: 4) {
                            Text("INVENTORY")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                            Text("sha256:\(String(server.inventoryHashHex.prefix(16)))…")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(Theme.dimText.opacity(0.8))
                                .help("Full hash: \(server.inventoryHashHex)")
                        }
                    }
                }
                Spacer()
                if let err = server.lastError {
                    Text(err).font(.system(size: 10)).foregroundColor(Theme.error).lineLimit(2)
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .cornerRadius(8)
    }

    // MARK: - Stats

    private var statRow: some View {
        HStack(spacing: 8) {
            statCard("REQUESTS", value: "\(server.requestCount)", icon: "tray.full", color: Theme.accent)
            statCard("SESSIONS", value: "\(server.sessionCount)", icon: "key", color: Theme.info)
            statCard("REJECTIONS", value: "\(server.rejectionCount)", icon: "exclamationmark.triangle", color: Theme.error)
            statCard("APPS", value: "\(server.inventoryAppCount)", icon: "app.badge", color: Theme.warning)
        }
    }

    private func statCard(_ label: String, value: String, icon: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 14)).foregroundColor(color)
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                Text(value).font(.system(size: 14, weight: .semibold, design: .monospaced)).foregroundColor(Theme.text)
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Theme.cardBg)
        .cornerRadius(6)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .frame(maxWidth: .infinity)
    }

    // MARK: - Sparkline

    private var sparkline: some View {
        let buckets = bucketLastHour()
        let maxV = max(buckets.max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("REQUESTS / MIN — LAST 60 MIN")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Spacer()
                Text("peak \(maxV)/min")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText.opacity(0.7))
            }
            GeometryReader { geo in
                let w = geo.size.width / CGFloat(buckets.count)
                HStack(alignment: .bottom, spacing: 1) {
                    ForEach(0..<buckets.count, id: \.self) { i in
                        let v = buckets[i]
                        let h = max(2, CGFloat(v) / CGFloat(maxV) * geo.size.height)
                        Rectangle()
                            .fill(v == 0 ? Theme.dimText.opacity(0.15) : Theme.accent.opacity(0.65))
                            .frame(width: w - 1, height: h)
                            .help("\(60 - i)m ago: \(v) req")
                    }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .frame(height: 60)
            .padding(.horizontal, 4)
            .background(Theme.cardBg)
            .cornerRadius(4)
        }
        .padding(12)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .cornerRadius(8)
    }

    private func bucketLastHour() -> [Int] {
        var buckets = Array(repeating: 0, count: 60)
        let now = Date()
        for e in serverEntries {
            let mins = Int(now.timeIntervalSince(e.timestamp) / 60)
            if mins < 60 && mins >= 0 {
                buckets[59 - mins] += 1
            }
        }
        return buckets
    }

    // MARK: - Action breakdown

    private var actionBreakdown: some View {
        let counts = actionCounts()
        let total = max(counts.values.reduce(0, +), 1)
        return VStack(alignment: .leading, spacing: 6) {
            Text("ACTIONS")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            if counts.isEmpty {
                Text("(no requests yet — connect a vault client)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText.opacity(0.6))
                    .padding(8)
            } else {
                ForEach(counts.sorted(by: { $0.value > $1.value }), id: \.key) { kv in
                    HStack(spacing: 8) {
                        Text(kv.key)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.text)
                            .frame(width: 220, alignment: .leading)
                        GeometryReader { geo in
                            let pct = CGFloat(kv.value) / CGFloat(total)
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Theme.cardBg).cornerRadius(2)
                                Rectangle()
                                    .fill(Theme.accent.opacity(0.7))
                                    .frame(width: geo.size.width * pct)
                                    .cornerRadius(2)
                            }
                        }
                        .frame(height: 12)
                        Text("\(kv.value)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .cornerRadius(8)
    }

    private func actionCounts() -> [String: Int] {
        var out: [String: Int] = [:]
        for e in serverEntries {
            out[e.action, default: 0] += 1
        }
        return out
    }

    // MARK: - Live tail

    private var liveTail: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("LIVE TAIL — RECENT 15")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(serverEntries.prefix(15).enumerated()), id: \.offset) { _, e in
                    HStack(spacing: 8) {
                        Text(formatTime(e.timestamp))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .frame(width: 65, alignment: .leading)
                        Text(e.action)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(actionColor(e.action))
                            .frame(width: 110, alignment: .leading)
                        Text(e.account)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.text.opacity(0.85))
                            .frame(width: 140, alignment: .leading)
                            .lineLimit(1).truncationMode(.tail)
                        Text(e.note ?? "")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(e.app)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText.opacity(0.7))
                            .frame(width: 140, alignment: .trailing)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.cardBg.opacity(0.4))
                    .cornerRadius(3)
                }
                if serverEntries.isEmpty {
                    Text("(no requests received yet)")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText.opacity(0.6))
                        .padding(8)
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .cornerRadius(8)
    }

    // MARK: - Client breakdown

    private var clientBreakdown: some View {
        let clients = uniqueClients
        return VStack(alignment: .leading, spacing: 6) {
            Text("CLIENT BUNDLES")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            if clients.isEmpty {
                Text("(no client bundles yet)")
                    .font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
                    .padding(8)
            } else {
                ForEach(clients.sorted(by: { $0.value > $1.value }), id: \.key) { kv in
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 11)).foregroundColor(Theme.accent)
                        Text(kv.key)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.text)
                        Spacer()
                        Text("\(kv.value) requests")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.cardBg.opacity(0.4))
                    .cornerRadius(4)
                }
            }
        }
        .padding(12)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .cornerRadius(8)
    }

    private var uniqueClients: [String: Int] {
        var out: [String: Int] = [:]
        for e in serverEntries where !e.app.isEmpty && e.app != "Vault" {
            out[e.app, default: 0] += 1
        }
        return out
    }

    // MARK: - Helpers

    private func formatTime(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    private func actionColor(_ action: String) -> Color {
        if action == "read" { return Theme.success }
        if action == "enroll" { return Theme.info }
        if action == "read-miss" { return Theme.warning }
        if action.hasPrefix("reject-") || action == "rate-limited" { return Theme.error }
        if action == "server-started" { return Theme.accent }
        return Theme.dimText
    }
}
