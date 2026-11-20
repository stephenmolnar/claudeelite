import Foundation
import Security

/// Thin wrapper over macOS Security framework. All credential storage in
/// ClaudeElite goes through here so we never write secrets to disk in plain
/// text. Items are scoped to one specific service+account so multiple apps
/// don't collide.
enum Keychain {
    /// Service name we use for our OWN secrets (separate from Claude CLI's
    /// "Claude Code-credentials" item, which we only ever read).
    static let serviceClaudeElite = "ClaudeElite"

    /// Service the Claude Code CLI uses. We READ-ONLY this so we can detect
    /// whether the user is already signed in via the CLI and reuse the token.
    static let serviceClaudeCLI = "Claude Code-credentials"

    enum KeychainError: Error {
        case notFound, unexpectedData, status(OSStatus)
        var localizedDescription: String {
            switch self {
            case .notFound: return "no item in keychain"
            case .unexpectedData: return "keychain item not utf8"
            case .status(let s): return "keychain status \(s)"
            }
        }
    }

    @discardableResult
    static func set(_ value: String, account: String, service: String = serviceClaudeElite) throws -> Bool {
        guard let data = value.data(using: .utf8) else { throw KeychainError.unexpectedData }
        // Try update first
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
        ]
        var status = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        return true
    }

    static func get(account: String, service: String = serviceClaudeElite) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { throw KeychainError.notFound }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = result as? Data,
              let s = String(data: data, encoding: .utf8) else { throw KeychainError.unexpectedData }
        return s
    }

    @discardableResult
    static func delete(account: String, service: String = serviceClaudeElite) throws -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return true }
        throw KeychainError.status(status)
    }

    /// Find the first account associated with `service`, regardless of name.
    /// Used to discover the Claude CLI's credential without knowing the OS
    /// username up front.
    static func firstAccount(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        guard let attrs = result as? [String: Any] else { return nil }
        return attrs[kSecAttrAccount as String] as? String
    }

    /// True when *any* item exists for the given service.
    static func exists(service: String) -> Bool {
        firstAccount(service: service) != nil
    }
}
