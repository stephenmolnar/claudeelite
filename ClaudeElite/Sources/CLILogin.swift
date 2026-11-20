import SwiftUI
import AppKit

/// Snapshot of `claude auth status --json`.
struct CLIAuthStatus: Codable, Equatable {
    var loggedIn: Bool
    var authMethod: String?
    var apiProvider: String?
    var email: String?
    var orgName: String?
    var subscriptionType: String?
    var loginExpiresAt: String?

    var expiresDate: Date? {
        guard let s = loginExpiresAt else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    var methodLabel: String {
        switch authMethod {
        case "claude.ai": return "Claude subscription"
        case "console", "api_key", "apiKey": return "Anthropic Console"
        case let m?: return m
        case nil: return "—"
        }
    }

    static func fetch() async -> CLIAuthStatus? {
        guard let r = try? await ClaudeCLI.run(["auth", "status", "--json"], timeout: 15),
              let data = r.stdout.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CLIAuthStatus.self, from: data)
    }
}

/// Drives `claude auth login` without a terminal. The CLI opens the browser
/// itself (localhost callback completes automatically); if the callback can't
/// reach us it falls back to "Paste code here if prompted >", which we answer
/// by writing to its stdin.
@MainActor
@Observable final class CLILoginController {
    static let shared = CLILoginController()

    enum Method: String, CaseIterable, Identifiable {
        case claudeai, console, sso
        var id: String { rawValue }
        var label: String {
            switch self {
            case .claudeai: return "Claude subscription (Pro / Max / Team)"
            case .console:  return "Anthropic Console (API billing)"
            case .sso:      return "Single sign-on (SSO)"
            }
        }
        var flag: String { "--\(rawValue)" }
    }

    enum Phase: Equatable { case idle, waiting, succeeded, failed(String) }

    var phase: Phase = .idle
    var output: String = ""
    var manualURL: URL?
    var codePrompted = false

    private var proc: Process?
    private var stdin: Pipe?

    var isRunning: Bool { phase == .waiting }

    func start(method: Method, email: String) {
        cancel()
        output = ""
        manualURL = nil
        codePrompted = false
        phase = .waiting

        var args = ["auth", "login", method.flag]
        let e = email.trimmingCharacters(in: .whitespaces)
        if !e.isEmpty { args += ["--email", e] }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: ClaudeBinary.path)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            Task { @MainActor in self?.ingest(s) }
        }
        p.terminationHandler = { [weak self] proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            let code = proc.terminationStatus
            Task { @MainActor in await self?.finished(code: code, process: proc) }
        }
        do {
            try p.run()
            proc = p
            stdin = inPipe
        } catch {
            phase = .failed("Couldn't launch Claude Code CLI at \(ClaudeBinary.path): \(error.localizedDescription)")
        }
    }

    func submitCode(_ code: String) {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, let h = stdin?.fileHandleForWriting else { return }
        try? h.write(contentsOf: Data((c + "\n").utf8))
    }

    func cancel() {
        if let p = proc, p.isRunning { p.terminate() }
        proc = nil
        stdin = nil
        if phase == .waiting { phase = .idle }
    }

    func reset() {
        cancel()
        phase = .idle
        output = ""
        manualURL = nil
        codePrompted = false
    }

    /// `claude auth logout`, then refresh app auth state.
    func logout() async -> Bool {
        let r = try? await ClaudeCLI.run(["auth", "logout"], timeout: 20)
        await AuthManager.shared.refresh()
        return r?.exitCode == 0
    }

    private func ingest(_ chunk: String) {
        output += chunk
        if manualURL == nil,
           let r = output.range(of: #"https://\S+oauth/authorize\S+"#, options: .regularExpression) {
            manualURL = URL(string: String(output[r]))
        }
        if output.localizedCaseInsensitiveContains("paste code") { codePrompted = true }
    }

    private func finished(code: Int32, process: Process) async {
        guard process === proc else { return }
        proc = nil
        stdin = nil
        await AuthManager.shared.refresh()
        if code == 0, AuthManager.shared.cliStatus?.loggedIn == true {
            phase = .succeeded
        } else if phase == .waiting {
            let tail = output.split(separator: "\n").last.map(String.init) ?? ""
            phase = .failed(tail.isEmpty ? "Login exited with code \(code)" : tail)
        }
    }
}

