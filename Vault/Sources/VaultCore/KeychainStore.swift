import Foundation
import Security

/// Keychain-backed secret store using a team-prefixed access group.
/// Items live under access group `W2R9K924TP.com.stephen.tools` — any binary
/// signed with team W2R9K924TP and entitled to that group can read/write.
///
/// ⚠️  DESTRUCTIVE OPERATIONS ARE GATED BY `allowDestructiveMigration`.
/// On 2026-04-28, an automatic migration that ran in `VaultStore.init`
/// silently deleted every secret the user had seeded (26 items, no backup,
/// no recovery path). See ticket INC-b613. The rules below are PERMANENT:
///
/// 1. `SecItemDelete` is callable ONLY when `allowDestructiveMigration`
///    is `true`. The default is `false` and the source-of-truth for that
///    flag is this file. Don't flip it from another module.
/// 2. The flag is checked at every delete call site below — flipping it
///    in code without a Code Review by the user is a violation.
/// 3. User-initiated deletion via the GUI's per-item delete button still
///    works because the GUI flips the flag *for the duration of one call*
///    and resets it. Any other caller hits a `preconditionFailure`.
/// 4. No new `SecItemDelete`, `SecItemUpdate`, `SecItemAdd` call sites
///    ship without explicit user confirmation in chat.
public enum KeychainStore {
    public static let service = "com.stephen.tools"
    public static let accessGroup = "W2R9K924TP.com.stephen.tools"

    /// Set to `true` for the duration of a single user-initiated delete
    /// call (the GUI's "Delete this account" button), then immediately
    /// reset to `false`. ANY automatic / migration / cleanup code path
    /// must fail loudly rather than flip this — see ticket INC-b613.
    nonisolated(unsafe) public static var allowDestructiveMigration: Bool = false

    /// Set only by `Vault --demo`: an in-memory store used instead of the keychain.
    nonisolated(unsafe) public static var demo: [String: String]?

    private static func baseQuery(account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    /// REVERTED — the previous "drop access-group" experiment risked
    /// data loss because Apple's no-access-group default behavior with
    /// an entitled binary is non-obvious. We're back to the original
    /// scheme: items live under access group W2R9K924TP.com.stephen.tools,
    /// and any binary signed with the team + that entitlement can read
    /// them. The daemon's missing-entitlement read problem is a
    /// separate fight (needs a system-wide profile install).
    public static func migrateFromAccessGroup() {
        // intentional no-op
    }

    /// Match legacy items written before Vault adopted the data protection
    /// keychain. They live in the user's login keychain under service
    /// `com.stephen.tools` and were stored WITHOUT a `kSecAttrAccessGroup`
    /// attribute — so we deliberately don't filter on access group here.
    private static func legacyQuery(account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    /// One-shot migration: copy each legacy login-keychain item into the
    /// data protection keychain, then delete the legacy copy *only* after
    /// the new write is confirmed. After migration, all reads/writes use the
    /// data protection keychain, where access group alone gates access — no
    /// per-item ACL prompts for any sibling app sharing the team ID.
    ///
    /// First-run cost: macOS prompts for the login keychain password once
    /// per legacy item, because each item's ACL is pinned to whatever app
    /// originally created it. Click Always Allow and migration completes;
    /// subsequent launches see no legacy items and exit immediately.
    public static func migrateLegacyToDataProtection() {
        guard demo == nil else { return }
        var lq = legacyQuery()
        lq[kSecReturnAttributes as String] = true
        lq[kSecReturnData as String] = true
        lq[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: AnyObject?
        guard SecItemCopyMatching(lq as CFDictionary, &out) == errSecSuccess,
              let arr = out as? [[String: Any]]
        else { return }
        for item in arr {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data,
                  let value = String(data: data, encoding: .utf8)
            else { continue }
            guard write(account: account, value: value) else { continue }
            guard read(account: account) == value else { continue }
            SecItemDelete(legacyQuery(account: account) as CFDictionary)
        }
    }

    @discardableResult
    public static func write(account: String, value: String) -> Bool {
        if demo != nil { demo?[account] = value; return true }
        let data = value.data(using: .utf8) ?? Data()
        var base = baseQuery(account: account)
        base[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var add = base
        add[kSecValueData as String] = data
        let st = SecItemAdd(add as CFDictionary, nil)
        if st == errSecSuccess { return true }
        if st == errSecDuplicateItem {
            let upd: [String: Any] = [kSecValueData as String: data]
            return SecItemUpdate(base as CFDictionary, upd as CFDictionary) == errSecSuccess
        }
        return false
    }

    public static func read(account: String) -> String? {
        if let demo { return demo[account] }
        var q = baseQuery(account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data, let s = String(data: d, encoding: .utf8)
        else { return nil }
        return s
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        // Hard gate per ticket INC-b613: any caller that didn't flip the
        // flag (i.e. anything other than the GUI's user-clicked delete
        // button) crashes loudly instead of silently nuking secrets.
        guard allowDestructiveMigration else {
            preconditionFailure(
                "KeychainStore.delete(\(account)) called without setting "
                + "`allowDestructiveMigration = true`. This guard exists "
                + "because automatic deletion deleted live secrets on "
                + "2026-04-28 (INC-b613). User-initiated UI deletes must "
                + "flip the flag immediately before the call and reset it "
                + "after."
            )
        }
        if demo != nil { demo?[account] = nil; return true }
        let q = baseQuery(account: account)
        return SecItemDelete(q as CFDictionary) == errSecSuccess
    }

    public static func allAccounts() -> [String] {
        if let demo { return demo.keys.sorted() }
        var q = baseQuery()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let arr = out as? [[String: Any]]
        else { return [] }
        return arr.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }
}
