#!/bin/bash
# Install a queued ClaudeEliteMobile build onto the paired iPhone over Wi-Fi.
#
# deploy.sh always builds, then copies the .app into the pending dir. This
# script (run by deploy.sh directly and every minute by the
# com.claudeelite.ios-autoinstall LaunchAgent) installs it as soon as the
# phone is reachable on the network — no cable, ever. Exits 0 when there's
# nothing to do or the phone is away; the queued build waits for next time.
set -uo pipefail

PENDING="$HOME/Library/Application Support/ClaudeElite/ios-pending"
APP="$PENDING/ClaudeEliteMobile.app"
LOG="$HOME/Library/Logs/ClaudeElite-ios-autoinstall.log"
LOCK="${TMPDIR:-/tmp}/claudeelite-ios-autoinstall.lock"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }

[ -d "$APP" ] || exit 0
mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$APP/Info.plist")

# Pick the paired iPhone and report its reachability ("unavailable" = not on
# the network / asleep with Wi-Fi off).
TMP=$(mktemp)
xcrun devicectl list devices --json-output "$TMP" >/dev/null 2>&1 || true
read -r DEV STATE NAME < <(python3 - "$TMP" <<'PY'
import json, sys
try: d = json.load(open(sys.argv[1]))
except Exception: print("- - -"); sys.exit()
for x in d.get("result", {}).get("devices", []):
    hw, props, conn = x.get("hardwareProperties", {}), x.get("deviceProperties", {}), x.get("connectionProperties", {})
    if hw.get("deviceType") == "iPhone" and conn.get("pairingState") == "paired":
        print(x.get("identifier", "-"), conn.get("tunnelState", "-"), props.get("name", "iPhone").replace(" ", "_"))
        break
else:
    print("- - -")
PY
)
rm -f "$TMP"
[ "$DEV" != "-" ] || { log "no paired iPhone — pair it once in Xcode (Window → Devices, 'Connect via network')"; exit 0; }
[ "$STATE" != "unavailable" ] || exit 0   # phone is away; try again next tick

log "installing queued build on $NAME ($DEV, tunnel=$STATE)…"
if xcrun devicectl device install app --device "$DEV" "$APP" >>"$LOG" 2>&1; then
  rm -rf "$APP"
  log "✓ installed"
  xcrun devicectl device process launch --terminate-existing --device "$DEV" "$BUNDLE_ID" >>"$LOG" 2>&1 \
    && log "✓ launched" || log "installed; launch skipped (phone locked) — it opens normally from the home screen"
  osascript -e "display notification \"Installed on ${NAME//_/ } over Wi-Fi\" with title \"ClaudeEliteMobile\"" 2>/dev/null || true
else
  log "install attempt failed — will retry next tick"
fi
exit 0
