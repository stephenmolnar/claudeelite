import SwiftUI
import AppKit

// MARK: - Top-level pane

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, account, privacy, billing, usage, capabilities, connectors, claudeCode, chrome, guests
    var id: String { rawValue }
    var label: String {
        switch self {
        case .general: return "General"
        case .account: return "Account"
        case .privacy: return "Privacy"
        case .billing: return "Billing"
        case .usage: return "Usage"
        case .capabilities: return "Capabilities"
        case .connectors: return "Connectors"
        case .claudeCode: return "Claude Code"
        case .chrome: return "Claude in Chrome"
        case .guests: return "Guest Agents"
        }
    }
    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .account: return "person.crop.circle"
        case .privacy: return "hand.raised.fill"
        case .billing: return "creditcard.fill"
        case .usage: return "chart.bar.fill"
        case .capabilities: return "sparkles"
        case .connectors: return "link"
        case .claudeCode: return "terminal.fill"
        case .chrome: return "globe"
        case .guests: return "person.2.wave.2.fill"
        }
    }
    var isBeta: Bool { self == .chrome || self == .guests }
}

struct SettingsPane: View {
    @State private var section: SettingsSection = .general
    @Bindable var auth = AuthManager.shared

    var body: some View {
        HStack(spacing: 0) {
            // Left sub-nav — matches the claude.ai settings sidebar layout
            VStack(alignment: .leading, spacing: 1) {
                Text("Settings")
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundColor(Theme.text)
                    .padding(.horizontal, 12).padding(.top, 18).padding(.bottom, 10)
                ForEach(SettingsSection.allCases) { s in
                    Button { section = s } label: {
                        HStack(spacing: 8) {
                            Image(systemName: s.icon)
                                .font(.system(size: 12))
                                .foregroundColor(section == s ? Theme.claudeOrange : Theme.dimText)
                                .frame(width: 16)
                            Text(s.label)
                                .font(.system(size: 13, weight: section == s ? .semibold : .regular))
                                .foregroundColor(section == s ? Theme.text : Theme.dimText)
                            if s.isBeta {
                                Text("Beta")
                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Theme.dimText.opacity(0.15))
                                    .foregroundColor(Theme.dimText)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(section == s ? Theme.claudeOrange.opacity(0.10) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }
                Spacer()
                // Bottom: signed-in chip
                ProfileChip(auth: auth)
                    .padding(12)
            }
            .frame(width: 220)
            .padding(.horizontal, 8)
            .background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            // Right panel
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Group {
                        switch section {
                        case .general:      GeneralSettings(auth: auth)
                        case .account:      AccountSettings(auth: auth)
                        case .privacy:      PrivacySettings()
                        case .billing:      BillingSettings(auth: auth)
                        case .usage:        SettingsUsageView()
                        case .capabilities: CapabilitiesSettings()
                        case .connectors:   ConnectorsSettings()
                        case .claudeCode:   ClaudeCodeSettings()
                        case .chrome:       ChromeSettings()
                        case .guests:       GuestAgentsSettings()
                        }
                    }
                    .padding(28)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.bg)
        }
    }
}

// MARK: - Sections

// ---------- General ----------

struct GeneralSettings: View {
    @Bindable var auth: AuthManager
    @State private var dirty = false

    private let workFunctions = [
        "", "Software engineering", "Product / design", "Data / research",
        "Marketing", "Sales", "Operations", "Founder / executive", "Student / learning",
        "Writing / media", "Legal / policy", "Finance", "Other"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsHeader("Profile")

            InfoCard(title: "Sign-in") { CLIAccountCard() }

            HStack(alignment: .top, spacing: 16) {
                AvatarView(initials: auth.avatarInitials, size: 72)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "pencil.circle.fill")
                            .foregroundStyle(Theme.text, Theme.claudeOrange)
                            .font(.system(size: 14))
                            .offset(x: 2, y: 2)
                    }
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        FieldColumn(label: "Full name") {
                            NativeTextField(placeholder: "Your name", text: $auth.displayName)
                                .frame(height: 30).padding(.horizontal, 10)
                                .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 6))
                                .onChange(of: auth.displayName) { _, _ in dirty = true }
                        }
                        FieldColumn(label: "What should Claude call you? *") {
                            NativeTextField(placeholder: "Nickname", text: $auth.preferredName)
                                .frame(height: 30).padding(.horizontal, 10)
                                .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 6))
                                .onChange(of: auth.preferredName) { _, _ in dirty = true }
                        }
                    }

                    FieldColumn(label: "What best describes your work?") {
                        Menu {
                            ForEach(workFunctions.filter { !$0.isEmpty }, id: \.self) { w in
                                Button(w) { auth.workFunction = w; dirty = true }
                            }
                            Divider()
                            Button("Clear") { auth.workFunction = ""; dirty = true }
                        } label: {
                            HStack {
                                Text(auth.workFunction.isEmpty ? "Select your work function" : auth.workFunction)
                                    .foregroundColor(auth.workFunction.isEmpty ? Theme.dimText : Theme.text)
                                    .font(.system(size: 13))
                                Spacer()
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10)).foregroundColor(Theme.dimText)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(Theme.surfaceBg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .menuStyle(.borderlessButton)
                    }

                    FieldColumn(label: "What personal preferences should Claude consider in responses?") {
                        MultilineComposer(
                            text: $auth.personalPreferences,
                            placeholder: "e.g. I prefer TypeScript over JavaScript, skip surface-level explanations, be terse.",
                            onSubmit: {}
                        )
                        .frame(height: 110)
                        .background(Theme.surfaceBg)
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .stroke(dirty ? Theme.claudeOrange : Theme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .onChange(of: auth.personalPreferences) { _, _ in dirty = true }
                        Text("Your preferences will apply to all conversations in ClaudeElite. This copy is local — sync to claude.ai manually if you want it there.")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { auth.saveLocalProfile(); dirty = false }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Theme.surfaceBg)
                    .foregroundColor(Theme.text)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Button("Save changes") { auth.saveLocalProfile(); dirty = false }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(dirty ? Theme.claudeOrange : Theme.surfaceBg)
                    .foregroundColor(dirty ? .white : Theme.dimText)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .disabled(!dirty)
            }

            Divider().overlay(Theme.divider).padding(.vertical, 8)

            SettingsHeader("Notifications")

            NotificationToggle(
                title: "Response completions",
                detail: "Get notified when Claude finishes a response. Most useful for long-running tool calls.",
                isOn: Binding(get: { auth.notifyResponseCompletions },
                              set: { auth.notifyResponseCompletions = $0; auth.saveLocalProfile() })
            )
            NotificationToggle(
                title: "Emails from Claude Code on the web",
                detail: "Get an email when Claude Code on the web has finished building or needs your response.",
                isOn: Binding(get: { auth.notifyClaudeCodeWeb },
                              set: { auth.notifyClaudeCodeWeb = $0; auth.saveLocalProfile() })
            )
            NotificationToggle(
                title: "Dispatch messages",
                detail: "Get a system notification when a scheduled trigger fires.",
                isOn: Binding(get: { auth.notifyDispatch },
                              set: { auth.notifyDispatch = $0; auth.saveLocalProfile() })
            )

            Divider().overlay(Theme.divider).padding(.vertical, 8)

            DemoModeSettings()
        }
    }
}

// ---------- Demo Mode ----------

/// Screenshot-safe mode. Points every store at a separate container
/// (`~/Library/Application Support/ClaudeElite-Demo`) seeded with fictional
/// agency data, so the app can be demoed without exposing real work.
struct DemoModeSettings: View {
    @State private var enabled = DemoMode.preference
    @State private var confirmingReset = false

