"""App control for the Tandem agent: bring apps to the front, launch, hide. `register(mcp)` adds the tools to a FastMCP server.

Everything here is benign: nothing quits, closes or kills an app. App focus/launch/running-list use `open` and `lsappinfo`
(no permission needed). Hiding and raising one specific window go through System Events (AppleScript), which needs
Automation (and, for window raising, Accessibility) permission for Tandem; without it the tools say exactly what to enable."""
import os, re, time, subprocess
from pathlib import Path

try:
    from computer_tools import _windows
except Exception:
    _windows = lambda: []

HOME = Path.home()
APP_DIRS = [Path("/Applications"), Path("/Applications/Utilities"), Path("/System/Applications"),
            Path("/System/Applications/Utilities"), HOME / "Applications", Path("/System/Library/CoreServices/Applications")]
ALIASES = {"vscode": "visual studio code", "code": "visual studio code", "chrome": "google chrome", "word": "microsoft word",
           "excel": "microsoft excel", "powerpoint": "microsoft powerpoint", "settings": "system settings",
           "preferences": "system settings", "system preferences": "system settings", "term": "terminal", "iterm": "iterm2"}
PERM_AUTO = ("macOS blocked Tandem from controlling System Events. Ask the user to allow it in System Settings > Privacy & Security > "
             "Automation (turn on System Events under Tandem).")
PERM_AX = ("macOS blocked Tandem from raising individual windows. Ask the user to allow Tandem in System Settings > Privacy & "
           "Security > Accessibility.")


def _run(cmd, timeout=10):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return 1, "", e.__class__.__name__


def _norm(s): return re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()


def _running():
    """Regular (Dock) apps that are running: [{name, bundle, pid, front}] from lsappinfo."""
    rc, out, _ = _run(["lsappinfo", "list"], 8)
    rc2, front, _ = _run(["lsappinfo", "front"], 5)
    front = front.strip()
    apps = []
    for blk in re.split(r"\n(?= *\d+\) )", out):
        m = re.match(r' *\d+\) "(.*?)" (ASN:\S+?):?\s', blk)
        if not m or 'type="Foreground"' not in blk: continue
        b = re.search(r'bundleID="([^"]+)"', blk); p = re.search(r"pid = (\d+)", blk)
        apps.append({"name": m.group(1), "bundle": b.group(1) if b else "", "pid": int(p.group(1)) if p else 0,
                     "front": bool(front) and m.group(2).rstrip(":") == front.rstrip(":")})
    return apps


def _front_name():
    for a in _running():
        if a["front"]: return a["name"]
    rc, out, _ = _run(["lsappinfo", "front"], 5)
    asn = out.strip()
    if asn:
        rc, out, _ = _run(["lsappinfo", "info", "-only", "name", asn], 5)
        m = re.search(r'"([^"]+)"', out)
        if m: return m.group(1)
    return ""


def _installed():
    seen = {}
    for d in APP_DIRS:
        try:
            for p in d.glob("*.app"): seen.setdefault(p.stem, str(p))
        except Exception: pass
    return seen


def resolve(name):
    """-> (match, None) with match={name,path,bundle,running} or (None, message) when nothing/ambiguous."""
    q = _norm(name)
    q = ALIASES.get(q, q)
    if not q: return None, "No app name given."
    run = _running(); inst = _installed()
    cands = {}
    for a in run: cands[a["name"]] = {"name": a["name"], "bundle": a["bundle"], "path": inst.get(a["name"]), "running": True}
    for n, path in inst.items():
        cands.setdefault(n, {"name": n, "bundle": "", "path": path, "running": False})
    def pick(pred):
        return [c for c in cands.values() if pred(_norm(c["name"]))]
    for pred in (lambda n: n == q, lambda n: n.startswith(q), lambda n: q in n.split() or n in q.split() and len(n) > 3,
                 lambda n: q in n):
        hits = pick(pred)
        if len(hits) == 1: return hits[0], None
        if len(hits) > 1:
            runh = [h for h in hits if h["running"]]
            if len(runh) == 1 and len(q) >= 4: return runh[0], None
            names = ", ".join(sorted(h["name"] for h in hits)[:8])
            return None, f"'{name}' is ambiguous: it could be {names}. Ask the user which one."
    return None, f"I can't find an app called '{name}' (not running, not installed in Applications)."


def _osa(script, timeout=8):
    rc, out, err = _run(["osascript", "-e", script], timeout)
    if rc == 0: return out.strip(), None
    if "-1743" in err or "-1744" in err or "not authorized" in err.lower(): return None, "auto"
    if "-25211" in err or "assistive" in err.lower() or "-1719" in err or "1002" in err: return None, "ax"
    return None, err.strip()[:140] or "failed"


def _q(s): return s.replace("\\", "\\\\").replace('"', '\\"')


def _wait_front(name, secs=2.5):
    end = time.time() + secs
    while time.time() < end:
        if _norm(_front_name()) == _norm(name): return True
        time.sleep(0.15)
    return _norm(_front_name()) == _norm(name)


def _activate(m):
    cmd = ["open", "-b", m["bundle"]] if m.get("bundle") else ["open", "-a", m["path"] or m["name"]]
    rc, _, err = _run(cmd, 15)
    if rc != 0: return False, f"open failed ({err.strip()[:100]})"
    return _wait_front(m["name"]), ""


