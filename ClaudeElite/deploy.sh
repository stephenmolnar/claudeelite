#!/bin/bash
# ClaudeElite deploy — single source of truth.
#
# Why this script exists: ad-hoc signing (`codesign -s -`) makes macOS treat
# every rebuild as a brand-new app, wiping TCC grants (Full Disk Access,
# Documents, Removable Volumes, etc.). This script ALWAYS signs with the
# stable self-signed `ClaudeElite Dev` identity in the user's login keychain,
# and refuses to finish if the result is ad-hoc. As long as this is the only
# deploy path, the user grants permissions ONCE and they persist forever.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/ClaudeElite.app"
DEST="$APP/Contents/MacOS"
SIGN_IDENTITY="ClaudeElite Dev"

cd "$PROJECT_DIR"

echo "==> Building ClaudeElite + helpers (debug)…"
swift build --build-system native --product ClaudeElite
swift build --build-system native --product TCCNotificationScreenshot

SRC="$PROJECT_DIR/.build/debug/ClaudeElite"
HELPER_SRC="$PROJECT_DIR/.build/debug/TCCNotificationScreenshot"
[ -f "$SRC" ] || { echo "FATAL: build output not found at $SRC"; exit 1; }
[ -f "$HELPER_SRC" ] || { echo "FATAL: helper build output not found at $HELPER_SRC"; exit 1; }

echo "==> Verifying signing identity is available…"
if ! security find-identity -v -p codesigning login.keychain | grep -q "\"$SIGN_IDENTITY\""; then
    echo "FATAL: '$SIGN_IDENTITY' not in login.keychain."
    echo "Create it: Keychain Access → Certificate Assistant → Create a Certificate"
    echo "  Name: $SIGN_IDENTITY"
    echo "  Identity Type: Self Signed Root"
    echo "  Certificate Type: Code Signing"
    exit 1
fi

echo "==> Quitting any running instance…"
osascript -e 'tell application "ClaudeElite" to quit' 2>/dev/null || true
sleep 1

echo "==> Copying binaries into bundle…"
cp "$SRC" "$DEST/ClaudeElite"
[ -f "$PROJECT_DIR/.build/debug/ClaudeElite.debug.dylib" ] && \
    cp "$PROJECT_DIR/.build/debug/ClaudeElite.debug.dylib" "$DEST/ClaudeElite.debug.dylib"
mkdir -p "$APP/Contents/Helpers"
rm -f "$APP/Contents/Helpers/TCCPopupRecorder"   # remove the old renamed helper
cp "$HELPER_SRC" "$APP/Contents/Helpers/TCCNotificationScreenshot"
chmod +x "$APP/Contents/Helpers/TCCNotificationScreenshot"

# Stamp the source path into the bundle so agents opened in /Applications/<App>.app
# know where the editable source is (SourceResolver reads this). Collision-proof:
# each app records its OWN build source, so same-named apps in different trees
# never confuse it.
mkdir -p "$APP/Contents/Resources"
printf '%s\n' "$PROJECT_DIR" > "$APP/Contents/Resources/.source_path"
echo "   stamped source path: $PROJECT_DIR"

# MLX Metal shader library — SwiftPM can't compile it, so it's prebuilt
# (metal/build-metallib.sh) and colocated next to the binary, which is the
# first path MLX's runtime loader checks. Without this, in-process MLX guest
# models fail with "Failed to load the default metallib".
if [ -f "$PROJECT_DIR/metal/mlx.metallib" ]; then
    cp "$PROJECT_DIR/metal/mlx.metallib" "$DEST/mlx.metallib"
    echo "   bundled mlx.metallib for in-process MLX inference"
else
    echo "   WARNING: metal/mlx.metallib missing — MLX guest models will fail. Run metal/build-metallib.sh"
fi

# Helper scripts that live outside the binary: the background-task
# dead-man's switch (run from launchd) and the optional
# exit-code wrapper. Hooks and LaunchAgents reference these by bundle path, so
# they have to land in the bundle on every deploy or the reference goes stale.
if [ -d "$PROJECT_DIR/Resources/scripts" ]; then
    mkdir -p "$APP/Contents/Resources/scripts"
    cp "$PROJECT_DIR/Resources/scripts/"*.py "$APP/Contents/Resources/scripts/" 2>/dev/null || true
    chmod +x "$APP/Contents/Resources/scripts/"*.py 2>/dev/null || true
    echo "   bundled $(ls "$PROJECT_DIR/Resources/scripts" | wc -l | tr -d ' ') helper script(s)"
fi

echo "==> Signing with '$SIGN_IDENTITY'…"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP"

echo "==> Verifying signature…"
SIG=$(codesign -dvv "$APP" 2>&1)
if echo "$SIG" | grep -q "Signature=adhoc"; then
    echo "FATAL: bundle ended up ad-hoc signed despite explicit identity."
    echo "$SIG"
    exit 1
fi
AUTH=$(echo "$SIG" | grep "^Authority=" | head -1)
if [ "$AUTH" != "Authority=$SIGN_IDENTITY" ]; then
    echo "FATAL: expected 'Authority=$SIGN_IDENTITY', got '$AUTH'"
    echo "$SIG"
    exit 1
fi

echo "==> Launching…"
open "$APP"

echo ""
echo "✅ Deployed. Signed with: $AUTH"
echo "   Binary: $(stat -f '%Sm  %z bytes' "$DEST/ClaudeElite")"
