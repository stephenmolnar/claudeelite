#!/usr/bin/env python3
"""
Bake-off runner — drives every model through the same task as a real in-app session.

Two phases on purpose:
  1. Create ALL sessions up front, so the whole field is visible in the sidebar
     immediately rather than appearing one at a time.
  2. Send prompts SEQUENTIALLY. Each 4-bit 7-35B model is 4-20GB resident in
     unified memory; loading them concurrently OOM-killed the GPU on the first
     attempt, so only one model is ever live.

Lives in the repo (not /tmp) because /tmp gets swept and took the previous
driver with it mid-run.

  python3 run_bakeoff.py [models.txt]
"""
import json, os, sys, time, urllib.request

BASE  = "http://127.0.0.1:47821"
TOKEN = open(os.path.expanduser(
    "~/Library/Application Support/ClaudeElite/api-token.txt")).read().strip()
APPS  = os.environ.get("BAKEOFF_APPS_DIR", os.path.expanduser("~/dev/apps"))
OUT   = "/tmp/bakeoff"
os.makedirs(OUT, exist_ok=True)

HERE = os.path.dirname(os.path.abspath(__file__))
MODELS_FILE = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "models.txt")
MODELS = [l.strip() for l in open(MODELS_FILE) if l.strip() and not l.startswith("#")]

LOG      = os.path.join(OUT, "bakeoff8.log")
SESSIONS = os.path.join(OUT, "bakeoff8_sessions.txt")
# Big MoE models take minutes just to page in off the external store.
PER_MODEL_TIMEOUT = 1500


def api(method, path, body=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + TOKEN,
                                          "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def log(s):
    print(s, flush=True)
    with open(LOG, "a") as f:
        f.write(s + "\n")


def prompt_for(leaf):
    return (
        f"[BAKE-OFF MODEL: {leaf}] Build a tiny Swift CLI app called FortuneKitty, "
        "one real tool call per message. Work ONLY inside the folder "
        f"./swift/bakeoff/{leaf}/ (create it first). Files: Package.swift (SwiftPM "
        "executable target FortuneKitty; sources MUST live in Sources/FortuneKitty/), "
        "Sources/FortuneKitty/Fortunes.swift (`let fortunes: [String]` with >=5 fun "
        "one-line fortunes), Sources/FortuneKitty/main.swift (read "
        'CommandLine.arguments; if it has "--all" print every fortune, else print one '
        "fortune in a small ASCII cat frame), and README.md. Then run "
        f"`cd swift/bakeoff/{leaf} && swift build && swift run FortuneKitty --all` "
        "to prove it works, and tell me it's done.")


def wait_done(sid, cap):
    seen, t0 = set(), time.time()
    while time.time() - t0 < cap:
        time.sleep(5)
        try:
            msgs = api("GET", f"/v1/threads/{sid}/messages?limit=400&snippet=2000") \
                   .get("messages", [])
        except Exception:
            continue
        for m in msgs:
            if m.get("id") in seen:
                continue
            seen.add(m.get("id"))
            k = m.get("kind", "")
            s = (m.get("snippet") or m.get("text") or "").replace("\n", " ")[:110]
            if k == "toolUse":
                log(f"    TOOL {m.get('toolName','')} {s}")
            elif k == "toolResult":
                log(f"     -> {s}")
            elif k == "guestText":
                log(f"    FINAL: {s}")
            elif k == "systemInit" and ("tok/s" in s or "tool call" in s):
                log(f"    STATS: {s}")
            elif k == "error":
                log(f"    ERROR: {s}")
        kinds = [m.get("kind") for m in msgs]
        if "guestText" in kinds or "error" in kinds:
            time.sleep(6)   # let the stats footer land
            try:
                for m in api("GET", f"/v1/threads/{sid}/messages?limit=400&snippet=2000") \
                         .get("messages", []):
                    s = m.get("snippet") or ""
                    if (m.get("kind") == "systemInit" and "tok/s" in s
                            and m.get("id") not in seen):
                        log(f"    STATS: {s[:180]}")
            except Exception:
                pass
            return int(time.time() - t0)
    return int(time.time() - t0)


def main():
    open(LOG, "w").close()
    n = len(MODELS)

    # Phase 1 — create every session so the full field shows in the sidebar.
    sessions = []
    for leaf in MODELS:
        sid = api("POST", "/v1/session/new", {"cwd": APPS})["sessionId"]
        api("POST", f"/v1/threads/{sid}/model",
            {"guest": "mlx:mlx-community/" + leaf})
        sessions.append((leaf, sid))
        log(f"  created session {sid[:8]}  {leaf}")
    with open(SESSIONS, "w") as f:
        f.writelines(f"{l} {s}\n" for l, s in sessions)
    log(f"\nAll {n} sessions exist in the sidebar. Running prompts sequentially "
        f"(one model resident at a time).\n")

    # Phase 2 — drive them one at a time.
    for i, (leaf, sid) in enumerate(sessions, 1):
        log(f"=== [{i}/{n}] {leaf}  (session {sid[:8]}) ===")
        api("POST", f"/v1/threads/{sid}/send", {"text": prompt_for(leaf)})
        log("  prompt sent")
        el = wait_done(sid, PER_MODEL_TIMEOUT)
        log(f"  [{i}/{n}] {leaf} finished (t+{el}s)\n")
    log("=== BAKE-OFF COMPLETE ===")


if __name__ == "__main__":
    main()
