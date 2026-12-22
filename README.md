# ClaudeElite Suite

A native macOS front-end for the Claude Code CLI, an iPhone companion that
drives it by voice, and a local secrets manager that both of them trust.

> **Not affiliated with Anthropic.** ClaudeElite is an independent, personal project. It is not made,
> endorsed or supported by Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic, PBC, used
> here only to describe what the app works with.

![ClaudeElite chat session](docs/screenshots/01-main.png)

<sub>All screenshots are taken in the app's built-in **Demo Mode** (Settings → Demo Mode), which runs
against a seeded, fictional workspace so nothing real is shown.</sub>

| App | Platform | What it is |
|---|---|---|
| **ClaudeElite** | macOS 14+ | A native desktop front-end for the Claude Code CLI: multi-session chat, projects, tickets, usage/cost analytics, MCP/agents/hooks management, voice dictation, on-device MLX models, and a local HTTP API the phone talks to. |
| **ClaudeEliteMobile** | iOS 17+ | iPhone companion: voice input into the Mac's focused chat, live chat transcripts, new sessions, tickets, updates, push notifications when Claude finishes a reply. |
| **Vault** | macOS 15+ | Local secrets manager. Stores credentials in the macOS keychain and serves them to signed apps over a peer-verified Unix socket (`vaultd`). ClaudeElite uses it for secret scanning/redaction and scoped credentials. |

## Screenshots

| | |
|---|---|
| ![Tickets](docs/screenshots/02-tickets.png) | ![Ticket detail](docs/screenshots/03-ticket-detail.png) |
| **Tickets**: bugs, features and questions tied to projects and sessions, with a local REST API for creating them from scripts, CI or the phone. | **Ticket detail**: per-ticket worktree, message history, cost and time-open stats. |
| ![MCP servers](docs/screenshots/04-mcp-servers.png) | ![Agent Hub](docs/screenshots/05-agent-hub.png) |
| **MCP servers**: status of every configured server at a glance. | **Agent Hub**: other models and tools join a thread as guests through a built-in MCP server. |
| ![Agents](docs/screenshots/06-agents.png) | |
| **Subagents**: edit the Claude Code subagents in `~/.claude/agents` with a live form. | |

## Engineering highlights

- **Demo Mode that can't touch real data.** Instead of guarding individual writes, demo mode relocates every
  storage root (Application Support container and the browsed `~/.claude` tree) at launch, so the real SQLite
  databases are never opened. The mode is frozen per process; toggling it relaunches the app.
