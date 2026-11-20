import SwiftUI
import VaultCore
import AppKit
import UniformTypeIdentifiers

struct SecretsView: View {
    @EnvironmentObject var store: VaultStore
    @State private var revealed: Set<String> = []
    @State private var editing: SecretEntry? = nil
    @State private var addNew = false
    @State private var exportSheet = false
    @State private var importSheet = false
    @State private var copyToast: String? = nil
    @State private var query = ""

    /// Inline test now — delegates to VaultStore so the result is persisted
    /// to UserDefaults and the per-row health badge updates the same way
    /// the background sweep would.
    private func testInline(entry: SecretEntry) async {
        await store.recordValidation(account: entry.key)
    }

    /// Banner shown above the list when ≥1 secret has failed its last
    /// probe ≥3 times consecutively. Surfaces rotation work that's overdue.
    private var failingCount: Int {
        store.health.values.filter { $0.lastResult == .bad && $0.consecutiveFailures >= 3 }.count
    }

    /// Catalog entries plus any keychain secret the catalog doesn't know
    /// (added via "Add custom" or approved from another app).
    var allEntries: [SecretEntry] {
        let known = Set(SecretCatalog.all.map(\.key))
        let extra = store.values.keys.filter { !known.contains($0) && !(store.values[$0] ?? "").isEmpty }.sorted()
        return SecretCatalog.all + extra.map {
            SecretEntry(id: $0, key: $0, displayName: $0, issuer: "", issuerURL: nil,
                        kind: .apiKey, description: "Stored secret (not in the inventory catalog).")
        }
    }

