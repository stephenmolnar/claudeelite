import SwiftUI
import AppKit

/// Full-screen auth welcome. Shown as a sheet when the user has no credentials
/// configured, and as a standalone screen if they open it from settings.
struct AuthFlow: View {
    @Binding var isPresented: Bool
    @Bindable var auth = AuthManager.shared
    @State private var apiKey: String = ""
    @State private var validating: Bool = false
    @State private var hasCLI: Bool = Keychain.exists(service: Keychain.serviceClaudeCLI)
    @State private var showKeyField: Bool = false
    @State private var message: String = ""
    @State private var isError: Bool = false
    @State private var showingLogin: Bool = false

    var body: some View {
        ZStack {
            // Vignette background — matches the terminal aesthetic of the rest of the app
            RadialGradient(
                colors: [Theme.bg, Theme.surfaceBg],
                center: .center, startRadius: 80, endRadius: 600
            ).ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                // Mascot + logo hero
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(
                                colors: [Theme.claudeOrange.opacity(0.25), .clear],
                                startPoint: .top, endPoint: .bottom))
                            .frame(width: 200, height: 200)
                            .blur(radius: 30)
                        Mascot(size: 120)
                    }
                    Text("Welcome to Claude Elite")
                        .font(.system(size: 26, weight: .heavy))
                        .foregroundColor(Theme.text)
                    Text("Connect your Claude account to get started")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.dimText)
                }

                VStack(spacing: 12) {
                    // Option 1 — CLI (green check if available)
                    AuthOptionCard(
                        icon: "terminal.fill",
                        title: "Sign in with Claude Code CLI",
                        subtitle: hasCLI
                            ? "Detected — tap to link this account"
                            : "Opens your browser to sign in — no terminal needed",
                        badge: hasCLI ? .available : .neutral,
                        iconColor: hasCLI ? Theme.success : Theme.claudeOrange,
                        action: {
                            guard hasCLI else { showingLogin = true; return }
                            Task {
                                if await auth.adoptCLIAuth() {
                                    message = "Linked via CLI ✓"
                                    isError = false
                                    isPresented = false
                                } else {
                                    message = auth.lastError
                                    isError = true
                                }
                            }
                        }
                    )

                    if hasCLI {
                        Button("Sign in with a different account…") { showingLogin = true }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.claudeOrange)
                    }

                    // Option 2 — Paste API key
                    AuthOptionCard(
                        icon: "key.fill",
                        title: "Paste an Anthropic API key",
                        subtitle: showKeyField
                            ? "Stored in macOS Keychain (service: ClaudeElite)"
                            : "Works with any sk-ant-… key. Stored locally in Keychain.",
                        badge: auth.source == .apiKey ? .available : .neutral,
                        iconColor: Theme.claudeOrange,
                        action: { withAnimation { showKeyField.toggle() } }
                    )

                    if showKeyField {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .foregroundColor(Theme.dimText).font(.system(size: 11))
                            SecureField("sk-ant-api03-…", text: $apiKey)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(Theme.text)
                            if validating {
                                ProgressView().controlSize(.small).scaleEffect(0.7)
                            } else {
                                Button {
                                    Task {
                                        validating = true
                                        let ok = await auth.setAPIKey(apiKey)
                                        validating = false
                                        if ok {
                                            message = "Validated ✓"
                                            isError = false
                                            apiKey = ""
                                            isPresented = false
                                        } else {
                                            message = auth.lastError.isEmpty
                                                ? "Invalid key"
                                                : auth.lastError
                                            isError = true
                                        }
                                    }
                                } label: {
                                    Text("Save & Validate")
                                        .font(.system(size: 11, weight: .semibold))
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(Theme.claudeOrange)
                                        .foregroundColor(.white)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                }
                                .buttonStyle(.plain)
                                .disabled(apiKey.count < 10)
                            }
                        }
                        .padding(10)
                        .background(Theme.surfaceBg)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 22)
                    }

                    // Option 3 — open claude.ai
                    AuthOptionCard(
                        icon: "safari.fill",
                        title: "Open claude.ai",
                        subtitle: "Don't have an account? Sign up at claude.ai, then come back",
                        badge: .neutral,
                        iconColor: Color(hex: "9C7DEB"),
                        action: {
                            NSWorkspace.shared.open(URL(string: "https://claude.ai")!)
                        }
                    )
                }
                .frame(maxWidth: 540)

                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(isError ? Theme.error : Theme.success)
                }

                Spacer()

                Button("Skip for now") { isPresented = false }
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .buttonStyle(.plain)
                    .padding(.bottom, 16)
            }
            .padding(30)
        }
        .frame(minWidth: 640, minHeight: 560)
        .sheet(isPresented: $showingLogin) { CLILoginSheet(isPresented: $showingLogin) }
        .onChange(of: showingLogin) { _, open in
            guard !open else { return }
            hasCLI = Keychain.exists(service: Keychain.serviceClaudeCLI)
            if auth.cliStatus?.loggedIn == true && auth.source == .cli { isPresented = false }
        }
    }
}

struct AuthOptionCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let badge: Badge
    let iconColor: Color
    let action: () -> Void
    @State private var hovering = false

    enum Badge { case available, disabled, neutral
        var label: String? {
            switch self {
            case .available: return "DETECTED"
            case .disabled:  return "NOT AVAILABLE"
            case .neutral:   return nil
            }
        }
        var color: Color {
            switch self {
            case .available: return Theme.success
            case .disabled:  return Theme.dimText
            case .neutral:   return Theme.claudeOrange
            }
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(iconColor.opacity(0.15))
                        .frame(width: 42, height: 42)
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(iconColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Theme.text)
                        if let lbl = badge.label {
                            Text(lbl)
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundColor(badge.color)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(badge.color.opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
            }
            .padding(16)
            .background(hovering ? Theme.cardBg : Theme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(hovering ? Theme.claudeOrange.opacity(0.5) : Theme.border,
                        lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
