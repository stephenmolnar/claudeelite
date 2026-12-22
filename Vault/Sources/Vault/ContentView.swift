import SwiftUI
import VaultCore

struct ContentView: View {
    @EnvironmentObject var store: VaultStore
    @EnvironmentObject var health: VaultHealth
    @State private var tab = Demo.tab

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider().background(Theme.border)
            Group {
                switch tab {
                case 0: SecretsView()
                case 1: AuditView()
                case 2: APIView()
                case 3: AppsView()
                case 4: BackupsHealthView()
                default: AboutView()
                }
            }
        }
        .frame(minWidth: 880, minHeight: 600)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            AuditLog.shared.record("app-launch", account: "")
        }
        .onChange(of: tab) { _, newValue in
            let names = ["Secrets", "Audit", "API", "Apps", "Backups", "About"]
            AuditLog.shared.record("tab-switch", account: "", note: names[safe: newValue] ?? "?")
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 20, height: 20)
                Text("Vault")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
            }
            .padding(.horizontal, 14)
            ForEach(Array(["Secrets", "Audit", "API", "Apps", "Backups", "About"].enumerated()), id: \.offset) { idx, name in
                tabBtn(name, idx: idx)
            }
            Spacer()
            // Live daemon health badge — probes the unix socket every 3s
            // with a real client request. NOT "did this process bind the
            // socket"; that was the old misleading semantic.
            healthBadge
                .padding(.horizontal, 12)
        }
        .frame(height: 38)
        .background(Theme.panelBg)
    }

    @ViewBuilder
    private var healthBadge: some View {
        let (color, label, detail): (Color, String, String?) = {
            switch health.state {
            case .online:                  return (Theme.success, "daemon online", "rt \(health.roundTripMs)ms")
            case .degraded(let reason):    return (Theme.warning, "daemon degraded", reason)
            case .offline(let reason):     return (Theme.error, "daemon offline", reason)
            case .unknown:                 return (Theme.dimText, "probing…", nil)
            }
        }()
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(color)
            if let d = detail {
                Text(d)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 240)
            }
        }
        .help(detail ?? "")
    }

    private func tabBtn(_ label: String, idx: Int) -> some View {
        Button(action: { tab = idx }) {
            Text(label)
                .font(.system(size: 11, weight: tab == idx ? .bold : .regular, design: .monospaced))
                .foregroundColor(tab == idx ? Theme.accent : Theme.dimText)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(tab == idx ? Theme.accent.opacity(0.10) : Color.clear)
        }
        .buttonStyle(.plain)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
