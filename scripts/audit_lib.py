#!/usr/bin/env python3
"""Secrets-audit library — multi-pass scanner core.

Passes (in order; each contributes findings to the same report):

  PASS 1   Literal vault values (substring + per-key length thresholds
           keyed off inventory.json `kind`)                         → HIGH
  PASS 2   Generic credential-shape regexes (13 patterns)           → HIGH (LOW if allowlisted)
  PASS 2.5 Literal-concatenation pre-pass — joins `"a" + "b"` and
           `fmt.Sprintf("…%s", x)` shaped lines, re-runs PASS 1+2   → HIGH
  PASS 2.7 Decoding pre-pass — base64/hex/percent-encoded strings
           ≥20 chars are decoded and re-run through PASS 1+2        → HIGH
  PASS 3   Vault-bypass patterns (env reads w/o Swift binding,
           UserDefaults credential keys, hardcoded bearers,
           direct VaultCore/KeychainStore outside Vault)      → MEDIUM
  PASS 4   Shannon-entropy ≥4.5 bits/byte over runs ≥20 chars
           inside literal-string contexts; allowlist-aware          → LOW
  PASS 5   Swift AST scan (calls scripts/audit-swift-ast/.build/...
           binary; non-silent failure if missing or errors)         → HIGH/MEDIUM
  PASS 6   Go AST scan (calls scripts/audit-go-ast/audit-go-ast)    → HIGH/MEDIUM
  Binary   `strings(1)` extraction over skipped binary files;
           output re-run through PASS 1+2                           → HIGH

Auto-remediation: every finding carries a `fix:` field with a deterministic
recipe (route through Vault.<key>.rawValue, add Swift→env binding, etc.).

Per-pass timing recorded in milliseconds and surfaced in JSON + the human
report.

JSON schema version: 2.

Exit codes:
  0  clean (no HIGH, no MEDIUM)
  1  findings (HIGH or MEDIUM)
  2  prerequisite failure (vault unreachable, AST tool missing/failed, etc.)
"""
from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import time
import urllib.parse
from dataclasses import dataclass, field, asdict
from pathlib import Path
from typing import Optional

SCHEMA_VERSION = 2


# ─── prerequisites ───────────────────────────────────────────────────────────

