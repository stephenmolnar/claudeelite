# Vault

Secrets manager for the ClaudeElite suite (and any other app you sign with the same team). Stores every credential in macOS Keychain under access group `W2R9K924TP.com.stephen.tools`, exposes a REST API on `127.0.0.1:39210`, writes a JSONL audit log of every operation, and ships a CLI wrapper.

This is the **first app to deploy** on a new machine — every other app in the toolkit reads its credentials through the access group Vault writes to.

## Get started

```bash
./deploy.sh
```

Vault opens. Paste each credential from the team password manager. Done — every other app can now read them via `Secrets.<key>`.

## UI tabs

- **Secrets** — search, brand-aware logos, reveal/copy/edit, rotation badges, "add custom secret" with logo upload, **encrypted bundle export & import** (header buttons).
- **Audit** — every read/write/copy across every app, searchable, filterable, exportable.
- **API** — live REST server status, request sparkline, endpoint breakdown, live tail, clients.
- **Apps** — auto-discovered matrix of which app uses which secret.
- **About** — version, build, identity, paths.

## Sharing secrets with teammates

Secrets are stored in the macOS **data protection keychain** under access group `W2R9K924TP.com.stephen.tools`. Items written by Vault are silently readable by every other app signed with team `W2R9K924TP` and entitled to that group — **no keychain prompts, ever**. Migration from the legacy login keychain runs automatically on first launch of the new build.

Onboarding a teammate:

1. They install Vault (`./deploy.sh`).
2. **You** open Vault → Secrets → **Export** → select the secrets to share → set a passphrase → save the `.vault` file.
3. Send the file and passphrase via separate channels (file via Slack/Drive, passphrase via 1Password share or text).
4. They open Vault → Secrets → **Import** → pick the file → enter passphrase → review the preview → **Import N**.
5. Every other app on the machine immediately reads those secrets silently — zero prompts.

Bundle format: AES-GCM with a PBKDF2-HMAC-SHA256 derived key (200k iterations, 16-byte salt), wrapped in a small JSON envelope. Wrong passphrase fails the GCM auth tag check.

## REST API

Local-only, bearer-auth, bound to `127.0.0.1:39210`. Token rotates on every Vault launch and is written to `~/.config/vault/token` (mode 600).

```bash
TOKEN=$(cat ~/.config/vault/token)
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:39210/v1/secrets
```


## CLI

### `vault-secret` — keychain CRUD via the REST API

```bash
scripts/vault-secret list
scripts/vault-secret get githubToken
scripts/vault-secret set dexscreenerKey "abc123"
scripts/vault-secret rotate githubToken "ghp_new..."
scripts/vault-secret audit --account githubToken --since 1d
```

Symlink `scripts/vault-secret` into `/usr/local/bin/` for global access.

### `vault-cli` — encrypted bundle encrypt/decrypt

Built from the same Package as the app via the `vault-cli` target (the binary is named `vault-cli` to avoid an APFS case-collision with `Vault`). `swift build -c release` produces `.build/release/vault-cli`. Symlink it to `/usr/local/bin/vault-cli` for the friendly name:

```bash
ln -sf "$PWD/.build/release/vault-cli" /usr/local/bin/vault-cli
```

```bash
# Build a bundle from a JSON file (passphrase prompted on TTY)
echo '[{"account":"githubToken","value":"ghp_xxx"}]' > /tmp/in.json
vault-cli encrypt -i /tmp/in.json -o team.vault

# Inspect a bundle without decrypting (metadata only)
vault-cli inspect -i team.vault

# Inspect with passphrase to also list account names
vault-cli inspect -i team.vault -p hunter2

# Decrypt back to JSON for scripting / piping
vault-cli decrypt -i team.vault -o - -p hunter2 | jq .

# Pipe-friendly
cat /tmp/in.json | vault-cli encrypt -i - -o team.vault -p hunter2
```

Bundles produced by the CLI are byte-identical in format to bundles exported by the GUI and vice-versa — both call the same `SecretBundle` codec from `VaultCore`, so there is no envelope drift. Use the GUI's **Import** sheet to load CLI-produced bundles into the keychain (or pipe `vault-cli decrypt` output into `scripts/vault-secret set` for full automation).

## Architecture

The Package ships **three targets**:

- **`VaultCore`** (library) — pure logic, no UI, no AppKit. Holds the shared keychain client and the secret-bundle codec. Consumed by both the GUI and the CLI so the encryption envelope can never silently drift between them.
- **`Vault`** (GUI executable) — SwiftUI app, depends on `VaultCore`.
- **`vault-cli`** (CLI executable, binary product name `vault-cli` to avoid case-collision with `Vault` on APFS) — depends on `VaultCore`.

