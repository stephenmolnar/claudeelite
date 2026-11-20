import SwiftUI
import AppKit
import VaultCore

struct AboutView: View {
    @EnvironmentObject var store: VaultStore
    @State private var confirmWipe = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(Theme.vaultGold.opacity(0.18))
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundColor(Theme.vaultGold)
                    }
                    .frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Vault")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(Theme.text)
                        Text("Credentials manager for Stephen's Swift apps")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                        Text("v1.0  ·  Keychain service: com.stephen.tools")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText.opacity(0.7))
                    }
                    Spacer()
                }

                section(title: "How it works") {
                    bullet("All values live in macOS Data Protection Keychain (encrypted at rest).")
                    bullet("Consumer apps read via Secrets.<key> — no plaintext on disk anywhere.")
                    bullet("Re-builds and re-deploys do NOT trigger keychain prompts.")
                    bullet("Audit log is append-only at ~/Library/Application Support/Vault/audit.jsonl")
                }

                section(title: "Add a new secret to the codebase") {
                    bullet("1. Open Secrets tab → Add custom secret. Pick a camelCase key name.")
                    bullet("2. In your consumer app's Secrets.swift, add: static var <key>: String { KeychainStore.read(account: \"<key>\") ?? \"\" }")
                    bullet("3. Reference it via Secrets.<key>. Done.")
                }

                section(title: "Danger zone") {
                    Button(role: .destructive) {
                        confirmWipe = true
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                            Text("Wipe all secrets from Keychain")
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Theme.error.opacity(0.12))
                        .foregroundColor(Theme.error)
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .alert("Wipe all secrets?", isPresented: $confirmWipe) {
                        Button("Cancel", role: .cancel) {}
                        Button("Wipe", role: .destructive) { store.wipeAll() }
                    } message: {
                        Text("This deletes every secret under com.stephen.tools from the Keychain. All consumer apps will stop working until you re-enter values.")
                    }
                }
            }
            .padding(20)
        }
        .background(Theme.bg)
    }

    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelBg)
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("·").font(.system(size: 11)).foregroundColor(Theme.dimText)
            Text(text).font(.system(size: 11)).foregroundColor(Theme.text.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
