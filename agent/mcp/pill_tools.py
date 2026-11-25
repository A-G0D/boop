"""Pill / chat / voice control tools for the Tandem agent. `register(mcp)` adds them to a FastMCP server.

Bus tools drop a command file into <support>/control/ and wait up to 3 s for the app's result file.
chat_list / chat_search / chat_recent read the chats folder directly (<support>/chats/index.json and <id>.json; the old
history.json only if there is no chats folder yet). TANDEM_SUPPORT_DIR overrides the support dir (tests)."""
import os, re, json, time, uuid
from datetime import datetime, timezone
from pathlib import Path


def support_dir():
    env = os.environ.get("TANDEM_SUPPORT_DIR")
    return Path(env) if env else Path.home() / "Library" / "Application Support" / "Tandem"


def bus_call(cmd, args=None, wait=3.0):
    """Send one command to the running app; returns (ok, message). Never raises, never blocks longer than `wait`."""
    ctl = support_dir() / "control"
    try:
        ctl.mkdir(parents=True, exist_ok=True)
        name = f"{int(time.time() * 1000)}-{uuid.uuid4().hex}"
        cmd_file, res_file, tmp = ctl / f"{name}.json", ctl / f"{name}.result.json", ctl / f".{name}.tmp"
        tmp.write_text(json.dumps({"cmd": cmd, "args": args or {}}))
        tmp.rename(cmd_file)  # atomic, so the app never sees half a file
    except Exception as e:
        return False, f"Could not reach Tandem ({e.__class__.__name__})."
    end = time.time() + wait
    while time.time() < end:
        if res_file.exists():
            try:
                r = json.loads(res_file.read_text())
            except Exception:
                time.sleep(0.05); continue
            try: res_file.unlink()
            except Exception: pass
            return bool(r.get("ok")), str(r.get("message", ""))
        time.sleep(0.05)
    try: cmd_file.unlink()  # app never picked it up: don't let it fire late
    except Exception: pass
    return False, "Tandem did not respond."


def _fmt(ok, msg, done):
    return (msg or done) if ok else f"Not done: {msg}"