    var filtered: [SecretEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return allEntries }
        return allEntries.filter {
            $0.key.lowercased().contains(q)
                || $0.displayName.lowercased().contains(q)
                || $0.issuer.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            failingBanner
            PendingSection()
            searchBar
            Divider().background(Theme.border)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(filtered) { entry in
                        row(entry)
                    }
                    if filtered.isEmpty {
                        Text("No secrets match \"\(query)\"")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                            .padding(20)
                    }
                    addCustomRow
                }
                .padding(12)
            }
        }
        .background(Theme.bg)
        .sheet(item: $editing) { entry in
            EditSheet(entry: entry).environmentObject(store)
        }
        .sheet(isPresented: $addNew) {
            AddCustomSheet().environmentObject(store)
        }
        .sheet(isPresented: $exportSheet) {
            BundleExportSheet().environmentObject(store)
        }
        .sheet(isPresented: $importSheet) {
            BundleImportSheet().environmentObject(store)
        }
        .overlay(alignment: .bottom) {
            if let msg = copyToast {
                Text(msg)
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.cardBg).foregroundColor(Theme.text)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.accent, lineWidth: 1))
                    .cornerRadius(8)
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill")
                .font(.system(size: 14)).foregroundColor(Theme.vaultGold)
            Text("SECRETS").font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.dimText)
            Text("· \(allEntries.count) tracked")
                .font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
            Spacer()
            if let summary = store.lastImportSummary {
                Text(summary)
                    .font(.system(size: 10)).foregroundColor(Theme.success)
            }
            Button(action: { importSheet = true }) {
                Label("Import", systemImage: "tray.and.arrow.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.accent)
            }.buttonStyle(.plain)
            Button(action: { exportSheet = true }) {
                Label("Export", systemImage: "lock.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.vaultGold)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11)).foregroundColor(Theme.dimText)
            TextField("Search by name, key, or issuer…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundColor(Theme.text)
            if !query.isEmpty {
                Button(action: { query = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText.opacity(0.6))
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.cardBg)
        .overlay(Rectangle().fill(Theme.border).frame(height: 1), alignment: .bottom)
    }

    private func row(_ entry: SecretEntry) -> some View {
        let value = store.values[entry.key] ?? ""
        let isSet = !value.isEmpty
        let isRevealed = revealed.contains(entry.key)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                IssuerIcon(issuer: entry.issuer, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text(entry.key)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText.opacity(0.6))
                }
                Spacer()
                statusBadge(isSet: isSet, key: entry.key)
            }
            HStack(spacing: 6) {
                Text(displayValue(value, revealed: isRevealed))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(isSet ? Theme.text.opacity(0.8) : Theme.dimText.opacity(0.4))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isSet {
                    iconBtn(isRevealed ? "eye.slash" : "eye", help: isRevealed ? "Hide" : "Reveal") {
                        if isRevealed {
                            revealed.remove(entry.key)
                        } else {
                            revealed.insert(entry.key)
                            AuditLog.shared.record("reveal", account: entry.key)
                        }
                    }
                    iconBtn("doc.on.doc", help: "Copy (clipboard auto-clears in 30s)") {
                        copy(value, account: entry.key)
                    }
                    iconBtn("checkmark.shield", help: probeHelpText(entry.key)) {
                        Task { await testInline(entry: entry) }
                    }
                }
                iconBtn("pencil", help: isSet ? "Edit / rotate" : "Set") {
                    AuditLog.shared.record("edit-open", account: entry.key)
                    editing = entry
                }
            }
            Text(entry.description)
                .font(.system(size: 9))
                .foregroundColor(Theme.dimText.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Theme.cardBg)
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
    }

    private var addCustomRow: some View {
        Button(action: { addNew = true }) {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle").font(.system(size: 12))
                Text("Add custom secret")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(Theme.dimText)
            .padding(.vertical, 10).frame(maxWidth: .infinity)
            .background(Theme.panelBg.opacity(0.5))
            .cornerRadius(6)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4])))
        }
        .buttonStyle(.plain)
    }

    private func statusBadge(isSet: Bool, key: String) -> some View {
        // Two stacked pills: health state (top, primary signal) and
        // rotation age (bottom, secondary). Health state is what tells you
        // whether to rotate now; rotation age tells you how overdue you
        // were if a probe just started failing.
        VStack(alignment: .trailing, spacing: 3) {
            healthPill(isSet: isSet, key: key)
            if isSet, let r = store.rotatedAt[key] {
                let days = Int(Date().timeIntervalSince(r) / 86400)
                pill("rotated \(days)d", color: days > 90 ? Theme.warning : Theme.dimText.opacity(0.7))
            }
        }
    }

    /// Primary status pill driven by `SecretHealth`. Color encodes severity;
    /// text shows the human-readable state so the user doesn't have to
    /// hover for the tooltip.
    private func healthPill(isSet: Bool, key: String) -> some View {
        Group {
            if !isSet {
                pill("not set", color: Theme.error)
            } else if let h = store.health[key] {
                let stale = h.staleness > 24 * 3600
                switch h.lastResult {
                case .ok:
                    pill(stale ? "ok · stale" : "ok",
                         color: stale ? Theme.warning : Theme.success)
                        .help("Last probe: \(h.lastDetail)\nChecked \(formatRelative(h.lastCheckedAt))")
                case .bad:
                    let severe = h.consecutiveFailures >= 3
                    pill(severe ? "INVALID" : "failing",
                         color: severe ? Theme.error : Theme.warning)
                        .help("Last probe: \(h.lastDetail)\nFailed \(h.consecutiveFailures)x in a row\nChecked \(formatRelative(h.lastCheckedAt))")
                case .error:
                    pill("probe error",
                         color: Theme.warning)
                        .help("Last probe: \(h.lastDetail)\nNetwork issue — retry from the test button.\nChecked \(formatRelative(h.lastCheckedAt))")
                case .unsupported:
                    pill("set", color: Theme.success)
                        .help("No programmatic check available for this key.")
                }
            } else {
                pill("set · unchecked", color: Theme.dimText)
                    .help("Click the shield to run the first health probe.")
            }
        }
    }

    /// Banner above the secret list when ≥1 secret has failed its last
    /// probe ≥3 times in a row. Surfaces "rotate me" overdue work without
    /// requiring the user to scan every row.
    @ViewBuilder
    private var failingBanner: some View {
        let n = failingCount
        if n > 0 {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundColor(Theme.error)
                Text("\(n) secret\(n == 1 ? "" : "s") failing health probes — rotate now")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.error)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Theme.error.opacity(0.12))
            .overlay(Rectangle().fill(Theme.error.opacity(0.4)).frame(height: 1), alignment: .bottom)
        }
    }

    private func probeHelpText(_ key: String) -> String {
        if let h = store.health[key] {
            let when = formatRelative(h.lastCheckedAt)
            return "Test now — last probe \(when): \(h.lastResult.rawValue) (\(h.lastDetail))"
        }
        return "Test now — runs the issuer's health endpoint with this value"
    }

    private func formatRelative(_ d: Date) -> String {
        let secs = Int(Date().timeIntervalSince(d))
        if secs < 60   { return "\(secs)s ago" }
        if secs < 3600 { return "\(secs / 60)m ago" }
        if secs < 86400 { return "\(secs / 3600)h ago" }
        return "\(secs / 86400)d ago"
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12)).cornerRadius(4)
    }

    private func iconBtn(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 11)).foregroundColor(Theme.dimText)
                .padding(5)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func displayValue(_ v: String, revealed: Bool) -> String {
        if v.isEmpty { return "(not set — click pencil to add)" }
        if revealed { return v }
        return String(repeating: "•", count: min(v.count, 24))
    }

    private func copy(_ v: String, account: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(v, forType: .string)
        copyToast = "Copied — clipboard clears in 30s"
        AuditLog.shared.record("copy", account: account, note: "clipboard auto-clear in 30s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            let pb = NSPasteboard.general
            if pb.string(forType: .string) == v {
                pb.clearContents()
                AuditLog.shared.record("clipboard-cleared", account: account)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation { copyToast = nil }
        }
    }
}

