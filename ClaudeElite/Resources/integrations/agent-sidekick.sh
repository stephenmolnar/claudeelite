#!/usr/bin/env bash
# Live agent sidekick — one-liner that streams ticket events into a
# tail-able file. Drop this into your shell profile or run in a tmux
# pane. A separate Claude session can `tail -f` the file and react.
set -euo pipefail

API_JSON="${HOME}/Library/Application Support/ClaudeElite/api.json"
TOKEN_FILE="${HOME}/Library/Application Support/ClaudeElite/api-token.txt"
OUT="${1:-/tmp/ce-events.jsonl}"

BASE=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["baseUrl"])' "$API_JSON")
TOKEN=$(<"$TOKEN_FILE")

echo "tailing ticket events into $OUT (Ctrl-C to stop)"
curl -N -H "Authorization: Bearer $TOKEN" "$BASE/v1/events" \
  | while IFS= read -r line; do
      [[ $line == data:* ]] && {
        echo "${line#data: }" >> "$OUT"
      }
    done
