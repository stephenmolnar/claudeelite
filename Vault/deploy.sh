#!/usr/bin/env bash
# Vault deploy — build, assemble, sign, install the vaultd LaunchAgent, launch.
#
# Usage:
#   Vault/deploy.sh [--debug] [--dest /path/Vault.app] [--no-daemon] [--no-launch]
#
# Environment:
#   SIGN_IDENTITY   codesigning identity (default: first "Developer ID Application"
#                   identity in your keychain, else first "Apple Development")
#   VAULT_PROFILE   Developer ID provisioning profile to embed (default:
#                   Vault/profiles/vault.provisionprofile). Required: macOS kills
#                   binaries that claim a keychain access group without one.
#
# Team ID and bundle ids come from the repo itself (Vault.entitlements and
# shared/inventory.json) — run scripts/configure-identity.sh once to set them.
set -euo pipefail

VAULT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$VAULT_DIR/.." && pwd)"
CONFIG=release
DEST=/Applications/Vault.app
INSTALL_DAEMON=1
LAUNCH=1
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG=debug ;;
    --dest) DEST="$2"; shift ;;
    --no-daemon) INSTALL_DAEMON=0 ;;
    --no-launch) LAUNCH=0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

TEAM_ID=$(/usr/libexec/PlistBuddy -c "Print :keychain-access-groups:0" "$VAULT_DIR/Vault.entitlements" | cut -d. -f1)
BUNDLE_ID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["vault_bundle_id"])' "$REPO_ROOT/shared/inventory.json")
DAEMON_BUNDLE_ID="${BUNDLE_ID}d"
[[ "$TEAM_ID" != YOUR*ID ]] || { echo "✗ run scripts/configure-identity.sh <TEAM_ID> <BUNDLE_PREFIX> first" >&2; exit 1; }

if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
  [ -n "$SIGN_IDENTITY" ] || SIGN_IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
fi
[ -n "${SIGN_IDENTITY:-}" ] || { echo "✗ no codesigning identity found — set SIGN_IDENTITY" >&2; exit 1; }
PROFILE="${VAULT_PROFILE:-$VAULT_DIR/profiles/vault.provisionprofile}"
[ -f "$PROFILE" ] || { echo "✗ no provisioning profile at $PROFILE (see README.md, step 3)" >&2; exit 1; }
HAVE_PROFILE=1

echo "→ team $TEAM_ID · bundle $BUNDLE_ID · identity \"$SIGN_IDENTITY\""

# Timestamp-tolerant codesign: Apple's timestamp server has outages; fall
# back to --timestamp=none rather than leaving an ad-hoc binary behind.
csign() {
  local out
  if out=$(codesign --timestamp "$@" 2>&1); then [ -n "$out" ] && echo "$out"; return 0; fi
  if grep -qiE "timestamp" <<<"$out"; then
    echo "⚠ timestamp server unavailable — signing without --timestamp" >&2
    codesign --timestamp=none "$@"; return $?
  fi
  echo "$out" >&2; return 1
}

echo "→ Regenerating secret catalog from inventory…"
bash "$VAULT_DIR/scripts/generate-secret-catalog.sh"

echo "→ Building Vault ($CONFIG)…"
( cd "$VAULT_DIR" && swift build -c "$CONFIG" )
BUILD="$VAULT_DIR/.build/$CONFIG"
[ -f "$BUILD/Vault" ] && [ -f "$BUILD/vaultd" ] || { echo "✗ build products missing in $BUILD" >&2; exit 1; }

mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources"
cat > "$DEST/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Vault</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Vault</string>
  <key>CFBundleDisplayName</key><string>Vault</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
</dict>
</plist>
PLIST

[ "$DEST" = /Applications/Vault.app ] && { killall -9 Vault 2>/dev/null || true; sleep 0.3; }
cp "$BUILD/Vault" "$DEST/Contents/MacOS/Vault"

# Resources: replace (not merge) SPM bundles, then the flat Resources/ files.
for b in "$BUILD"/*.bundle; do
  [ -d "$b" ] || continue
  rm -rf "$DEST/Contents/Resources/$(basename "$b")"
  cp -R "$b" "$DEST/Contents/Resources/"
done
for f in "$VAULT_DIR"/Resources/*; do
  [ -e "$f" ] || continue
  if [ -d "$f" ]; then rm -rf "$DEST/Contents/Resources/$(basename "$f")"; cp -R "$f" "$DEST/Contents/Resources/"
  else cp -f "$f" "$DEST/Contents/Resources/"; fi
done
cp "$REPO_ROOT/shared/inventory.json" "$DEST/Contents/Resources/inventory.json"

# vaultd ships as a sub-bundle so it can carry its own embedded profile and
# keychain-access-groups entitlement (AMFI kills bare Mach-Os that claim it).
DAEMON_APP="$DEST/Contents/Library/vaultd.app"
mkdir -p "$DAEMON_APP/Contents/MacOS" "$DAEMON_APP/Contents/Resources"
cp "$BUILD/vaultd" "$DAEMON_APP/Contents/MacOS/vaultd"
cat > "$DAEMON_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>vaultd</string>
  <key>CFBundleIdentifier</key><string>$DAEMON_BUNDLE_ID</string>
  <key>CFBundleName</key><string>vaultd</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
cp "$REPO_ROOT/shared/inventory.json" "$DAEMON_APP/Contents/Resources/inventory.json"
if [ "$HAVE_PROFILE" = 1 ]; then
  cp "$PROFILE" "$DAEMON_APP/Contents/embedded.provisionprofile"
  cp "$PROFILE" "$DEST/Contents/embedded.provisionprofile"
fi

# The daemon is signed with the Vault bundle id so clients' peer verifier
# accepts it as the legitimate server.
echo "→ Signing…"
csign --force --options runtime --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" \
  --entitlements "$VAULT_DIR/vaultd.entitlements" "$DAEMON_APP"
rm -f "$DEST/Contents/MacOS/vaultd"
codesign --remove-signature "$DEST" 2>/dev/null || true
csign --force --options runtime --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" \
  --entitlements "$VAULT_DIR/Vault.entitlements" "$DEST"

# Never "succeed" with an ad-hoc or wrong-team signature — peer verification
# and keychain-access-groups both depend on the TeamIdentifier.
for bin in "$DEST/Contents/MacOS/Vault" "$DAEMON_APP/Contents/MacOS/vaultd"; do
  sig_info="$(codesign -dv --verbose=2 "$bin" 2>&1 || true)"
  if ! grep -q "TeamIdentifier=$TEAM_ID" <<<"$sig_info"; then
    echo "✗ $bin is not signed with team $TEAM_ID:" >&2
    codesign -dv --verbose=2 "$bin" 2>&1 | grep -E "Identifier|TeamIdentifier|Authority" >&2
    exit 1
  fi
done
echo "✓ Vault assembled at $DEST (team $TEAM_ID$([ "$HAVE_PROFILE" = 1 ] && echo ", profile embedded"))"

if [ "$INSTALL_DAEMON" = 1 ]; then
  echo "→ Registering vaultd LaunchAgent…"
  bash "$VAULT_DIR/scripts/install-daemon.sh" "$DAEMON_APP/Contents/MacOS/vaultd"
fi
# The Dock and Finder cache icons by the bundle's modified date, which copying files
# into Contents/ doesn't change. Without this they keep showing the old (or blank) icon.
touch "$DEST"
if [ "$DEST" = /Applications/Vault.app ]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
fi
if [ "$LAUNCH" = 1 ]; then open "$DEST"; fi
