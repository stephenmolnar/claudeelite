#!/usr/bin/env bash
# Generate Vault's GeneratedSecretCatalog.swift from shared/inventory.json.
# Run automatically by Vault/deploy.sh. Manual:
#   bash Vault/scripts/generate-secret-catalog.sh
set -euo pipefail

VAULT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$VAULT_DIR/.." && pwd)"
INVENTORY="$REPO_ROOT/shared/inventory.json"
OUT="$VAULT_DIR/Sources/Vault/GeneratedSecretCatalog.swift"

[ -f "$INVENTORY" ] || { echo "no inventory at $INVENTORY" >&2; exit 1; }

python3 - "$INVENTORY" "$OUT" <<'PY'
import json, sys, re, datetime
inv_path, out_path = sys.argv[1], sys.argv[2]
inv = json.load(open(inv_path))
secrets = inv.get("secrets", {})

# Allowed kind values match SecretEntry.Kind in SecretCatalog.swift.
ALLOWED_KIND = {"apiKey", "bearerToken", "password", "authString"}

# Default display-name humanizer: turn camelCase / snake_case into Title Case.
def humanize(key: str) -> str:
    s = re.sub(r"(?<!^)(?=[A-Z])", " ", key)
    s = s.replace("_", " ").strip()
    return " ".join(w[:1].upper() + w[1:] for w in s.split())

def swift_string(s: str) -> str:
    if s is None:
        return "nil"
    escaped = s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
    return f'"{escaped}"'

lines = [
    "// GENERATED FILE — do not edit by hand.",
    "// Source:    shared/inventory.json (`secrets` block)",
    "// Generator: Vault/scripts/generate-secret-catalog.sh",
    f"// Run at:    {datetime.datetime.utcnow().isoformat(timespec='seconds')}Z",
    "//",
    "// Adding/removing a secret means editing inventory.json, not this file.",
    "// Vault/deploy.sh re-runs the generator on every build so",
    "// drift between inventory and the GUI catalog is impossible.",
    "",
    "import Foundation",
    "",
    "enum GeneratedSecretCatalog {",
    "    static let all: [SecretEntry] = [",
]

for key in sorted(secrets.keys()):
    meta = secrets[key] or {}
    kind = meta.get("kind", "apiKey")
    if kind not in ALLOWED_KIND:
        kind = "apiKey"
    issuer = meta.get("issuer", "stephen")
    issuer_url = meta.get("issuerURL")
    display = meta.get("displayName") or humanize(key)
    desc = meta.get("description") or f"{display} secret managed by Vault."
    lines += [
        "        SecretEntry(",
        f"            id: {swift_string(key)},",
        f"            key: {swift_string(key)},",
        f"            displayName: {swift_string(display)},",
        f"            issuer: {swift_string(issuer)},",
        f"            issuerURL: {swift_string(issuer_url)},",
        f"            kind: .{kind},",
        f"            description: {swift_string(desc)}",
        "        ),",
    ]

lines += [
    "    ]",
    "}",
    "",
]

open(out_path, "w").write("\n".join(lines))
print(f"→ wrote {out_path} ({len(secrets)} entries)")
PY
