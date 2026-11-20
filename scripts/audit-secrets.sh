#!/usr/bin/env bash
# audit-secrets.sh — diff-aware driver for the secrets-audit pipeline.
#
# Modes:
#   --staged             scan files staged for commit  (pre-commit hook)
#   --range A B          scan files changed between two refs  (pre-push hook)
#   --all                full-tree scan  (genesis / manual)
#   --json               emit JSON report to stdout
#
# Exits non-zero on HIGH/MEDIUM findings.
# and tests/fixtures/* (exercised only by the test harness).
#
# AST scanners: this driver REQUIRES the Swift + Go AST tools to be built.
# If either binary is missing, it auto-runs scripts/setup-audit-tools.sh once.
# A second missing-binary failure aborts loudly — no silent fallback.

set -uo pipefail

MODE="${1:---all}"
shift || true
JSON=0

REPO_ROOT="$(git rev-parse --show-toplevel)"
LIB="$REPO_ROOT/scripts/audit_lib.py"
SETUP="$REPO_ROOT/scripts/setup-audit-tools.sh"

cd "$REPO_ROOT"

# Forward --json flag if passed anywhere on the command line
for a in "$@"; do
  [ "$a" = "--json" ] && JSON=1
done

# ── ensure AST tools exist (one-time auto-build) ──
need_setup=0
[ -x "$REPO_ROOT/scripts/audit-swift-ast/.build/release/audit-swift-ast" ] || need_setup=1
[ -x "$REPO_ROOT/scripts/audit-go-ast/audit-go-ast" ]                       || need_setup=1

if [ "$need_setup" -eq 1 ]; then
  echo "[audit] AST tools missing — running scripts/setup-audit-tools.sh once"
  bash "$SETUP" 1>&2
fi

# Re-check; if still missing, abort loudly.
if [ ! -x "$REPO_ROOT/scripts/audit-swift-ast/.build/release/audit-swift-ast" ] \
|| [ ! -x "$REPO_ROOT/scripts/audit-go-ast/audit-go-ast" ]; then
  echo "✗ audit-secrets.sh: AST tools still missing after setup. ABORT." >&2
  echo "  Build manually: bash scripts/setup-audit-tools.sh" >&2
  exit 2
fi

# ── pick file set per mode ──
JSON_FLAG=""
[ "$JSON" -eq 1 ] && JSON_FLAG="--json"

case "$MODE" in
  --staged)
    FILES="$(git diff --cached --name-only --diff-filter=ACMR || true)"
    LABEL="pre-commit (staged)"
    ;;
  --range)
    A="${1:-}"; B="${2:-}"
    if [ -z "$A" ] || [ -z "$B" ]; then
      echo "usage: audit-secrets.sh --range <local-sha> <remote-sha>" >&2
      exit 2
    fi
    FILES="$(git diff --name-only --diff-filter=ACMR "$A".."$B" || true)"
    LABEL="pre-push ($A..$B)"
    ;;
  --all|--json)
    LABEL="full-tree"
    [ "$MODE" = "--json" ] && JSON_FLAG="--json"
    exec python3 "$LIB" --label "$LABEL" --all-tracked $JSON_FLAG
    ;;
  *)
    echo "audit-secrets.sh: unknown mode: $MODE" >&2
    exit 2
    ;;
esac

# Defense in depth: drop archived app + fixture trees
FILES="$(echo "$FILES" | grep -v '^tests/fixtures/' || true)"

if [ -z "$FILES" ]; then
  echo "[audit] $LABEL — no scannable files in the diff"
  exit 0
fi

exec python3 "$LIB" --label "$LABEL" --files-stdin $JSON_FLAG <<<"$FILES"
