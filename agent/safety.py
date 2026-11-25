#!/usr/bin/env python3
"""Personal-agent safety layer: classify every tool, confirm before acting, audit everything.

Risk classes
  read      looks, searches, lists. Runs freely.
  write     changes something on this Mac or in Tandem's own data. Needs an explicit yes.
  external  sends, calls, spends, deletes or shares: anything that leaves the machine or cannot be taken back. Needs an explicit yes.

Confirmation protocol (the first call only ASKS; nothing has happened):
  1. The tool is called. The gate builds a plain sentence stating exactly what will happen ("Call Mom at the number ending 4321?"),
     stores a pending request (id, tool, args hash, sentence, chat, issued, expires) in <support>/confirm/pending.json and returns
     a CONFIRMATION NEEDED message telling the agent to ask that sentence and stop. The Swift confirm card (ConfirmUI.swift) shows
     the same pending request and can answer it by click.
  2. The tool is called again with the same arguments. It runs only if, within TIMEOUT seconds of the request, EITHER the card
     was clicked yes (<support>/confirm/response.json, matching id) OR the user's very next message (last_user.json, written by the
     app) is a plain yes. A no cancels. Anything else is an unrelated turn: the request is dropped and never carried forward,
     and the call is treated as a brand new request.
  3. A yes heard in a different chat than the one that asked is refused and does not consume the request. The app side of that rule
     is ChatRouter.swift (RouterBrain.awaiting); this module only compares the chat ids the app records in last_user.json.
  4. The description is rebuilt at confirm time; if it no longer matches what was asked, the old yes is void and a new ask is made.

Everything is appended to <support>/audit/actions.jsonl (append-only: this module opens it with O_APPEND and never rewrites it).

Off by default: tandem_tools.py loads this only when TANDEM_PERSONAL_AGENT=1. With the flag off nothing here is imported."""
import os, re, sys, json, time, hashlib, functools, inspect, threading
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "core"))
import boop_config

READ, WRITE, EXTERNAL = "read", "write", "external"
RISKS = (READ, WRITE, EXTERNAL)
TIMEOUT = float(os.environ.get("TANDEM_CONFIRM_TIMEOUT", "30"))     # seconds a pending question stays open


def enabled():
    return os.environ.get("TANDEM_PERSONAL_AGENT") == "1"


def support_dir():
    d = boop_config.support_dir()
    d.mkdir(parents=True, exist_ok=True)
    return d


# ----------------------------------------------------------------------------- classification
# Existing tools. Anything not listed is treated as WRITE (fail closed): add new tools here or register them with a risk.
CLASSIFICATION = {
    **{n: READ for n in (
        "projects_list", "project_overview", "project_read", "project_search", "project_changes", "project_todos", "project_ask",
        "jobs", "job_result", "system_status", "processes", "services", "usage_status", "github_overview", "notes_search",
        "disk_report", "clipboard", "deep_think", "tools_guide", "screen_text", "frontmost", "open_apps", "browser_tabs",
        "finder_selection", "recent_files", "file_preview", "look_at_screens", "look_at_window", "screenshot_only",
        "chat_list", "chat_search", "chat_recent", "trace_open", "web_search", "web_fetch", "wikipedia", "hn_search",
        "github_search", "arxiv_search", "package_info", "weather", "define", "docs_lookup", "background_research",
        "background_screen_check", "research_parallel", "apps_running", "contact_lookup", "find_file", "audit_recent",
        "contact_aliases")},
    # UI-only effects on Tandem itself; harmless and constant, so not worth a spoken yes
    **{n: READ for n in ("pill_extend", "pill_close", "pill_show", "chat_open", "chat_new", "chat_close", "voice_stop",
                         "voice_say", "voice_speed", "listen_extend", "mac_notify", "app_focus", "window_focus", "app_hide")},
    "mac_open": WRITE, "app_launch": WRITE, "chat_clear": EXTERNAL,        # chat_clear deletes history
    "job_cancel": WRITE, "background": WRITE,
    "project_action": WRITE, "project_task": WRITE, "service_control": WRITE,
    "contact_alias_set": WRITE, "index_folder": WRITE,
    "call_contact": EXTERNAL,
}
# These already hold their own spoken-confirmation gate (need_confirmation in tandem_tools.py); the layer audits them but does
# not ask twice.
SELF_GATED = {"project_action", "project_task", "service_control"}


