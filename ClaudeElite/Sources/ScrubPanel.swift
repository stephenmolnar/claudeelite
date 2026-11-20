import SwiftUI
import AppKit

/// The "Scrub" tab: finds leaked secrets in chat history. Scrub runs a Vault
/// scan, a pattern pass and a Scrub agent; each run is listed on the left as a
/// Scrub session. Secrets already in Vault can be redacted; secrets that
/// aren't can be added to Vault (approved in Vault.app) and then redacted.
struct ScrubPanel: View {
    @State private var store = ScrubStore.shared
    @State private var backup = BackupWatcher.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            if store.runs.isEmpty {
                emptyState
            } else {
                HStack(spacing: 0) {
                    runList.frame(width: 250)
                    Divider().overlay(Theme.divider)
                    if let run = store.runs.first(where: { $0.id == store.selectedRunId }) ?? store.runs.first {
                        RunDetail(run: run)
                    }
                }
            }
        }
        .background(Theme.bg)
        .onAppear { backup.refresh() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled").foregroundStyle(Theme.accent)
                Text("Scrub").font(.title2.bold()).foregroundStyle(Theme.text)
                Spacer()
                Button { store.startScrub() } label: {
                    Label(store.isScanning ? "Scrubbing…" : "Scrub",
                          systemImage: store.isScanning ? "hourglass" : "sparkles")
                }
                .disabled(store.isScanning)
                .buttonStyle(.borderedProminent).tint(Theme.accent)
            }
            backupBanner
        }
        .padding(16)
    }

    private var backupBanner: some View {
        HStack(spacing: 8) {
            Circle().fill(backup.primaryReachable ? Theme.accent : Theme.warning)
                .frame(width: 8, height: 8)
            Text(backupStatusText).font(.caption).foregroundStyle(Theme.text.opacity(0.7))
            Spacer()
            Button { backup.refresh() } label: {
                Image(systemName: "arrow.clockwise").font(.caption)
            }.buttonStyle(.plain).foregroundStyle(Theme.text.opacity(0.5))
        }
        .padding(10)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var backupStatusText: String {
        var parts: [String] = []
        if backup.primaryReachable {
            if let last = backup.lastBackupAt {
                let f = RelativeDateTimeFormatter()
                parts.append("Backups healthy · last \(f.localizedString(for: last, relativeTo: Date()))")
            } else {
                parts.append("Backups healthy")
            }
            parts.append(backup.mirrorHealthy ? "mirrored to both drives" : "mirror drive offline")
            if backup.backupsToday > 0 { parts.append("\(backup.backupsToday) today") }
        } else {
            parts.append("Primary backup drive not mounted")
        }
        return parts.joined(separator: " · ")
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.shield").font(.system(size: 40)).foregroundStyle(Theme.text.opacity(0.3))
            Text("No Scrub sessions yet.").foregroundStyle(Theme.text.opacity(0.6))
            Text("Scrub checks your whole chat history for Vault secrets, secret-shaped strings, and anything else sensitive a Scrub agent spots. Anything not in Vault can be added to it before it's redacted.")
                .font(.caption).foregroundStyle(Theme.text.opacity(0.4))
                .multilineTextAlignment(.center).frame(maxWidth: 420)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var runList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                Text("SCRUB SESSIONS").font(.caption2.bold()).foregroundStyle(Theme.text.opacity(0.4))
                    .padding(.horizontal, 10).padding(.top, 10)
                ForEach(store.runs) { run in
                    let fs = store.findings(for: run.id)
                    let open = fs.filter { $0.state == "open" || $0.state == "staged" }.count
                    Button { store.selectedRunId = run.id } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                statusDot(run.status)
                                Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.callout).foregroundStyle(Theme.text)
                            }
                            Text(open > 0 ? "\(open) to review · \(fs.count) found" : "\(fs.count) found · \(run.status)")
                                .font(.caption).foregroundStyle(Theme.text.opacity(0.5))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(store.selectedRunId == run.id ? Theme.accent.opacity(0.15) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Delete Scrub session", role: .destructive) { store.deleteRun(run.id) }
                            .disabled(run.status == "running")
                    }
                }
            }
            .padding(6)
        }
    }

    private func statusDot(_ status: String) -> some View {
        let c: Color = switch status {
        case "running": Theme.accent
        case "review": Theme.warning
        case "failed": Theme.error
        default: Theme.text.opacity(0.3)
        }
        return Circle().fill(c).frame(width: 7, height: 7)
    }
}

private struct RunDetail: View {
    @State private var store = ScrubStore.shared
    let run: ScrubStore.Run
    @State private var showResolved = false