- **On-device inference inside the app.** MLX language and image models run in-process, with a prebuilt Metal
  library (SwiftPM can't compile Metal shaders) and a pre-load safety audit that blocks models shipping
  executable code or tampered weights.
- **Secrets with compile-time scoping.** `shared/inventory.json` declares which bundle IDs may read which
  secrets. `vaultd` enforces it at request time over a Unix socket that verifies the caller's code signature,
  and each client's accessor is generated from the same file, so reading an out-of-scope secret fails to compile.
- **Secret scanning that runs on every commit.** Pre-commit and pre-push hooks combine credential-shape regexes,
  a decoding pass and Swift/Go AST scanners. False positives get fixed in the detectors, never allowlisted.
- **Phone ↔ Mac without a server.** Bonjour discovery plus QR pairing, a token-authenticated HTTP + WebSocket API
  on the Mac, APNs push when a reply finishes, and Siri / App Intents for hands-free dictation.

## Layout

```
.
├── ClaudeElite/          macOS app (SwiftPM)            → ClaudeElite/deploy.sh
├── ClaudeEliteMobile/    iOS app (Xcode project)        → ClaudeEliteMobile/deploy.sh
├── Vault/                secrets manager + vaultd       → Vault/deploy.sh
├── shared/
│   ├── Socket/           peer-verified Unix-socket transport (ClaudeElite + Vault)
│   ├── Store/            ClickHouse client (Vault's Backups Health tab)
│   └── inventory.json    which bundle ids may read which Vault secrets
├── scripts/              secrets-audit suite + configure-identity.sh
└── .githooks/            pre-commit / pre-push secret scanning
```

---

## 1. Prerequisites

- **macOS 15 or later** on Apple silicon (Vault needs 15; ClaudeElite runs on 14+).
- **Xcode 16+** with command-line tools: `xcode-select --install`.
- **Claude Code CLI** installed: `curl -fsSL https://claude.ai/install.sh | bash`
  (ClaudeElite looks for it at `~/.local/bin/claude`, `/opt/homebrew/bin/claude`, or `/usr/local/bin/claude`).
  You don't need to sign in from a terminal — ClaudeElite has a built-in `/login`.
- **Apple Developer Program membership** for Vault and the iPhone app (a *Developer ID Application* certificate for Vault; any team for iOS device installs).
- Optional: **Go** (for the secrets-audit AST scanner), **Node 22** (only if you regenerate the dictation vocabulary).

## 2. Clone and set your identity

Vault's security model is built on code signing: the keychain access group,
the daemon's peer verification, and every client's expected server identity
embed an Apple **Team ID** and a reverse-DNS **bundle prefix**. Rewrite both
to yours once, right after cloning:

```bash
git clone <this repo> && cd <repo dir>

# Your 10-character Team ID (shown in parentheses here):
security find-identity -v -p codesigning

scripts/configure-identity.sh ABCDE12345 com.yourname
git diff --stat        # review what changed
```

Enable the secret-scanning hooks:

```bash
git config core.hooksPath .githooks
bash scripts/setup-audit-tools.sh     # builds the Swift + Go AST scanners once
```

## 3. Vault (install first)

Vault is also available on its own at [stephenmolnar/vault](https://github.com/stephenmolnar/vault).

It needs a provisioning profile, because macOS kills any app that claims a
keychain access group without one. At
[developer.apple.com](https://developer.apple.com/account/resources):

1. *Identifiers*: add a macOS App ID with the explicit bundle ID `com.yourname.vault`.
2. *Profiles*: add a *Developer ID* profile for that App ID and your certificate.
3. Save it as `Vault/profiles/vault.provisionprofile` (gitignored).

```bash
Vault/deploy.sh
```

This regenerates the secret catalog from `shared/inventory.json`, builds,
assembles `/Applications/Vault.app` with the `vaultd` daemon as a sub-bundle,
signs both with your Developer ID identity (auto-detected; override with
`SIGN_IDENTITY="Developer ID Application: …"`), verifies the TeamIdentifier,
registers the `vaultd` LaunchAgent, and launches the GUI.

Check it's healthy:

```bash
launchctl print "gui/$(id -u)/com.yourname.vaultd" | head
ls -la ~/Library/Application\ Support/Vault/secrets.sock
```

Add secrets in the Vault GUI (Secrets → *Add*). Shell scripts, which can't be
code-signed, use a separate login-keychain copy that `vaultd` doesn't serve:

```bash
Vault/scripts/vault-secret list
Vault/scripts/vault-secret get githubToken
```

To register a new secret or grant an app access, edit `shared/inventory.json`
(`secrets` + `apps.<bundle id>.scopes`) and re-run `Vault/deploy.sh`.
See [`Vault/README.md`](Vault/README.md) for bundles (encrypted export/import),
the audit log, and the CLI.

## 4. ClaudeElite (macOS)

ClaudeElite signs with a **stable self-signed identity** so macOS privacy
grants (Full Disk Access, microphone, etc.) survive rebuilds. Create it once:

1. Keychain Access → *Certificate Assistant* → *Create a Certificate…*
2. Name **`ClaudeElite Dev`**, Identity Type **Self Signed Root**, Certificate Type **Code Signing**.

Then build and install:

```bash
ClaudeElite/deploy.sh
```

It builds with SwiftPM, copies into `/Applications/ClaudeElite.app`, bundles
the prebuilt MLX Metal library, signs with `ClaudeElite Dev`, and relaunches.

**Let Vault trust ClaudeElite.** Vault admits ClaudeElite by pinning that
self-signed certificate. Put your certificate's SHA-1 into
`shared/inventory.json` → `apps."com.claudeelite.app".designated_requirement`
and redeploy Vault:

```bash
security find-certificate -c "ClaudeElite Dev" -Z | awk '/SHA-1/{print $3}'
# → identifier "com.claudeelite.app" and certificate leaf = H"<that hash>"
Vault/deploy.sh
```

### First run

- **Sign in to Claude:** the welcome screen offers *Sign in with Claude Code CLI*
  (opens your browser; works for Claude Pro/Max/Team subscriptions, Anthropic
  Console, or SSO). Any time later: type **`/login`** in a chat, use the command
  palette, or **Settings → Profile / Account → Sign in**. `/logout` signs out.
  Credentials are stored by the Claude Code CLI in your keychain; ClaudeElite
  never sees the token. Pasting an Anthropic API key is also supported.
- Grant microphone + speech recognition when you first dictate.
- Open a folder as a project and start a session.

### Local API

ClaudeElite runs an HTTP API on port **47821** (LAN + localhost, Bearer-token
auth). The token is in `~/Library/Application Support/ClaudeElite/api-token.txt`;
discovery info is in `~/Library/Application Support/ClaudeElite/api.json`.

```bash
TOKEN=$(cat ~/Library/Application\ Support/ClaudeElite/api-token.txt)
curl -s -H "Authorization: Bearer $TOKEN" http://localhost:47821/v1/health
curl -s -H "Authorization: Bearer $TOKEN" http://localhost:47821/v1/tickets
```

Use `localhost`, not `127.0.0.1` (the listener is IPv6 dual-stack).

## 5. ClaudeEliteMobile (iOS)

1. Open `ClaudeEliteMobile/ClaudeEliteMobile.xcodeproj` once in Xcode and sign in
   with your Apple ID (Xcode → Settings → Accounts). `configure-identity.sh`
   already set `DEVELOPMENT_TEAM` and the bundle ids.
2. Pair the phone for wireless installs **once**: Xcode → Window → Devices and
   Simulators → select the iPhone → *Connect via network* (Developer Mode on).
   After this you never need a cable.
3. Build and install:

   ```bash
   ClaudeEliteMobile/deploy.sh
   ```

   It builds, queues the app, and installs it over Wi-Fi. If the phone isn't on
   the network right now, the `com.claudeelite.ios-autoinstall` LaunchAgent
   (registered automatically) installs the queued build the next time the
   phone shows up on Wi-Fi. Log: `~/Library/Logs/ClaudeElite-ios-autoinstall.log`.
4. **Pair the app with the Mac:** on the Mac open the API dashboard in ClaudeElite and scan the
   pairing QR code with the phone (or let it discover the Mac via Bonjour on
   the same Wi-Fi).

**Push notifications (optional).** Create an APNs auth key (`.p8`) in your
developer account, then tell the Mac app where it is:

```bash
defaults write com.claudeelite.app push.apns.keyID   <KEY_ID>
defaults write com.claudeelite.app push.apns.keyPath ~/Downloads/AuthKey_<KEY_ID>.p8
```

Development-signed phone builds use the APNs sandbox (the default); set
`push.apns.production -bool true` for TestFlight/App Store builds. The APNs
team id is your Team ID; the topic is the phone's bundle id.

## 6. Day-to-day

| Task | Command |
|---|---|
| Rebuild + reinstall the Mac app | `ClaudeElite/deploy.sh` |
| Rebuild + reinstall Vault | `Vault/deploy.sh` |
| Install on the iPhone (over Wi-Fi, queued if away) | `ClaudeEliteMobile/deploy.sh` |
| Full secrets audit of the tree | `scripts/audit-secrets.sh --all` |
| Sign in / switch Claude account | `/login` in any chat |

Commits are scanned by `.githooks/pre-commit` and pushes by
`.githooks/pre-push` (live Vault values, credential-shape regexes, and
Vault-bypass patterns). Don't bypass them with `--no-verify`.

## Troubleshooting

- **"ClaudeElite Dev not in login.keychain"** — create the self-signed identity (section 4).
- **Vault launch fails with `Unsatisfied entitlements: keychain-access-groups`** — Vault must be signed with a *Developer ID Application* identity whose team matches `Vault/Vault.entitlements`, and needs the provisioning profile from step 3.
- **Phone shows Disconnected** — Mac and phone must be on the same network; check `curl http://localhost:47821/v1/health` on the Mac.
- **Chats don't run** — Settings → Account → *Claude Code CLI* card shows sign-in state; use *Sign in*.

## License

[MIT](LICENSE) © 2026 Stephen Molnar. Not affiliated with or endorsed by Anthropic.