def classify(tool, default=WRITE):
    if tool.startswith("computer_"):
        return CLASSIFICATION.get(tool, WRITE)                     # computer_* have their own risk gate; audited, and asked here too
    return CLASSIFICATION.get(tool, default)


# ----------------------------------------------------------------------------- yes / no
_YES = {"yes", "yeah", "yep", "yup", "sure", "ok", "okay", "confirm", "confirmed", "proceed", "absolutely", "affirmative", "please"}
_NO = {"no", "nope", "nah", "cancel", "negative", "stop", "wait", "never", "dont", "don't", "wrong"}


def parse_reply(text):
    """'yes' | 'no' | 'other'. Mirrors ConfirmReply.parse in ChatRouter.swift: only a short, plain answer counts."""
    w = re.findall(r"[a-z']+", (text or "").lower().replace("’", "'"))
    if not w or len(w) > 6: return "other"
    f = w[0]
    neg = "not" in w or "dont" in w or "don't" in w
    if f in _YES: return "no" if neg else "yes"
    if f == "go" and "ahead" in w: return "yes"
    if f == "do" and len(w) <= 3: return "no" if neg else "yes"
    if f in ("dont", "don't", "never") or (f == "not" and len(w) <= 3): return "no"
    if f in _NO: return "no"
    return "other"


class NeedsClarification(Exception):
    """Raised by a describe() function when the request is ambiguous: the message is returned to the agent, no confirmation is asked."""


# ----------------------------------------------------------------------------- audit log
class AuditLog:
    """Append-only JSONL. One line per event: requested, confirmed, denied, timeout, dropped, ran, failed, refused."""

    def __init__(self, path=None):
        self.path = Path(path) if path else support_dir() / "audit" / "actions.jsonl"
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()

    def append(self, **rec):
        rec = {"ts": round(time.time(), 3), "iso": time.strftime("%Y-%m-%dT%H:%M:%S%z"), **rec}
        line = (json.dumps(rec, ensure_ascii=False, default=str) + "\n").encode()
        with self._lock:
            fd = os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            try: os.write(fd, line)
            finally: os.close(fd)
        return rec

    def read(self, limit=None):
        if not self.path.exists(): return []
        out = []
        for l in self.path.read_text(errors="ignore").splitlines():
            try: out.append(json.loads(l))
            except Exception: pass
        return out[-limit:] if limit else out

    def summary(self, limit=10):
        """Plain lines for a viewer: 'time  tool  what  -> result  (undo: ...)'. Only final states and refusals, newest last."""
        rows = []
        for r in self.read():
            ev = r.get("event")
            if ev in ("requested",): continue
            when = time.strftime("%b %d %H:%M", time.localtime(r.get("ts", 0)))
            what = r.get("description") or r.get("tool")
            tail = {"ran": "done", "failed": "failed", "denied": "you said no", "timeout": "no answer, cancelled",
                    "dropped": "dropped, you changed the subject", "refused": "refused", "read": "read"}.get(ev, ev)
            if r.get("outcome") and ev in ("ran", "failed"): tail += f": {str(r['outcome'])[:80]}"
            undo = f"  (undo: {r['undo']})" if r.get("undo") else ""
            rows.append(f"{when}  [{r.get('risk', '?')}] {what} -> {tail}{undo}")
        return rows[-limit:]


# ----------------------------------------------------------------------------- the gate
def _hash(tool, args):
    return hashlib.sha1((tool + json.dumps(args, sort_keys=True, default=str)).encode()).hexdigest()[:12]


_SENSITIVE_ARG = re.compile(r"(password|token|secret|key|passcode)", re.I)


def _audit_args(args):
    out = {}
    for k, v in args.items():
        out[k] = "***" if _SENSITIVE_ARG.search(k) else (v if isinstance(v, (int, float, bool, type(None))) else str(v)[:200])
    return out


