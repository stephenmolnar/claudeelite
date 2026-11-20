#!/usr/bin/env python3
"""
Bake-off harness for ClaudeElite MLX guest models.

Drives real in-app sessions through the ClaudeElite HTTP API so every run is a
normal chat thread you can open, read and screenshot — not a headless CLI.

  bakeoff.py run     --models models.txt   create sessions + drive them sequentially
  bakeoff.py audit                          grade each run, capture screenshots
  bakeoff.py report                         render markdown (blog-ready)

Why sequential: each 4-bit 7-9B model is ~4-5GB resident in unified memory.
Loading them concurrently OOM-kills the GPU (this actually happened), so the
harness creates every session up front (so the whole field is visible in the
sidebar) and then sends prompts one at a time.
"""
import json, os, re, subprocess, sys, time, urllib.request

BASE   = "http://127.0.0.1:47821"
TOKEN  = open(os.path.expanduser(
    "~/Library/Application Support/ClaudeElite/api-token.txt")).read().strip()
APPS   = os.environ.get("BAKEOFF_APPS_DIR", os.path.expanduser("~/dev/apps"))
WORKDIR= os.path.join(APPS, "swift", "bakeoff")          # where models build
OUT    = "/tmp/bakeoff"
SHOTS  = os.path.join(OUT, "shots")
SESSIONS_FILE = os.path.join(OUT, "bakeoff8_sessions.txt")

