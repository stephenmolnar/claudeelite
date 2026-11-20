import Foundation
import Security

/// Local secure store for mailbox app-passwords, kept in ClaudeElite's own
/// keychain (generic-password items under a private service). ClaudeElite is
/// self-signed, so this needs no provisioning profile — unlike the Vault
/// daemon, which requires an Apple profile that isn't installed yet.
///
/// When the Vault daemon is reachable, `EmailSync` also pulls any mailboxes it
/// serves; until then these locally-entered credentials drive the sync. Shape
/// matches what `EmailSync` expects: (email, password) pairs.
enum EmailCredStore {
    private static let service = "com.claudeelite.email"

    static func accounts() -> [(email: String, password: String)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        var out: [(email: String, password: String)] = []
        for it in items {
            guard let acct = it[kSecAttrAccount as String] as? String,
                  let data = it[kSecValueData as String] as? Data,
                  let pw = String(data: data, encoding: .utf8), !pw.isEmpty else { continue }
            out.append((email: acct, password: pw))
        }
        return out.sorted { $0.email < $1.email }
    }

    static func emails() -> [String] { accounts().map { $0.email } }

    static func set(email: String, password: String) {
        let addr = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !addr.isEmpty, !password.isEmpty else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: addr,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }

    static func remove(email: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: email,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