| File | Target | Responsibility |
|---|---|---|
| `Sources/VaultCore/KeychainStore.swift` | Core | The only writer to the shared keychain access group; performs one-shot legacy → data-protection migration on launch |
| `Sources/VaultCore/SecretBundle.swift` | Core | AES-GCM + PBKDF2 envelope used by both the export/import sheets and the CLI |
| `Sources/Vault/App.swift` | GUI | `@main` entry, kicks off the migration and the API server |
| `Sources/Vault/ContentView.swift` | GUI | Root tab bar |
| `Sources/Vault/BundleExportSheet.swift` | GUI | Multi-select UI + passphrase, writes a `.vault` file |
| `Sources/Vault/BundleImportSheet.swift` | GUI | File picker + passphrase, preview & per-row overwrite, writes selected items to keychain via `VaultStore.save` |
| `Sources/CLI/main.swift` | CLI | `vault-cli` commands: `encrypt`, `decrypt`, `inspect` |
| `Sources/Vault/SecretCatalog.swift` | GUI | Metadata for every known secret (display name, issuer, kind, description) |
| `Sources/Vault/VaultStore.swift` | GUI | View-model glue between `KeychainStore`, `AuditLog`, and the UI |
| `Sources/Vault/SecretsView.swift` | GUI | Secrets tab (with Import / Export header buttons) |
| `Sources/Vault/AuditLog.swift` | GUI | JSONL append-only audit at `~/Library/Application Support/Vault/audit.jsonl` |
| `Sources/Vault/AuditView.swift` | GUI | Audit tab |
| `Sources/Vault/APIServer.swift` | GUI | `NWListener`-backed local HTTP server (no third-party deps) |
| `Sources/Vault/APIView.swift` | GUI | API monitoring tab |
| `Sources/Vault/AppDependencyScanner.swift` | GUI | Walks `apps/*/Sources/Secrets.swift` to map which app uses which key |
| `Sources/Vault/AppsView.swift` | GUI | Apps × Secrets matrix |
| `Sources/Vault/IssuerIcon.swift` | GUI | Brand logo loader (SVG-first, PNG fallback, monogram fallback) |
| `Sources/Vault/Theme.swift` | GUI | color palette |
| `Resources/issuer-*.svg` | GUI | Brand logos (one per issuer) |
| `Vault.entitlements` | GUI | `keychain-access-groups` + `network.client` + `network.server` (Vault is the only app that needs `network.server`) |

## Adding a new secret

1. Open Vault → Secrets → "Add custom secret".
2. Set a camelCase key, pick an issuer, paste the value.
3. (Optional) Drop `Resources/issuer-<slug>.svg` for the brand logo, then rebuild Vault.
4. In the consumer app's `Secrets.swift`, add `static var newKey: String { read("newKey") ?? "" }`.
5. Register the key (and which bundle ids may read it) in `../shared/inventory.json`, then redeploy — `deploy.sh` regenerates the GUI catalog from it.

## Storage

- **Keychain**: every value, under access group `W2R9K924TP.com.stephen.tools`.
- **Audit log**: `~/Library/Application Support/Vault/audit.jsonl` (append-only, JSONL, queryable from the UI or via `vault-secret audit`).
- **API token**: `~/.config/vault/token` (mode 600, regenerated each launch).

No plaintext credentials ever live on disk.

## Auto-restart (LaunchAgent)

A user-level `launchd` agent at `~/Library/LaunchAgents/com.stephen.vault.plist` keeps Vault alive so consumer apps (ClaudeElite, etc.) never hit the REST API while Vault is down.

Behavior:
- **Starts at login** (`RunAtLoad = true`).
- **Respawns on abnormal exit only** (`KeepAlive = { SuccessfulExit = false; Crashed = true; }`). If Vault dies because of port-already-in-use, a crash, or `kill -9`, launchd brings it back. Quitting via Cmd-Q (clean exit) leaves it stopped — relaunch from the Dock or `launchctl kickstart -k gui/$UID/com.stephen.vault` when you want it back.
- **Throttle** of 10 seconds between respawn attempts to avoid CPU burn during a tight crash loop.
- Logs to `/tmp/vault-launchd.out` and `/tmp/vault-launchd.err`.

### Install / reinstall

```bash
launchctl bootout  "gui/$UID" ~/Library/LaunchAgents/com.stephen.vault.plist 2>/dev/null
launchctl bootstrap "gui/$UID" ~/Library/LaunchAgents/com.stephen.vault.plist
launchctl list com.stephen.vault   # confirm PID
```

### Uninstall

```bash
launchctl bootout "gui/$UID" ~/Library/LaunchAgents/com.stephen.vault.plist
rm ~/Library/LaunchAgents/com.stephen.vault.plist
```

### After rebuilding Vault

The deploy script swaps the binary in place. To pick it up: `launchctl kickstart -k gui/$UID/com.stephen.vault`. Or `bootout` + `bootstrap` if you also changed the plist.

## Deploy

```bash
./deploy.sh
```

`deploy.sh` signs the GUI with `Vault.entitlements` and the `vaultd` sub-bundle with `vaultd.entitlements`, then refuses to finish unless both carry your TeamIdentifier.

**Signing identity (important on macOS Sequoia 26+):** This app and any sibling that declares `keychain-access-groups: W2R9K924TP.com.stephen.tools` must be signed with a `Developer ID Application` identity, *not* an `Apple Development` one. Sequoia's `taskgated-helper` rejects the wildcard `W2R9K924TP.*` in the per-app development profile when the binary requests the specific group, while it accepts the same combination under the Developer ID identity. If the app is signed with `Apple Development` and the launch fails with `error=163 / "Unsatisfied entitlements: keychain-access-groups"`, re-sign manually:

```bash
codesign --force --options runtime \
  --entitlements Vault.entitlements \
  --sign "Developer ID Application: <Your Name> (<TEAMID>)" \
  --timestamp /Applications/Vault.app
```
