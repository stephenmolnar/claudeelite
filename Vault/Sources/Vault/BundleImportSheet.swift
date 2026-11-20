import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VaultCore

struct BundleImportSheet: View {
    @EnvironmentObject var store: VaultStore
    @Environment(\.dismiss) private var dismiss

    @State private var fileURL: URL? = nil
    @State private var fileData: Data? = nil
    @State private var passphrase: String = ""
    @State private var preview: [SecretBundle.Item] = []
    @State private var selected: Set<String> = []
    @State private var overwriteExisting: Bool = false
    @State private var error: String? = nil
    @State private var working = false
    @State private var unlocked = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if !unlocked {
                pickerStep
            } else {
                previewStep
            }
            footer
        }
        .frame(width: 520, height: 560)
        .background(Theme.bg)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down.fill").foregroundColor(Theme.accent)
            Text(unlocked ? "Choose secrets to import" : "Import encrypted bundle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.text)
            Spacer()
            if unlocked {
                Button(action: { selected = Set(preview.map { $0.account }) }) {
                    Text("All").font(.system(size: 11)).foregroundColor(Theme.accent)
                }.buttonStyle(.plain)
                Button(action: { selected.removeAll() }) {
                    Text("None").font(.system(size: 11)).foregroundColor(Theme.dimText)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var pickerStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button(action: pickFile) {
                    Label("Choose .\(SecretBundle.fileExtension) file…", systemImage: "doc.badge.plus")
                }
                if let url = fileURL {
                    Text(url.lastPathComponent)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Passphrase").font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.dimText)
                SecureField("Passphrase used to encrypt", text: $passphrase)
                    .textFieldStyle(.roundedBorder)
            }
            Spacer()
        }
        .padding(14)
    }

    private var previewStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(preview, id: \.account) { item in
                        row(item: item)
                    }
                }
                .padding(10)
            }
            HStack {
                Toggle("Overwrite existing values", isOn: $overwriteExisting)
                    .font(.system(size: 11)).foregroundColor(Theme.text)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Theme.panelBg)
        }
    }

    private func row(item: SecretBundle.Item) -> some View {
        let key = item.account
        let isOn = selected.contains(key)
        let existing = !(store.values[key] ?? "").isEmpty
        let display = SecretCatalog.all.first { $0.key == key }?.displayName ?? key
        return Button(action: {
            if isOn { selected.remove(key) } else { selected.insert(key) }
        }) {
            HStack(spacing: 10) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .foregroundColor(isOn ? Theme.accent : Theme.dimText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(display).font(.system(size: 12, weight: .medium)).foregroundColor(Theme.text)
                    Text(key).font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText.opacity(0.6))
                }
                Spacer()
                if existing {
                    Text(overwriteExisting ? "will overwrite" : "exists — skip")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(overwriteExisting ? Theme.warning.opacity(0.18) : Theme.dimText.opacity(0.15))
                        .foregroundColor(overwriteExisting ? Theme.warning : Theme.dimText)
                        .cornerRadius(4)
                } else {
                    Text("new")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.success.opacity(0.18))
                        .foregroundColor(Theme.success)
                        .cornerRadius(4)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(isOn ? Theme.cardBg : Color.clear)
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack {
            if let error { Text(error).font(.system(size: 11)).foregroundColor(Theme.error) }
            Spacer()
            Button("Cancel") { dismiss() }
            if unlocked {
                Button("Import \(selected.count)") { runImport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || working)
            } else {
                Button("Unlock") { runUnlock() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(fileData == nil || passphrase.isEmpty || working)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.panelBg)
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.title = "Open encrypted secrets bundle"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let ut = UTType(filenameExtension: SecretBundle.fileExtension) {
            panel.allowedContentTypes = [ut]
        }
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            fileURL = url
            fileData = try? Data(contentsOf: url)
            error = nil
        }
    }

    private func runUnlock() {
        guard let data = fileData else { return }
        working = true
        error = nil
        do {
            let items = try SecretBundle.decrypt(data: data, passphrase: passphrase)
            preview = items
            selected = Set(items.map { $0.account })
            unlocked = true
        } catch {
            self.error = error.localizedDescription
        }
        working = false
    }

    private func runImport() {
        working = true
        var imported = 0
        var skipped = 0
        for item in preview where selected.contains(item.account) {
            let existing = !(store.values[item.account] ?? "").isEmpty
            if existing && !overwriteExisting { skipped += 1; continue }
            store.save(account: item.account, value: item.value, note: "imported from bundle")
            imported += 1
        }
        AuditLog.shared.record("import", account: "bundle", note: "\(imported) imported, \(skipped) skipped")
        store.lastImportSummary = "Imported \(imported) secret\(imported == 1 ? "" : "s")\(skipped > 0 ? " (\(skipped) skipped)" : "")"
        working = false
        dismiss()
    }
}