def _ago(ts):
    s = max(0, time.time() - ts)
    if s < 90: return "just now"
    if s < 3600: return f"{int(s // 60)} min ago"
    if s < 86400: return f"{int(s // 3600)} h ago"
    d = int(s // 86400)
    return "yesterday" if d == 1 else f"{d} days ago"


def _ts(d):
    try:
        if isinstance(d, (int, float)):  # Foundation reference-date seconds, if ever encoded numerically
            return d + 978307200
        return datetime.fromisoformat(str(d).replace("Z", "+00:00")).astimezone(timezone.utc).timestamp()
    except Exception:
        return 0


def _read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except Exception:
        return None


def _chat_index():
    """Chats newest first: [{id, title, updated(ts), preview, count}]. Uses index.json, or scans the chat files."""
    root = support_dir() / "chats"
    idx = _read_json(root / "index.json")
    rows = []
    if isinstance(idx, list):
        for r in idx:
            if isinstance(r, dict) and r.get("id") and (root / f"{r['id']}.json").exists():
                rows.append({"id": r["id"], "title": r.get("title") or "Untitled", "updated": _ts(r.get("updated")),
                             "preview": r.get("preview", ""), "count": r.get("count", 0)})
    elif root.is_dir():
        for f in root.glob("*.json"):
            c = _read_json(f)
            if f.name != "index.json" and isinstance(c, dict) and c.get("messages"):
                rows.append({"id": c.get("id", f.stem), "title": c.get("title") or "Untitled", "updated": _ts(c.get("updated")),
                             "preview": "", "count": len(c["messages"])})
    rows.sort(key=lambda r: -r["updated"])
    return rows


def _chat_messages(chat_id, title=""):
    c = _read_json(support_dir() / "chats" / f"{chat_id}.json")
    out = []
    for m in (c or {}).get("messages", []) if isinstance(c, dict) else []:
        out.append((_ts(m.get("date")), m.get("role", "?"), str(m.get("text", "")).strip(), title))
    return out


def _history(max_chats=60):
    """Messages across the newest chats as (ts, role, text, chat title), oldest first."""
    out = []
    rows = _chat_index()[:max_chats]
    for r in rows:
        out += _chat_messages(r["id"], r["title"])
    if not rows and not (support_dir() / "chats").is_dir():  # before the first run of the chat-aware app
        raw = _read_json(support_dir() / "history.json")
        for m in raw if isinstance(raw, list) else []:
            out.append((_ts(m.get("date")), m.get("role", "?"), str(m.get("text", "")).strip(), "Earlier"))
    out.sort(key=lambda x: x[0])
    return out


def _line(ts, role, text, n=220, title=""):
    who = "user" if role == "user" else "you"
    t = re.sub(r"\s+", " ", text)
    where = f" ({title})" if title else ""
    return f"[{_ago(ts)}]{where} {who}: {t[:n]}{'...' if len(t) > n else ''}"


def register(mcp):
    @mcp.tool()
    def pill_extend(seconds: int = 20) -> str:
        """Keep Tandem's pill on screen longer before it auto-dismisses. Use when the user says things like 'keep this open',
        'don't close yet', 'give me a minute', or when you are clearly mid-conversation. seconds 1-120."""
        s = max(1, min(120, int(seconds)))
        return _fmt(*bus_call("pill.extend", {"seconds": s}), f"Pill will stay open {s} more seconds.")

    @mcp.tool()
    def pill_close() -> str:
        """Dismiss the pill now. Use when the user says 'close that', 'go away', 'that's all', 'dismiss'."""
        return _fmt(*bus_call("pill.close"), "Pill closed.")

    @mcp.tool()
    def pill_show(text: str, seconds: int = 8) -> str:
        """Show a short piece of text on the pill without speaking it (a result, a number, a name). Keep it under ~120 characters.
        Use when the user asks you to 'put that on screen' or 'show me'. seconds 1-120."""
        s = max(1, min(120, int(seconds)))
        return _fmt(*bus_call("pill.show", {"text": text[:400], "seconds": s}), "Shown on the pill.")

    @mcp.tool()
    def chat_open(chat: str = "") -> str:
        """Open an earlier chat in the pill by its title words or id (see chat_list), e.g. 'open the chat about pricing'. With no
        argument it opens the current chat window. Use for 'open my chat', 'go back to the pricing chat', 'show our conversation'."""
        args = {"title": chat.strip()[:200]} if chat.strip() else {}
        return _fmt(*bus_call("chat.open", args), "Chat opened.")

    @mcp.tool()
    def chat_new() -> str:
        """Start a fresh chat (a new conversation with no memory of this one). Use for 'new chat', 'start over', 'let's talk about
        something else'. The old chat stays in the chat list."""
        return _fmt(*bus_call("chat.new"), "Started a new chat.")

    @mcp.tool()
    def chat_list(count: int = 8) -> str:
        """List the most recent chats (title, id, how long ago), newest first. Use for 'what chats do I have', 'show my chats',
        or to find the right one before chat_open. count 1-8."""
        n = max(1, min(8, int(count)))
        rows = _chat_index()[:n]
        if not rows: return "There are no saved chats yet."
        return "\n".join(f"{r['title']} (id {str(r['id'])[:8].lower()}, {_ago(r['updated'])}, {r['count']} messages)" for r in rows)

    @mcp.tool()
    def trace_open() -> str:
        """Open the Details of your last reply on the pill: your thinking, the tools you used and the screenshots you took.
        Use for 'show me what you did', 'show your thinking', 'what did you look at', 'show the screenshots'."""
        return _fmt(*bus_call("trace.open"), "Details are open.")

    @mcp.tool()
    def chat_close() -> str:
        """Close the large chat window. Use for 'close the chat', 'hide the history'."""
        return _fmt(*bus_call("chat.close"), "Chat closed.")

    @mcp.tool()
    def chat_clear() -> str:
        """Permanently delete the messages (and screenshots) of the current chat. Destructive: only when the user explicitly asks to clear or delete it.
        The first call returns a confirmation request; ask the user, and call again only after they say yes."""
        try:
            import sys  # lazy: avoids a circular import; when run as a script the module is __main__
            m = sys.modules.get("tandem_tools") or sys.modules["__main__"]
            need_confirmation = getattr(m, "need_confirmation", None)
            if need_confirmation is None:
                from tandem_tools import need_confirmation
            gate = need_confirmation("chat:clear", "permanently delete this chat's messages")
        except Exception as e:
            return f"Not done: could not run the confirmation check ({e.__class__.__name__})."
        if gate: return gate
        return _fmt(*bus_call("chat.clear"), "This chat was cleared.")

    @mcp.tool()
    def chat_search(query: str) -> str:
        """Search every saved chat for earlier things said (by the user or by you). Use for 'what did I say about X',
        'what did we decide about Y', 'did I mention Z'. Returns the best matches with how long ago they were said."""
        words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 2] or re.findall(r"\w+", query.lower())
        if not words: return "Give me something to search for."
        scored = []
        for ts, role, text, title in _history():
            low = text.lower()
            hits = sum(1 for w in words if w in low)
            if hits: scored.append((hits, ts, role, text, title))
        if not scored: return f"Nothing in the history matches '{query}'."
        scored.sort(key=lambda x: (-x[0], -x[1]))
        top = sorted(scored[:6], key=lambda x: x[1])
        return "\n".join(_line(ts, role, text, title=title) for _, ts, role, text, title in top)

    @mcp.tool()
    def chat_recent(count: int = 6) -> str:
        """The most recent messages across your chats, oldest first, with relative times. Use for 'what were we talking about',
        'what did we discuss earlier', 'remind me where we left off'. count 1-30."""
        n = max(1, min(30, int(count)))
        h = _history()[-n:]
        if not h: return "The chat history is empty."
        return "\n".join(_line(ts, role, text, title=title) for ts, role, text, title in h)

    @mcp.tool()
    def voice_stop() -> str:
        """Stop talking immediately. Use when the user says 'stop', 'be quiet', 'stop talking', 'shut up', 'enough'."""
        return _fmt(*bus_call("voice.stop"), "Stopped talking.")

    @mcp.tool()
    def voice_say(text: str) -> str:
        """Speak exact words aloud right now, in Tandem's voice. Use to repeat something ('say that again') or say it louder/clearer
        after a request; pass the precise sentence to speak."""
        return _fmt(*bus_call("voice.say", {"text": text[:1200]}), "Spoken.")

    @mcp.tool()
    def voice_speed(value: float) -> str:
        """Change how fast Tandem talks, persistently. 1.0 is normal; 0.8 slowest, 1.8 fastest. Use for 'slow down', 'talk faster',
        'speak a bit slower' (try 0.85 or 1.25 as small steps)."""
        v = max(0.8, min(1.8, float(value)))
        return _fmt(*bus_call("voice.speed", {"value": v}), f"Speaking speed set to {v:.2f}.")

    @mcp.tool()
    def listen_extend(seconds: int = 15) -> str:
        """Give the user more time to speak before Tandem stops listening. Use when they say 'wait', 'hold on', 'let me think',
        'give me a sec' and you want to keep the mic open. seconds 1-60."""
        s = max(1, min(60, int(seconds)))
        return _fmt(*bus_call("listen.extend", {"seconds": s}), f"Listening {s} more seconds.")
