import Foundation
import SwiftUI

@MainActor
@Observable final class AuthManager {
    static let shared = AuthManager()

    enum Source: String, Codable, Equatable {
        case none, cli, apiKey
        var label: String {
            switch self {
            case .none:   return "Not signed in"
            case .cli:    return "Claude Code CLI"
            case .apiKey: return "API key"
            }
        }
        var icon: String {
            switch self {
            case .none:   return "person.crop.circle.badge.questionmark"
            case .cli:    return "terminal.fill"
            case .apiKey: return "key.fill"
            }
        }
    }

    enum Plan: String, Codable {
        case unknown, free, pro, max, max5x, max20x, team, enterprise
        var label: String {
            switch self {
            case .unknown:    return "Unknown"
            case .free:       return "Free"
            case .pro:        return "Pro"
            case .max:        return "Max"
            case .max5x:      return "Max 5×"
            case .max20x:     return "Max 20×"
            case .team:       return "Team"
            case .enterprise: return "Enterprise"
            }
        }
        var color: Color {
            switch self {
            case .unknown:    return Theme.dimText
            case .free:       return Theme.info
            case .pro:        return Theme.claudeOrange
            case .max:        return Color(hex: "9C7DEB")
            case .max5x:      return Color(hex: "9C7DEB")
            case .max20x:     return Color(hex: "E6B84C")
            case .team:       return Theme.success
            case .enterprise: return Theme.error
            }
        }
    }

    /// Public state — observed by every settings/profile surface.
    var isAuthenticated: Bool = false
    var source: Source = .none
    var email: String = ""
    var displayName: String = ""
    var plan: Plan = .unknown
    var lastValidatedAt: Date?
    var lastError: String = ""
    /// Live `claude auth status --json` — nil until first refresh or if the CLI is missing.
    var cliStatus: CLIAuthStatus?
    /// Flips true once the launch-time refresh() has finished, so first-run
    /// UI can wait for a real answer instead of guessing with a timer.
    var didInitialRefresh = false

    /// Locally-cached profile fields — NOT synced to claude.ai (no public API).
    /// Persisted to ~/Library/Application Support/ClaudeElite/profile.json.
    var preferredName: String = ""
    var workFunction: String = ""
    var personalPreferences: String = ""
    var notifyResponseCompletions: Bool = false
    var notifyClaudeCodeWeb: Bool = false
    var notifyDispatch: Bool = false

    private var profilePath: String {
        DemoMode.supportRoot
            .appendingPathComponent("profile.json").path
    }
    private struct Persisted: Codable {
        var preferredName: String
        var workFunction: String
        var personalPreferences: String
        var displayName: String
        var email: String
        var plan: Plan
        var notifyResponseCompletions: Bool
        var notifyClaudeCodeWeb: Bool
        var notifyDispatch: Bool
    }

    init() {
        loadLocalProfile()
        Task { await refresh() }
    }

    // MARK: - Detect / refresh

    /// Pulls everything fresh: which credential source is active, whether it
    /// still validates, and any account info we can derive (rate-limit tier).
    func refresh() async {
        cliStatus = await CLIAuthStatus.fetch()
        // 1) Prefer user-configured API key over CLI auth so they can override.
        if let _ = try? Keychain.get(account: "anthropic-api-key", service: Keychain.serviceClaudeElite) {
            source = .apiKey
            await validateAPIKey()
        } else if cliStatus?.loggedIn ?? Keychain.exists(service: Keychain.serviceClaudeCLI) {
            source = .cli
            isAuthenticated = true
            lastValidatedAt = Date()
            // Use the CLI itself to derive account info (no cleartext token reads).
            await readCLIAccount()
        } else {
            source = .none
            isAuthenticated = false
        }
        // Plan tier hint from the live rate-limit-event utilization, if the CLI didn't report one
        if cliStatus?.subscriptionType == nil { derivePlanFromRateLimit() }
        didInitialRefresh = true
    }

