# Vault

## Architecture: GUI + daemon

Vault ships two binaries inside the same `.app` bundle:

| Binary | Role | Lifetime |
|---|---|---|
| `Vault` (Contents/MacOS/Vault) | SwiftUI GUI for managing secrets, viewing audit log, importing/exporting bundles. Optional. | User-launched |
| `vaultd` (Contents/Library/vaultd.app) | Headless secret server. Owns the Unix-domain socket at `~/Library/Application Support/Vault/secrets.sock`, peer-verifies clients, returns scoped secrets, writes audit log. | launchd KeepAlive |

The daemon is registered as a LaunchAgent (`~/Library/LaunchAgents/com.stephen.vaultd.plist`) on every `Vault/deploy.sh`, with `KeepAlive=true` and `RunAtLoad=true` — the OS auto-starts it on user login and respawns it within `ThrottleInterval=5` seconds if it crashes or is killed. Logs live at `~/Library/Logs/Vault/vaultd.{log,err}`.

The daemon is the **only** process that owns the socket — the GUI never binds it. Previously the GUI had a "fall back to running its own server when the daemon isn't installed" path; that's been removed. If the daemon isn't running, the system is broken and `VaultHealth` reports `daemon offline` so it's visible. There is no fallback.

The GUI's role is purely keychain management UI + audit-log viewer + health badge. It reads/writes keychain via direct `KeychainStore` calls (it carries the `keychain-access-groups` entitlement) and reports daemon health via `VaultHealth`, which probes the unix socket every 3 seconds with a real client request and shows `online | degraded | offline` based on the round trip — not on whether the GUI itself bound the socket.

Manual control:

```bash
# Install/reload daemon (deploy.sh runs this for you)
bash Vault/scripts/install-daemon.sh

# Tear it down — every Vault client app will then crash on bootstrap
bash Vault/scripts/uninstall-daemon.sh

# Status
launchctl print "gui/$(id -u)/com.stephen.vaultd" | head
```

## Build & Deploy

**Always deploy with `deploy.sh` — never a plain `cp` of the binary.**

Canonical command:

    Vault/deploy.sh            # SIGN_IDENTITY=… to override the auto-detected identity

A plain `cp` of the swift-build binary leaves it ad-hoc signed with no embedded provisioning profile, which trips Gatekeeper on subsequent launches. Run deploy.sh whenever the binary changes.

- SPM project: `swift build` from this dir to compile.
- Signing identity: your `Developer ID Application` identity (auto-detected; team must match `Vault.entitlements`).
- Deploys to `/Applications/Vault.app`.
