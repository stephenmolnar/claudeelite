// GENERATED FILE — do not edit by hand.
// Source:    shared/inventory.json (`secrets` block)
// Generator: Vault/scripts/generate-secret-catalog.sh
// Run at:    2026-12-22T00:54:06Z
//
// Adding/removing a secret means editing inventory.json, not this file.
// Vault/deploy.sh re-runs the generator on every build so
// drift between inventory and the GUI catalog is impossible.

import Foundation

enum GeneratedSecretCatalog {
    static let all: [SecretEntry] = [
        SecretEntry(
            id: "claudeAccountPassword",
            key: "claudeAccountPassword",
            displayName: "Claude Account Password",
            issuer: "anthropic",
            issuerURL: "https://claude.ai",
            kind: .password,
            description: "Login password for the Claude account used by ClaudeElite."
        ),
        SecretEntry(
            id: "exampleServiceApiKey",
            key: "exampleServiceApiKey",
            displayName: "Example service API key",
            issuer: "example",
            issuerURL: nil,
            kind: .apiKey,
            description: "Placeholder showing how to add a secret. Scope it to an app in the `apps` block below; that app's generated accessor then exposes it."
        ),
        SecretEntry(
            id: "githubToken",
            key: "githubToken",
            displayName: "GitHub PAT",
            issuer: "github",
            issuerURL: "https://github.com/settings/tokens?type=beta",
            kind: .apiKey,
            description: "Fine-grained PAT used by ClaudeElite for repo metadata, README fetches and contributor lookups."
        ),
    ]
}
