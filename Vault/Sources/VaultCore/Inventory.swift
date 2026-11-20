import Foundation
import CryptoKit

/// Loaded representation of `shared/inventory.json` — the single
/// source of truth for which bundle IDs may read which secrets. The vault
/// server consults this for every request; the client-side AllSecrets
/// generator emits typed accessors from the same file.
public struct Inventory: Codable {
    public let version: Int
    public let team_id: String
    public let vault_bundle_id: String
    public let designated_requirement_template: String
    public let secrets: [String: SecretMeta]
    public let apps: [String: App]

    public struct SecretMeta: Codable {
        public let kind: String
        public let issuer: String
    }

    public struct App: Codable {
        public let name: String
        public let scope: [String]
        /// Extra ops beyond `get`: "scan" (scan_start/scan_status/scan_results/check)
        /// and "stage" (stage/stage_status). Values never leave Vault for either.
        public let capabilities: [String]
        /// Full designated-requirement string for apps not signed with the team
        /// Developer ID (e.g. a pinned self-signed leaf certificate hash).
        public let designated_requirement: String?

        enum CodingKeys: String, CodingKey {
            case name, displayName, scope, scopes, capabilities, designated_requirement
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let n = try c.decodeIfPresent(String.self, forKey: .name)
            let dn = try c.decodeIfPresent(String.self, forKey: .displayName)
            name = n ?? dn ?? ""
            let s = try c.decodeIfPresent([String].self, forKey: .scope)
            let ss = try c.decodeIfPresent([String].self, forKey: .scopes)
            scope = s ?? ss ?? []
            capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
            designated_requirement = try c.decodeIfPresent(String.self, forKey: .designated_requirement)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(scope, forKey: .scope)
            try c.encode(capabilities, forKey: .capabilities)
            try c.encodeIfPresent(designated_requirement, forKey: .designated_requirement)
        }
    }

    /// bundleID → designated requirement, for apps that pin their own.
    public var requirementOverrides: [String: String] {
        var out: [String: String] = [:]
        for (id, a) in apps { if let dr = a.designated_requirement { out[id] = dr } }
        return out
    }

    /// Look the inventory up by bundle ID. Returns nil if the bundle isn't
    /// allowlisted at all — the server treats that as a hard reject.
    public func app(forBundleID id: String) -> App? { apps[id] }

    /// True if this bundle is permitted to read this key. Server enforces
    /// per-request; client only sees keys for which it's authorised.
    public func bundleHasScope(bundleID: String, key: String) -> Bool {
        guard let a = apps[bundleID] else { return false }
        return a.scope.contains(key)
    }

    /// Build the canonical designated-requirement string for a given bundle.
    /// Uses the template from JSON so the substring `W2R9K924TP` only lives
    /// in the inventory, not scattered across server source files.
    public func designatedRequirement(forBundleID bundleID: String) -> String {
        // template: identifier "%@" and anchor apple generic and certificate leaf[subject.OU] = W2R9K924TP
        designated_requirement_template.replacingOccurrences(of: "%@", with: bundleID)
    }

    // MARK: - Loading

    public enum LoadError: Error {
        case notFound
        case decodeFailed(String)
    }

    /// Search order:
    ///   1. $VAULT_INVENTORY, if set
    ///   2. <repo>/shared/inventory.json next to this source file
    ///      (tried early so dev edits to the source tree take effect
    ///      without redeploying Vault.app)
    ///   3. Bundle.main resourceURL (deployed app fallback)
    ///   4. Walk up from the running binary to find `shared/inventory.json`
    public static func load() throws -> Inventory {
        try loadWithIntegrity().0
    }

    /// Same as `load()` but also returns the SHA-256 of the on-disk bytes,
    /// hex-encoded. Logged at server startup and surfaced in the GUI so an
    /// inventory swap (intentional or not) is visible without signing.
    public static func loadWithIntegrity() throws -> (Inventory, String) {
        let candidates = locateCandidates()
        for url in candidates {
            guard let data = try? Data(contentsOf: url) else { continue }
            let digest = SHA256.hash(data: data)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            do {
                let inv = try JSONDecoder().decode(Inventory.self, from: data)
                return (inv, hex)
            } catch {
                throw LoadError.decodeFailed("\(url.path): \(error)")
            }
        }
        throw LoadError.notFound
    }

    private static func locateCandidates() -> [URL] {
        var out: [URL] = []
        if let env = ProcessInfo.processInfo.environment["VAULT_INVENTORY"], !env.isEmpty {
            out.append(URL(fileURLWithPath: env))
        }
        // Vault/Sources/VaultCore/Inventory.swift → <repo>/shared/inventory.json
        out.append(URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared/inventory.json"))
        if let res = Bundle.main.url(forResource: "inventory", withExtension: "json") {
            out.append(res)
        }
        if let exe = Bundle.main.executableURL {
            var dir = exe.deletingLastPathComponent()
            for _ in 0..<8 {
                let candidate = dir.appendingPathComponent("shared/inventory.json")
                out.append(candidate)
                dir = dir.deletingLastPathComponent()
                if dir.path == "/" { break }
            }
        }
        return out
    }
}