struct EditSheet: View {
    let entry: SecretEntry
    @EnvironmentObject var store: VaultStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String = ""
    @State private var note: String = ""
    @State private var validating: Bool = false
    @State private var validation: SecretValidator.Result? = nil
    @State private var showDeleteConfirm: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IssuerIcon(issuer: entry.issuer, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayName)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text(entry.description)
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Spacer()
            }
            if let url = entry.issuerURL {
                Link(destination: URL(string: url)!) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.right.square")
                        Text("Manage / rotate at \(url)")
                    }
                    .font(.system(size: 10)).foregroundColor(Theme.accent)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("VALUE").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                SecureField("paste secret here", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("ROTATION NOTE (optional)").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                TextField("e.g. \"rotated after team turnover\"", text: $note)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
            }
            validationBanner
            Spacer()
            HStack {
                if !(store.values[entry.key] ?? "").isEmpty {
                    Button("Delete") {
                        showDeleteConfirm = true
                    }
                    .foregroundColor(Theme.error)
                    .confirmationDialog(
                        "Delete \(entry.displayName)?",
                        isPresented: $showDeleteConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Delete permanently", role: .destructive) {
                            store.delete(account: entry.key)
                            dismiss()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This removes the secret from the keychain. There is no undo. Make sure you have it backed up (Bundles tab → Export) or stored somewhere safe before continuing.")
                    }
                }
                Button {
                    Task { await runValidation() }
                } label: {
                    HStack(spacing: 4) {
                        if validating { ProgressView().scaleEffect(0.5).frame(width: 12, height: 12) }
                        Image(systemName: "checkmark.shield")
                        Text("Test value")
                    }
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || validating)
                Spacer()
                Button("Cancel") { dismiss() }
                Button(saveButtonLabel) {
                    Task {
                        // If we haven't validated yet, run it now.
                        if validation == nil { await runValidation() }
                        // If validation explicitly failed, require a second confirm via the
                        // "Save anyway" label below; this Save click commits whatever state
                        // we're in (ok / unsupported / error).
                        store.save(account: entry.key, value: draft, note: note.isEmpty ? nil : note)
                        dismiss()
                    }
                }
                .keyboardShortcut(.return)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 540, height: 380)
        .background(Theme.panelBg)
        .onAppear { draft = store.values[entry.key] ?? ""; validation = nil }
    }

    private var saveButtonLabel: String {
        if let v = validation, v.isFailure { return "Save anyway" }
        return "Save to Keychain"
    }

    @ViewBuilder
    private var validationBanner: some View {
        if let v = validation {
            HStack(spacing: 6) {
                switch v {
                case .ok(let detail):
                    Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.success)
                    Text(detail).font(.system(size: 10)).foregroundColor(Theme.success)
                case .bad(let detail):
                    Image(systemName: "xmark.octagon.fill").foregroundColor(Theme.error)
                    Text(detail).font(.system(size: 10)).foregroundColor(Theme.error)
                case .error(let detail):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Theme.warning)
                    Text(detail).font(.system(size: 10)).foregroundColor(Theme.warning)
                case .unsupported:
                    Image(systemName: "circle.dashed").foregroundColor(Theme.dimText)
                    Text("no programmatic check available — value will be saved without validation")
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Spacer()
            }
            .padding(8)
            .background(Theme.cardBg.opacity(0.6))
            .cornerRadius(5)
        }
    }

    private func runValidation() async {
        validating = true; defer { validating = false }
        let v = draft
        // Resolve sibling values from the live store so combined probes
        // (X session triple) work even when the user is rotating one half
        // of the bundle but the others are already saved.
        let result = await SecretValidator.validate(
            key: entry.key,
            value: v,
            lookup: { siblingKey in store.values[siblingKey] }
        )
        validation = result
        // Persist the result so the row badge updates as soon as the
        // sheet closes — and so a save-anyway flow records the failure
        // in health rather than discarding it.
        store.applyValidation(account: entry.key, result: result)
    }

}