    var body: some View {
        SettingsHeader("Demo Mode")

        InfoCard(title: DemoMode.isActive ? "Demo Mode is ON" : "Demo Mode") {
            NotificationToggle(
                title: "Demo Mode",
                detail: "Swap the whole app onto a separate, fictional dataset — projects, sessions, tickets, skills, agents and dashboards — so screenshots can be shared without exposing real work. Your real data is stored in a different folder and is never opened while this is on.",
                isOn: Binding(get: { enabled }, set: { enabled = $0; DemoMode.preference = $0 })
            )

            if DemoMode.needsRelaunch {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundColor(Theme.claudeOrange)
                    Text(enabled
                         ? "Relaunch to enter Demo Mode."
                         : "Relaunch to return to your real data.")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                    Spacer()
                    Button("Relaunch now") { DemoMode.relaunch() }
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.vertical, 6)
            }

            HStack(spacing: 10) {
                Text(DemoMode.isActive
                     ? "Reading and writing: ClaudeElite-Demo"
                     : "Reading and writing: ClaudeElite (your real data)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Spacer()
                if confirmingReset {
                    Text("Delete all demo data?")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    Button("Cancel") { confirmingReset = false }
                        .font(.system(size: 11))
                    Button("Reset") {
                        DemoMode.resetDemoData()
                        confirmingReset = false
                        if DemoMode.isActive { DemoMode.relaunch() }
                    }
                    .font(.system(size: 11, weight: .semibold))
                } else {
                    Button("Reset demo data") { confirmingReset = true }
                        .font(.system(size: 11))
                        .help("Deletes the ClaudeElite-Demo folder and reseeds it. Never touches your real data.")
                }
            }
        }
    }
}

// ---------- Account ----------

struct AccountSettings: View {
    @Bindable var auth: AuthManager
    @State private var showingAuthSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeader("Account")

            InfoCard(title: "Claude Code sign-in") { CLIAccountCard() }

            InfoCard {
                HStack(spacing: 14) {
                    AvatarView(initials: auth.avatarInitials, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(auth.displayName.isEmpty ? "You" : auth.displayName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Theme.text)
                        Text(auth.email)
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dimText)
                        HStack(spacing: 6) {
                            Image(systemName: auth.source.icon)
                                .font(.system(size: 10))
                            Text("Signed in via \(auth.source.label)")
                                .font(.system(size: 10, design: .monospaced))
                            if auth.isAuthenticated {
                                Circle().fill(Theme.success).frame(width: 6, height: 6)
                            }
                        }
                        .foregroundColor(auth.isAuthenticated ? Theme.success : Theme.dimText)
                    }
                    Spacer()
                    Button(auth.isAuthenticated ? "Switch" : "Sign in") {
                        showingAuthSheet = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Theme.surfaceBg)
                    .foregroundColor(Theme.text)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }

            InfoCard(title: "Account identity") {
                VStack(spacing: 12) {
                    Row(label: "Email") {
                        NativeTextField(placeholder: "you@example.com", text: $auth.email,
                                        monospaced: true, fontSize: 12)
                            .frame(height: 26).padding(.horizontal, 8)
                            .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    Row(label: "Plan") {
                        HStack(spacing: 6) {
                            Circle().fill(auth.plan.color).frame(width: 8, height: 8)
                            Text(auth.plan.label)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(auth.plan.color)
                            Text(auth.cliStatus?.subscriptionType != nil ? "(from Claude Code CLI)" : "(derived from rate limits)")
                                .font(.system(size: 10))
                                .foregroundColor(Theme.dimText)
                        }
                    }
                    Row(label: "Validated") {
                        if let at = auth.lastValidatedAt {
                            Text(RelativeDateTimeFormatter().localizedString(for: at, relativeTo: Date()))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                        } else {
                            Text("never").font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText)
                        }
                        Button("Re-validate") { Task { await auth.refresh() } }
                            .font(.system(size: 11))
                            .buttonStyle(.plain)
                            .foregroundColor(Theme.claudeOrange)
                    }
                }
            }

            InfoCard(title: "Danger zone") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign out of ClaudeElite")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Theme.text)
                        Text("Removes any API key we have stored. Doesn't touch the Claude Code CLI credentials in Keychain.")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dimText)
                    }
                    Spacer()
                    Button(role: .destructive) { auth.signOut() } label: {
                        Text("Sign out")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(Theme.error.opacity(0.15))
                            .foregroundColor(Theme.error)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }

                Divider().overlay(Theme.divider).padding(.vertical, 6)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Delete your Claude account")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Theme.text)
                        Text("This has to happen on claude.ai — we open the right page for you.")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dimText)
                    }
                    Spacer()
                    Button {
                        NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/account")!)
                    } label: {
                        Label("Manage on claude.ai", systemImage: "arrow.up.right.square")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(Theme.surfaceBg)
                            .foregroundColor(Theme.text)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }
            }
        }
        .sheet(isPresented: $showingAuthSheet) { AuthFlow(isPresented: $showingAuthSheet) }
    }
}

// ---------- Privacy ----------

struct PrivacySettings: View {
    @State private var trainingOptOut: Bool = UserDefaults.standard.bool(forKey: "privacy_training_opt_out")
    @State private var keepTranscripts: Bool = !UserDefaults.standard.bool(forKey: "privacy_no_transcripts")

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeader("Privacy")

            InfoCard(title: "Data controls") {
                NotificationToggle(
                    title: "Opt out of model training",
                    detail: "Request that Anthropic not use your conversations to improve models. This setting lives on claude.ai — we open the right page.",
                    isOn: $trainingOptOut
                ) {
                    NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/data-privacy-controls")!)
                }

                NotificationToggle(
                    title: "Keep transcripts on this Mac",
                    detail: "When off, ClaudeElite stops storing new events to its SQLite DB. Past sessions remain until you clear them.",
                    isOn: Binding(
                        get: { keepTranscripts },
                        set: {
                            keepTranscripts = $0
                            UserDefaults.standard.set(!$0, forKey: "privacy_no_transcripts")
                        })
                )
            }

            InfoCard(title: "Import history from Claude CLI") {
                SessionImportControls()
            }

            InfoCard(title: "Local data") {
                VStack(alignment: .leading, spacing: 10) {
                    Row(label: "Session DB") {
                        Text(sessionsDB)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            NSWorkspace.shared.selectFile(
                                sessionsDB,
                                inFileViewerRootedAtPath: URL(fileURLWithPath: sessionsDB)
                                    .deletingLastPathComponent().path)
                        } label: {
                            Image(systemName: "folder").font(.system(size: 11))
                        }.buttonStyle(.plain)
                    }
                    Row(label: "Memory dir") {
                        Text(MemoryStore.shared.dir)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(URL(fileURLWithPath: MemoryStore.shared.dir))
                        } label: {
                            Image(systemName: "folder").font(.system(size: 11))
                        }.buttonStyle(.plain)
                    }
                    Button(role: .destructive) { clearAllLocal() } label: {
                        HStack {
                            Image(systemName: "trash.fill")
                            Text("Clear all local data")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.error.opacity(0.15))
                        .foregroundColor(Theme.error)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var sessionsDB: String {
        DemoMode.supportRoot
            .appendingPathComponent("sessions.sqlite").path
    }

    private func clearAllLocal() {
        let base = DemoMode.supportRoot
        try? FileManager.default.removeItem(at: base)
    }
}

// ---------- Billing ----------

struct BillingSettings: View {
    @Bindable var auth: AuthManager
    @Bindable var usage = UsageStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeader("Billing")

