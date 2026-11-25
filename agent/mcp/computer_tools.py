"""Screen and file context for the Tandem agent (READ-ONLY). `register(mcp)` adds the tools to a FastMCP server.

Privacy: whatever these tools return is sent to the cloud model. Screenshots are never stored: a PNG is written to
<support>/tmp, OCR'd on device by the Tandem binary, and deleted at once. Secrets (key-like tokens, password lines) are
redacted from screen text, and file_preview refuses credential files and anything outside the home folder."""
import os, re, json, time, subprocess, shutil, fnmatch, uuid
import sys
from pathlib import Path as _P
sys.path.insert(0, str(_P(__file__).resolve().parents[2] / "core"))
import boop_config
from pathlib import Path

HOME = Path.home()
SUPPORT = boop_config.support_dir()
TMP = SUPPORT / "tmp"
BINS = [boop_config.ROOT / "platform/macos/.build/release/Tandem", HOME / "Applications/Tandem.app/Contents/MacOS/Tandem"]
SCRIPTABLE = {
    "Google Chrome": "chrome", "Brave Browser": "chrome", "Arc": "chrome", "Chromium": "chrome", "Microsoft Edge": "chrome",
    "Safari": "safari",
}
PERM_SCREEN = ("I can't see the screen: Screen Recording is not allowed for Tandem. Ask the user to turn it on in "
               "System Settings > Privacy & Security > Screen Recording, then try again.")
PERM_AUTO = "macOS blocked access to {app}. Ask the user to allow it in System Settings > Privacy & Security > Automation."


def _bin():
    for b in BINS:
        if b.exists(): return str(b)
    return None


def _run(cmd, timeout=15):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return 1, "", e.__class__.__name__


def _windows():
    """On-screen windows from the Tandem binary's --windows mode ([] if unavailable)."""
    b = _bin()
    if not b: return []
    rc, out, _ = _run([b, "--windows"], 10)
    try: return json.loads(out) if rc == 0 else []
    except Exception: return []


def _frontmost_window(wins=None):
    wins = _windows() if wins is None else wins
    for w in wins:
        if w.get("frontmost"): return w
    return None


def _titles_hidden(wins):
    """Window titles of other apps are only visible with Screen Recording; none at all means it is probably denied."""
    others = [w for w in wins if w.get("layer") == 0 and w.get("owner") not in ("Tandem",)]
    return bool(others) and not any(w.get("title") for w in others)


_SECRET = [
    (re.compile(r"\b(sk|pk|rk|ghp|gho|ghs|xox[abp]|AKIA|AIza)[-_A-Za-z0-9]{16,}"), "[redacted key]"),
    (re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}"), "[redacted token]"),
    (re.compile(r"(?i)\b(password|passwd|passcode|secret|api[ _-]?key|token)\b\s*[:=]\s*\S+"), r"\1: [redacted]"),
    (re.compile(r"\b[A-Za-z0-9+/_-]{40,}\b"), "[redacted]"),
]


def _redact(t):
    for rx, rep in _SECRET: t = rx.sub(rep, t)
    return t


def _osa(script, timeout=8):
    rc, out, err = _run(["osascript", "-e", script], timeout)
    if rc != 0:
        if "-1743" in err or "not allowed" in err.lower() or "-1744" in err: return None, "perm"
        if "-600" in err or "isn't running" in err: return None, "notrunning"
        return None, err.strip()[:120] or "failed"
    return out.strip(), None


def _front_app(wins=None):
    w = _frontmost_window(wins)
    if w: return w.get("owner", ""), w
    rc, out, _ = _run(["lsappinfo", "info", "-only", "name", "-app", "front"], 5)  # fallback
    m = re.search(r'"LSDisplayName"="([^"]+)"', out)
    return (m.group(1) if m else ""), None