# ---------------------------------------------------------------- API helpers
def api(method, path, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
        headers={"Authorization": "Bearer " + TOKEN,
                 "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)

def messages(sid, limit=400, snippet=2000):
    # NB: this endpoint returns `snippet` (not `text`), truncated to 320 chars
    # unless you ask for more — the stats line is longer than that.
    return api("GET",
        f"/v1/threads/{sid}/messages?limit={limit}&snippet={snippet}").get("messages", [])

def body(m):
    """Message text, whichever field the API used."""
    return m.get("snippet") or m.get("text") or ""

def focus(sid):
    """Navigate the Mac UI to a thread (used before screenshotting)."""
    return api("POST", "/v1/focus", {"sessionId": sid, "pane": "chat"})

# ------------------------------------------------------------- screenshotting
_WIN_SWIFT = '''
import CoreGraphics
import Foundation
let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
if let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] {
    for w in list {
        if (w[kCGWindowOwnerName as String] as? String) == "ClaudeElite",
           let num = w[kCGWindowNumber as String] as? Int,
           let b = w[kCGWindowBounds as String] as? [String: Any],
           let width = b["Width"] as? Double, width > 400 { print(num); exit(0) }
    }
}
print("")
'''
def window_id():
    p = os.path.join(OUT, "winbounds.swift")
    open(p, "w").write(_WIN_SWIFT)
    out = subprocess.run(["swift", p], capture_output=True, text=True).stdout.strip()
    return out or None

def screenshot(sid, name):
    """Focus a thread, let it render, capture just the app window."""
    os.makedirs(SHOTS, exist_ok=True)
    focus(sid); time.sleep(2.5)
    wid = window_id()
    dest = os.path.join(SHOTS, f"{name}.png")
    if not wid:
        return None
    subprocess.run(["screencapture", "-x", "-o", "-l", wid, dest],
                   capture_output=True)
    return dest if os.path.exists(dest) else None

# -------------------------------------------------------------------- parsing
STATS_RE = re.compile(
    r"⏱\s*([\d.]+)s"                      # wall
    r"(?:.*?↑([\d,]+)\s*prompt)?"
    r"(?:.*?↓([\d,]+)\s*gen)?"
    r"(?:.*?([\d.]+)\s*tok/s)?"
    r"(?:.*?(\d+)\s*model turns?)?"
    r"(?:.*?~([\d.]+)GB)?"
    r"(?:.*?(\d+)\s*tool calls?)?"
    r"(?:.*?(\d+)\s*failed)?", re.S)

def parse_stats(text):
    m = STATS_RE.search(text or "")
    if not m: return {}
    g = m.groups()
    def i(x): return int(x.replace(",", "")) if x else 0
    return {"wallSec": float(g[0]) if g[0] else 0.0,
            "promptTokens": i(g[1]), "genTokens": i(g[2]),
            "tokensPerSec": float(g[3]) if g[3] else 0.0,
            "modelTurns": i(g[4]),
            "sizeGB": float(g[5]) if g[5] else 0.0,
            "toolCalls": i(g[6]), "toolFailures": i(g[7])}

# ------------------------------------------------------------ objective grade
def sh(cmd, cwd, timeout=240):
    try:
        p = subprocess.run(cmd, cwd=cwd, shell=True, capture_output=True,
                           text=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr)
    except subprocess.TimeoutExpired:
        return -1, "timeout"

def progress_score(g, tool_calls):
    """How far a model got, so the leaderboard still ranks when nobody passes.
    0 no tools · 1 explored · 2 made project · 3 wrote sources · 4 builds · 5 runs"""
    if g.get("runOK"):   return 5
    if g.get("buildOK"): return 4
    if g.get("srcFiles"): return 3
    if g.get("dirExists"): return 2
    return 1 if tool_calls else 0

def grade(leaf):
    """The only objective measure: does the app it wrote actually build and run?"""
    d = os.path.join(WORKDIR, leaf)
    res = {"dir": d, "dirExists": os.path.isdir(d), "hasPackage": False,
           "buildOK": False, "runOK": False, "runOutput": "", "error": ""}
    if not res["dirExists"]:
        res["error"] = "never created its project folder"; return res
    srcs = []
    for root, _, files in os.walk(os.path.join(d, "Sources")):
        srcs += [f for f in files if f.endswith(".swift")]
    res["srcFiles"] = srcs
    res["hasPackage"] = os.path.exists(os.path.join(d, "Package.swift"))
    if not res["hasPackage"]:
        res["error"] = "no Package.swift"; return res
    rc, out = sh("swift build", d)
    res["buildOK"] = rc == 0
    if not res["buildOK"]:
        res["error"] = out.strip().splitlines()[-1][:200] if out.strip() else "build failed"
        return res
    rc, out = sh("swift run FortuneKitty --all", d, timeout=90)
    body = out.strip()
    res["runOK"] = rc == 0 and len(body) > 10
    res["runOutput"] = body[:400]
    if not res["runOK"]: res["error"] = "built but did not run"
    return res

# --------------------------------------------------------------------- audit
def load_sessions():
    out = []
    for ln in open(SESSIONS_FILE):
        parts = ln.split()
        if len(parts) == 2: out.append((parts[0], parts[1]))
    return out

def audit(shots=True):
    results = []
    for leaf, sid in load_sessions():
        msgs = messages(sid)
        kinds = [m.get("kind") for m in msgs]
        stats_txt = ""
        for m in msgs:
            t = body(m)
            if m.get("kind") == "systemInit" and ("tok/s" in t or "tool call" in t):
                stats_txt = t
        tools = [m.get("toolName") for m in msgs if m.get("kind") == "toolUse"]
        final = next((body(m) for m in reversed(msgs)
                      if m.get("kind") == "guestText"), "")
        errored = "error" in kinds
        g = grade(leaf)
        r = {"model": leaf, "session": sid,
             "stats": parse_stats(stats_txt), "statsLine": stats_txt.strip(),
             "toolCalls": len(tools), "toolNames": tools,
             "finalAnswer": final[:300], "hadError": errored,
             "grade": g,
             "pass": bool(g["buildOK"] and g["runOK"]),
             "progress": progress_score(g, len(tools))}
        if shots:
            r["screenshot"] = screenshot(sid, leaf)
        results.append(r)
        print(f"  {'PASS' if r['pass'] else 'FAIL'}  {leaf:34} "
              f"tools={r['toolCalls']:2}  {g.get('error','')[:60]}")
    json.dump(results, open(os.path.join(OUT, "results.json"), "w"), indent=2)
    return results

# -------------------------------------------------------------------- report
def report():
    results = json.load(open(os.path.join(OUT, "results.json")))
    # Winner: must pass; tie-break on wall time, then fewer tool failures.
    winners = [r for r in results if r["pass"]]
    winners.sort(key=lambda r: (r["stats"].get("wallSec", 9e9),
                                r["stats"].get("toolFailures", 99)))
    champ = winners[0]["model"] if winners else None
    # No clean pass -> report who got furthest instead of inventing a winner.
    closest = max(results, key=lambda r: (r.get("progress",0),
                                          -r["stats"].get("wallSec",9e9))) if not champ else None

    L = []
    L.append("# MLX model bake-off — FortuneKitty\n")
    L.append("Each model got the same prompt: build a small Swift CLI app "
             "(`FortuneKitty`) from scratch using real tool calls, then prove it "
             "works with `swift build` + `swift run`. Every run is a real "
             "ClaudeElite chat session driven through the app's API — same tools, "
             "same prompt, one model resident at a time.\n")
    L.append(f"**Result: {len(winners)}/{len(results)} produced a working app.**")
    if not champ and closest:
        L.append(f"\n## No outright winner — nothing built *and* ran\n")
        L.append(f"**Closest: {closest['model']}** (progress {closest['progress']}/5) — "
                 f"`{closest['grade'].get('error','')[:120]}`\n")
        L.append(f"```\n{closest['statsLine']}\n```")
    if champ:
        w = winners[0]
        L.append(f"\n## 🏆 Winner: {champ}\n")
        L.append(f"Only model to build *and* run cleanly in the fastest time.\n")
        L.append(f"```\n{w['statsLine']}\n```")
        if w["grade"]["runOutput"]:
            L.append(f"\nIts app actually runs:\n\n```\n{w['grade']['runOutput'][:200]}\n```")
    L.append("\n## Leaderboard\n")
    L.append("| # | Model | Result | Progress | Wall | Gen tok | tok/s | Turns | Tools | Failed |")
    L.append("|---|-------|--------|---------:|-----:|--------:|------:|------:|------:|-------:|")
    ordered = sorted(results, key=lambda r: (not r["pass"],
                                             -r.get("progress", 0),
                                             r["stats"].get("wallSec", 9e9)))
    for i, r in enumerate(ordered, 1):
        s = r["stats"]
        L.append(f"| {i} | **{r['model']}** | {'✅ PASS' if r['pass'] else '❌ FAIL'} | "
                 f"{r.get('progress',0)}/5 | "
                 f"{s.get('wallSec',0):.1f}s | {s.get('genTokens',0):,} | "
                 f"{s.get('tokensPerSec',0):.1f} | {s.get('modelTurns',0)} | "
                 f"{r['toolCalls']} | {s.get('toolFailures',0)} |")
    L.append("\n## Per-model detail\n")
    for r in ordered:
        L.append(f"### {r['model']} — {'✅ PASS' if r['pass'] else '❌ FAIL'}\n")
        if r["statsLine"]: L.append(f"```\n{r['statsLine']}\n```\n")
        g = r["grade"]
        L.append(f"- Build: {'✅' if g['buildOK'] else '❌'}  ·  "
                 f"Run: {'✅' if g['runOK'] else '❌'}")
        if g.get("error"): L.append(f"- Failure: `{g['error']}`")
        if r["toolNames"]:
            L.append(f"- Tools used: `{'`, `'.join(r['toolNames'][:12])}`")
        if g.get("runOutput"):
            L.append(f"\n```\n{g['runOutput'][:220]}\n```")
        if r.get("screenshot"):
            L.append(f"\n![{r['model']}]({r['screenshot']})")
        L.append("")
    md = "\n".join(L)
    open(os.path.join(OUT, "REPORT.md"), "w").write(md)
    print(md)
    return md

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "audit"
    if cmd == "audit":  audit(shots="--no-shots" not in sys.argv)
    elif cmd == "report": report()
    elif cmd == "all":  audit(shots=True); report()
    else: print(__doc__)
