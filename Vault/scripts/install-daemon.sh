#!/usr/bin/env bash
# install-daemon.sh — register the Vault secret daemon with launchd.
#
# Run once after the first Vault/deploy.sh. Subsequent
# deploys just need to redeploy the binary; launchd notices the new
# inode and respawns. If you ever want to fully reload, this script is
# idempotent — re-running it bootstraps a fresh service.
#
# What this does:
#   1. Renders ~/Library/LaunchAgents/com.stephen.vaultd.plist from the
#      template, substituting the real binary path + log paths.
#   2. Creates ~/Library/Logs/Vault/ if it doesn't exist.
#   3. launchctl bootstraps the service into the user's GUI domain.
#   4. launchctl kickstarts it so it's running before the script exits.

set -euo pipefail

DAEMON_BIN="${1:-/Applications/Vault.app/Contents/Library/vaultd.app/Contents/MacOS/vaultd}"
[ -x "$DAEMON_BIN" ] || { echo "✗ daemon binary not executable: $DAEMON_BIN" >&2; exit 1; }

LABEL="com.stephen.vaultd"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG_DIR="$HOME/Library/Logs/Vault"
TEMPLATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$TEMPLATE_DIR/com.stephen.vaultd.plist.template"

mkdir -p "$LOG_DIR" "$HOME/Library/LaunchAgents"

sed \
  -e "s|__VAULTD_PATH__|$DAEMON_BIN|g" \
  -e "s|__LOG_DIR__|$LOG_DIR|g" \
  -e "s|__HOME__|$HOME|g" \
  "$TEMPLATE" > "$PLIST"

UID_NUM=$(id -u)
DOMAIN="gui/$UID_NUM"

# Idempotent reload: bootout if loaded, then bootstrap fresh. Suppress
# stderr because bootout fails harmlessly when nothing is loaded.
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
# bootout returns before launchd has finished tearing the job down; a
# bootstrap issued too early fails with "5: Input/output error" and leaves
# the daemon unloaded. Wait for it to be gone, then retry bootstrap briefly.
for _ in $(seq 1 20); do
  launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break
  sleep 0.25
done
for attempt in 1 2 3 4 5; do
  launchctl bootstrap "$DOMAIN" "$PLIST" && break
  [ "$attempt" = 5 ] && exit 1
  sleep 1
done
launchctl kickstart "$DOMAIN/$LABEL"

# Brief settle so the daemon has time to bind the socket before we exit.
sleep 1

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  echo "✓ vaultd loaded into $DOMAIN"
  echo "  binary: $DAEMON_BIN"
  echo "  plist:  $PLIST"
  echo "  logs:   $LOG_DIR/vaultd.{log,err}"
else
  echo "✗ launchctl print failed — service did not load. Check:" >&2
  echo "  cat $LOG_DIR/vaultd.err" >&2
  exit 1
fi