            // Plan card (mirrors claude.ai's Max plan box)
            HStack(alignment: .top, spacing: 16) {
                ZStack {
                    Circle().fill(auth.plan.color.opacity(0.18)).frame(width: 56, height: 56)
                    Image(systemName: "seal.fill")
                        .font(.system(size: 22))
                        .foregroundColor(auth.plan.color)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(auth.plan.label) plan")
                        .font(.system(size: 18, weight: .heavy))
                        .foregroundColor(Theme.text)
                    Text(planBlurb(auth.plan))
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dimText)
                    Text("Manage subscription & invoices on claude.ai")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/billing")!)
                } label: {
                    Text("Adjust plan")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Theme.surfaceBg)
                        .foregroundColor(Theme.text)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)
            }
            .padding(16)
            .background(Theme.panelBg)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // Payment card
            InfoCard(title: "Payment") {
                HStack {
                    Image(systemName: "creditcard.fill").foregroundColor(Theme.dimText)
                    Text("Managed on claude.ai")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                    Spacer()
                    Button {
                        NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/billing")!)
                    } label: {
                        Text("Update")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Theme.surfaceBg)
                            .foregroundColor(Theme.text)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain)
                }
            }

            InfoCard(title: "Extra usage") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Buy extra usage so you can keep going if you hit a limit.")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dimText)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "$%.2f spent this month", usage.totalCostLast(days: 30)))
                                .font(.system(size: 16, weight: .heavy))
                                .foregroundColor(Theme.text)
                            Text("Tracked locally from stream-json usage events")
                                .font(.system(size: 10))
                                .foregroundColor(Theme.dimText)
                        }
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Buy more")
                                Text("Up to 30% off")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Color(hex: "4DB6FF").opacity(0.15))
                                    .foregroundColor(Color(hex: "4DB6FF"))
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(Theme.surfaceBg)
                            .foregroundColor(Theme.text)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain)
                    }
                    Divider().overlay(Theme.divider)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-reload").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text)
                            Text("Automatically buy more extra usage when your balance is low.")
                                .font(.system(size: 11)).foregroundColor(Theme.dimText)
                        }
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/billing")!)
                        } label: {
                            Text("Turn on")
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Theme.surfaceBg)
                                .foregroundColor(Theme.text)
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain)
                    }
                }
            }

            InfoCard(title: "Invoices (local rollup)") {
                VStack(spacing: 0) {
                    HStack {
                        Text("Date").font(.system(size: 10, weight: .bold)).foregroundColor(Theme.dimText).frame(width: 120, alignment: .leading)
                        Text("Model").font(.system(size: 10, weight: .bold)).foregroundColor(Theme.dimText).frame(width: 160, alignment: .leading)
                        Text("Tokens in").font(.system(size: 10, weight: .bold)).foregroundColor(Theme.dimText).frame(width: 90, alignment: .trailing)
                        Text("Tokens out").font(.system(size: 10, weight: .bold)).foregroundColor(Theme.dimText).frame(width: 90, alignment: .trailing)
                        Text("Cost").font(.system(size: 10, weight: .bold)).foregroundColor(Theme.dimText).frame(width: 80, alignment: .trailing)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    Divider().overlay(Theme.divider)
                    ForEach(usage.entries.suffix(10).reversed()) { e in
                        HStack {
                            Text(shortDate(e.timestamp)).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.text).frame(width: 120, alignment: .leading)
                            Text(e.model).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText).frame(width: 160, alignment: .leading).lineLimit(1).truncationMode(.tail)
                            Text(formatK(e.inputTokens)).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText).frame(width: 90, alignment: .trailing)
                            Text(formatK(e.outputTokens)).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText).frame(width: 90, alignment: .trailing)
                            Text(String(format: "$%.4f", e.costUsd)).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.claudeOrange).frame(width: 80, alignment: .trailing)
                            Spacer()
                        }
                        .padding(.vertical, 5)
                    }
                    if usage.entries.isEmpty {
                        Text("No usage entries yet — send a message.")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText).padding(14)
                    }
                }
            }
        }
    }

    private func planBlurb(_ p: AuthManager.Plan) -> String {
        switch p {
        case .max20x:     return "20× more usage than Pro · 1M context on Opus"
        case .max5x:      return "5× more usage than Pro"
        case .max:        return "Max plan — higher limits than Pro"
        case .pro:        return "Higher limits, priority bandwidth, Opus access"
        case .team:       return "Shared organization plan"
        case .enterprise: return "Custom limits and SSO"
        case .free:       return "Limited daily usage"
        case .unknown:    return "Plan tier not yet determined"
        }
    }
    private func shortDate(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MMM d, yyyy"; return f.string(from: d)
    }
    private func formatK(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n)/1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n)/1_000) }
        return "\(n)"
    }
}

// ---------- Usage (mirrors claude.ai/settings/usage — plan limits, weekly
// caps per model, routine runs, extra usage) ----------

struct SettingsUsageView: View {
    @Bindable var rate = RateLimitStore.shared
    @Bindable var usage = UsageStore.shared
    @Bindable var importer = HistoricalImporter.shared
    @Bindable var schedule = ScheduleManager.shared
    @Bindable var auth = AuthManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            // Header row — matches claude.ai: "Plan usage limits" with plan tag right
            HStack(alignment: .firstTextBaseline) {
                Text("Plan usage limits")
                    .font(.system(size: 18, weight: .heavy))
                    .foregroundColor(Theme.text)
                Spacer()
                Text(auth.plan.label).font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(auth.plan.color)
            }

            // Current session
            LimitRow(
                title: "Current session",
                subtitle: rate.humanResetIn.map { "Resets in \($0)" }
                          ?? "No active session yet — send a message to start the 5-hour window",
                pct: sessionPct,
                trailing: "\(Int(sessionPct * 100))% used",
                tint: colorFor(sessionPct)
            )

            Divider().overlay(Theme.divider)

