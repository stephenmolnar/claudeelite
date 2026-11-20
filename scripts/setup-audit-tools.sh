#!/usr/bin/env bash
# setup-audit-tools.sh — one-time builder for the AST scanners.
#
# Run after fresh clone (or any time the tool sources change). Hooks call this
# automatically if either binary is missing, but you can run it manually too.
#
# Builds:
#   scripts/audit-swift-ast/.build/release/audit-swift-ast
#   scripts/audit-go-ast/audit-go-ast

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "→ Building Swift AST scanner (swift-syntax, this may take a minute)…"
(
  cd "$REPO_ROOT/scripts/audit-swift-ast"
  swift build -c release
)
SWIFT_BIN="$REPO_ROOT/scripts/audit-swift-ast/.build/release/audit-swift-ast"
[ -x "$SWIFT_BIN" ] || { echo "✗ Swift AST scanner build failed"; exit 1; }
echo "  ✓ $SWIFT_BIN"

echo "→ Building Go AST scanner…"
(
  cd "$REPO_ROOT/scripts/audit-go-ast"
  if [ -x "/usr/local/go/bin/go" ]; then
    /usr/local/go/bin/go build -o audit-go-ast .
  else
    go build -o audit-go-ast .
  fi
)
GO_BIN="$REPO_ROOT/scripts/audit-go-ast/audit-go-ast"
[ -x "$GO_BIN" ] || { echo "✗ Go AST scanner build failed"; exit 1; }
echo "  ✓ $GO_BIN"

echo
echo "✅ AST tools ready."