struct AddCustomSheet: View {
    @EnvironmentObject var store: VaultStore
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var displayName = ""
    @State private var issuer = ""
    @State private var issuerURL = ""
    @State private var description = ""
    @State private var value = ""
    @State private var logoData: Data? = nil
    @State private var logoFilename: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                logoPreview
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add custom secret")
                        .font(.system(size: 14, weight: .bold)).foregroundColor(Theme.text)
                    Text("Stored in Keychain under com.stephen.tools. Reference via Secrets.<key>.")
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    field("KEY", placeholder: "camelCase, no spaces (e.g. dexscreenerKey)", text: $key, mono: true)
                    field("DISPLAY NAME", placeholder: "e.g. DexScreener API Key", text: $displayName)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("ISSUER SLUG").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                            TextField("e.g. dexscreener (matches uploaded logo filename)", text: $issuer)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                        }
                        Button(action: pickLogo) {
                            HStack(spacing: 4) {
                                Image(systemName: "photo")
                                Text("Upload logo").font(.system(size: 11))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        .background(Theme.cardBg)
                        .foregroundColor(Theme.accent)
                        .cornerRadius(5)
                        .help("PNG/JPG/SVG — saved to Resources/issuer-<slug>.png")
                    }
                    field("ISSUER URL (optional)", placeholder: "e.g. https://dexscreener.com/api", text: $issuerURL)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("DESCRIPTION (optional)").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                        TextEditor(text: $description)
                            .font(.system(size: 11))
                            .frame(height: 50)
                            .padding(4)
                            .background(Theme.cardBg)
                            .cornerRadius(5)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("VALUE").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
                        SecureField("paste secret here", text: $value)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save to Keychain") {
                    saveLogo()
                    store.save(account: key, value: value,
                               note: displayName.isEmpty ? nil : "added: \(displayName)")
                    dismiss()
                }
                .keyboardShortcut(.return)
                .disabled(key.isEmpty || value.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .background(Theme.panelBg)
    }

    private var logoPreview: some View {
        Group {
            if let data = logoData, let img = NSImage(data: data) {
                Image(nsImage: img).resizable().scaledToFit()
            } else if !issuer.isEmpty {
                IssuerIcon(issuer: issuer, size: 40)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Theme.cardBg)
                    Image(systemName: "key.fill").foregroundColor(Theme.vaultGold)
                }
            }
        }
        .frame(width: 40, height: 40)
    }

    private func field(_ label: String, placeholder: String, text: Binding<String>, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(Theme.dimText)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: mono ? 12 : 11, design: mono ? .monospaced : .default))
        }
    }

    private func pickLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .svg, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            logoData = try? Data(contentsOf: url)
            logoFilename = url.lastPathComponent
            if issuer.isEmpty {
                issuer = url.deletingPathExtension().lastPathComponent.lowercased()
            }
        }
    }

    private func saveLogo() {
        guard let data = logoData, !issuer.isEmpty else { return }
        // Write into Vault/Resources in the source tree this app was built from
        // (Vault/Sources/Vault/SecretsView.swift → Vault/Resources).
        let dest = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources")
            .appendingPathComponent("issuer-\(issuer).png")
        // If it's an SVG or non-PNG, attempt rasterization via NSImage
        if let img = NSImage(data: data),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dest)
        } else {
            try? data.write(to: dest)
        }
    }
}

import UniformTypeIdentifiers