class Gate:
    def __init__(self, support=None, audit=None, clock=time.time, timeout=None, chat=None):
        self.dir = Path(support) if support else support_dir()
        (self.dir / "confirm").mkdir(parents=True, exist_ok=True)
        self.pending_path = self.dir / "confirm" / "pending.json"
        self.response_path = self.dir / "confirm" / "response.json"
        self.last_user = self.dir / "last_user.json"
        self.audit = audit or AuditLog(self.dir / "audit" / "actions.jsonl")
        self.clock = clock
        self.timeout = TIMEOUT if timeout is None else timeout
        self._chat = chat
        self._lock = threading.Lock()

    # -- state files
    def _load(self, p):
        try: return json.loads(p.read_text())
        except Exception: return {}

    def _save(self, p, data):
        tmp = p.with_suffix(".tmp"); tmp.write_text(json.dumps(data)); os.replace(tmp, p)

    def chat(self):
        return self._chat if self._chat is not None else os.environ.get("TANDEM_CHAT_ID", "")

    def _user(self):
        u = self._load(self.last_user)
        return {"text": u.get("text", ""), "time": float(u.get("time", 0)), "seq": u.get("seq"), "chat": u.get("chat")}

    # -- the one entry point
    def run(self, tool, risk, args, describe, fn, undo=None, audit_only=False, actor="agent"):
        """Run fn(**args) under the rules for `risk`. describe(**args) -> the exact sentence to confirm ('Call Mom at the number ending
        4321?'); it may raise NeedsClarification. undo(result) -> a short hint or None."""
        assert risk in RISKS, risk
        who = {"actor": actor, "chat": self.chat()}
        if risk == READ or audit_only:
            return self._exec(tool, risk, args, fn, undo, None, {"state": "not_required"}, who)
        with self._lock:
            try: desc = describe(**args)
            except NeedsClarification as e: return str(e)
            now = self.clock()
            pend = self._load(self.pending_path)
            key = _hash(tool, args)
            entry = next((p for p in pend.values() if p["key"] == key), None)
            # other open requests for different actions are dropped: one question at a time, nothing lingers
            for pid, p in list(pend.items()):
                if p["key"] != key:
                    self.audit.append(event="dropped", id=pid, tool=p["tool"], risk=p["risk"], description=p["description"], reason="superseded", **who)
                    pend.pop(pid)
            if entry:
                verdict = self._verdict(entry, desc, now)
                if verdict == "yes":
                    pend.pop(entry["id"]); self._save(self.pending_path, pend); self._clear_response(entry["id"])
                    return self._exec(tool, risk, args, fn, undo, desc, {"state": "confirmed", "via": entry.get("_via", "voice")}, who, entry["id"])
                if verdict == "no":
                    pend.pop(entry["id"]); self._save(self.pending_path, pend); self._clear_response(entry["id"])
                    self.audit.append(event="denied", id=entry["id"], tool=tool, risk=risk, description=desc, args=_audit_args(args), confirmation={"state": "denied"}, **who)
                    return f"Cancelled. Nothing was done: {desc}"
                if verdict == "wrong_chat":
                    self._save(self.pending_path, pend)
                    self.audit.append(event="refused", id=entry["id"], tool=tool, risk=risk, description=desc, reason="answer came from a different chat", **who)
                    return "REFUSED. That answer came from a different chat than the one that asked. Nothing was done. Tell the user to answer in the chat where it was asked."
                if verdict == "wait":
                    self._save(self.pending_path, pend)
                    return self._ask_text(entry["description"], waiting=True)
                # expired / unrelated / changed: the old request is dead; fall through to a new one
                self.audit.append(event="timeout" if verdict == "expired" else "dropped", id=entry["id"], tool=tool, risk=risk,
                                  description=entry["description"], reason=verdict, **who)
                pend.pop(entry["id"])
            pid = "c" + hashlib.sha1(f"{key}{now}".encode()).hexdigest()[:8]
            u = self._user()
            pend[pid] = {"id": pid, "key": key, "tool": tool, "risk": risk, "description": desc, "chat": self.chat(),
                         "issued": now, "expires": now + self.timeout, "user_seq": u["seq"], "user_time": u["time"]}
            self._save(self.pending_path, pend)
            self.audit.append(event="requested", id=pid, tool=tool, risk=risk, description=desc, args=_audit_args(args), **who)
            return self._ask_text(desc)

    @staticmethod
    def _ask_text(desc, waiting=False):
        lead = "STILL WAITING FOR AN ANSWER. " if waiting else ""
        return (f"{lead}CONFIRMATION NEEDED. Nothing has been done. Ask the user exactly this, in one sentence, then stop and wait: \"{desc}\" "
                "Only if their very next message is a plain yes, call this same tool again with the same arguments. If they say no or "
                "talk about something else, do not call it again.")

    def _verdict(self, e, desc_now, now):
        if now > e["expires"]: return "expired"
        if desc_now != e["description"]: return "changed"
        resp = self._load(self.response_path).get(e["id"])
        if resp and resp.get("time", 0) >= e["issued"] - 1:                # a click on the confirm card
            e["_via"] = "click"
            return "yes" if resp.get("decision") == "yes" else "no"
        u = self._user()
        fresh = u["time"] > e["issued"] and (e["user_seq"] is None or u["seq"] is None or u["seq"] != e["user_seq"])
        if not fresh: return "wait"                                          # the user has not said anything since the question
        if u["chat"] and e["chat"] and u["chat"] != e["chat"]: return "wrong_chat"
        if e["user_seq"] is not None and u["seq"] is not None and u["seq"] != e["user_seq"] + 1: return "unrelated"   # a turn came between
        r = parse_reply(u["text"])
        if r == "yes": e["_via"] = "voice"; return "yes"
        if r == "no": return "no"
        return "unrelated"

    def _clear_response(self, pid):
        r = self._load(self.response_path)
        if r.pop(pid, None) is not None: self._save(self.response_path, r)

    def _exec(self, tool, risk, args, fn, undo, desc, conf, who, pid=None):
        t0 = time.time()
        try:
            res = fn(**args)
        except Exception as ex:
            self.audit.append(event="failed", id=pid, tool=tool, risk=risk, description=desc, args=_audit_args(args), confirmation=conf,
                              outcome=f"{type(ex).__name__}: {ex}"[:200], **who)
            raise
        hint = None
        try: hint = undo(res) if undo else None
        except Exception: pass
        self.audit.append(event="ran" if risk != READ else "read", id=pid, tool=tool, risk=risk, description=desc, args=_audit_args(args),
                          confirmation=conf, outcome=str(res)[:200], undo=hint, ms=int((time.time() - t0) * 1000), **who)
        return res

    # -- helpers for the Swift card / tests
    def pending(self):
        now = self.clock()
        return [p for p in self._load(self.pending_path).values() if p["expires"] > now]

    def answer(self, pid, yes):
        """What the confirm card does on a click."""
        r = self._load(self.response_path); r[pid] = {"decision": "yes" if yes else "no", "time": self.clock()}; self._save(self.response_path, r)


