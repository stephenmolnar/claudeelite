import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VaultCore

struct BundleExportSheet: View {
    @EnvironmentObject var store: VaultStore
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<String> = []
    @State private var passphrase: String = ""
    @State private var passphraseConfirm: String = ""
    @State private var error: String? = nil
    @State private var working = false

    private var availableAccounts: [(key: String, label: String)] {
        let cataloged = SecretCatalog.all.map { ($0.key, $0.displayName) }
        let cataloguedKeys = Set(cataloged.map { $0.0 })
        let extras: [(String, String)] = store.values.keys
            .filter { !cataloguedKeys.contains($0) && !(store.values[$0] ?? "").isEmpty }
            .sorted()
            .map { ($0, $0) }
        let cataloguedNonEmpty = cataloged.filter { !(store.values[$0.0] ?? "").isEmpty }
        return (cataloguedNonEmpty + extras).map { (key: $0.0, label: $0.1) }
    }

    private var canExport: Bool {
        !selected.isEmpty
            && passphrase.count >= 8
            && passphrase == passphraseConfirm
            && !working
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            list
            Divider().background(Theme.border)
            passphraseFields
            footer
        }
        .frame(width: 520, height: 560)
        .background(Theme.bg)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.doc.fill").foregroundColor(Theme.vaultGold)
            Text("Export encrypted bundle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.text)
            Spacer()
            Button(action: { selected = Set(availableAccounts.map { $0.key }) }) {
                Text("All").font(.system(size: 11)).foregroundColor(Theme.accent)
            }.buttonStyle(.plain)
            Button(action: { selected.removeAll() }) {
                Text("None").font(.system(size: 11)).foregroundColor(Theme.dimText)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(availableAccounts, id: \.key) { entry in
                    row(key: entry.key, label: entry.label)
                }
                if availableAccounts.isEmpty {
                    Text("No populated secrets to export.")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                        .padding(20)
                }
            }
            .padding(10)
        }
    }

    private func row(key: String, label: String) -> some View {
        let isOn = selected.contains(key)
        return Button(action: {
            if isOn { selected.remove(key) } else { selected.insert(key) }
        }) {
            HStack(spacing: 10) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .foregroundColor(isOn ? Theme.accent : Theme.dimText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.system(size: 12, weight: .medium)).foregroundColor(Theme.text)
                    Text(key).font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText.opacity(0.6))
                }
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(isOn ? Theme.cardBg : Color.clear)
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }

    private var passphraseFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Passphrase")
                .font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.dimText)
            SecureField("At least 8 characters", text: $passphrase)
                .textFieldStyle(.roundedBorder)
            SecureField("Confirm", text: $passphraseConfirm)
                .textFieldStyle(.roundedBorder)
            if !passphrase.isEmpty && passphrase != passphraseConfirm {
                Text("Passphrases do not match").font(.system(size: 10)).foregroundColor(Theme.error)
            } else if !passphrase.isEmpty && passphrase.count < 8 {
                Text("Passphrase must be at least 8 characters").font(.system(size: 10)).foregroundColor(Theme.warning)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var footer: some View {
        HStack {
            if let error { Text(error).font(.system(size: 11)).foregroundColor(Theme.error) }
            Spacer()
            Button("Cancel") { dismiss() }
            Button("Export…") { runExport() }
                .keyboardShortcut(.defaultAction)
                .disabled(!canExport)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.panelBg)
    }

    private func runExport() {
        working = true
        error = nil
        let items: [SecretBundle.Item] = selected.compactMap { key in
            let v = store.values[key] ?? ""
            return v.isEmpty ? nil : SecretBundle.Item(account: key, value: v)
        }
        do {
            let blob = try SecretBundle.encrypt(items: items, passphrase: passphrase)
            let panel = NSSavePanel()
            panel.title = "Save encrypted secrets bundle"
            panel.nameFieldStringValue = "vault-secrets-\(stamp()).\(SecretBundle.fileExtension)"
            if let ut = UTType(filenameExtension: SecretBundle.fileExtension) {
                panel.allowedContentTypes = [ut]
            }
            panel.begin { resp in
                defer { working = false }
                guard resp == .OK, let url = panel.url else { return }
                do {
                    try blob.write(to: url)
                    AuditLog.shared.record("export", account: "bundle", note: "\(items.count) items → \(url.lastPathComponent)")
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } catch {
            working = false
            self.error = error.localizedDescription
        }
    }

    private func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}
