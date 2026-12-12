"""Screen vision for the Tandem agent. `register(mcp)` adds the tools to a FastMCP server.

The lead agent (DeepSeek) is text-only. These tools take real screenshots of every display, hand the PNGs to Claude Haiku
(vision) through the Claude Code CLI (`claude -p ... --model haiku`, Read tool on the image files), and return Haiku's
answer as text followed by one `[screenshot: /abs/path.png]` line per image (the app turns those lines into thumbnails).

Env contract: TANDEM_SHOTS_DIR = folder for the PNGs (the app sets it per chat). If unset, the PNGs go to
~/Library/Application Support/Tandem/shots-tmp/ and files older than a day there are deleted on each call.
Privacy: the (downscaled) screenshots are sent to Anthropic's cloud. Nothing is OCR'd; no fake descriptions are ever made."""
import os, sys, re, json, time, subprocess
from pathlib import Path as _P
sys.path.insert(0, str(_P(__file__).resolve().parents[2] / "core"))
import boop_config
from pathlib import Path

try:
    from computer_tools import _windows, _front_app, _titles_hidden, PERM_SCREEN
except Exception:  # standalone use
    _windows = lambda: []
    _front_app = lambda wins=None: ("", None)
    _titles_hidden = lambda wins: False
    PERM_SCREEN = ("I can't see the screen: Screen Recording is not allowed for Tandem. Ask the user to turn it on in "
                   "System Settings > Privacy & Security > Screen Recording, then try again.")

HOME = Path.home()
SUPPORT = boop_config.support_dir()
DEFAULT_Q = "What is on my screens right now? Say which app and window is in front and what the user seems to be doing."
MAX_PX = 1800
MAX_DISPLAYS = 6
WORKER_TIMEOUT = 60

INSTRUCTIONS = (
    "You are the eyes of a voice assistant. Use the Read tool to open each image file listed below (they are screenshots of the "
    "user's screens) and answer the question about them. Rules: be concise (at most 10 sentences, plain text, no markdown); "
    "name the frontmost app and window; read out text that matters to the question; NEVER repeat passwords, API keys, tokens, "
    "card or other personal numbers, say 'a secret is visible' instead; say so when something is cut off or unreadable; "
    "say which display (1, 2, ...) something is on when there is more than one image; do not guess what you cannot see.")


LOCAL_REFUSAL = ("I can't describe the screen in local mode: that would send the screenshots to a cloud vision model, and nothing "
                 "leaves this Mac in local mode. Nothing was captured or sent. screenshot_only still works if the user just wants to see their screens.")


def local_refusal():
    """The sentence to return instead of any cloud vision call, or None. Checked BEFORE a screenshot is taken or sent."""
    return LOCAL_REFUSAL if boop_config.local_mode() else None


def _shots_dir():
    d = os.environ.get("TANDEM_SHOTS_DIR")
    if d:
        p = Path(os.path.expanduser(d)); p.mkdir(parents=True, exist_ok=True); return p
    p = SUPPORT / "shots-tmp"; p.mkdir(parents=True, exist_ok=True)
    cutoff = time.time() - 86400
    for f in p.glob("*.png"):  # only our own default folder, only old PNGs
        try:
            if f.stat().st_mtime < cutoff: f.unlink()
        except Exception: pass
    return p


def _run(cmd, timeout=15):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return 1, "", e.__class__.__name__


def _shrink(png: Path):
    """Downscale in place to at most MAX_PX on the long side."""
    rc, o, _ = _run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(png)], 10)
    w = re.search(r"pixelWidth: (\d+)", o); h = re.search(r"pixelHeight: (\d+)", o)
    if rc == 0 and w and h and max(int(w.group(1)), int(h.group(1))) > MAX_PX:
        _run(["sips", "-Z", str(MAX_PX), str(png)], 20)


def _valid_png(p: Path):
    try:
        with open(p, "rb") as f: return f.read(8) == b"\x89PNG\r\n\x1a\n" and p.stat().st_size > 1000
    except Exception: return False


