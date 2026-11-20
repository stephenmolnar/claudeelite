#!/usr/bin/env bash
# configure-identity.sh — rebrand a fresh clone to YOUR Apple team + bundle prefix.
#
# Vault's security model is built on code-signing identity: the keychain
# access group, the daemon's peer verification, and every client's expected
# server identity all embed an Apple Team ID and a reverse-DNS bundle prefix.
# This rewrites both across every tracked text file, once, right after cloning.
#
# Usage:
#   scripts/configure-identity.sh <TEAM_ID> <BUNDLE_PREFIX>
#   scripts/configure-identity.sh ABCDE12345 com.example
#
# Find your Team ID at https://developer.apple.com/account (Membership details)
# or: security find-identity -v -p codesigning   (the 10 chars in parentheses)
set -euo pipefail

OLD_TEAM="W2R9K924TP"
OLD_PREFIX="com.stephen"

NEW_TEAM="${1:-}"; NEW_PREFIX="${2:-}"
[ -n "$NEW_TEAM" ] && [ -n "$NEW_PREFIX" ] || { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[[ "$NEW_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "✗ Team ID must be 10 uppercase letters/digits" >&2; exit 1; }
[[ "$NEW_PREFIX" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || { echo "✗ bundle prefix must look like com.example" >&2; exit 1; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

changed=0
while IFS= read -r -d '' f; do
  grep -Iq . "$f" 2>/dev/null || continue          # skip binaries
  if grep -qE "$OLD_TEAM|${OLD_PREFIX//./\\.}\." "$f"; then
    OLD_TEAM="$OLD_TEAM" NEW_TEAM="$NEW_TEAM" OLD_PREFIX="$OLD_PREFIX." NEW_PREFIX="$NEW_PREFIX." \
      perl -pi -e 's/\Q$ENV{OLD_TEAM}\E/$ENV{NEW_TEAM}/g; s/\Q$ENV{OLD_PREFIX}\E/$ENV{NEW_PREFIX}/g' "$f"
    changed=$((changed+1))
  fi
done < <(git ls-files -z)

# The LaunchAgent template's filename carries the old label too.
for t in Vault/scripts/${OLD_PREFIX}.vaultd.plist.template; do
  [ -f "$t" ] && git mv "$t" "Vault/scripts/${NEW_PREFIX}.vaultd.plist.template" 2>/dev/null \
    || { [ -f "$t" ] && mv "$t" "Vault/scripts/${NEW_PREFIX}.vaultd.plist.template"; }
done
perl -pi -e "s/\Q${OLD_PREFIX}.vaultd.plist.template\E/${NEW_PREFIX}.vaultd.plist.template/g" Vault/scripts/install-daemon.sh 2>/dev/null || true

echo "✓ rewrote $changed files: team $OLD_TEAM → $NEW_TEAM, bundle prefix $OLD_PREFIX. → $NEW_PREFIX."
echo "  Review with: git diff --stat"
