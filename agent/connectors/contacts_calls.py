"""Contacts + calling connector.

resolve a spoken name or alias ("mom") to a person and a number; never guess: several matches come back as candidates.
Placing a call is EXTERNAL: it goes through the safety gate (tools/safety.py) and only then opens a tel: or facetime-audio: URL.

Providers (where contacts come from) and sinks (what "place the call" does) are injected, so tests use FakeContacts and DryRunSink
and never touch the real address book or open FaceTime. The real provider (AppleScriptContacts) is only constructed when a tool
is called with TANDEM_PERSONAL_AGENT=1; the first use makes macOS show the Contacts permission prompt, which is the user's to grant.

Alias table: <support>/contact_aliases.json, plain JSON the user can edit by hand:
    {"mom": "Jane Doe", "work": {"name": "Sam Lee", "label": "work"}, "dentist": {"number": "+15551230000"}}
"""
import os, re, json, difflib, subprocess, sys
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import safety


@dataclass
class Phone:
    label: str
    value: str

    @property
    def digits(self): return re.sub(r"\D", "", self.value)

    @property
    def last4(self): return self.digits[-4:]


@dataclass
class Contact:
    name: str
    nickname: str = ""
    phones: list = field(default_factory=list)

    @property
    def first(self): return self.name.split(" ")[0] if self.name else ""


# ----------------------------------------------------------------------------- providers
class FakeContacts:
    def __init__(self, contacts): self._c = list(contacts); self.reads = 0
    def all(self): self.reads += 1; return list(self._c)


class AppleScriptContacts:
    """Reads names, nicknames and phone numbers through osascript. Touching this triggers the Contacts permission prompt."""
    SCRIPT = '''
tell application "Contacts"
  set out to ""
  repeat with p in people
    set nm to name of p
    set nk to ""
    try
      set nk to nickname of p
      if nk is missing value then set nk to ""
    end try
    set ph to ""
    repeat with x in phones of p
      set ph to ph & (label of x) & ":" & (value of x) & ";"
    end repeat
    set out to out & nm & "\\t" & nk & "\\t" & ph & "\\n"
  end repeat
  return out
end tell'''

    def all(self):
        r = subprocess.run(["osascript", "-e", self.SCRIPT], capture_output=True, text=True, timeout=60)
        if r.returncode: raise RuntimeError("Contacts is not available: " + r.stderr.strip()[:160])
        out = []
        for line in r.stdout.splitlines():
            parts = line.split("\t")
            if len(parts) < 3 or not parts[0].strip(): continue
            phones = []
            for chunk in parts[2].split(";"):
                if ":" in chunk:
                    lab, val = chunk.split(":", 1)
                    phones.append(Phone(re.sub(r"[_$!<>]", "", lab).strip().lower() or "phone", val.strip()))
            out.append(Contact(parts[0].strip(), parts[1].strip(), phones))
        return out


# ----------------------------------------------------------------------------- call sinks
class DryRunSink:
    """Records the URL it would have opened. Nothing is dialed."""
    def __init__(self): self.calls = []
    def place(self, url): self.calls.append(url); return f"dry run: would open {url}"


class OpenSink:
    """Opens the URL with macOS `open`: Phone/FaceTime then shows its own call screen."""
    def place(self, url):
        r = subprocess.run(["open", url], capture_output=True, text=True, timeout=15)
        if r.returncode: raise RuntimeError("could not open the call: " + r.stderr.strip()[:120])
        return "call screen opened"


# ----------------------------------------------------------------------------- aliases
def alias_path(): return safety.support_dir() / "contact_aliases.json"


def load_aliases(path=None):
    p = Path(path) if path else alias_path()
    try: raw = json.loads(p.read_text())
    except Exception: return {}
    return {_norm(k): v for k, v in raw.items()} if isinstance(raw, dict) else {}


def save_alias(alias, target, path=None):
    p = Path(path) if path else alias_path()
    try: raw = json.loads(p.read_text())
    except Exception: raw = {}
    raw[alias.strip()] = target
    p.write_text(json.dumps(raw, indent=2, ensure_ascii=False))


def _norm(s): return re.sub(r"[^a-z0-9 ]", "", (s or "").lower().replace("’", "'")).strip()


# ----------------------------------------------------------------------------- resolution
@dataclass
class Candidate:
    contact: Contact
    phone: Phone

    def spoken(self):
        return f"{self.contact.name}, {self.phone.label} ending {self.phone.last4}"


@dataclass
class Resolution:
    status: str                  # "one" | "ambiguous" | "none"
    candidates: list             # list[Candidate]
    note: str = ""


def _people_matching(name, contacts):
    q = _norm(name)
    if not q: return []
    exact = [c for c in contacts if _norm(c.name) == q or (c.nickname and _norm(c.nickname) == q)]
    if exact: return exact
    first = [c for c in contacts if _norm(c.first) == q]
    if first: return first
    toks = q.split()
    sub = [c for c in contacts if all(t in _norm(c.name).split() or any(w.startswith(t) for w in _norm(c.name).split()) for t in toks)]
    if sub: return sub
    close = [c for c in contacts if difflib.SequenceMatcher(None, q, _norm(c.name)).ratio() >= 0.86]
    return close