            // Weekly limits
            HStack {
                Text("Weekly limits")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://support.anthropic.com/en/articles/11145838-using-claude-code-with-your-pro-or-max-plan")!)
                } label: {
                    Text("Learn more about usage limits")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.claudeOrange)
                        .underline()
                }.buttonStyle(.plain)
            }

            // All models — driven by the actual 7-day rate_limit_event payload
            LimitRow(
                title: "All models",
                subtitle: rate.humanResetIn.map { "Resets in \($0)" } ?? "No rate-limit data yet",
                pct: rate.utilization,
                trailing: rate.utilization > 0 ? "\(Int(rate.utilization * 100))% used" : "—",
                tint: colorFor(rate.utilization)
            )

            // Per-family breakdown from our local usage history
            ModelFamilyRow(family: "Opus",   pct: familyPct(.opus),   usedLabel: familyLabel(.opus))
            ModelFamilyRow(family: "Sonnet", pct: familyPct(.sonnet), usedLabel: familyLabel(.sonnet))
            ModelFamilyRow(family: "Haiku",  pct: familyPct(.haiku),  usedLabel: familyLabel(.haiku))

            HStack(spacing: 6) {
                if let last = importer.lastRun {
                    Text("Last updated: \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                } else {
                    Text("Last updated: —").font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Button {
                    Task { await importer.importAll(force: true) }
                } label: {
                    Image(systemName: importer.isRunning ? "arrow.clockwise.circle" : "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                        .rotationEffect(.degrees(importer.isRunning ? 360 : 0))
                        .animation(.linear(duration: 1).repeatForever(autoreverses: false),
                                   value: importer.isRunning)
                }.buttonStyle(.plain)
            }

            Divider().overlay(Theme.divider).padding(.top, 6)

            // Additional features — matches the claude.ai section with "Daily included routine runs"
            Text("Additional features")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(Theme.text)
                .padding(.top, 4)

            let quotaRuns = 15
            let usedRuns = routineRunsToday()
            LimitRow(
                title: "Daily included routine runs",
                subtitle: usedRuns == 0 ? "You haven't run any routines yet today" : "\(usedRuns) fired today",
                pct: Double(usedRuns) / Double(max(1, quotaRuns)),
                trailing: "\(usedRuns) / \(quotaRuns)",
                tint: Theme.info
            )

            Divider().overlay(Theme.divider).padding(.top, 6)

            // Extra usage — matches claude.ai's "Extra usage" panel (local rollup)
            HStack {
                Text("Extra usage")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!)
                } label: {
                    Text("Manage on claude.ai")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.claudeOrange)
                        .underline()
                }.buttonStyle(.plain)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "%@$%.2f",
                                usage.hasEstimatedEntries ? "~" : "",
                                usage.totalCostLast(days: 30)))
                        .font(.system(size: 22, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .help(usage.hasEstimatedEntries
                              ? "Includes list-price estimates for historical CLI sessions."
                              : "Exact — from Anthropic total_cost_usd.")
                    Text(usage.hasEstimatedEntries
                         ? "Last 30 days · mostly estimated from token counts × list prices"
                         : "Last 30 days · exact from Anthropic total_cost_usd")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!)
                } label: {
                    HStack(spacing: 6) {
                        Text("Buy more")
                        Text("Up to 30% off")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color(hex: "4DB6FF").opacity(0.15))
                            .foregroundColor(Color(hex: "4DB6FF"))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Theme.surfaceBg)
                    .foregroundColor(Theme.text)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)
            }
            .padding(14)
            .background(Theme.panelBg)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // By project — unique value-add: 1,347 CLI sessions span a lot of cwds,
            // and the 42K spend story is way more interesting when you see
            // which repos burned the most tokens.
            Divider().overlay(Theme.divider).padding(.top, 6)

            HStack {
                Text("By project")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer()
                Text("Last 30 days · top spenders")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            ProjectBreakdownView()

            // Lifetime token rollup — our value-add over claude.ai
            Divider().overlay(Theme.divider).padding(.top, 6)

            Text("Lifetime (local rollup)")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(Theme.text)

            // Exact vs estimated split — make the nature of this number explicit
            HStack(spacing: 12) {
                let split = usage.lifetimeBySource
                LifetimeTile(label: "Exact (from Anthropic)",
                             value: String(format: "$%.4f", split.exact),
                             tint: Theme.success)
                    .help("Summed from total_cost_usd fields in the stream-json result events of live ClaudeElite sessions. This is what Anthropic actually billed.")
                LifetimeTile(label: "Estimated (list-price)",
                             value: String(format: "~$%.2f", split.estimated),
                             tint: Theme.warning)
                    .help("Computed locally: token counts from CLI jsonl × published Anthropic list prices. Doesn't reflect Max plan flat-rate usage, credits, or pricing adjustments.")
            }

            HStack(spacing: 12) {
                LifetimeTile(label: "Total cost",
                             value: String(format: "%@$%.2f",
                                           usage.hasEstimatedEntries ? "~" : "",
                                           usage.lifetime.cost),
                             tint: Theme.claudeOrange)
                LifetimeTile(label: "Input tokens",
                             value: formatK(usage.lifetime.input),
                             tint: Theme.info)
                LifetimeTile(label: "Output tokens",
                             value: formatK(usage.lifetime.output),
                             tint: Theme.success)
                LifetimeTile(label: "Cache read",
                             value: formatK(usage.lifetime.cacheRead),
                             tint: Theme.dimText)
                LifetimeTile(label: "Cache write",
                             value: formatK(usage.lifetime.cacheWrite),
                             tint: Theme.warning)
            }

            if importer.isRunning {
                HStack(spacing: 8) {
                    ProgressView(value: importer.progress).tint(Theme.claudeOrange)
                    Text("Scanning ~/.claude/projects — \(importer.filesScanned) / \(importer.totalFiles) files")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
            } else if usage.entries.isEmpty {
                Button {
                    Task { await importer.importAll(force: true) }
                } label: {
                    Text("Import from Claude CLI history")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.claudeOrange)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - Derived metrics

    /// 5-hour rolling session bar. The real claude.ai gauge is driven by a
    /// short-window signal the server sends, but the 5-hour quota window is
    /// documented — approximate it from the most recent user activity.
    private var sessionPct: Double {
        let cutoff = Date().addingTimeInterval(-5 * 3600)
        let recent = usage.entries.filter { $0.timestamp >= cutoff }
        guard !recent.isEmpty else { return 0 }
        // Rough visual mapping: 50 turns → 100%
        let turns = recent.count
        return min(1.0, Double(turns) / 50.0)
    }

    private func familyPct(_ f: ClaudeModel.Family) -> Double {
        // Share of this family's cost across the weekly window
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let week = usage.entries.filter { $0.timestamp >= cutoff }
        guard !week.isEmpty else { return 0 }
        let famCost = week.filter { modelFamily(of: $0.model) == f }.reduce(0) { $0 + $1.costUsd }
        let total = week.reduce(0) { $0 + $1.costUsd }
        return total > 0 ? min(1.0, famCost / total) : 0
    }

    private func familyLabel(_ f: ClaudeModel.Family) -> String {
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let famEntries = usage.entries.filter {
            $0.timestamp >= cutoff && modelFamily(of: $0.model) == f
        }
        if famEntries.isEmpty { return "You haven't used \(f.rawValue.capitalized) yet" }
        let cost = famEntries.reduce(0) { $0 + $1.costUsd }
        let tokens = famEntries.reduce(0) { $0 + $1.inputTokens + $1.outputTokens }
        return String(format: "$%.2f · %@ tokens over 7d", cost, formatK(tokens))
    }

    private func modelFamily(of id: String) -> ClaudeModel.Family {
        let l = id.lowercased()
        if l.contains("opus") { return .opus }
        if l.contains("haiku") { return .haiku }
        return .sonnet
    }

    private func routineRunsToday() -> Int {
        let start = Calendar.current.startOfDay(for: Date())
        return schedule.triggers.filter {
            if let last = $0.lastRun { return last >= start }
            return false
        }.count
    }

    private func colorFor(_ pct: Double) -> Color {
        if pct > 0.9 { return Theme.error }
        if pct > 0.6 { return Theme.warning }
        return Color(hex: "4DB6FF")
    }

    private func formatK(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n)/1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n)/1_000) }
        return "\(n)"
    }
}

// Shared by the usage sections — progress row with title + subtitle + bar.
struct LimitRow: View {
    let title: String
    let subtitle: String
    let pct: Double
    let trailing: String
    let tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text)
                    Text(subtitle).font(.system(size: 11)).foregroundColor(Theme.dimText)
                }
                Spacer()
                Text(trailing).font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.surfaceBg)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * CGFloat(min(1.0, max(0, pct)))))
                }
            }
            .frame(height: 8)
        }
    }
}

struct ModelFamilyRow: View {
    let family: String
    let pct: Double
    let usedLabel: String
    var body: some View {
        LimitRow(
            title: family,
            subtitle: usedLabel,
            pct: pct,
            trailing: pct > 0 ? "\(Int(pct * 100))% used" : "0% used",
            tint: familyTint
        )
    }
    private var familyTint: Color {
        switch family.lowercased() {
        case "opus":   return Theme.claudeOrange
        case "sonnet": return Color(hex: "9C7DEB")
        case "haiku":  return Color(hex: "5EC9D3")
        default:       return Theme.info
        }
    }
}

struct SessionImportControls: View {
    @Bindable var importer = SessionImporter.shared
    @Bindable var sessionStore = SessionStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pull every conversation from `~/.claude/projects/*.jsonl` into the sidebar so they become searchable and browsable here.")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)