    var body: some View {
        let fs = store.findings(for: run.id)
        let vault = fs.filter { $0.source == "vault" && $0.state == "open" }
        let unvaulted = fs.filter { $0.source != "vault" && ($0.state == "open" || $0.state == "staged") }
        let resolved = fs.filter { !["open", "staged"].contains($0.state) }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summary
                if !vault.isEmpty {
                    section("Vault secrets found in your history", "These are stored in Vault, but their values also appear in chat history. Redact them, and consider rotating them.")
                    ForEach(vault) { FindingCard(finding: $0) }
                }
                if !unvaulted.isEmpty {
                    section("Secrets not in Vault", "Add each one to Vault (you approve it in Vault.app) and it's redacted once saved, or just redact it.")
                    ForEach(unvaulted) { FindingCard(finding: $0) }
                }
                if !resolved.isEmpty {
                    DisclosureGroup(isExpanded: $showResolved) {
                        VStack(spacing: 8) { ForEach(resolved) { FindingCard(finding: $0) } }.padding(.top, 6)
                    } label: {
                        Text("Resolved · \(resolved.count)").font(.callout.bold()).foregroundStyle(Theme.text.opacity(0.7))
                    }
                }
                if fs.isEmpty && run.status != "running" {
                    Text(run.status == "failed" ? "This run didn't finish." : "Nothing sensitive found.")
                        .foregroundStyle(Theme.text.opacity(0.5)).padding(.top, 20)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if run.status == "running" { ProgressView().controlSize(.small) }
                Text(run.phase).font(.callout).foregroundStyle(Theme.text.opacity(0.85))
                Spacer()
                if let sid = run.agentSessionId {
                    Button("Open agent session") {
                        NotificationCenter.default.post(name: .selectSession, object: nil, userInfo: ["sessionId": sid])
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack(spacing: 14) {
                Label(vaultLabel, systemImage: run.vaultStatus == "ok" ? "lock.shield" : "lock.slash")
                    .foregroundStyle(run.vaultStatus == "ok" || run.vaultStatus.isEmpty ? Theme.text.opacity(0.6) : Theme.warning)
                if run.rowsScanned > 0 { Text("\(run.rowsScanned.formatted()) events checked") }
                if let e = run.error { Text(e).foregroundStyle(Theme.warning) }
            }
            .font(.caption).foregroundStyle(Theme.text.opacity(0.6))
        }
        .padding(12)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var vaultLabel: String {
        switch run.vaultStatus {
        case "": return "Vault: connecting…"
        case "ok": return run.keysChecked > 0 ? "Vault: checked \(run.keysChecked) secret(s)" : "Vault: connected"
        default: return run.vaultStatus
        }
    }

    private func section(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline).foregroundStyle(Theme.text)
            Text(detail).font(.caption).foregroundStyle(Theme.text.opacity(0.5))
        }
    }
}

private struct FindingCard: View {
    @State private var store = ScrubStore.shared
    let finding: ScrubStore.Finding
    @State private var key = ""

    private var busy: Bool { store.busyFindings.contains(finding.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(badge)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(badgeColor.opacity(0.22)).foregroundStyle(badgeColor)
                    .clipShape(Capsule())
                Text(finding.kind == "vault" ? "Vault key" : finding.kind).font(.caption).foregroundStyle(Theme.text.opacity(0.6))
                Spacer()
                Text("\(finding.occurrences)× · \(finding.source)").font(.caption2).foregroundStyle(Theme.text.opacity(0.4))
            }
            Text(finding.preview).font(.system(.callout, design: .monospaced)).foregroundStyle(Theme.text)
            if !finding.note.isEmpty {
                Text(finding.note).font(.caption).foregroundStyle(Theme.text.opacity(0.6))
            }
            if let m = finding.message {
                Text(m).font(.caption).foregroundStyle(finding.state == "failed" ? Theme.warning : Theme.accent)
            }
            actions
        }
        .padding(12)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onAppear { if key.isEmpty { key = finding.suggestedKey } }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if busy { ProgressView().controlSize(.small) }
            switch finding.state {
            case "open" where finding.source == "vault":
                Spacer()
                Button("Ignore") { store.ignore(finding) }.buttonStyle(.bordered).disabled(busy)
                Button("Redact \(finding.occurrences)") { store.redact(finding) }
                    .buttonStyle(.borderedProminent).tint(Theme.accent).disabled(busy)
            case "open":
                TextField("Vault key name", text: $key)
                    .textFieldStyle(.roundedBorder).font(.system(.caption, design: .monospaced)).frame(maxWidth: 220)
                Spacer()
                Button("Ignore") { store.ignore(finding) }.buttonStyle(.bordered).disabled(busy)
                Button("Redact only") { store.redact(finding) }.buttonStyle(.bordered).disabled(busy)
                Button("Add to Vault") { store.addToVault(finding, key: key.trimmingCharacters(in: .whitespaces)) }
                    .buttonStyle(.borderedProminent).tint(Theme.accent)
                    .disabled(busy || key.trimmingCharacters(in: .whitespaces).isEmpty)
            case "staged":
                Text("Saved as “\(finding.suggestedKey)” once you approve it in Vault.").font(.caption).foregroundStyle(Theme.text.opacity(0.6))
                Spacer()
                Button("Open Vault") {
                    if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.stephen.vault") {
                        NSWorkspace.shared.openApplication(at: u, configuration: .init())
                    }
                }.buttonStyle(.bordered)
            case "ignored":
                Spacer()
                Button("Undo ignore") { store.reopen(finding) }.buttonStyle(.link)
            default:
                EmptyView()
            }
        }
    }

    private var badge: String {
        switch finding.state {
        case "redacted": return "REDACTED"
        case "ignored": return "IGNORED"
        case "staged": return "IN VAULT QUEUE"
        case "failed": return "FAILED"
        default: return finding.source == "vault" ? "IN VAULT" : "NOT IN VAULT"
        }
    }

    private var badgeColor: Color {
        switch finding.state {
        case "redacted": return Theme.accent
        case "ignored": return Theme.text.opacity(0.5)
        case "failed": return Theme.error
        default: return Theme.warning
        }
    }
}