/// The `/login` sheet — also opened from the welcome screen and Settings.
struct CLILoginSheet: View {
    @Binding var isPresented: Bool
    @Bindable var ctl = CLILoginController.shared
    @Bindable var auth = AuthManager.shared
    @State private var method: CLILoginController.Method = .claudeai
    @State private var email = ""
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(Theme.claudeOrange)
                Text("Sign in to Claude Code")
                    .font(.system(size: 18, weight: .heavy))
                    .foregroundColor(Theme.text)
                Spacer()
            }

            if let s = auth.cliStatus, s.loggedIn, ctl.phase == .idle {
                Text("Currently signed in as \(s.email ?? "unknown") · \(s.methodLabel). Signing in again switches accounts.")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
            }

            switch ctl.phase {
            case .idle, .failed:
                form
            case .waiting:
                waiting
            case .succeeded:
                success
            }

            if case .failed(let msg) = ctl.phase {
                Text(msg)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.error)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button(ctl.phase == .succeeded ? "Done" : "Close") {
                    ctl.reset()
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(Theme.bg)
        .onDisappear { if ctl.phase != .waiting { ctl.reset() } }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Account type", selection: $method) {
                ForEach(CLILoginController.Method.allCases) { m in Text(m.label).tag(m) }
            }
            .pickerStyle(.radioGroup)

            HStack {
                Text("Email (optional)").font(.system(size: 12)).foregroundColor(Theme.dimText)
                TextField("you@example.com", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
            }

            Button {
                ctl.start(method: method, email: email)
            } label: {
                Label("Sign in with browser", systemImage: "safari")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Theme.claudeOrange)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)

            Text("Runs `claude auth login`. Credentials are stored by the Claude Code CLI in your macOS Keychain — ClaudeElite never sees the token.")
                .font(.system(size: 10)).foregroundColor(Theme.dimText)
        }
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Finish signing in in your browser…")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text)
            }
            if let url = ctl.manualURL {
                HStack(spacing: 8) {
                    Button("Open sign-in page again") { NSWorkspace.shared.open(url) }
                    Button("Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    }
                }
                .font(.system(size: 11))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(ctl.codePrompted
                     ? "If the browser shows a code instead of returning here, paste it:"
                     : "Waiting for the browser…")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                HStack {
                    SecureField("Authentication code", text: $code)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(submit)
                    Button("Submit", action: submit).disabled(code.isEmpty)
                }
            }
            Button("Cancel") { ctl.cancel() }.font(.system(size: 11))
        }
    }

    private var success: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Signed in", systemImage: "checkmark.seal.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(Theme.success)
            if let s = auth.cliStatus {
                Text("\(s.email ?? "") · \(s.methodLabel)\(s.subscriptionType.map { " · \($0.capitalized)" } ?? "")")
                    .font(.system(size: 12, design: .monospaced)).foregroundColor(Theme.text)
            }
        }
    }

    private func submit() {
        ctl.submitCode(code)
        code = ""
    }
}

/// Compact Claude Code CLI account card for Settings → Profile / Account.
struct CLIAccountCard: View {
    @Bindable var auth = AuthManager.shared
    @State private var showingLogin = false
    @State private var confirmingLogout = false
    @State private var busy = false

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                Circle().fill((signedIn ? Theme.success : Theme.dimText).opacity(0.15))
                    .frame(width: 40, height: 40)
                Image(systemName: "terminal.fill")
                    .foregroundColor(signedIn ? Theme.success : Theme.dimText)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Claude Code CLI")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text)
                if let s = auth.cliStatus, s.loggedIn {
                    Text([s.email, s.methodLabel, s.subscriptionType?.capitalized]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.dimText)
                    if let exp = s.expiresDate {
                        Text("Session renews \(RelativeDateTimeFormatter().localizedString(for: exp, relativeTo: Date()))")
                            .font(.system(size: 10)).foregroundColor(Theme.dimText)
                    }
                } else {
                    Text(FileManager.default.isExecutableFile(atPath: ClaudeBinary.path)
                         ? "Not signed in — chats can't run until you sign in."
                         : "Claude Code CLI not found at \(ClaudeBinary.path).")
                        .font(.system(size: 11)).foregroundColor(Theme.error)
                }
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button(signedIn ? "Switch account" : "Sign in") { showingLogin = true }
                .buttonStyle(.borderedProminent)
                .tint(Theme.claudeOrange)
            if signedIn {
                Button("Sign out") { confirmingLogout = true }
            }
        }
        .sheet(isPresented: $showingLogin) { CLILoginSheet(isPresented: $showingLogin) }
        .confirmationDialog("Sign out of Claude Code?", isPresented: $confirmingLogout) {
            Button("Sign out", role: .destructive) {
                busy = true
                Task { _ = await CLILoginController.shared.logout(); busy = false }
            }
        } message: {
            Text("Runs `claude auth logout`. This also signs out the `claude` command in your terminal.")
        }
        .task { if auth.cliStatus == nil { await auth.refresh() } }
    }

    private var signedIn: Bool { auth.cliStatus?.loggedIn == true }
}