def capture_displays(out_dir: Path):
    """Capture every display. Returns (paths, error_text_or_None)."""
    # 1) ask Tandem itself to capture: the Screen Recording permission belongs to Tandem.app, not to this tool chain
    try:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from pill_tools import bus_call
        ok, msg = bus_call("screen.capture", {"dir": str(out_dir)}, wait=25)
        if ok:
            got = [Path(x.strip()) for x in msg.splitlines() if x.strip() and Path(x.strip()).exists()]
            if got: return got, None
        elif msg and not msg.startswith(("Tandem did not respond", "Could not reach")):
            return [], msg                       # the app answered: its reason (e.g. permission) is the honest one
    except Exception:
        pass
    # 2) fallback for when the app is not running: the command-line tool
    stamp = int(time.time())
    paths = []
    for n in range(1, MAX_DISPLAYS + 1):
        p = out_dir / f"{stamp}-display{n}.png"
        rc, _, err = _run(["screencapture", "-x", "-t", "png", "-D", str(n), str(p)], 20)
        if rc != 0 or not p.exists():
            if "Invalid display" in err or n > 1: break  # ran past the last display
            return [], PERM_SCREEN
        if not _valid_png(p):
            try: p.unlink()
            except Exception: pass
            if n == 1: return [], PERM_SCREEN
            break
        _shrink(p); paths.append(p)
    if not paths: return [], PERM_SCREEN
    return paths, None


def _sees_nothing_note():
    try: return _titles_hidden(_windows())
    except Exception: return False


