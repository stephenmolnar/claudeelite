import SwiftUI

/// "Context Sources" — surfaces the external data ClaudeElite keeps fresh for
/// agents. Currently: email across every mailbox stored in Vault. Toggling
/// exposure adds the synced corpus to every new session so the agent can find
/// whatever email the user references, on its own.
struct ContextSourcesPanel: View {
    @Bindable private var store = EmailStore.shared
    @Bindable private var sync = EmailSync.shared
    @State private var enabled = ContextSources.emailEnabled
    @State private var limit = Double(ContextSources.perAccountLimit)
    @State private var selected: EmailRecord?
    @State private var newEmail = ""
    @State private var newPassword = ""
    @State private var localAccounts: [String] = EmailCredStore.emails()

    private var dateFmt: DateFormatter {
        let f = DateFormatter(); f.dateFormat = "MMM d, h:mm a"; return f
    }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider()
                controls
                Divider()
                emailList
            }
            .frame(minWidth: 360)

            detail
                .frame(minWidth: 320)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Context Sources", systemImage: "envelope.badge.person.crop")
                .font(.title2.bold())
            Text("Live data ClaudeElite keeps on hand so any session's agent can search it. Add a Gmail address + app-password below; email syncs across every mailbox you add.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Expose email to session agents", isOn: $enabled)
                .onChange(of: enabled) { _, v in ContextSources.emailEnabled = v }
                .help("Adds the synced email corpus to every new session via --add-dir, and tells the agent to search it when you mention an email.")

            HStack {
                Text("Keep newest").foregroundStyle(.secondary)
                Text("\(Int(limit))").monospacedDigit().bold()
                Text("per account").foregroundStyle(.secondary)
                Slider(value: $limit, in: 10...150, step: 10)
                    .frame(width: 160)
                    .onChange(of: limit) { _, v in ContextSources.perAccountLimit = Int(v) }
            }

            HStack(spacing: 12) {
                Button {
                    Task { await sync.syncAll() }
                } label: {
                    Label(sync.isSyncing ? "Syncing…" : "Sync now", systemImage: "arrow.clockwise")
                }
                .disabled(sync.isSyncing)

                if let last = sync.lastSync {
                    Text("Updated \(dateFmt.string(from: last))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !store.accounts.isEmpty {
                    Text("\(store.accounts.count) account\(store.accounts.count == 1 ? "" : "s") · \(store.emails.count) emails")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider().padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                Text("Mailboxes").font(.subheadline.bold())
                if localAccounts.isEmpty {
                    Text("No mailboxes yet — add a Gmail address + app-password.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(localAccounts, id: \.self) { addr in
                    HStack {
                        Image(systemName: "envelope").foregroundStyle(.secondary)
                        Text(addr).font(.callout)
                        Spacer()
                        Button {
                            EmailCredStore.remove(email: addr)
                            localAccounts = EmailCredStore.emails()
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Remove this mailbox")
                    }
                }
                HStack(spacing: 8) {
                    TextField("you@gmail.com", text: $newEmail)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    SecureField("app-password", text: $newPassword)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                    Button("Add") {
                        EmailCredStore.set(email: newEmail, password: newPassword)
                        newEmail = ""; newPassword = ""
                        localAccounts = EmailCredStore.emails()
                        Task { await sync.syncAll() }
                    }
                    .disabled(newEmail.isEmpty || newPassword.isEmpty)
                }
                Text("Gmail needs an App Password (Google Account → Security → 2-Step Verification → App passwords), not your normal login password.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let err = sync.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
    }

    private var emailList: some View {
        Group {
            if store.emails.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                    Text(sync.isSyncing ? "Fetching mail…" : "No emails synced yet.")
                        .foregroundStyle(.secondary)
                    if !sync.isSyncing {
                        Text("Add a Gmail address + app-password above, then Sync.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.emails, selection: Binding(
                    get: { selected?.id },
                    set: { id in selected = store.emails.first { $0.id == id } }
                )) { mail in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mail.subject).font(.body.weight(.medium)).lineLimit(1)
                        Text(mail.fromAddr).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        HStack {
                            Text(mail.account).font(.caption2).foregroundStyle(.tertiary)
                            Spacer()
                            Text(dateFmt.string(from: mail.date)).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .tag(mail.id)
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detail: some View {
        Group {
            if let mail = selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(mail.subject).font(.title3.bold())
                        VStack(alignment: .leading, spacing: 2) {
                            Text("From: \(mail.fromAddr)").font(.callout)
                            Text("Account: \(mail.account)").font(.callout).foregroundStyle(.secondary)
                            Text(mail.date.formatted()).font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                        Text(mail.body.isEmpty ? "(no text body)" : mail.body)
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding()
                }
            } else {
                Text("Select an email")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
