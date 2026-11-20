#!/bin/bash
# Build ClaudeEliteMobile and install it on the paired iPhone over Wi-Fi.
#
# Never needs a cable. The build is queued in
# ~/Library/Application Support/ClaudeElite/ios-pending/ and installed right
# away if the phone is on the network; otherwise the
# com.claudeelite.ios-autoinstall LaunchAgent installs it automatically the
# next time the phone shows up on Wi-Fi.
#
# One-time setup per phone: pair it once (Xcode → Window → Devices and
# Simulators → "Connect via network"). After that, cable-free forever.
set -euo pipefail
cd "$(dirname "$0")"

SCHEME="ClaudeEliteMobile"
DD="build/DerivedData"
PENDING="$HOME/Library/Application Support/ClaudeElite/ios-pending"

echo "==> Building for device (Debug, automatic signing)…"
xcodebuild -project "$SCHEME.xcodeproj" -scheme "$SCHEME" \
  -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" -allowProvisioningUpdates build \
  >/tmp/claudeelitemobile-build.log 2>&1 || { echo "❌ Build failed. Tail:"; tail -30 /tmp/claudeelitemobile-build.log; exit 1; }

APP="$DD/Build/Products/Debug-iphoneos/$SCHEME.app"
[ -d "$APP" ] || { echo "❌ Built .app not found at $APP"; exit 1; }

echo "==> Queueing build for Wi-Fi install…"
mkdir -p "$PENDING"
rm -rf "$PENDING/$SCHEME.app"
cp -R "$APP" "$PENDING/"

# Make sure the background installer is registered (idempotent, cheap).
launchctl print "gui/$(id -u)/com.claudeelite.ios-autoinstall" >/dev/null 2>&1 \
  || bash scripts/install-autoinstall-agent.sh

echo "==> Installing over Wi-Fi…"
bash scripts/install-pending.sh
if [ -d "$PENDING/$SCHEME.app" ]; then
  echo
  echo "📶 The Mac can't reach the iPhone over Wi-Fi right now (the router is"
  echo "   blocking device-to-device traffic, or the phone is away). The build is"
  echo "   queued and installs automatically as soon as the Mac can reach it"
  echo "   (log: ~/Library/Logs/ClaudeElite-ios-autoinstall.log)."
else
  echo
  echo "✅ Installed $SCHEME over Wi-Fi  $(date '+%Y-%m-%d %H:%M:%S')"
fi