            HStack(spacing: 10) {
                Button {
                    Task { await importer.importAll(force: true) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: importer.isRunning ? "arrow.triangle.2.circlepath" : "tray.and.arrow.down.fill")
                        Text(importer.isRunning ? "Importing…" : "Import CLI sessions")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(importer.isRunning ? Theme.surfaceBg : Theme.claudeOrange)
                    .foregroundColor(importer.isRunning ? Theme.dimText : .white)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).disabled(importer.isRunning)

                if importer.isRunning {
                    VStack(alignment: .leading, spacing: 2) {
                        ProgressView(value: importer.progress)
                            .tint(Theme.claudeOrange)
                            .frame(width: 220)
                        Text("\(importer.filesScanned) / \(importer.totalFiles) files · \(importer.sessionsImported) sessions · \(importer.eventsImported) events")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                } else if let last = importer.lastRun {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Last import: \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                        Text("\(sessionStore.sessions.count) sessions in sidebar · \(importer.sessionsImported) imported this run")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
                Spacer()
            }

            if !importer.lastError.isEmpty {
                Text(importer.lastError)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.error)
            }
        }
    }
}

struct ProjectBreakdownView: View {
    @Bindable var usage = UsageStore.shared
    @State private var windowDays: Int = 30

    private var rows: [UsageStore.ProjectRollup] {
        let all = usage.byProject(windowDays: windowDays)
        return Array(all.prefix(12))
    }

    private var maxCost: Double {
        rows.map(\.cost).max() ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("", selection: $windowDays) {
                    Text("7d").tag(7)
                    Text("30d").tag(30)
                    Text("90d").tag(90)
                    Text("All time").tag(0)
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
                Spacer()
                Text("\(rows.count) projects")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.bottom, 10)

            if rows.isEmpty {
                Text("No project-attributed spend in this window yet.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        ProjectRow(row: row, maxCost: maxCost)
                        Divider().overlay(Theme.divider.opacity(0.6))
                    }
                }
                .padding(12)
                .background(Theme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

struct ProjectRow: View {
    let row: UsageStore.ProjectRollup
    let maxCost: Double
    @State private var hovering = false

    private var pct: Double { maxCost > 0 ? row.cost / maxCost : 0 }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .font(.system(size: 12))
                .foregroundColor(Theme.claudeOrange)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Text(DemoMode.displayPath(row.path))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 8)
            // Inline bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.surfaceBg)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(LinearGradient(
                            colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                            startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(2, geo.size.width * CGFloat(pct)))
                }
            }
            .frame(width: 180, height: 6)
            VStack(alignment: .trailing, spacing: 1) {
                Text(String(format: "$%.2f", row.cost))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                Text("\(row.sessions) sess · \(formatK(row.tokens)) tok")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .frame(width: 130, alignment: .trailing)
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: row.path))
            } label: {
                Image(systemName: "folder.badge.plus")
                    .foregroundColor(hovering ? Theme.claudeOrange : Theme.dimText)
            }.buttonStyle(.plain)
            .help("Open \(row.path)")
        }
        .padding(.vertical, 6)
        .onHover { hovering = $0 }
    }

    private func formatK(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n)/1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n)/1_000) }
        return "\(n)"
    }
}

struct LifetimeTile: View {
    let label: String
    let value: String
    let tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10)).foregroundColor(Theme.dimText)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundColor(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// ---------- Capabilities ----------

struct CapabilitiesSettings: View {
    @State private var webSearch: Bool = true
    @State private var thinking: Bool = true
    @State private var vision: Bool = true
    @State private var analysis: Bool = true
    @State private var computerUse: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeader("Capabilities")
            Text("Toggle which Claude capabilities are available in ClaudeElite sessions. These mirror what claude.ai/settings/capabilities exposes; changes persist locally.")
                .font(.system(size: 12))
                .foregroundColor(Theme.dimText)

            InfoCard {
                VStack(spacing: 10) {
                    CapabilityToggle(icon: "magnifyingglass.circle.fill", title: "Web search",
                                     detail: "Let Claude fetch up-to-date info from the internet.",
                                     isOn: $webSearch)
                    CapabilityToggle(icon: "brain.head.profile", title: "Extended thinking",
                                     detail: "Allow Claude to think before responding on hard tasks.",
                                     isOn: $thinking)
                    CapabilityToggle(icon: "eye.fill", title: "Vision",
                                     detail: "Analyze images in conversation.",
                                     isOn: $vision)
                    CapabilityToggle(icon: "chart.bar.doc.horizontal.fill", title: "Analysis tool",
                                     detail: "Run Python to compute results.",
                                     isOn: $analysis)
                    CapabilityToggle(icon: "display.2", title: "Computer use",
                                     detail: "Allow Claude to interact with your screen. Requires explicit per-session allow.",
                                     isOn: $computerUse)
                }
            }
        }
    }
}

// ---------- Connectors ----------

struct ConnectorsSettings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader("Connectors")
            Text("Model Context Protocol servers extend Claude with your tools. Same list you'd see at claude.ai/customize/connectors, plus anything added with `claude mcp add`.")
                .font(.system(size: 12))
                .foregroundColor(Theme.dimText)
            MCPPanel()
                .frame(minHeight: 420)
                .background(Theme.bg)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border, lineWidth: 1))
        }
    }
}

// ---------- Claude Code ----------

struct ClaudeCodeSettings: View {
    @Bindable var store = SessionDefaultsStore.shared
    @Bindable var prefs = AppPrefs.shared

    private var allToolsAllowed: Binding<Bool> {
        Binding(
            get: { store.defaults.allowedTools.count == ClaudeTool.allCases.count },
            set: { on in
                if on { store.defaults.allowedTools = ClaudeTool.allCases.map(\.rawValue) }
                else { store.defaults.allowedTools = [] }
            }
        )
    }

    private var acceptEditsOn: Binding<Bool> {
        Binding(
            get: { store.defaults.permissionMode == "acceptEdits" },
            set: { on in store.defaults.permissionMode = on ? "acceptEdits" : "default" }
        )
    }