def resolve(spoken, provider, aliases=None, label="", suffix=""):
    """Name or alias -> Resolution. label ("mobile") and suffix ("4321") narrow a person's numbers. Never picks between people."""
    aliases = load_aliases() if aliases is None else {_norm(k): v for k, v in aliases.items()}
    target = aliases.get(_norm(spoken))
    name = spoken
    if isinstance(target, str): name = target
    elif isinstance(target, dict):
        if target.get("number"):
            ph = Phone(target.get("label", "phone"), target["number"])
            return Resolution("one", [Candidate(Contact(spoken.strip().title(), phones=[ph]), ph)], "alias to a saved number")
        name = target.get("name", spoken); label = label or target.get("label", ""); suffix = suffix or target.get("suffix", "")
    people = _people_matching(name, provider.all())
    if not people: return Resolution("none", [], f"No contact matches '{spoken}'.")
    cands = [Candidate(c, p) for c in people for p in c.phones]
    if not cands: return Resolution("none", [], f"{people[0].name} has no phone number.")
    if suffix: cands = [c for c in cands if c.phone.digits.endswith(re.sub(r"\D", "", suffix))]
    if label and not suffix: cands = [c for c in cands if _norm(label) in _norm(c.phone.label)] or cands
    # the same number saved twice is not an ambiguity
    seen, uniq = set(), []
    for c in cands:
        k = (_norm(c.contact.name), c.phone.digits[-10:])
        if k not in seen: seen.add(k); uniq.append(c)
    if not uniq: return Resolution("none", [], f"No number for '{spoken}' matches that.")
    return Resolution("one" if len(uniq) == 1 else "ambiguous", uniq)


def candidates_text(res, spoken):
    if res.status == "none": return res.note
    opts = "; ".join(f"{i + 1}) {c.spoken()}" for i, c in enumerate(res.candidates))
    return (f"AMBIGUOUS. '{spoken}' could be: {opts}. Nothing was called. Ask the user which one, then call again with "
            "number_ending set to that number's last four digits (and nothing else guessed).")


# ----------------------------------------------------------------------------- the connector
class ContactsCalls:
    def __init__(self, provider, sink, gate, aliases=None):
        self.provider, self.sink, self.gate, self._aliases = provider, sink, gate, aliases

    def lookup(self, name, label="", number_ending=""):
        res = resolve(name, self.provider, self._aliases, label, number_ending)
        if res.status == "one":
            c = res.candidates[0]; return f"{c.spoken()}"
        return candidates_text(res, name)

    def _target(self, name, label, number_ending, via):
        res = resolve(name, self.provider, self._aliases, label, number_ending)
        if res.status != "one": raise safety.NeedsClarification(candidates_text(res, name))
        return res.candidates[0]

    def describe(self, name, via="phone", label="", number_ending=""):
        c = self._target(name, label, number_ending, via)
        who = c.contact.name if _norm(name) == _norm(c.contact.name) else f"{c.contact.name} ({name})"
        verb = "Call" if via == "phone" else "Start a FaceTime audio call with"
        return f"{verb} {who} at the number ending {c.phone.last4}?"

    def place(self, name, via="phone", label="", number_ending=""):
        c = self._target(name, label, number_ending, via)
        num = re.sub(r"[^\d+]", "", c.phone.value)
        url = ("facetime-audio://" if via == "facetime" else "tel:") + num
        out = self.sink.place(url)
        return f"Calling {c.contact.name} (number ending {c.phone.last4}): {out}"

    def set_alias(self, alias, name):
        save_alias(alias, name)
        return f"Saved: '{alias}' now means {name}."


def build(provider=None, sink=None, gate=None, aliases=None):
    """Default wiring: real contacts via AppleScript, calls through `open`, unless TANDEM_CALLS_DRYRUN=1."""
    provider = provider or AppleScriptContacts()
    sink = sink or (DryRunSink() if os.environ.get("TANDEM_CALLS_DRYRUN") == "1" else OpenSink())
    return ContactsCalls(provider, sink, gate or safety.Gate(), aliases)


def register(mcp, conn=None, gate=None):
    """Adds contact_lookup (read), contact_alias_set (write), call_contact (external: asks first)."""
    state = {"c": conn}

    def C():
        if state["c"] is None: state["c"] = build(gate=gate)
        return state["c"]

    g = gate or (conn.gate if conn else None) or safety.Gate()

    @mcp.tool()
    def contact_lookup(name: str, label: str = "", number_ending: str = "") -> str:
        """Find who a spoken name or alias ('mom', 'Sam') is in the user's Contacts. Returns the person and the number's last four digits,
        or the list of candidates when it is ambiguous. Never reads out full numbers."""
        return g.run("contact_lookup", safety.READ, dict(name=name, label=label, number_ending=number_ending), None,
                     lambda **k: C().lookup(**k))

    @safety.guarded_tool(mcp, g, safety.WRITE, lambda alias, name: f"Save '{alias}' as an alias for {name}?")
    def contact_alias_set(alias: str, name: str) -> str:
        """Teach the assistant a nickname: 'mom' means Jane Doe. Needs a yes."""
        return C().set_alias(alias, name)

    @safety.guarded_tool(mcp, g, safety.EXTERNAL, lambda **k: C().describe(**k),
                         undo=lambda r: "a placed call cannot be undone; hang up on the device")
    def call_contact(name: str, via: str = "phone", label: str = "", number_ending: str = "") -> str:
        """Call a person from the user's Contacts. via: 'phone' (tel:) or 'facetime' (audio). Resolves the name or alias first; if it is
        ambiguous it returns the candidates instead (ask the user which, then pass number_ending). The call is only placed after the user
        says yes to the exact sentence the gate asks."""
        return C().place(name, via if via in ("phone", "facetime") else "phone", label, number_ending)

    return ["contact_lookup", "contact_alias_set", "call_contact"]