    /// Test the stored API key against the public /v1/models endpoint.
    @discardableResult
    func validateAPIKey() async -> Bool {
        guard let key = try? Keychain.get(account: "anthropic-api-key", service: Keychain.serviceClaudeElite) else {
            isAuthenticated = false; lastError = "no key stored"; return false
        }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models")!)
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.timeoutInterval = 10
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { isAuthenticated = false; return false }
            if http.statusCode == 200 {
                isAuthenticated = true
                lastValidatedAt = Date()
                lastError = ""
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let arr = json["data"] as? [[String: Any]] {
                    // Sanity check that we can list models
                    _ = arr
                }
                saveLocalProfile()
                return true
            } else {
                isAuthenticated = false
                lastError = "API key rejected (HTTP \(http.statusCode))"
                return false
            }
        } catch {
            isAuthenticated = false
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Mutating actions

    /// Stores an API key in Keychain and validates it. Returns true on success.
    func setAPIKey(_ key: String) async -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try Keychain.set(trimmed, account: "anthropic-api-key",
                             service: Keychain.serviceClaudeElite)
            source = .apiKey
            return await validateAPIKey()
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Detect-and-trust the existing CLI auth without needing the user to
    /// re-paste anything. The Keychain read confirms presence; we don't try
    /// to extract the actual token string (keeping the CLI's encryption envelope intact).
    @discardableResult
    func adoptCLIAuth() async -> Bool {
        cliStatus = await CLIAuthStatus.fetch()
        if cliStatus?.loggedIn ?? Keychain.exists(service: Keychain.serviceClaudeCLI) {
            source = .cli
            isAuthenticated = true
            lastValidatedAt = Date()
            lastError = ""
            await readCLIAccount()
            saveLocalProfile()
            return true
        }
        lastError = "Claude Code CLI is not signed in. Use /login (or Settings → Account) to sign in."
        return false
    }

    /// Sign out: deletes our key from Keychain (does NOT touch the CLI's item).
    func signOut() {
        try? Keychain.delete(account: "anthropic-api-key", service: Keychain.serviceClaudeElite)
        source = .none
        isAuthenticated = false
        email = ""
        displayName = ""
        plan = .unknown
        saveLocalProfile()
    }

    // MARK: - Account info derivation

    /// Best-effort: the only public surface for "who am I" is what `claude`
    /// prints in its `/status` interactive command. Until that gets a non-
    /// interactive variant, we just leave email/name editable and rely on
    /// the rate-limit hint for the plan tier.
    private func readCLIAccount() async {
        if let s = cliStatus, s.loggedIn {
            if let e = s.email, !e.isEmpty { email = e }
            switch s.subscriptionType?.lowercased() {
            case "max"?:        plan = .max
            case "pro"?:        plan = .pro
            case "team"?:       plan = .team
            case "enterprise"?: plan = .enterprise
            case "free"?:       plan = .free
            default: break
            }
        }
        if email.isEmpty {
            // Email defaults to the system username — user can override in settings.
            email = NSUserName() + "@local"
        }
        if displayName.isEmpty {
            displayName = NSFullUserName()
        }
        if preferredName.isEmpty {
            preferredName = NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName()
        }
    }

    /// Map RateLimitStore data into a coarse plan guess. Maxes have higher
    /// 7-day allowances; if we never see throttling we can't be sure.
    private func derivePlanFromRateLimit() {
        let store = RateLimitStore.shared
        if store.utilization > 0.6 && store.utilization < 0.95 {
            plan = .max20x   // lots of headroom typically means Max
        } else if store.utilization >= 0.95 {
            plan = .pro
        }
        // .unknown is fine when we just don't know
    }

    // MARK: - Persistence (local profile only)

    private func loadLocalProfile() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: profilePath)),
              let p = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        preferredName = p.preferredName
        workFunction = p.workFunction
        personalPreferences = p.personalPreferences
        displayName = p.displayName
        email = p.email
        plan = p.plan
        notifyResponseCompletions = p.notifyResponseCompletions
        notifyClaudeCodeWeb = p.notifyClaudeCodeWeb
        notifyDispatch = p.notifyDispatch
    }

    func saveLocalProfile() {
        let dir = URL(fileURLWithPath: profilePath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Persisted(
            preferredName: preferredName,
            workFunction: workFunction,
            personalPreferences: personalPreferences,
            displayName: displayName,
            email: email,
            plan: plan,
            notifyResponseCompletions: notifyResponseCompletions,
            notifyClaudeCodeWeb: notifyClaudeCodeWeb,
            notifyDispatch: notifyDispatch
        )
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(p) {
            try? d.write(to: URL(fileURLWithPath: profilePath))
        }
    }

    /// Convenience: avatar initials from displayName / email / username.
    var avatarInitials: String {
        let src = !preferredName.isEmpty ? preferredName :
                  !displayName.isEmpty   ? displayName :
                  email.isEmpty ? "C" : email
        let parts = src.split(separator: " ").map(String.init)
        let first = parts.first?.first.map(String.init) ?? "C"
        let last = parts.count > 1 ? (parts.last?.first.map(String.init) ?? "") : ""
        return (first + last).uppercased()
    }
}