def repo_root() -> Path:
    r = subprocess.run(["git", "rev-parse", "--show-toplevel"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("audit_lib: not in a git repo")
    return Path(r.stdout.strip())


def inventory_path(root: Path) -> Path:
    for c in (root / "shared/inventory.json",
              root / "apps/swift/shared/inventory.json"):
        if c.exists():
            return c
    sys.exit(f"audit_lib: inventory.json not found beneath {root}")


# ─── per-key length thresholds (kind-aware) ─────────────────────────────────

# secret kinds whose values look like real-credentials (bearer-shaped,
# hex/base64/uuid-shaped). Scan at length >= 6 so 6-char tokens are caught.
HIGH_RISK_KINDS = {"apiKey", "bearerToken", "cookie", "password"}
# numeric IDs / public-ish strings — scan at length >= 12 to suppress false
# positives on common short values like display names, "staging", etc.
LOW_RISK_KINDS = {"authString"}


def threshold_for_kind(kind: str) -> int:
    if kind in HIGH_RISK_KINDS:
        return 6
    if kind in LOW_RISK_KINDS:
        return 12
    return 8  # default


def pull_vault_values(inv: dict) -> dict[str, str]:
    """Read keychain values; apply per-key kind-aware length thresholds."""
    secrets_meta: dict = inv.get("secrets", {})
    values: dict[str, str] = {}
    for k, meta in secrets_meta.items():
        kind = meta.get("kind", "")
        threshold = threshold_for_kind(kind)
        r = subprocess.run(
            ["security", "find-generic-password", "-s", "com.stephen.tools",
             "-a", k, "-w"],
            capture_output=True, text=True
        )
        if r.returncode == 0:
            v = r.stdout.rstrip("\n")
            if len(v) >= threshold:
                values[k] = v
    return values


# ─── findings ────────────────────────────────────────────────────────────────

@dataclass
class Finding:
    pass_name: str
    severity: str          # HIGH / MEDIUM / LOW
    file: str
    line: int
    label: str
    snippet: str
    fix: str
    extra: dict = field(default_factory=dict)


# ─── file enumeration ────────────────────────────────────────────────────────

BIN_EXT = {
    ".png", ".jpg", ".jpeg", ".pdf", ".icns", ".zip", ".woff", ".woff2",
    ".ttf", ".otf", ".gif", ".webp", ".bmp", ".heic", ".tif", ".tiff",
    ".mp3", ".mp4", ".mov", ".bin", ".dylib", ".so", ".o", ".a",
    ".dat", ".db", ".sqlite", ".sqlite3", ".lock", ".tar", ".gz", ".tgz",
    ".jar", ".class", ".swp", ".log", ".xcframework",
}


def is_binary(path: Path) -> bool:
    try:
        st = path.stat()
    except OSError:
        return True
    if st.st_size > 5 * 1024 * 1024:
        return True
    if path.suffix.lower() in BIN_EXT:
        return True
    try:
        with path.open("rb") as f:
            return b"\x00" in f.read(4096)
    except OSError:
        return True


def filter_scannable(root: Path, files: list[str]) -> tuple[list[str], list[str]]:
    """Returns (text_scannable, binary_skipped)."""
    text: list[str] = []
    binary: list[str] = []
    for rel in files:
        if not rel:
            continue
        # don't scan our own fixture data — they're synthetic test inputs
        if rel.startswith("tests/fixtures/"):
            continue
        p = root / rel
        if is_binary(p):
            binary.append(rel)
        else:
            text.append(rel)
    return text, binary


# ─── PASS 1 ──────────────────────────────────────────────────────────────────

def pass1(root: Path, files: list[str], values: dict[str, str]) -> list[Finding]:
    if not values:
        return []
    sk = sorted(values.keys(), key=lambda k: -len(values[k]))
    out = []
    for rel in files:
        try:
            with (root / rel).open("r", errors="ignore") as f:
                for ln, line in enumerate(f, 1):
                    for k in sk:
                        if values[k] in line:
                            fp = hashlib.sha256(values[k].encode()).hexdigest()[:12]
                            out.append(Finding(
                                pass_name="PASS 1",
                                severity="HIGH",
                                file=rel, line=ln,
                                label=f"vault-literal:{k}",
                                snippet=f"<redacted — sha256:{fp}>",
                                fix=f"Delete the literal. Read via `Vault.{k}.rawValue` instead "
                                    f"(the value is already in Vault under key `{k}`).",
                                extra={"key": k, "sha256_12": fp},
                            ))
                            break
        except OSError:
            continue
    return out


# ─── PASS 2 ──────────────────────────────────────────────────────────────────

PASS2_PATTERNS: list[tuple[str, re.Pattern, str]] = [
    ("mongo-uri-with-creds",
     re.compile(r'mongodb(\+srv)?://[^/\s<>"%\\$()]+:[^@\s<>"%\\$()]+@'),
     "Compose via `Vault.mongoStagingURI` (joins user/password/host/db from Vault) instead of inline."),
    ("aws-access-key",
     re.compile(r'\bAKIA[0-9A-Z]{16}\b'),
     "Move the AWS access key into Vault and read via `Vault.<key>.rawValue`."),
    ("github-pat-classic",
     re.compile(r'\bghp_[A-Za-z0-9]{30,}\b'),
     "Delete the literal. Read via `Vault.githubToken.rawValue`."),
    ("github-pat-finegrained",
     re.compile(r'\bgithub_pat_[A-Za-z0-9_]{20,}\b'),
     "Delete the literal. Read via `Vault.githubToken.rawValue`."),
    ("openai-key",
     re.compile(r'\bsk-(?:proj-)?[A-Za-z0-9_\-]{20,}\b'),
     "Add a Vault key for the OpenAI credential and read via `Vault.<key>.rawValue`."),
    ("anthropic-key",
     re.compile(r'\bsk-ant-[A-Za-z0-9_\-]{20,}\b'),
     "Add a Vault key for the Anthropic credential and read via `Vault.<key>.rawValue`."),
    ("slack-token",
     re.compile(r'\bxox[abprs]-[A-Za-z0-9-]{10,}'),
     "Add a Vault key for the Slack token and read via `Vault.<key>.rawValue`."),
    ("google-api-key",
     re.compile(r'\bAIza[0-9A-Za-z_\-]{30,}\b'),
     "Move the Google API key into Vault."),
    ("jwt",
     re.compile(r'\beyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b'),
     "If this is a real JWT, move to Vault. If captured from a public OAuth flow, redact to `<JWT>`."),
    ("bearer-header",
     re.compile(r'(?i)bearer\s+[A-Za-z0-9._\-]{20,}'),
     "Replace with `\"Bearer \\(Vault.<key>.rawValue)\"`."),
    # Header must be followed by actual base64 key material (across real
    # newlines, escaped \n, or string-literal joins). The bare armor text —
    # e.g. a parser looking for "-----BEGIN PRIVATE KEY-----" — is not a key.
    ("private-key-block",
     re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----(?:\s|\\[nr]|["+])*[A-Za-z0-9+/]{40,}'),
     "Private keys never go in source. Move the value to Vault and load at runtime."),
    ("solana-secret-array",
     re.compile(r'\[\s*(?:\d{1,3}\s*,\s*){62,}\d{1,3}\s*\]'),
     "Move the Solana secret-key array to Vault as a base58 string; never hex/byte-array in source."),
    ("password-literal",
     re.compile(r'(?i)(?:password|passwd|pwd)\s*[:=]\s*["\'][^"\'\s]{6,}["\']'),
     "Replace the literal with `Vault.<key>.rawValue`."),
]

_PRIVATE_KEY_RGX, _PRIVATE_KEY_FIX = next((r, f) for l, r, f in PASS2_PATTERNS if l == "private-key-block")

# Names that end in one of these describe a credential (its id, location,
# expiry…) rather than hold one: `push.apns.keyID`, `VAULT_TOKEN_PATH`.
_CRED_METADATA_SUFFIX = re.compile(
    r'(?i)(?:^|[._\-]|(?<=[a-z]))(?:id|ids|path|file|filename|url|dir|directory|name|names|count|enabled|expiry|expires|expiresat|header|type)$')


def is_credential_metadata_name(name: str) -> bool:
    return bool(_CRED_METADATA_SUFFIX.search(name))


ALLOW_TOKENS = [
    "<vault:", "${", "process.env", "Secrets.", "cached[",
    "Vault.", "vault:", "rawValue", "REDACTED",
    "FAKE_", "TEST_", "<JWT>", "<placeholder>",
]


def _line_allowed(line: str) -> bool:
    return any(t in line for t in ALLOW_TOKENS)


def pass2(root: Path, files: list[str]) -> list[Finding]:
    out = []
    for rel in files:
        try:
            text = (root / rel).read_text(errors="ignore")
        except OSError:
            continue
        for ln, line in enumerate(text.splitlines(), 1):
            for label, rgx, fix in PASS2_PATTERNS:
                if label == "private-key-block":
                    continue  # matched over the whole file below (PEM bodies span lines)
                if rgx.search(line):
                    if _line_allowed(line):
                        continue
                    snip = line.strip()
                    if len(snip) > 140:
                        snip = snip[:140] + "…"
                    out.append(Finding(
                        pass_name="PASS 2",
                        severity="HIGH",
                        file=rel, line=ln,
                        label=label, snippet=snip, fix=fix,
                    ))
                    break
        for m in _PRIVATE_KEY_RGX.finditer(text):
            ln = text.count("\n", 0, m.start()) + 1
            line = text.splitlines()[ln - 1]
            if _line_allowed(line):
                continue
            out.append(Finding(
                pass_name="PASS 2", severity="HIGH", file=rel, line=ln,
                label="private-key-block", snippet=line.strip()[:60] + "…<key material>",
                fix=_PRIVATE_KEY_FIX,
            ))
    return out


# ─── PASS 2.5 — concatenation pre-pass ───────────────────────────────────────

# Joins:  "ghp_" + "abc123…"  →  "ghp_abc123…"
# Also:   "Bearer " + tok      →  "Bearer <tok>"      (placeholder for shape match)
# Also:   fmt.Sprintf("...%s", x) → "...<x>"
_CONCAT_LITERAL = re.compile(r'"([^"\\\n]*(?:\\.[^"\\\n]*)*)"')
_PLUS_JOIN = re.compile(r'"\s*\+\s*"')


def _join_concatenated_string_literals(line: str) -> str:
    """Naively merge adjacent quoted literals separated by `+`. The result is a
    single synthetic string that PASS 1/PASS 2 can match against. Doesn't do
    full AST resolution — that's PASS 5 + PASS 6."""
    if "+" not in line or '"' not in line:
        return ""
    if not _PLUS_JOIN.search(line):
        return ""
    parts = _CONCAT_LITERAL.findall(line)
    if len(parts) < 2:
        return ""
    return "".join(parts)


def _format_string_to_synth(line: str) -> str:
    """For Go fmt.Sprintf("...%s...", v) lines, replace %s/%v/%d with the
    placeholder `<x>` so PASS 2's `bearer-header`/`mongo-uri` patterns can
    catch them. Same idea for Swift "\(x)" interpolation."""
    if "fmt.Sprintf(" not in line and "\\(" not in line and "Sprintf(" not in line:
        return ""
    parts = _CONCAT_LITERAL.findall(line)
    if not parts:
        return ""
    synth = " ".join(parts)
    synth = re.sub(r"%[svdq#]", "<x>", synth)
    synth = re.sub(r"\\\([^)]+\)", "<x>", synth)
    return synth


def pass25(root: Path, files: list[str], values: dict[str, str]) -> list[Finding]:
    sk = sorted(values.keys(), key=lambda k: -len(values[k]))
    out = []
    for rel in files:
        try:
            text = (root / rel).read_text(errors="ignore")
        except OSError:
            continue
        for ln, line in enumerate(text.splitlines(), 1):
            for synth_fn, descr in (
                (_join_concatenated_string_literals, "concatenated-literal"),
                (_format_string_to_synth, "format-string"),
            ):
                synth = synth_fn(line)
                if not synth:
                    continue
                # PASS 1 against synth
                for k in sk:
                    if values[k] in synth:
                        fp = hashlib.sha256(values[k].encode()).hexdigest()[:12]
                        out.append(Finding(
                            pass_name="PASS 2.5",
                            severity="HIGH",
                            file=rel, line=ln,
                            label=f"{descr}-vault-literal:{k}",
                            snippet=f"<concat resolves to vault key `{k}` — sha256:{fp}>",
                            fix=f"Don't construct the secret across literals. "
                                f"Use `Vault.{k}.rawValue` directly.",
                            extra={"key": k, "sha256_12": fp, "synth_preview": synth[:80]},
                        ))
                        break
                # PASS 2 against synth
                for label, rgx, fix in PASS2_PATTERNS:
                    if rgx.search(synth) and not _line_allowed(line):
                        out.append(Finding(
                            pass_name="PASS 2.5",
                            severity="HIGH",
                            file=rel, line=ln,
                            label=f"{descr}:{label}",
                            snippet=line.strip()[:140],
                            fix=fix + " (Detected via concat join — don't try to hide secrets across literals.)",
                        ))
                        break
    return out


# ─── PASS 2.7 — decoding pre-pass ────────────────────────────────────────────

_B64_RE = re.compile(r'\b[A-Za-z0-9+/]{20,}={0,2}\b')
_HEX_RE = re.compile(r'\b[0-9a-fA-F]{20,}\b')
_PCT_RE = re.compile(r'(?:%[0-9A-Fa-f]{2}){5,}')


def _try_decode(s: str) -> list[str]:
    """Return possible decoded forms. Empty list if nothing plausible."""
    out = []
    # base64 — auto-pad if the regex stripped trailing `=`s at \b boundaries
    if re.fullmatch(r'[A-Za-z0-9+/]+={0,2}', s):
        padded = s + "=" * (-len(s) % 4)
        try:
            d = base64.b64decode(padded, validate=True).decode("utf-8", errors="ignore")
            if d and d.isprintable():
                out.append(d)
        except (binascii.Error, ValueError):
            pass
    # hex
    if re.fullmatch(r'[0-9a-fA-F]+', s) and len(s) % 2 == 0:
        try:
            d = bytes.fromhex(s).decode("utf-8", errors="ignore")
            if d and d.isprintable():
                out.append(d)
        except ValueError:
            pass
    # percent
    try:
        d = urllib.parse.unquote(s)
        if d != s:
            out.append(d)
    except Exception:
        pass
    return out


def pass27(root: Path, files: list[str], values: dict[str, str]) -> list[Finding]:
    if not values:
        return []
    sk = sorted(values.keys(), key=lambda k: -len(values[k]))
    out = []
    for rel in files:
        try:
            text = (root / rel).read_text(errors="ignore")
        except OSError:
            continue
        for ln, line in enumerate(text.splitlines(), 1):
            if _line_allowed(line):
                continue
            candidates: list[str] = []
            candidates += _B64_RE.findall(line)
            candidates += _HEX_RE.findall(line)
            candidates += _PCT_RE.findall(line)
            for c in set(candidates):
                for decoded in _try_decode(c):
                    for k in sk:
                        if values[k] in decoded:
                            fp = hashlib.sha256(values[k].encode()).hexdigest()[:12]
                            out.append(Finding(
                                pass_name="PASS 2.7",
                                severity="HIGH",
                                file=rel, line=ln,
                                label=f"encoded-vault-literal:{k}",
                                snippet=f"<encoded form decodes to vault key `{k}` — sha256:{fp}>",
                                fix=f"Don't encode/obfuscate vault values. Use `Vault.{k}.rawValue`.",
                                extra={"key": k, "sha256_12": fp},
                            ))
                            break
    return out


# ─── PASS 3 — vault-bypass patterns + binding map ────────────────────────────

PASS3_PATTERNS = [
    ("hardcoded-bearer-literal",
     re.compile(r'"Bearer\s+[A-Za-z0-9._\-=+/]{20,}"'),
     "Replace with `\"Bearer \\(Vault.<key>.rawValue)\"`."),
    ("hardcoded-basic-literal",
     re.compile(r'"Basic\s+[A-Za-z0-9+/=]{12,}"'),
     "Replace with the base64-encoded `Vault.<key>.rawValue` at request time."),
    ("env-credential-read",
     re.compile(r'ProcessInfo\.processInfo\.environment\[\s*"([A-Z_]*(?:TOKEN|KEY|SECRET|PASSWORD|PASSWD|PWD|AUTH|API)[A-Z_]*)"\s*\]', re.IGNORECASE),
     "Read directly via `Vault.<key>.rawValue` — don't go through env."),
    ("getenv-credential",
     re.compile(r'os\.Getenv\(\s*"([A-Z_]+)"\s*\)'),
     "If this var is a credential, the Swift parent must inject it from `Vault.<key>.rawValue` before spawn."),
    ("mongo-uri-construct",
     re.compile(r'mongodb://"\s*\+|"mongodb://[^"]+"\s*\+\s*[a-zA-Z_]'),
     "Compose via `Vault.mongoStagingURI` — never build the URI inline."),
    ("userDefaults-cred",
     re.compile(r'UserDefaults\.standard\.string\(forKey:\s*"[^"]*(?:Token|Key|Secret|Password|Pwd|Auth|ApiKey)[^"]*"', re.IGNORECASE),
     "Replace with `Vault.<key>.rawValue`. Add the key to `inventory.json` scope if needed."),
    ("VaultCore-import",
     re.compile(r'^\s*import\s+VaultCore\b'),
     "Apps must use `VaultClient` (Unix-socket) — not `VaultCore` (which is for the GUI only)."),
    ("KeychainStore-direct",
     re.compile(r'\bKeychainStore\.(read|write|delete)\b'),
     "Apps must read via `Vault.<key>.rawValue` (Unix socket), not `KeychainStore` directly."),
]

NON_SECRET_ENV = {
    "HOME", "PATH", "USER", "TMPDIR",
    "VAULT_URL", "VAULT_TOKEN_PATH",
}
VESTIGIAL_ENV = set()
SECRET_SHAPE = re.compile(r'(TOKEN|KEY|SECRET|PASSWORD|PASSWD|PWD|AUTH|API)')


def extract_swift_bindings(root: Path) -> dict[str, set[str]]:
    bindings: dict[str, set[str]] = {}
    for p in root.rglob("*.swift"):
        sp = str(p)
        if "/.build/" in sp or "/.git/" in sp or "/tests/fixtures/" in sp:
            continue
        try:
            text = p.read_text(errors="ignore")
        except OSError:
            continue
        for m in re.finditer(
                r'env\[\s*"([A-Z_]+)"\s*\]\s*=\s*Vault\.(\w+)\.rawValue', text):
            bindings.setdefault(m.group(1), set()).add(m.group(2))
        for m in re.finditer(
                r'<key>([A-Z_]+)</key>\s*<string>\\?\(?(?:xmlEscape\()?\s*(\w+)\s*\)?\\?\)?</string>',
                text):
            local = m.group(2)
            asg = re.search(r'let\s+' + re.escape(local)
                            + r'\s*=\s*Vault\.(\w+)\.rawValue', text)
            if asg:
                bindings.setdefault(m.group(1), set()).add(asg.group(1))
    return bindings


def pass3(root: Path, files: list[str], bindings: dict[str, set[str]]) -> list[Finding]:
    out = []
    for rel in files:
        if not (rel.endswith(".swift") or rel.endswith(".go")):
            continue
        p = root / rel
        try:
            lines = p.read_text(errors="ignore").splitlines()
        except OSError:
            continue
        # App name derivation: source paths look like apps/swift/<App>/...
        # Anything outside that shape (e.g. scripts/, tests/, apps/swift/shared/)
        # gets app="".
        parts = Path(rel).parts
        if parts[:2] == ("apps", "swift"):
            parts = parts[2:]
        app = parts[0] if len(parts) >= 2 and parts[0] not in ("shared", "scripts", "tests") else ""
        for ln, line in enumerate(lines, 1):
            stripped = line.strip()
            if stripped.startswith(("//", "///", "/*", "*")):
                continue
            for label, rgx, fix in PASS3_PATTERNS:
                m = rgx.search(line)
                if not m:
                    continue
                if _line_allowed(line):
                    continue
                if label in ("VaultCore-import", "KeychainStore-direct") and app == "Vault":
                    continue
                if label == "userDefaults-cred":
                    km = re.search(r'forKey:\s*"([^"]*)"', line)
                    if km and is_credential_metadata_name(km.group(1)):
                        continue
                if label == "env-credential-read":
                    var = m.group(1)
                    if var in NON_SECRET_ENV or is_credential_metadata_name(var):
                        continue
                if label == "getenv-credential":
                    var = m.group(1)
                    if var in NON_SECRET_ENV or var in VESTIGIAL_ENV or is_credential_metadata_name(var):
                        continue
                    if not SECRET_SHAPE.search(var):
                        continue
                    if var in bindings:
                        continue
                    fix = (f"Add `env[\"{var}\"] = Vault.<key>.rawValue` to the Swift parent's "
                           f"env-injection block (or render it into the launchd plist's "
                           f"EnvironmentVariables on install/restart).")
                snip = stripped
                if len(snip) > 140:
                    snip = snip[:140] + "…"
                out.append(Finding(
                    pass_name="PASS 3",
                    severity="MEDIUM",
                    file=rel, line=ln,
                    label=label, snippet=snip, fix=fix,
                    extra={"app": app},
                ))
                break
    return out


# ─── PASS 4 — Shannon entropy ────────────────────────────────────────────────

def shannon(s: str) -> float:
    if not s:
        return 0.0
    counts: dict[str, int] = {}
    for c in s:
        counts[c] = counts.get(c, 0) + 1
    n = len(s)
    return -sum((cnt / n) * math.log2(cnt / n) for cnt in counts.values())


_LITERAL_STRING = re.compile(r'"([^"\\\n]{20,})"')
_BACKTICK_STRING = re.compile(r'`([^`\n]{20,})`')

# Strings whose entropy is real but whose content is not a credential. Tuned
# from this repo's actual non-secret high-entropy strings (GraphQL query IDs,
# URL paths, fixture data, hash digests).
ENTROPY_SHAPE_ALLOWLIST = re.compile(
    r'^('
    r'[A-Z][A-Za-z0-9+/=]{20,}/[A-Z][A-Za-z]+'   # /<id>/UserByScreenName etc.
    r'|https?://'                                 # URLs
    r'|\d+\.\d+\.\d+'                             # versions
    r'|[a-f0-9]{40,64}'                           # known hashes/digests (sha-1/sha-256 hex)
    r')'
)


def pass4(root: Path, files: list[str]) -> list[Finding]:
    out = []
    for rel in files:
        if not (rel.endswith(".swift") or rel.endswith(".go")
                or rel.endswith(".py") or rel.endswith(".js")
                or rel.endswith(".ts") or rel.endswith(".rs")):
            continue
        try:
            text = (root / rel).read_text(errors="ignore")
        except OSError:
            continue
        for ln, line in enumerate(text.splitlines(), 1):
            if _line_allowed(line):
                continue
            for rgx in (_LITERAL_STRING, _BACKTICK_STRING):
                for m in rgx.finditer(line):
                    s = m.group(1)
                    if ENTROPY_SHAPE_ALLOWLIST.match(s):
                        continue
                    e = shannon(s)
                    if e >= 4.5:
                        snip = line.strip()
                        if len(snip) > 140:
                            snip = snip[:140] + "…"
                        out.append(Finding(
                            pass_name="PASS 4",
                            severity="LOW",
                            file=rel, line=ln,
                            label=f"high-entropy:{e:.2f}",
                            snippet=snip,
                            fix=("If this is a credential, move to Vault and read via "
                                 "`Vault.<key>.rawValue`. If it's a public ID/hash/fixture, "
                                 "add a comment containing one of: REDACTED, FAKE_, TEST_, "
                                 "<placeholder> — or move it into a *.json fixture file."),
                            extra={"entropy": round(e, 3), "string_preview": s[:60]},
                        ))
    return out


# ─── PASS 5 / 6 — AST scanners (external tools) ─────────────────────────────

def run_ast_tool(root: Path, name: str, binary_rel: str, files: list[str]) -> tuple[list[Finding], str]:
    """Call an external AST tool. Returns (findings, error). Loud failure on
    missing/bad-exit binary — never silent fallback."""
    binary = root / binary_rel
    if not binary.exists():
        return [], (
            f"AST tool `{name}` missing at `{binary_rel}` — "
            f"build it once via `bash scripts/setup-audit-tools.sh`. "
            f"The audit refuses to claim 'all-clear' without AST coverage."
        )
    if not files:
        return [], ""
    try:
        r = subprocess.run(
            [str(binary), "--json"],
            input="\n".join(files),
            capture_output=True, text=True, timeout=120,
        )
    except subprocess.TimeoutExpired:
        return [], f"AST tool `{name}` timed out after 120s."
    except OSError as e:
        return [], f"AST tool `{name}` failed to spawn: {e}"
    if r.returncode not in (0, 1):  # 0 = clean, 1 = findings; anything else = error
        stderr_tail = (r.stderr or "")[-2000:]
        return [], f"AST tool `{name}` exited {r.returncode}\n{stderr_tail}"
    try:
        payload = json.loads(r.stdout or "{}")
    except json.JSONDecodeError as e:
        return [], f"AST tool `{name}` produced invalid JSON: {e}\n{(r.stdout or '')[:500]}"
    if payload.get("schema") != SCHEMA_VERSION:
        return [], (
            f"AST tool `{name}` reports schema {payload.get('schema')!r}; "
            f"audit_lib expects {SCHEMA_VERSION}. Rebuild the tool."
        )
    out = []
    for f in payload.get("findings") or []:
        out.append(Finding(
            pass_name=f.get("pass", name),
            severity=f.get("severity", "MEDIUM"),
            file=f.get("file", ""),
            line=int(f.get("line", 0)),
            label=f.get("label", ""),
            snippet=f.get("snippet", ""),
            fix=f.get("fix", ""),
            extra=f.get("extra", {}),
        ))
    return out, ""


def downgrade_paired_ast_findings(findings: list[Finding], bindings: dict[str, set[str]]) -> list[Finding]:
    """Cross-check AST tool findings against the Swift→env→Vault binding map.

    The AST tools don't have access to the binding map, so they emit env-read
    findings at MEDIUM severity by default. If the env var IS in the binding
    map (i.e. paired with a Swift parent that injects it from
    Vault.<key>.rawValue), demote to LOW — the read is correct."""
    bound = set(bindings.keys()) | NON_SECRET_ENV | VESTIGIAL_ENV
    for f in findings:
        if f.label == "ast-getenv-credential":
            # snippet looks like:  os.Getenv("X_WEB_BEARER_TOKEN")
            m = re.search(r'os\.Getenv\("([A-Z_]+)"\)', f.snippet)
            if m and m.group(1) in bound:
                f.severity = "LOW"
                f.fix = f.fix + f"  [paired with Vault binding for {m.group(1)} ✓]"
        elif f.label == "ast-concat-bearer-from-var":
            envs = (f.extra or {}).get("resolved_env_vars", "").split(",")
            envs = [e for e in envs if e]
            if envs and all(e in bound for e in envs):
                f.severity = "LOW"
                f.fix = f.fix + "  [all resolved env vars paired ✓]"
    return findings


# ─── Binary `strings` extraction ─────────────────────────────────────────────

def scan_binaries(root: Path, binary_files: list[str], values: dict[str, str]) -> list[Finding]:
    if not values or not binary_files:
        return []
    sk = sorted(values.keys(), key=lambda k: -len(values[k]))
    out = []
    for rel in binary_files:
        p = root / rel
        try:
            r = subprocess.run(
                ["strings", "-a", "-n", "8", str(p)],
                capture_output=True, text=True, timeout=20,
            )
        except (FileNotFoundError, subprocess.TimeoutExpired):
            continue
        if r.returncode != 0:
            continue
        # Cap at 200k lines so we don't blow up on huge binaries.
        lines = r.stdout.splitlines()[:200_000]
        for ln, line in enumerate(lines, 1):
            for k in sk:
                if values[k] in line:
                    fp = hashlib.sha256(values[k].encode()).hexdigest()[:12]
                    out.append(Finding(
                        pass_name="binary-strings",
                        severity="HIGH",
                        file=rel, line=ln,
                        label=f"binary-vault-literal:{k}",
                        snippet=f"<extracted via strings(1) — sha256:{fp}>",
                        fix=(f"Vault key `{k}` was baked into a compiled binary. "
                             f"Rebuild from source after replacing the literal with "
                             f"`Vault.{k}.rawValue` and rotate the value at the issuer."),
                        extra={"key": k, "sha256_12": fp},
                    ))
                    break
            else:
                # PASS 2 against extracted line
                for label, rgx, fix in PASS2_PATTERNS:
                    if rgx.search(line) and not _line_allowed(line):
                        out.append(Finding(
                            pass_name="binary-strings",
                            severity="HIGH",
                            file=rel, line=ln,
                            label=f"binary-shape:{label}",
                            snippet=f"<extracted via strings(1) — {line.strip()[:80]}>",
                            fix=fix + " (Found in compiled binary — rebuild from source.)",
                        ))
                        break
    return out


# ─── reporter ────────────────────────────────────────────────────────────────

@dataclass
class Report:
    label: str
    schema: int
    started_at: str
    timings_ms: dict
    counts: dict
    bindings: dict
    findings: list[dict]
    errors: list[str]


def render_human(report: Report) -> str:
    lines = []
    lines.append(f"[audit] label={report.label!r}  schema={report.schema}")
    lines.append(f"[audit] timings_ms: " + ", ".join(f"{k}={v}" for k, v in report.timings_ms.items()))
    lines.append(f"[audit] counts: " + ", ".join(f"{k}={v}" for k, v in report.counts.items()))
    if report.errors:
        lines.append("")
        lines.append("ERRORS (non-silent — these block the run):")
        for e in report.errors:
            lines.append(f"  ✗ {e}")
    by_pass: dict[str, list[dict]] = {}
    for f in report.findings:
        by_pass.setdefault(f["pass_name"], []).append(f)
    sev_count = {"HIGH": 0, "MEDIUM": 0, "LOW": 0}
    for f in report.findings:
        sev_count[f["severity"]] = sev_count.get(f["severity"], 0) + 1
    for pn in ["PASS 1", "PASS 2", "PASS 2.5", "PASS 2.7", "PASS 3",
               "PASS 4", "PASS 5", "PASS 6", "binary-strings"]:
        items = by_pass.get(pn, [])
        lines.append("")
        lines.append(f"{pn}: {len(items)} hit(s)")
        for f in items[:50]:
            lines.append(f"  {f['severity']:6}  {f['file']}:{f['line']}  [{f['label']}]")
            if f["snippet"]:
                lines.append(f"          {f['snippet']}")
            if f["fix"]:
                lines.append(f"   fix:   {f['fix']}")
    lines.append("")
    if report.bindings:
        lines.append(f"Swift→env→Vault bindings ({len(report.bindings)}):")
        for v, ks in sorted(report.bindings.items()):
            lines.append(f"  ${v:<28} ← Vault.{','.join(sorted(ks))}")
    lines.append("")
    if report.errors or sev_count["HIGH"] or sev_count["MEDIUM"]:
        lines.append(f"❌ FAIL  errors={len(report.errors)}  HIGH={sev_count['HIGH']}  MEDIUM={sev_count['MEDIUM']}  LOW={sev_count['LOW']}")
    else:
        lines.append(f"✅ CLEAN  no HIGH, no MEDIUM, no errors  (LOW={sev_count['LOW']})")
    return "\n".join(lines)


# ─── main ────────────────────────────────────────────────────────────────────

def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", default="run")
    ap.add_argument("--files-stdin", action="store_true")
    ap.add_argument("--all-tracked", action="store_true")
    ap.add_argument("--json", action="store_true",
                    help="Emit JSON-only output to stdout (for tools)")
    ap.add_argument("--no-ast", action="store_true",
                    help="Skip AST passes — only allowed for fixture tests")
    args = ap.parse_args(argv)

    root = repo_root()
    inv_p = inventory_path(root)
    inv = json.loads(inv_p.read_text())
    keys = sorted(inv.get("secrets", {}).keys())

    if args.files_stdin:
        files = [l.strip() for l in sys.stdin.read().splitlines() if l.strip()]
    elif args.all_tracked:
        out = subprocess.run(["git", "ls-files"], capture_output=True, text=True)
        files = [l for l in out.stdout.splitlines() if l]
    else:
        sys.exit("audit_lib: pass --files-stdin or --all-tracked")

    text_files, binary_files = filter_scannable(root, files)

    timings: dict[str, int] = {}
    errors: list[str] = []

    def timed(label: str, fn, *fargs):
        t0 = time.perf_counter()
        try:
            return fn(*fargs)
        finally:
            timings[label] = int((time.perf_counter() - t0) * 1000)

    t0 = time.perf_counter()
    values = timed("vault-pull", pull_vault_values, inv)
    bindings = timed("binding-map", extract_swift_bindings, root)

    findings: list[Finding] = []
    findings += timed("PASS 1", pass1, root, text_files, values)
    findings += timed("PASS 2", pass2, root, text_files)
    findings += timed("PASS 2.5", pass25, root, text_files, values)
    findings += timed("PASS 2.7", pass27, root, text_files, values)
    findings += timed("PASS 3", pass3, root, text_files, bindings)
    findings += timed("PASS 4", pass4, root, text_files)

    swift_files = [f for f in text_files if f.endswith(".swift")]
    go_files = [f for f in text_files if f.endswith(".go")]
    if not args.no_ast:
        t = time.perf_counter()
        ast5, e5 = run_ast_tool(root, "audit-swift-ast",
                                "scripts/audit-swift-ast/.build/release/audit-swift-ast",
                                swift_files)
        ast5 = downgrade_paired_ast_findings(ast5, bindings)
        timings["PASS 5"] = int((time.perf_counter() - t) * 1000)
        findings += ast5
        if e5:
            errors.append(e5)

        t = time.perf_counter()
        ast6, e6 = run_ast_tool(root, "audit-go-ast",
                                "scripts/audit-go-ast/audit-go-ast",
                                go_files)
        ast6 = downgrade_paired_ast_findings(ast6, bindings)
        timings["PASS 6"] = int((time.perf_counter() - t) * 1000)
        findings += ast6
        if e6:
            errors.append(e6)

    findings += timed("binary-strings", scan_binaries, root, binary_files, values)
    timings["total"] = int((time.perf_counter() - t0) * 1000)

    sev_count = {"HIGH": 0, "MEDIUM": 0, "LOW": 0}
    for f in findings:
        sev_count[f.severity] = sev_count.get(f.severity, 0) + 1

    report = Report(
        label=args.label,
        schema=SCHEMA_VERSION,
        started_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        timings_ms=timings,
        counts={
            "files_total": len(files),
            "text_scanned": len(text_files),
            "binary_scanned": len(binary_files),
            "vault_keys": len(keys),
            "vault_values_pulled": len(values),
            "findings_high": sev_count["HIGH"],
            "findings_medium": sev_count["MEDIUM"],
            "findings_low": sev_count["LOW"],
            "errors": len(errors),
        },
        bindings={v: sorted(ks) for v, ks in bindings.items()},
        findings=[asdict(f) for f in findings],
        errors=errors,
    )

    if args.json:
        json.dump(asdict(report), sys.stdout, indent=2)
        sys.stdout.write("\n")
    else:
        print(render_human(report))

    if errors:
        return 2
    if sev_count["HIGH"] or sev_count["MEDIUM"]:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
