import SwiftUI

/// Catalog of all known secrets used across the monorepo.
///
/// To add or remove a secret: edit `shared/inventory.json`'s
/// `secrets` block, then run `bash Vault/scripts/generate-secret-catalog.sh`
/// (Vault/deploy.sh runs the generator automatically). The hand-coded
/// catalog used to drift from inventory; see DEBT-3436. The struct lives
/// here; the array lives in the generated file.
struct SecretEntry: Identifiable, Hashable {
    let id: String
    let key: String          // matches Keychain account + Secrets.<key>
    let displayName: String
    let issuer: String       // brand for the icon (github, etherscan, etc.)
    let issuerURL: String?   // where to manage / rotate the credential
    let kind: Kind
    let description: String

    enum Kind: String {
        case apiKey, bearerToken, password, authString
    }
}

enum SecretCatalog {
    /// All entries, generated from inventory.json.
    static var all: [SecretEntry] { Demo.on ? Demo.catalog : GeneratedSecretCatalog.all }

    static func entry(for key: String) -> SecretEntry? {
        all.first { $0.key == key }
    }
}