def ask_vision(paths, question, extra=""):
    """Run the Haiku worker over the images. Returns (answer, error)."""
    if local_refusal(): return None, LOCAL_REFUSAL      # last line of defence: never reaches the cloud worker in local mode
    files = "\n".join(f"- {p}" for p in paths)
    prompt = f"{INSTRUCTIONS}\n{extra}\nImage files:\n{files}\n\nQuestion: {question}"
    dirs = sorted({str(p.parent) for p in paths})
    cmd = ["claude", "-p", prompt, "--model", "haiku", "--output-format", "json", "--allowedTools", "Read",
           "--disallowedTools", "Bash,WebFetch,WebSearch,Agent,Task,Edit,Write", "--setting-sources", "project",
           "--no-session-persistence"]
    for d in dirs: cmd += ["--add-dir", d]
    env = dict(os.environ)
    # the MCP server inherits the lead's DeepSeek routing; the vision worker must go to Anthropic with the user's own login
    for k in list(env):
        if k.startswith("ANTHROPIC_") or k in ("CLAUDE_CODE_SUBAGENT_MODEL", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "API_TIMEOUT_MS", "LG_WORKER"):
            env.pop(k, None)
    env["UG_OFF"] = "1"
    env["PATH"] = ":".join([str(HOME / ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin", env.get("PATH", "")])
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=WORKER_TIMEOUT, env=env, cwd=str(HOME))
    except subprocess.TimeoutExpired:
        return None, f"The vision helper took longer than {WORKER_TIMEOUT} s and was stopped."
    except FileNotFoundError:
        return None, "The vision helper could not start: the claude command was not found."
    except Exception as e:
        return None, f"The vision helper failed to start ({e.__class__.__name__})."
    try:
        data = json.loads(r.stdout)
    except Exception:
        tail = (r.stderr or r.stdout or "").strip()[-160:]
        return None, f"The vision helper returned nothing usable{(': ' + tail) if tail else ''}."
    if data.get("is_error"):
        return None, f"The vision helper reported an error: {str(data.get('result') or data.get('error') or 'unknown')[:200]}"
    ans = (data.get("result") or "").strip()
    if not ans: return None, "The vision helper gave no answer."
    return ans, None


def _answer(paths, question, extra="", note=""):
    ans, err = ask_vision(paths, question, extra)
    lines = [f"[screenshot: {p}]" for p in paths]
    if err:
        return (f"I took {len(paths)} screenshot{'s' if len(paths) != 1 else ''} but could not read them: {err}\n" + "\n".join(lines))
    ans = re.sub(r"\[screenshot:[^\]]*\]", "", ans).strip()  # never let the model forge thumbnail lines
    return ans + ("\n" + note if note else "") + "\n" + "\n".join(lines)


def register(mcp):
    @mcp.tool()
    def look_at_screens(question: str = DEFAULT_Q) -> str:
        """LOOK at the user's screens with a vision model and get a text answer. This is the DEFAULT way to see the screen: use it for
        'what is on my screen', 'what am I looking at', 'what does this error say', 'read this', 'what's wrong here', 'what's open on my
        other monitor'. Takes real screenshots of ALL displays, a cloud vision model (Claude Haiku) looks at them and answers your
        question; you get text back plus [screenshot: path] lines (keep those lines at the end of your reply so the user sees
        thumbnails). Ask a specific question for a better answer. Takes about 10 to 20 s, so look only when the question needs it.
        PRIVACY: screenshots go to Anthropic's cloud; never read secrets aloud. Needs Screen Recording permission; if missing this says so."""
        if local_refusal(): return LOCAL_REFUSAL
        question = (question or DEFAULT_Q).strip()[:600]
        out_dir = _shots_dir()
        paths, err = capture_displays(out_dir)
        if err: return err
        note = ("Note: Screen Recording looks denied, so windows of other apps may be missing from the screenshots (ask the user to allow it)."
                if _sees_nothing_note() else "")
        extra = f"There are {len(paths)} images, one per display in order (display1 first)." if len(paths) > 1 else "There is one image (one display)."
        return _answer(paths, question, extra, note)

    @mcp.tool()
    def look_at_window(app: str, question: str = "What is in this window? Say what the user seems to be doing.") -> str:
        """LOOK at one app's front window with a vision model (cheaper and sharper than all screens). Use when the question is about a
        specific app, e.g. 'what does the error in Terminal say', 'what's on my Xcode window'. app is the app name (fuzzy, e.g.
        'terminal', 'chrome'); use 'front' or '' for whichever app is in front. Returns a text answer plus a [screenshot: path] line
        (keep it at the end of your reply). The image goes to Anthropic's cloud; never read secrets aloud. Needs Screen Recording."""
        if local_refusal(): return LOCAL_REFUSAL
        want = (app or "").strip().lower()
        wins = _windows()
        cands = [w for w in wins if w.get("layer") == 0 and w.get("owner") not in ("Tandem", "Window Server", "Dock", "Control Center")
                 and w.get("bounds", {}).get("w", 0) > 80 and w.get("bounds", {}).get("h", 0) > 60]
        if want in ("", "front", "frontmost", "current", "this"):
            w = next((x for x in cands if x.get("frontmost")), None)
        else:
            pool = [x for x in cands if want == x.get("owner", "").lower()] or [x for x in cands if want in x.get("owner", "").lower()]
            w = next((x for x in pool if x.get("frontmost")), pool[0] if pool else None)
        if not w:
            return (f"I can't find a visible window for '{app}'. " + ("The window list is unavailable." if not wins else "Try apps_running to see what is open."))
        out_dir = _shots_dir()
        p = out_dir / f"{int(time.time())}-window.png"
        rc, _, err = _run(["screencapture", "-x", "-t", "png", "-o", "-l", str(w["id"]), str(p)], 20)
        if rc != 0 or not p.exists() or not _valid_png(p):
            return PERM_SCREEN
        _shrink(p)
        extra = f"The image is the front window of {w.get('owner')}" + (f' titled "{w.get("title")}".' if w.get("title") else ".")
        return _answer([p], question, extra)

    @mcp.tool()
    def screenshot_only() -> str:
        """Take screenshots of all displays and return only [screenshot: path] lines, with NO model call (free and instant). Use when the user
        just wants to SEE or keep their screens ('screenshot my screen', 'show me my screens'), not have them described. Put the lines
        in your reply so thumbnails appear. Needs Screen Recording permission; if missing this says so."""
        paths, err = capture_displays(_shots_dir())
        if err: return err
        return "\n".join(f"[screenshot: {p}]" for p in paths)