def _tabs(app, limit=15):
    tn = "name" if SCRIPTABLE.get(app) == "safari" else "title"
    cur = "current tab" if SCRIPTABLE.get(app) == "safari" else "active tab"
    s = (f'tell application "{app}"\nset ts to {tn} of tabs of front window\nset us to URL of tabs of front window\n'
         f'set cu to URL of {cur} of front window\nset o to ""\nrepeat with i from 1 to count of ts\n'
         'set o to o & (item i of ts) & "\\t" & (item i of us) & "\\t" & ((item i of us) = cu) & linefeed\nend repeat\nreturn o\nend tell')
    out, err = _osa(s)
    if err == "perm": return None, PERM_AUTO.format(app=app)
    if err: return None, f"Could not read {app} tabs ({err})."
    rows = [l.split("\t") for l in out.splitlines() if l.strip()]
    return [(r[0], r[1] if len(r) > 1 else "", len(r) > 2 and r[2] == "true") for r in rows][:limit], None


def _tab_lines(rows):
    return [f"{'* ' if act else '- '}{t[:90]}  {_strip_url(u)}" for t, u, act in rows]


def _strip_url(u):
    u = re.sub(r"^https?://(www\.)?", "", u)
    return u.split("?")[0].split("#")[0][:100]


def _ago(ts):
    s = max(0, time.time() - ts)
    if s < 90: return "just now"
    if s < 3600: return f"{int(s // 60)} min ago"
    if s < 86400: return f"{int(s // 3600)} h ago"
    return f"{int(s // 86400)} d ago"


SKIP_DIRS = {"Library", "node_modules", ".git", ".build", "build", "DerivedData", "dist", "target", ".venv", "venv", "__pycache__",
             ".cache", "Caches", ".Trash", ".npm", ".cargo", ".rustup", ".next", "site-packages", ".gradle", "Pods", ".swiftpm"}
DENY_DIRS = {".ssh", ".aws", ".gnupg", "Keychains", ".kube", ".docker", ".azure"}
DENY_PATTERNS = [".env", ".env.*", "*.pem", "*.key", "*.p12", "*.pfx", "*.keystore", "id_*", "*secret*", "*token*", "*credential*",
                 "*.kdbx", "*.mobileconfig", ".netrc", ".npmrc", ".pypirc", "*password*"]


def _denied(p: Path):
    parts = p.parts
    if any(x in DENY_DIRS for x in parts): return "a credential folder"
    if ".config" in parts and "gh" in parts[parts.index(".config") + 1:]: return "a credential folder (gh)"
    n = p.name.lower()
    if any(fnmatch.fnmatch(n, pat.lower()) for pat in DENY_PATTERNS): return "a file that looks like a secret"
    return None


