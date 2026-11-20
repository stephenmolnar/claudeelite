#!/usr/bin/env python3
"""OPTIONAL PreToolUse hook: capture real exit codes for background Bash tasks.

NOT INSTALLED BY DEFAULT. Wiring this in means a hook rewrites every
`run_in_background` Bash command before it runs, so the blast radius is every
background shell on the machine. Enable it deliberately:

    /usr/bin/python3 - <<'EOF'
    import json, pathlib
    p = pathlib.Path.home() / ".claude/settings.json"
    d = json.loads(p.read_text())
    d.setdefault("hooks", {}).setdefault("PreToolUse", []).append({
        "matcher": "Bash",
        "hooks": [{"type": "command",
                   "command": "python3 /Applications/ClaudeElite.app/Contents/Resources/scripts/bg-exit-wrapper.py",
                   "timeout": 5}]})
    p.write_text(json.dumps(d, indent=2))
    EOF

Why it exists: without it, a background task's exit status is unobservable — the
process is not our child, so there is no `waitpid` to call. The warden then has
to report `orphaned` ("it ended; we could not see how") rather than claim a
success it cannot prove. This wrapper appends a sentinel that records `$?` to a
file the warden reads, turning those into real `succeeded` / `failed` verdicts
with exit codes.

Fail-open by design: any error, any unexpected payload shape, and it emits
nothing at all, which leaves the command exactly as the model wrote it.
"""
import json, os, sys

SENTINEL_DIR = "/tmp/ce-bg"


def main():
    try:
        evt = json.load(sys.stdin)
    except Exception:
        return 0

    if (evt.get("tool_name") or "") != "Bash":
        return 0
    ti = evt.get("tool_input") or {}
    if not ti.get("run_in_background"):
        return 0
    cmd = ti.get("command")
    if not isinstance(cmd, str) or not cmd.strip():
        return 0
    # Never double-wrap.
    if SENTINEL_DIR in cmd:
        return 0

    try:
        os.makedirs(SENTINEL_DIR, exist_ok=True)
    except Exception:
        return 0

    sid = evt.get("session_id") or "unknown"
    # The warden globs this directory by mtime, so the name only has to be
    # unique and sortable, not guessable.
    stamp = "%s-%d" % (sid[:8], os.getpid())
    marker = os.path.join(SENTINEL_DIR, stamp + ".exit")

    # Three details here are load-bearing; all were established by testing this
    # against zsh AND bash across pipelines, chains, heredocs and explicit exits.
    #
    # 1. CE_PIPE matters more than CE_EXIT. `deploy.sh | tail -6` exits with
    #    *tail's* status — always 0 — so trusting `$?` alone reports a broken
    #    deploy as a clean success. The pipeline array exposes every stage.
    #    zsh spells it `pipestatus`, bash `PIPESTATUS`; the fallback covers both.
    #
    # 2. The capture must happen INSIDE the braces, as ONE assignment command.
    #    zsh resets `pipestatus` when the `{ }` block closes, and both shells
    #    reset it on the next command — so `__ce_rc=$?` on its own line silently
    #    destroys the pipeline detail before it can be read. A single assignment
    #    expands both right-hand sides before either takes effect.
    #
    # 3. The marker is emitted from an EXIT trap, not inline. A command whose
    #    last statement is `exit 3` terminates the shell before any trailing
    #    line runs, so an inline echo would simply never fire for that shape.
    #
    # Reporting only: the shell's own behaviour and exit status are unchanged,
    # so nothing starts failing that did not fail before.
    trap = ('trap \'echo "CE_EXIT=${__ce_rc:-$?} CE_PIPE=${__ce_ps:-${__ce_rc:-$?}}"'
            ' | tee -a %s\' EXIT' % marker)
    wrapped = (
        "%s\n"
        "{ %s\n"
        "__ce_rc=$? __ce_ps=\"${pipestatus[*]:-${PIPESTATUS[*]:-}}\"\n"
        "}\n"
        "exit $__ce_rc" % (trap, cmd)
    )

    out = {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": dict(ti, command=wrapped),
        }
    }
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