# ----------------------------------------------------------------------------- wiring into FastMCP
def _wrap(gate, name, fn, risk, describe, undo=None, audit_only=False):
    sig = inspect.signature(fn)

    def bound(a, kw):
        b = sig.bind(*a, **kw); b.apply_defaults(); return dict(b.arguments)

    if inspect.iscoroutinefunction(fn):
        raise TypeError(f"{name}: async tools are not supported by the safety layer; make it sync")

    @functools.wraps(fn)
    def wrapper(*a, **kw):
        return gate.run(name, risk, bound(a, kw), describe or _default_describe(name), fn, undo, audit_only)
    wrapper._guarded = True
    return wrapper


def _default_describe(name):
    def d(**args):
        shown = ", ".join(f"{k}={str(v)[:60]!r}" for k, v in args.items() if v not in ("", None, False))
        return f"Run {name.replace('_', ' ')}" + (f" with {shown}" if shown else "") + "?"
    return d


def guarded_tool(mcp, gate, risk, describe, undo=None, name=None):
    """Decorator for NEW tools: registers on mcp and puts the gate in front of the function."""
    def deco(fn):
        n = name or fn.__name__
        w = _wrap(gate, n, fn, risk, describe, undo)
        w.__name__ = n
        mcp.tool(name=n)(w)
        return fn
    return deco


def apply(mcp, gate=None):
    """Wrap every already registered tool that is not READ (audit-only for self-gated ones; read tools are audited too)."""
    gate = gate or Gate()
    tools = mcp._tool_manager._tools
    changed = {}
    for name, t in tools.items():
        if getattr(t.fn, "_guarded", False): continue
        risk = classify(name)
        t.fn = _wrap(gate, name, t.fn, risk, None, audit_only=(risk == READ) or name in SELF_GATED)
        changed[name] = risk
    return changed