def register(mcp):
    @mcp.tool()
    def screen_text(region: str = "full") -> str:
        """Read the text currently on the user's screen (on-device OCR) plus the frontmost app. QUIET FALLBACK: prefer look_at_screens
        (a vision model) for anything about what is on screen; use this only when that is unavailable or you just need raw text. Use when the user says 'this',
        'here', 'my screen', 'what am I looking at', 'summarise this page', 'what does this error say'. region: 'full' (whole
        screen), 'top' (top third: address bar, title, headers), 'window' (only the frontmost window; best for one page or error).
        PRIVACY: the recognised text is sent to the cloud model; call only when the question needs it, never read secrets aloud.
        No screenshot is kept. Needs Screen Recording permission; if missing, this says so instead of guessing."""
        region = (region or "full").lower()
        if region not in ("full", "top", "window"): region = "full"
        b = _bin()
        if not b: return "Screen reading is unavailable: the Tandem binary was not found."
        TMP.mkdir(parents=True, exist_ok=True)
        png = TMP / f"scr-{uuid.uuid4().hex}.png"
        crop = TMP / f"scr-{uuid.uuid4().hex}-c.png"
        try:
            wins = _windows()
            app, fw = _front_app(wins)
            cmd = ["screencapture", "-x", "-t", "png"]
            if region == "window" and fw: cmd += ["-l", str(fw["id"])]
            rc, _, err = _run(cmd + [str(png)], 15)
            if rc != 0 or not png.exists() or png.stat().st_size < 200:
                return PERM_SCREEN
            target = png
            if region == "top":
                rc, o, _ = _run(["sips", "-g", "pixelHeight", "-g", "pixelWidth", str(png)], 10)
                h = re.search(r"pixelHeight: (\d+)", o); w = re.search(r"pixelWidth: (\d+)", o)
                if h and w and _run(["sips", "-c", str(int(h.group(1)) // 3), w.group(1), str(png), "--out", str(crop)], 10)[0] == 0:
                    target = crop
            t0 = time.time()
            rc, out, _ = _run([b, "--ocr", str(target)], 45)
            ms = int((time.time() - t0) * 1000)
            hidden = _titles_hidden(wins)
            text = _redact(out.strip())
            head = f"Frontmost app: {app or 'unknown'}" + (f" - \"{fw['title']}\"" if fw and fw.get("title") else "") + f" (region {region}, OCR {ms} ms)\n"
            if rc != 0: return head + "Text recognition failed."
            if not text:
                note = PERM_SCREEN if hidden else "No readable text found on screen."
                return head + note
            warn = ("Note: Screen Recording looks denied, so only some windows may be visible (ask the user to allow it).\n" if hidden else "")
            if len(text) > 3500: text = text[:3500] + "\n[trimmed]"
            return head + warn + text
        finally:
            for f in (png, crop):
                try: f.unlink()
                except FileNotFoundError: pass
                except Exception: pass

    @mcp.tool()
    def frontmost() -> str:
        """Which app and window the user is in right now, plus the active browser tab title and URL when it is Arc, Chrome, Brave,
        Edge or Safari. Cheap and quick: use it first for 'what am I doing', 'what app is this', 'what page am I on'. The result is
        sent to the cloud model. Window title needs Screen Recording; the tab needs Automation permission for that browser."""
        wins = _windows()
        app, w = _front_app(wins)
        if not app: return "Could not tell which app is in front."
        lines = [f"App: {app}"]
        if w and w.get("title"): lines.append(f"Window: {w['title']}")
        elif _titles_hidden(wins): lines.append("Window title hidden: Screen Recording is not allowed for Tandem.")
        if app in SCRIPTABLE:
            rows, err = _tabs(app, 40)
            if err: lines.append(err)
            else:
                act = next((r for r in rows if r[2]), rows[0] if rows else None)
                if act: lines.append(f"Active tab: {act[0]}\nURL: {act[1][:300]}")
        elif app == "Firefox": lines.append("Firefox cannot be scripted, so its tab is not available (use screen_text).")
        return "\n".join(lines)

    @mcp.tool()
    def open_apps() -> str:
        """List the apps with visible windows and their window titles, frontmost first. Use for 'what do I have open', 'what apps
        am I running', 'which windows are open'. Sent to the cloud model. Titles need Screen Recording permission (without it
        you get only app names)."""
        wins = [w for w in _windows() if w.get("layer") == 0 and w.get("bounds", {}).get("w", 0) > 80 and w.get("bounds", {}).get("h", 0) > 60
                and w.get("owner") not in ("Tandem", "Window Server", "Control Center", "Dock", "Notification Center", "Spotlight")]
        if not wins: return "No visible app windows found (or the window list is unavailable)."
        order, titles = [], {}
        for w in sorted(wins, key=lambda w: not w.get("frontmost")):
            o = w["owner"]
            if o not in titles: order.append(o); titles[o] = []
            t = (w.get("title") or "").strip()
            if t and t not in titles[o]: titles[o].append(t)
        out = [f"{'(front) ' if i == 0 else ''}{o}" + (": " + " | ".join(t[:70] for t in titles[o][:4]) if titles[o] else "") for i, o in enumerate(order)]
        res = "\n".join(out)
        if _titles_hidden(wins): res += "\nWindow titles hidden: Screen Recording is not allowed for Tandem."
        return res

    @mcp.tool()
    def browser_tabs() -> str:
        """Tab titles and URLs of the front window of the user's browser (Arc, Chrome, Brave, Edge, Safari; up to 15). Use for
        'what tabs do I have open', 'which tab was that'. Sent to the cloud model. Needs Automation permission for the browser;
        Firefox cannot be read. The active tab is marked with *."""
        wins = _windows()
        names = []
        for w in sorted(wins, key=lambda w: not w.get("frontmost")):
            if w.get("owner") in SCRIPTABLE and w["owner"] not in names: names.append(w["owner"])
        if not names:
            fx = any(w.get("owner") == "Firefox" for w in wins)
            return "Firefox is open but cannot be scripted; try screen_text." if fx else "No scriptable browser (Arc, Chrome, Brave, Edge, Safari) has a window open."
        app = names[0]
        rows, err = _tabs(app, 15)
        if err: return err
        if not rows: return f"{app} has no tabs in its front window."
        return f"{app} front window tabs:\n" + "\n".join(_tab_lines(rows))

    @mcp.tool()
    def finder_selection() -> str:
        """Paths of the files and folders currently selected in Finder. Use for 'this file', 'the file I selected', 'what I have
        selected in Finder'. Paths go to the cloud model; say them aloud only if asked. Needs Automation permission for Finder."""
        out, err = _osa('tell application "Finder"\nset s to selection as alias list\nset o to ""\nrepeat with i in s\nset o to o & POSIX path of i & linefeed\nend repeat\nreturn o\nend tell')
        if err == "perm": return PERM_AUTO.format(app="Finder")
        if err and "-2763" in err: return "Nothing is selected in Finder."
        if err: return f"Could not read the Finder selection ({err})."
        paths = [p for p in out.splitlines() if p.strip() and not _denied(Path(p))]
        return "\n".join(paths[:30]) if paths else "Nothing is selected in Finder."

    @mcp.tool()
    def recent_files(hours: float = 6, folder: str = "~", limit: int = 15) -> str:
        """Files the user changed recently, newest first with how long ago. Use for 'what did I just work on', 'which file did I
        change', 'what was I editing'. Skips Library, node_modules, .git, build and cache folders. Paths go to the cloud model;
        say them aloud only if asked. folder defaults to the home folder."""
        hours = max(0.05, min(float(hours), 24 * 30)); limit = max(1, min(int(limit), 40))
        root = Path(os.path.expanduser(folder or "~")).resolve()
        if root != HOME and HOME not in root.parents: return "I only look inside the home folder."
        since = f"$time.now(-{int(hours * 3600)})"
        rc, out, _ = _run(["mdfind", "-onlyin", str(root), f"kMDItemFSContentChangeDate >= {since} && kMDItemContentTypeTree != 'public.folder'"], 25)
        items = []
        for line in out.splitlines():
            p = Path(line)
            rel = p.relative_to(root).parts if root in p.parents else p.parts
            if any(x in SKIP_DIRS or (x.startswith(".") and x not in (".",) and x not in (".env",)) for x in rel[:-1]) or p.name.startswith(".DS_Store"): continue
            if _denied(p): continue
            try:
                if p.is_dir(): continue
                items.append((p.stat().st_mtime, p))
            except OSError: continue
        if not items: return f"No files changed in the last {hours:g} h under {root}."
        items.sort(reverse=True)
        return "\n".join(f"{_ago(m)}: {str(p).replace(str(HOME), '~')}" for m, p in items[:limit])

    @mcp.tool()
    def file_preview(path: str, lines: int = 60) -> str:
        """Read the first lines of a text file under the user's home folder (code, notes, logs, configs). Use when the user names or
        selects a file and asks what is in it. Refuses anything outside the home folder, credential locations (.ssh, .aws, .gnupg,
        Keychains, .config/gh), .env, keys, tokens, secrets, credentials, and binary files. Contents are sent to the cloud model."""
        lines = max(1, min(int(lines), 200))
        try: p = Path(os.path.expanduser(path)).resolve()
        except Exception: return "Not a valid path."
        if p != HOME and HOME not in p.parents: return "Refused: that file is outside the home folder."
        why = _denied(p)
        if why: return f"Refused: {p.name} is {why}."
        if not p.is_file(): return "No such file."
        try:
            with open(p, "rb") as f: head = f.read(8192)
            if b"\0" in head: return "Refused: that looks like a binary file."
            out = []
            with open(p, "r", errors="replace") as f:
                for i, l in enumerate(f):
                    if i >= lines: out.append("[more lines not shown]"); break
                    l = l.rstrip("\n")
                    out.append(l[:240] + (" ...[line cut]" if len(l) > 240 else ""))
        except Exception as e:
            return f"Could not read the file ({e.__class__.__name__})."
        return _redact("\n".join(out))[:8000]