def register(mcp):
    @mcp.tool()
    def app_focus(name: str) -> str:
        """Bring an app to the front. Use for 'bring up Spotify', 'switch to Terminal', 'go to my browser', 'open Xcode' when it is already
        running (if it is not running it is started, which is fine for a plain 'open X'). name is fuzzy ('chrome', 'vscode', 'settings').
        Reports honestly whether the app really became the frontmost one. If several apps match it asks which instead of guessing.
        No permission needed. To pick one window of the app use window_focus."""
        m, err = resolve(name)
        if err: return err
        before = _front_name()
        if m["running"] and _norm(before) == _norm(m["name"]): return f"{m['name']} is already in front."
        ok, why = _activate(m)
        if ok: return f"{m['name']} is now in front."
        now = _front_name()
        return (f"I asked macOS to bring {m['name']} forward but {now or 'another app'} is still in front"
                + (f" ({why})" if why else "") + ". It may be on another Space or in full screen; ask the user to switch.")

    @mcp.tool()
    def window_focus(app: str, title_contains: str) -> str:
        """Raise one specific window of an app, picked by part of its title (e.g. app 'Chrome', title_contains 'Gmail'). Use for 'show me
        the window with X', 'go to the Terminal that is running the build'. Needs Automation (System Events) and Accessibility permission
        for Tandem; without them it just brings the app forward and says the exact window could not be selected. Use apps_running first
        if you do not know the window titles."""
        m, err = resolve(app)
        if err: return err
        if not m["running"]: return f"{m['name']} is not running, so it has no windows. Use app_launch to open it."
        t = title_contains.strip()
        script = (f'tell application "System Events"\ntell process "{_q(m["name"])}"\nset ws to (every window whose name contains "{_q(t)}")\n'
                  'if (count of ws) is 0 then return "NOWIN"\nset frontmost to true\nperform action "AXRaise" of (item 1 of ws)\nreturn "OK"\nend tell\nend tell')
        out, e = _osa(script)
        if out == "OK":
            return f"Raised the {m['name']} window containing '{t}'." + ("" if _wait_front(m["name"], 1.5) else " (the app may be on another Space)")
        if out == "NOWIN":
            titles = [w.get("title") for w in _windows() if w.get("owner") == m["name"] and w.get("title")]
            return f"{m['name']} has no window with '{t}' in the title." + (f" Its windows: {' | '.join(titles[:6])}." if titles else "")
        ok, _ = _activate(m)
        why = {"auto": PERM_AUTO, "ax": PERM_AX}.get(e, f"System Events failed ({e}).")
        return (f"I brought {m['name']} forward{'' if ok else ' (it may not have come to the front)'} but could not select the exact window. {why}")

    @mcp.tool()
    def app_launch(name: str) -> str:
        """Open an app that is not running yet ('open Calculator', 'start Spotify'). Refuses if the name matches more than one app (asks which)
        and says so if the app is already running (then use app_focus). Never quits anything. No permission needed."""
        m, err = resolve(name)
        if err: return err
        if m["running"]: return f"{m['name']} is already running; use app_focus to bring it to the front."
        rc, _, e = _run(["open", "-a", m["path"] or m["name"]], 15)
        if rc != 0: return f"Could not open {m['name']} ({e.strip()[:100]})."
        end = time.time() + 6
        while time.time() < end:
            if any(a["name"] == m["name"] for a in _running()): return f"{m['name']} is open."
            time.sleep(0.25)
        return f"I asked macOS to open {m['name']} but it has not shown up yet; it may still be starting."

    @mcp.tool()
    def app_hide(name: str) -> str:
        """Hide an app's windows (like Cmd-H), NEVER quit it; the app keeps running and app_focus brings it back. Use for 'hide X', 'get
        Slack out of the way'. Needs Automation (System Events) permission for Tandem; says exactly what to enable if missing."""
        m, err = resolve(name)
        if err: return err
        if not m["running"]: return f"{m['name']} is not running."
        out, e = _osa(f'tell application "System Events" to set visible of process "{_q(m["name"])}" to false')
        if e == "auto": return PERM_AUTO
        if e == "ax": return PERM_AX
        if e: return f"Could not hide {m['name']} ({e})."
        return f"Hid {m['name']} (it is still running)."

    @mcp.tool()
    def apps_running() -> str:
        """List the running apps (the ones with a Dock icon), the frontmost marked, with their window titles when available. Use for 'what
        apps do I have open', 'is X running', and before window_focus to learn window titles. Names are sent to the cloud model. Window
        titles need Screen Recording permission for Tandem; without it you get app names only."""
        apps = _running()
        if not apps: return "Could not list the running apps."
        titles = {}
        for w in _windows():
            t = (w.get("title") or "").strip()
            if w.get("layer") == 0 and t and t not in titles.setdefault(w.get("owner"), []): titles[w["owner"]].append(t)
        lines = []
        for a in sorted(apps, key=lambda a: (not a["front"], a["name"].lower())):
            ts = titles.get(a["name"], [])
            lines.append(("(front) " if a["front"] else "") + a["name"] + (": " + " | ".join(t[:60] for t in ts[:4]) if ts else ""))
        return "\n".join(lines)