    private var bypassOn: Binding<Bool> {
        Binding(
            get: { store.defaults.permissionMode == "bypassPermissions" },
            set: { on in
                if on {
                    store.defaults.permissionMode = "bypassPermissions"
                } else if store.defaults.permissionMode == "bypassPermissions" {
                    store.defaults.permissionMode = "acceptEdits"
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeader("Claude Code")
            Text("Defaults that every new ClaudeElite session inherits. Override per-session in the configuration panel (⌘,).")
                .font(.system(size: 12))
                .foregroundColor(Theme.dimText)

            InfoCard(title: "Defaults") {
                VStack(spacing: 10) {
                    CapabilityToggle(icon: "exclamationmark.shield.fill", title: "Dangerous mode (--dangerously-skip-permissions)",
                                     detail: "Skip every permission prompt in spawned claude sessions.",
                                     isOn: $store.defaults.dangerouslySkipPermissions)
                    CapabilityToggle(icon: "bolt.shield", title: "Bypass all permissions mode",
                                     detail: "Set --permission-mode bypassPermissions so tools run without prompting.",
                                     isOn: bypassOn)
                    CapabilityToggle(icon: "wrench.and.screwdriver.fill", title: "Allow all tools",
                                     detail: "Pre-fill the --allowedTools list with every known tool for new sessions.",
                                     isOn: allToolsAllowed)
                    CapabilityToggle(icon: "pencil.circle.fill", title: "Accept edits by default",
                                     detail: "New sessions start in acceptEdits permission mode (only if Bypass is off).",
                                     isOn: acceptEditsOn)
                    CapabilityToggle(icon: "text.alignleft", title: "Verbose stream",
                                     detail: "Pass --verbose so stream-json returns full tool metadata.",
                                     isOn: $store.defaults.verbose)
                    CapabilityToggle(icon: "link.circle.fill", title: "Include hook events",
                                     detail: "Surface PreToolUse / PostToolUse / Stop events in the chat.",
                                     isOn: $store.defaults.includeHookEvents)
                }
            }

            InfoCard(title: "Model") {
                HStack {
                    Text("Default model").font(.system(size: 12))
                    Spacer()
                    Picker("", selection: $store.defaults.model) {
                        Text("opus").tag("opus")
                        Text("sonnet").tag("sonnet")
                        Text("haiku").tag("haiku")
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }

            InfoCard(title: "Session recovery") {
                CapabilityToggle(icon: "arrow.clockwise.circle.fill",
                                 title: "Auto-restart crashed sessions",
                                 detail: "When the claude CLI is killed mid-turn (\"exited with code 143\"), resubmit the thread's original prompt and attachments verbatim into a new session with the same agent. One automatic retry per session; the Restart button under the error stays available either way.",
                                 isOn: $prefs.autoRestartOnCrash)
            }

            InfoCard(title: "Quick replies") {
                VStack(spacing: 10) {
                    CapabilityToggle(icon: "bubble.left.and.bubble.right.fill",
                                     title: "Show quick-reply chips",
                                     detail: "Detect when Claude asks a question or offers an action and show tappable reply suggestions above the composer.",
                                     isOn: $prefs.quickRepliesEnabled)
                    CapabilityToggle(icon: "sparkles",
                                     title: "Use Haiku fallback for tricky prompts",
                                     detail: "When the local pattern matcher can't parse the question, send it to claude-haiku to generate contextual chips. Costs a few tokens per triggered turn.",
                                     isOn: $prefs.quickRepliesHaikuFallback)
                }
            }

            HStack {
                Button("Reset to allow-all + dangerous") { store.resetToAllowAll() }
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Button("Open defaults JSON") {
                    let p = DemoMode.supportRoot
            .appendingPathComponent("session-defaults.json").path
                    NSWorkspace.shared.open(URL(fileURLWithPath: p))
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
            }

            InfoCard(title: "Config files") {
                VStack(spacing: 10) {
                    Row(label: "Settings") {
                        Text("~/.claude/settings.json")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                        Spacer()
                        Button("Open") {
                            NSWorkspace.shared.open(URL(fileURLWithPath:
                                DemoMode.claudeHome("settings.json")))
                        }.buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                    }
                    Row(label: "Keybindings") {
                        Text("~/.claude/keybindings.json")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                        Spacer()
                        Button("Open") {
                            NSWorkspace.shared.open(URL(fileURLWithPath:
                                DemoMode.claudeHome("keybindings.json")))
                        }.buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                    }
                    Row(label: "Memory") {
                        Text(MemoryStore.shared.dir)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: MemoryStore.shared.dir)) }
                            .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                    }
                }
            }

            InfoCard(title: "CLI") {
                HStack {
                    Text(DemoMode.displayPath(ClaudeBinary.path))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                    Spacer()
                    Button("Check version") {
                        NotificationCenter.default.post(
                            name: .insertIntoComposer, object: nil,
                            userInfo: ["text": "/version"])
                    }
                    .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.claudeOrange)
                }
            }
        }
    }
}

// ---------- Chrome ----------

struct ChromeSettings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                SettingsHeader("Claude in Chrome")
                Text("Beta")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color(hex: "9C7DEB").opacity(0.2))
                    .foregroundColor(Color(hex: "9C7DEB"))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            Text("Claude in Chrome works with the Chrome extension to let you control your browser directly from Claude Code. Navigate websites, fill forms, capture screenshots, and debug with console logs.")
                .font(.system(size: 12))
                .foregroundColor(Theme.dimText)

            InfoCard {
                HStack {
                    Image(systemName: "globe").foregroundColor(Color(hex: "9C7DEB"))
                    Text("Install the Chrome extension").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button {
                        NSWorkspace.shared.open(URL(string: "https://claude.ai/chrome")!)
                    } label: {
                        Text("Open setup")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(Color(hex: "9C7DEB"))
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }
            }

            Text("Site-level permissions are inherited from the Chrome extension. Manage permissions in the Chrome extension settings to control which sites Claude can browse, click, and type on.")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
        }
    }
}

// MARK: - Reusable bits

private struct SettingsHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 20, weight: .heavy))
            .foregroundColor(Theme.text)
    }
}

private struct FieldColumn<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.dimText)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct InfoCard<Content: View>: View {
    let title: String?
    @ViewBuilder let content: () -> Content
    init(title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title { Text(title).font(.system(size: 14, weight: .bold)).foregroundColor(Theme.text) }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct Row<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.dimText)
                .frame(width: 100, alignment: .leading)
            content()
        }
    }
}

struct NotificationToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var onChange: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text)
                Text(detail).font(.system(size: 11)).foregroundColor(Theme.dimText)
            }
            Spacer()
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden()
                .onChange(of: isOn) { _, _ in onChange?() }
        }
        .padding(.vertical, 6)
    }
}

struct CapabilityToggle: View {
    let icon: String
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundColor(Theme.claudeOrange).font(.system(size: 14)).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text)
                Text(detail).font(.system(size: 11)).foregroundColor(Theme.dimText)
            }
            Spacer()
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden()
        }
    }
}

