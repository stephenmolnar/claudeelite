#!/usr/bin/env python3
"""Out-of-process dead-man's switch for ClaudeElite's background-task warden.

The in-app warden dies with the app. If ClaudeElite crashes mid-build, every
guarantee it makes dies with it and tasks abandon exactly the way they used to.
This runs from launchd, reads the same SQLite ledger read-only, and enforces one
invariant from outside:

    No non-terminal task may sit past its deadline without a recent escalation.

On violation it escalates in the order that does the least damage:
  1. app up   -> POST /v1/bg/sweep, forcing an immediate reconcile
  2. app down -> relaunch ClaudeElite, which reconciles on launch
  3. either   -> log the violation so there is a record the app can't erase

Read-only on the database. It never writes task state; the app owns that.
"""
import json, os, sqlite3, subprocess, sys, time, urllib.request

SUPPORT = os.path.expanduser("~/Library/Application Support/ClaudeElite")
DB = os.path.join(SUPPORT, "sessions.sqlite")
API_JSON = os.path.join(SUPPORT, "api.json")
TOKEN_FILE = os.path.join(SUPPORT, "api-token.txt")
APP = "/Applications/ClaudeElite.app"
LOG = "/tmp/claudeelite-bg-warden.log"

# How far past its deadline a task may drift before we call the in-app warden
# broken. Comfortably longer than the app's own 5-minute nag throttle so a
# healthy escalation cycle never trips this.
SLACK = 20 * 60

TERMINAL = ("succeeded", "failed", "cancelled", "orphaned", "timedOut")


def log(msg):
    with open(LOG, "a") as f:
        f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), msg))


def app_running():
    """Is there a warden on the other end?

    Deliberately NOT pgrep: on this machine `pgrep -f` does not match the main
    app bundle's process at all (it sees the TCC helper and nothing else), so it
    reports the app as down while it is plainly running — which would make this
    script relaunch a healthy app on every violation.

    `/v1/health` is both more reliable and more relevant: the only action we can
    take against a live app is an API call, so an app whose API does not answer
    is functionally down no matter what the process table says. The `ps` sweep
    is the tiebreaker for the window where the app is up but the server has not
    bound its port yet.
    """
    base = api_base()
    if base:
        try:
            with urllib.request.urlopen(base + "/v1/health", timeout=4) as r:
                if json.loads(r.read().decode()).get("ok") is True:
                    return True
        except Exception:
            pass
    try:
        out = subprocess.run(["/bin/ps", "-Ao", "command"], capture_output=True,
                             text=True, timeout=10)
        return APP + "/Contents/MacOS/ClaudeElite" in out.stdout
    except Exception:
        return False


def api_base():
    try:
        with open(API_JSON) as f:
            return json.load(f).get("baseUrl")
    except Exception:
        return None


def api_token():
    try:
        with open(TOKEN_FILE) as f:
            return f.read().strip()
    except Exception:
        return None


def violations():
    """Live tasks that are overdue with no escalation recorded recently.

    Opened read-only + immutable=0 so a concurrent WAL writer (the app) is never
    blocked or corrupted by this process.
    """
    if not os.path.exists(DB):
        return []
    uri = "file:%s?mode=ro" % DB
    con = sqlite3.connect(uri, uri=True, timeout=5)
    try:
        cur = con.cursor()
        now = time.time()
        placeholders = ",".join("?" for _ in TERMINAL)
        cur.execute(
            "SELECT id, title, state, deadline, started_at, nag_count, last_nag_at "
            "FROM bg_tasks WHERE state NOT IN (%s) AND deadline IS NOT NULL "
            "AND deadline < ?" % placeholders,
            TERMINAL + (now - SLACK,))
        bad = []
        for tid, title, state, deadline, started, nag, last_nag in cur.fetchall():
            # An actively-escalating task is being handled; only silence counts.
            if last_nag and (now - last_nag) < SLACK:
                continue
            bad.append({"id": tid, "title": title, "state": state,
                        "overdueMin": int((now - deadline) / 60),
                        "ageMin": int((now - started) / 60), "nagCount": nag})
        return bad
    finally:
        con.close()


def sweep():
    """Force an immediate in-app reconcile.

    Retried, because the window where this matters most — just after the app
    launches, when its reconcile has resolved a pile of stale tasks — is also
    the window where the HTTP server may not have bound its port yet. A single
    connection-refused there would be reported as "the warden is wedged", which
    is a false alarm about the exact thing this script exists to detect.
    """
    base, tok = api_base(), api_token()
    if not (base and tok):
        return False
    req = urllib.request.Request(
        base + "/v1/bg/sweep", data=b"{}",
        headers={"Content-Type": "application/json", "Authorization": "Bearer " + tok},
        method="POST")
    last = None
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=8) as r:
                return json.loads(r.read().decode()).get("ok") is True
        except Exception as e:
            last = e
            time.sleep(2 * (attempt + 1))
    log("sweep failed after 3 attempts: %s" % last)
    return False


def relaunch():
    try:
        subprocess.run(["/usr/bin/open", "-g", APP], check=False, timeout=30)
        log("relaunched ClaudeElite")
        return True
    except Exception as e:
        log("relaunch failed: %s" % e)
        return False


def main():
    try:
        bad = violations()
    except Exception as e:
        log("check failed: %s" % e)
        return 0
    if not bad:
        return 0

    summary = "; ".join("%s (%dm overdue, %d nags)" % (b["title"], b["overdueMin"], b["nagCount"])
                        for b in bad[:5])
    log("INVARIANT VIOLATION x%d: %s" % (len(bad), summary))

    if app_running():
        if sweep():
            log("forced in-app sweep")
        else:
            log("app is up but the API did not answer — warden may be wedged")
    else:
        # Nothing is watching at all. Bring the app back; its launch reconcile
        # resolves every unprovable task and the warden restarts with it.
        relaunch()
    return 0


if __name__ == "__main__":
    sys.exit(main())
