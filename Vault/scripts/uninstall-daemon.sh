#!/usr/bin/env bash
# uninstall-daemon.sh — unload and remove the Vault secret daemon.
#
# Use when you want every Vault client app to fail closed (no socket =
# preconditionFailure on Vault.bootstrap). Reversible by running
# install-daemon.sh again.

set -euo pipefail

LABEL="com.stephen.vaultd"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
UID_NUM=$(id -u)
DOMAIN="gui/$UID_NUM"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
rm -f "$PLIST"

# Force-cleanup the socket file so a future GUI run can bind it.
rm -f "$HOME/Library/Application Support/Vault/secrets.sock"

echo "✓ vaultd unloaded and plist removed"
echo "  rm $PLIST"