struct AvatarView: View {
    let initials: String
    let size: CGFloat
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(
                colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(initials)
                .font(.system(size: size * 0.36, weight: .heavy))
                .foregroundColor(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
    }
}

struct ProfileChip: View {
    @Bindable var auth: AuthManager
    var body: some View {
        HStack(spacing: 8) {
            AvatarView(initials: auth.avatarInitials, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(auth.preferredName.isEmpty ? auth.displayName : auth.preferredName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text).lineLimit(1)
                HStack(spacing: 3) {
                    Circle().fill(auth.isAuthenticated ? Theme.success : Theme.dimText.opacity(0.5))
                        .frame(width: 5, height: 5)
                    Text(auth.plan.label)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
            }
            Spacer()
        }
        .padding(8)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Guest Agents settings

struct GuestAgentsSettings: View {
    @State private var refreshTick: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Guest Agents")
                    .font(.system(size: 22, weight: .heavy))
                    .foregroundColor(Theme.text)
                Text("Add API keys for the providers you want to invite into chat threads via the **Get Agent** button. Keys are stored in macOS Keychain — never written to disk in plain text.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dimText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 8) {
                ForEach(GuestProviderInfo.all, id: \.id) { info in
                    if info.id == "ollama" {
                        OllamaProviderRow()
                    } else {
                        GuestProviderRow(info: info, refreshTick: $refreshTick)
                    }
                }
            }
            .padding(.top, 4)

            // How it works
            VStack(alignment: .leading, spacing: 6) {
                Text("How it works")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
                    .padding(.top, 8)
                Label("Hit **Get Agent** in any chat to open the model picker.",
                      systemImage: "1.circle.fill")
                Label("Pick a model — it reads the full thread and drafts the next reply.",
                      systemImage: "2.circle.fill")
                Label("Accept, edit, copy, or forward the draft back to Claude as a new turn.",
                      systemImage: "3.circle.fill")
                Label("Every guest reply is persisted, searchable, and tied to the thread.",
                      systemImage: "4.circle.fill")
            }
            .font(.system(size: 11))
            .foregroundColor(Theme.dimText)

            // Project sharing
            ProjectShareSettingsSection()

            // Replica / audit log
            ReplicaSettingsSection()

            Spacer()
        }
        .id(refreshTick)
    }
}

// MARK: - Project share settings

private struct ProjectShareSettingsSection: View {
    @Bindable private var store = ProjectShareStore.shared
    @State private var defaultPreset: String = ProjectShareStore.shared.defaultPreset

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "shippingbox.and.arrow.backward.fill")
                    .foregroundColor(Theme.claudeOrange)
                Text("Project Sharing")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Theme.text)
            }
            .padding(.top, 8)

            Text("Right-click any project in the sidebar to bundle a zip + telemetry header and paste it into ChatGPT.")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
                .fixedSize(horizontal: false, vertical: true)

            // Telemetry verbosity
            VStack(alignment: .leading, spacing: 4) {
                Text("Telemetry header")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                Picker("Verbosity", selection: Binding(
                    get: { store.verbosity },
                    set: { store.verbosity = $0 }
                )) {
                    Text("Full — device, OS, git, sender (recommended)")
                        .tag(ProjectShareTelemetry.Verbosity.full)
                    Text("Minimal — just project + timestamp")
                        .tag(ProjectShareTelemetry.Verbosity.minimal)
                }
                .pickerStyle(.radioGroup)
            }

            // Privacy toggles
            VStack(alignment: .leading, spacing: 4) {
                Text("Privacy")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                Toggle("Include device name & hostname",
                       isOn: Binding(get: { store.includeDeviceName },
                                     set: { store.includeDeviceName = $0 }))
                Toggle("Include sender email",
                       isOn: Binding(get: { store.includeEmail },
                                     set: { store.includeEmail = $0 }))
                Toggle("Include git remote URL",
                       isOn: Binding(get: { store.includeGitRemote },
                                     set: { store.includeGitRemote = $0 }))
                Toggle("Redact home directory in paths (replace /Users/me/ with ~/)",
                       isOn: Binding(get: { store.redactPaths },
                                     set: { store.redactPaths = $0 }))
            }

            // Secrets policy
            VStack(alignment: .leading, spacing: 4) {
                Text("Secrets policy")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                Picker("", selection: Binding(
                    get: { store.secretsPolicy },
                    set: { store.secretsPolicy = $0 }
                )) {
                    Text("Redact (default)").tag(ProjectShareBundler.SecretsPolicy.redact)
                    Text("Flag & ship as-is").tag(ProjectShareBundler.SecretsPolicy.flag)
                    Text("Block bundling on detection").tag(ProjectShareBundler.SecretsPolicy.block)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            // Size limits
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Per-file cap (MB)")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    Stepper(value: Binding(
                        get: { store.perFileMaxMB },
                        set: { store.perFileMaxMB = $0 }
                    ), in: 1...50) {
                        Text("\(store.perFileMaxMB)")
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Total bundle cap (MB)")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    Stepper(value: Binding(
                        get: { store.totalMaxMB },
                        set: { store.totalMaxMB = $0 }
                    ), in: 1...500) {
                        Text("\(store.totalMaxMB)")
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
            }

            // Retention
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Keep zip bundles after sending (for re-send / diff)",
                       isOn: Binding(get: { store.keepBundles },
                                     set: { store.keepBundles = $0 }))
                if store.keepBundles {
                    HStack {
                        Text("Retention (days):")
                            .font(.system(size: 11)).foregroundColor(Theme.dimText)
                        Stepper(value: Binding(
                            get: { store.bundleTTLDays },
                            set: { store.bundleTTLDays = $0 }
                        ), in: 1...90) {
                            Text("\(store.bundleTTLDays)")
                                .font(.system(size: 12, design: .monospaced))
                        }
                    }
                }
            }

            // Default preset
            HStack(spacing: 8) {
                Text("Default prompt preset:")
                    .font(.system(size: 11)).foregroundColor(Theme.text)
                Picker("", selection: $defaultPreset) {
                    ForEach(ProjectShareStore.presets, id: \.id) { p in
                        Text(p.name).tag(p.id)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 180)
                .onChange(of: defaultPreset) { _, new in
                    store.defaultPreset = new
                }
                Spacer()
            }
        }
        .font(.system(size: 11))
        .foregroundColor(Theme.text)
        .padding(12)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.top, 14)
    }
}

// MARK: - Replica / audit-log settings

private struct ReplicaSettingsSection: View {
    @Bindable private var cfg = ReplicaConfig.shared
    @State private var pingResult: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.fill.badge.timemachine")
                    .foregroundColor(Theme.info)
                Text("Audit & Replica")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer()
                statusBadge
            }
            .padding(.top, 8)

            Text("Every copy + share runs through the secret scrubber, lands in **sessions.sqlite** as the durable primary, then drains to ClickHouse and (optionally) Postgres in the background. SQLite is local-first — remote outage never blocks copy.")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
                .fixedSize(horizontal: false, vertical: true)

            // ClickHouse
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Replicate to ClickHouse", isOn: Binding(
                    get: { cfg.clickhouseEnabled },
                    set: { cfg.clickhouseEnabled = $0 }
                ))
                HStack {
                    Text("URL:")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    TextField("URL", text: Binding(
                        get: { cfg.clickhouseURL },
                        set: { cfg.clickhouseURL = $0 }
                    ))
                    .font(.system(size: 11, design: .monospaced))
                }
                HStack {
                    Text("Database:")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    TextField("Database", text: Binding(
                        get: { cfg.clickhouseDatabase },
                        set: { cfg.clickhouseDatabase = $0 }
                    ))
                    .font(.system(size: 11, design: .monospaced))
                    Button("Ping") { Task { await ping() } }
                        .buttonStyle(.bordered)
                }
                if !pingResult.isEmpty {
                    Text(pingResult)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(pingResult.hasPrefix("✓") ? Theme.success : Theme.error)
                }
            }

            Divider().overlay(Theme.divider).padding(.vertical, 4)

            // Postgres
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Replicate to Postgres (via HTTP shim)", isOn: Binding(
                    get: { cfg.postgresEnabled },
                    set: { cfg.postgresEnabled = $0 }
                ))
                HStack {
                    Text("DSN:")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    TextField("DSN", text: Binding(
                        get: { cfg.postgresURL },
                        set: { cfg.postgresURL = $0 }
                    ))
                    .font(.system(size: 11, design: .monospaced))
                }
                HStack {
                    Text("HTTP shim:")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    TextField("e.g. http://127.0.0.1:39260", text: Binding(
                        get: { cfg.postgresHTTPProxy },
                        set: { cfg.postgresHTTPProxy = $0 }
                    ))
                    .font(.system(size: 11, design: .monospaced))
                }
                Text("ClaudeElite doesn't link libpq directly — set an HTTP shim that accepts `POST /insert?table=<t>` with a JSON row body. PeerDB or a tiny Go shim handles the libpq dance. With no shim configured, Postgres rows stay queued (no error).")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().overlay(Theme.divider).padding(.vertical, 4)

            // Drainer cadence
            HStack(spacing: 18) {
                Toggle("Drainer enabled", isOn: Binding(
                    get: { cfg.drainerEnabled },
                    set: { cfg.drainerEnabled = $0 }
                ))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Interval (s)")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    Stepper(value: Binding(
                        get: { cfg.drainIntervalSec },
                        set: { cfg.drainIntervalSec = $0 }
                    ), in: 1...300) {
                        Text("\(cfg.drainIntervalSec)")
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Batch")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    Stepper(value: Binding(
                        get: { cfg.batchSize },
                        set: { cfg.batchSize = $0 }
                    ), in: 1...500) {
                        Text("\(cfg.batchSize)")
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
            }

            // Live status
            VStack(alignment: .leading, spacing: 2) {
                statRow("Pending", "\(cfg.pendingCount)")
                statRow("Sent (since launch)", "\(cfg.sentTotal)")
                if let s = cfg.lastSuccessAt {
                    statRow("Last success", formatDate(s))
                }
                if let f = cfg.lastFailureAt {
                    statRow("Last failure", "\(formatDate(f)) — \(cfg.lastFailureReason ?? "?")",
                            color: Theme.error)
                }
            }
            .font(.system(size: 11, design: .monospaced))
        }
        .font(.system(size: 11))
        .foregroundColor(Theme.text)
        .padding(12)
        .background(Theme.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.top, 14)
    }

    private var statusBadge: some View {
        let (color, label): (Color, String) = {
            if !cfg.drainerEnabled { return (Theme.dimText, "PAUSED") }
            if cfg.pendingCount > 0 && cfg.lastFailureAt != nil
                && (cfg.lastSuccessAt ?? .distantPast) < (cfg.lastFailureAt ?? .distantPast) {
                return (Theme.error, "FAILING")
            }
            if cfg.pendingCount > 0 { return (Theme.warning, "DRAINING") }
            return (Theme.success, "LIVE")
        }()
        return Text(label)
            .font(.system(size: 9, weight: .black, design: .monospaced))
            .tracking(0.8)
            .foregroundColor(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(color)
            .clipShape(Capsule())
    }

    private func statRow(_ label: String, _ value: String,
                         color: Color = Theme.text) -> some View {
        HStack {
            Text(label)
                .foregroundColor(Theme.dimText)
            Text(value)
                .foregroundColor(color)
            Spacer()
        }
    }

    private func formatDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    private func ping() async {
        let url = URL(string: "\(cfg.clickhouseURL)/ping")!
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            let http = resp as? HTTPURLResponse
            let body = String(data: data, encoding: .utf8) ?? ""
            if (http?.statusCode ?? 0) == 200 && body.contains("Ok") {
                pingResult = "✓ ClickHouse reachable (\(cfg.clickhouseURL))"
            } else {
                pingResult = "✗ HTTP \(http?.statusCode ?? -1): \(body.prefix(80))"
            }
        } catch {
            pingResult = "✗ \(error.localizedDescription)"
        }
    }
}

