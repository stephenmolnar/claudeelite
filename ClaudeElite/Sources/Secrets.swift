import Foundation

/// Vault-backed credential accessors. Keys are read over the Vault daemon's
/// peer-verified socket (see VaultClient); mail accounts still use the
/// daemon's HTTP listing at 127.0.0.1:39210 when it's available. Subsequent
/// reads (`Secrets.githubToken`, etc.) hit the in-memory cache populated
/// at `bootstrap()`.
///
/// All other code paths must read via these typed accessors — direct
/// `KeychainStore` access, hardcoded bearers, or `os.Getenv("…SECRET…")`
/// reads will be caught by the audit suite at commit/push time.
enum Secrets {
    private static var cache: [String: String] = [:]

    static var claudeAccountPassword: String { cache["claudeAccountPassword"] ?? "" }
    static var githubToken: String           { cache["githubToken"] ?? "" }

    /// Prefetch known keys from Vault into the in-memory cache. Call once
    /// from `App.swift`'s root scene `.task`. Safe to call repeatedly —
    /// values are refreshed each call.
    static func bootstrap() async {
        for key in ["claudeAccountPassword", "githubToken"] {
            if let v = await fetch(key) { cache[key] = v }
        }
    }

    /// Every mailbox stored in Vault under category `mail`. Each entry's
    /// `subkey` is the email address and its value is the IMAP app-password.
    /// Used by `EmailSync` to keep the Context Sources email index fresh.
    static func mailAccounts() async -> [(email: String, password: String)] {
        let base = vaultURL
        guard let token = vaultToken,
              let metaURL = URL(string: "\(base)/v1/secrets?category=mail") else { return [] }
        var req = URLRequest(url: metaURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 3
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secrets = payload["secrets"] as? [[String: Any]] else { return [] }
        var out: [(email: String, password: String)] = []
        for entry in secrets {
            guard let key = entry["key"] as? String,
                  let subkey = entry["subkey"] as? String, !subkey.isEmpty else { continue }
            if let value = await fetch(key) { out.append((email: subkey, password: value)) }
        }
        return out
    }

    private static var vaultURL: String {
        ProcessInfo.processInfo.environment["VAULT_URL"] ?? "http://127.0.0.1:39210"
    }

    private static var vaultToken: String? {
        let tokenPath = ProcessInfo.processInfo.environment["VAULT_TOKEN_PATH"]
            ?? "\(NSHomeDirectory())/.config/vault/token"
        guard let token = try? String(contentsOfFile: tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else { return nil }
        return token
    }

    private static func fetch(_ key: String) async -> String? {
        await Task.detached(priority: .utility) { try? VaultClient.get(key) }.value
    }
}