private struct GuestProviderRow: View {
    let info: GuestProviderInfo
    @Binding var refreshTick: Int
    @State private var keyText: String = ""
    @State private var revealed: Bool = false
    @State private var saved: Bool = false

    private var hasKey: Bool { GuestProviders.hasKey(for: info.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(hasKey ? Theme.success : Theme.dimText.opacity(0.35))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.displayName)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text(info.keyLabel)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
                Button {
                    if let url = URL(string: info.homepage) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Text("Get key →")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                Group {
                    if revealed {
                        TextField(hasKey ? "Stored — paste a new key to replace" : "Paste \(info.keyLabel) here",
                                  text: $keyText)
                    } else {
                        SecureField(hasKey ? "Stored — paste a new key to replace" : "Paste \(info.keyLabel) here",
                                    text: $keyText)
                    }
                }
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 6))

                Button { revealed.toggle() } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                        .frame(width: 28, height: 28)
                        .background(Theme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(revealed ? "Hide key" : "Show key")

                Button {
                    let trimmed = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    do {
                        try GuestProviders.setApiKey(trimmed, for: info.id)
                        saved = true
                        keyText = ""
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { saved = false }
                        refreshTick &+= 1
                    } catch {
                        // Silent — user can retry; Keychain failures are rare.
                    }
                } label: {
                    Text(saved ? "Saved" : (hasKey ? "Update" : "Save"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(saved ? Theme.success : Theme.claudeOrange)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .disabled(keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)

                if hasKey {
                    Button {
                        try? GuestProviders.setApiKey("", for: info.id)
                        keyText = ""
                        refreshTick &+= 1
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.error)
                            .frame(width: 28, height: 28)
                            .background(Theme.cardBg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("Remove this API key from Keychain")
                }
            }
        }
        .padding(12)
        .background(Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}


// MARK: - Ollama settings row (local · no API key · live discovery)

private struct OllamaProviderRow: View {
    @Bindable private var disc = OllamaDiscovery.shared
    @State private var copied: String? = nil

    private var statusColor: Color {
        switch disc.status {
        case .online: return Theme.success
        case .offline: return Theme.warning
        case .unknown: return Theme.dimText
        }
    }

    private var statusText: String {
        switch disc.status {
        case .online: return "online · \(disc.discoveredModels.count) model\(disc.discoveredModels.count == 1 ? "" : "s") installed"
        case .offline(let why): return "offline · \(why)"
        case .unknown: return "checking…"
        }
    }

    private let suggestedPulls: [(name: String, blurb: String)] = [
        ("llama3.3", "Meta’s flagship · 70B"),
        ("qwen2.5:14b", "Alibaba · strong open-weight · 14B"),
        ("deepseek-r1:14b", "Reasoning specialist · 14B"),
        ("phi4", "Microsoft small but mighty · 14B"),
        ("mistral", "Compact & fast · 7B"),
        ("llama3.2:3b", "Tiny + lightning-fast · 3B"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Hero
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(LinearGradient(colors: [Color(hex: "00B894"), Color(hex: "00715F")],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: 34, height: 34)
                    Image(systemName: "house.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Ollama").font(.system(size: 14, weight: .heavy))
                            .foregroundColor(Theme.text)
                        Text("LOCAL · UNLIMITED · FREE")
                            .font(.system(size: 8, weight: .black, design: .monospaced))
                            .tracking(0.8)
                            .foregroundColor(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(LinearGradient(colors: [Color(hex: "00B894"), Color(hex: "00715F")],
                                                       startPoint: .leading, endPoint: .trailing))
                            .clipShape(Capsule())
                    }
                    HStack(spacing: 4) {
                        Circle().fill(statusColor).frame(width: 6, height: 6)
                        Text(statusText)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                }
                Spacer()
                Button {
                    Task { await disc.refresh() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: disc.isRefreshing ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                            .rotationEffect(.degrees(disc.isRefreshing ? 360 : 0))
                            .animation(disc.isRefreshing
                                       ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                                       : .default, value: disc.isRefreshing)
                        Text("Refresh")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }

            // Daemon installation hint when offline
            if case .offline = disc.status {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Ollama daemon isn’t reachable at \(OllamaDiscovery.host)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.warning)
                    Text("Install + start Ollama to unlock unlimited local guests:")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    HStack(spacing: 6) {
                        Button {
                            NSWorkspace.shared.open(OllamaDiscovery.downloadURL)
                        } label: {
                            Text("Download from ollama.com →")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(Color(hex: "00B894"))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        OllamaCommandChip(text: "brew install ollama", copied: $copied)
                    }
                }
                .padding(10)
                .background(Theme.warning.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .stroke(Theme.warning.opacity(0.4), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }

            // Installed models grid
            if !disc.discoveredModels.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Installed locally")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundColor(Theme.dimText)
                    let cols = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
                    LazyVGrid(columns: cols, spacing: 6) {
                        ForEach(disc.discoveredModels) { m in
                            HStack(spacing: 7) {
                                Image(systemName: "house.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(Color(hex: "00B894"))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.displayName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(Theme.text)
                                        .lineLimit(1)
                                    Text(m.tagline)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(Theme.dimText)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .background(Theme.surfaceBg)
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(hex: "00B894").opacity(0.3), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }

            // Suggested pulls
            VStack(alignment: .leading, spacing: 6) {
                Text("One-tap install — copies the pull command")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundColor(Theme.dimText)
                let cols = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
                LazyVGrid(columns: cols, spacing: 6) {
                    ForEach(suggestedPulls, id: \.name) { p in
                        OllamaCommandChip(text: "ollama pull \(p.name)",
                                          subtitle: p.blurb,
                                          copied: $copied)
                    }
                }
            }
        }
        .padding(14)
        .background(
            LinearGradient(colors: [Color(hex: "00B894").opacity(0.06), Theme.cardBg],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(Color(hex: "00B894").opacity(0.35), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// Slim mono pill that copies its `text` to the pasteboard when clicked.
private struct OllamaCommandChip: View {
    let text: String
    var subtitle: String? = nil
    @Binding var copied: String?

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                if copied == text { copied = nil }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copied == text ? "checkmark.circle.fill" : "doc.on.doc")
                    .font(.system(size: 10))
                    .foregroundColor(copied == text ? Theme.success : Theme.dimText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(text)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if let sub = subtitle, !sub.isEmpty {
                        Text(sub).font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 6)
                .stroke(copied == text ? Theme.success.opacity(0.6) : Theme.border,
                        lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(copied == text ? "Copied" : "Copy: \(text)")
    }
}

