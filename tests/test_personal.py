#!/usr/bin/env python3
"""Self-test for the personal-agent slice: safety gate, audit log, contacts+calls connector, private file index.

Run: .venv/bin/python tests/test_personal.py
Uses only temp dirs, a fake contacts provider, a dry-run call sink and synthetic files. It never reads the real Contacts, never
dials, never opens FaceTime and never reads real documents."""
import os, sys, json, time, zlib, tempfile, subprocess, shutil
from pathlib import Path

HERE = Path(__file__).resolve().parents[1] / "agent"      # safety.py, connectors/, memory_store.py live here
sys.path.insert(0, str(HERE)); sys.path.insert(0, str(HERE / "mcp"))
TMP = Path(tempfile.mkdtemp(prefix="personal-selftest-"))
os.environ["TANDEM_SUPPORT_DIR"] = str(TMP / "support")
os.environ.pop("TANDEM_PERSONAL_AGENT", None)

# hard guard: any attempt to start osascript / open / tesseract during the test is a failure
_real_run = subprocess.run
def _guard(cmd, *a, **k):
    prog = os.path.basename(cmd[0] if isinstance(cmd, (list, tuple)) else str(cmd).split()[0])
    if prog in ("osascript", "open", "tesseract"): raise AssertionError(f"selftest tried to run {prog}")
    return _real_run(cmd, *a, **k)
subprocess.run = _guard

import safety
from connectors import contacts_calls as cc
from connectors import file_index as fi
from mcp.server.fastmcp import FastMCP

passed = failed = 0
def check(name, ok):
    global passed, failed
    if ok: passed += 1
    else: failed += 1; print("FAIL", name)


class Clock:
    def __init__(self): self.t = 1_000_000.0
    def __call__(self): return self.t
    def adv(self, s): self.t += s


def say(sup, text, clock, seq=None, chat=None, dt=1):
    clock.adv(dt)
    d = {"text": text, "time": clock.t}
    if seq is not None: d["seq"] = seq
    if chat is not None: d["chat"] = chat
    (sup / "last_user.json").write_text(json.dumps(d))


def fresh(chat="chatA"):
    sup = Path(tempfile.mkdtemp(dir=TMP)); clock = Clock()
    g = safety.Gate(support=sup, clock=clock, timeout=30, chat=chat)
    box = {"ran": 0}
    def act(n=1): box["ran"] += 1; return f"did {n}"
    return sup, clock, g, box, act


desc = lambda n=1: f"Do thing {n}?"

# ----------------------------------------------------------------------------- 1. safety gate
sup, clock, g, box, act = fresh()
check("read runs freely", g.run("r", safety.READ, {"n": 1}, desc, act) == "did 1" and box["ran"] == 1 and not g.pending())

for risk in (safety.WRITE, safety.EXTERNAL):
    sup, clock, g, box, act = fresh()
    r = g.run("t", risk, {"n": 1}, desc, act)
    check(f"{risk}: first call only asks", box["ran"] == 0 and "CONFIRMATION NEEDED" in r and "Do thing 1?" in r and len(g.pending()) == 1)
    say(sup, "yes", clock)
    r = g.run("t", risk, {"n": 1}, desc, act)
    check(f"{risk}: yes runs it once", box["ran"] == 1 and r == "did 1" and not g.pending())
    r = g.run("t", risk, {"n": 1}, desc, act)
    check(f"{risk}: a yes is single use", box["ran"] == 1 and "CONFIRMATION NEEDED" in r)

sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("no answer yet: still waiting, not run", box["ran"] == 0 and "STILL WAITING" in r)

sup, clock, g, box, act = fresh()
say(sup, "yes", clock)                                        # a yes spoken BEFORE the question
g.run("t", safety.WRITE, {"n": 1}, desc, act)
g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("an earlier yes does not count", box["ran"] == 0)

sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act); say(sup, "no", clock)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("no cancels", box["ran"] == 0 and r.startswith("Cancelled") and not g.pending())
check("denied is audited", any(e["event"] == "denied" for e in g.audit.read()))

sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act); clock.adv(31); say(sup, "yes", clock, dt=0)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("timeout: a late yes does not run", box["ran"] == 0 and "CONFIRMATION NEEDED" in r)
check("timeout is audited", any(e["event"] == "timeout" for e in g.audit.read()))

sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act); say(sup, "what's the weather like today", clock)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("unrelated turn drops the request and asks again", box["ran"] == 0 and "CONFIRMATION NEEDED" in r)
say(sup, "yes", clock)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("a later yes answers the NEW question only", box["ran"] == 1)

sup, clock, g, box, act = fresh()
say(sup, "call mom", clock, seq=4)
g.run("t", safety.WRITE, {"n": 1}, desc, act)
say(sup, "hold on", clock, seq=5); say(sup, "yes", clock, seq=6)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("a yes after an intervening turn (seq jumped) is not carried over", box["ran"] == 0)
say(sup, "yes", clock, seq=7)
g.run("t", safety.WRITE, {"n": 1}, desc, act)
sup, clock, g, box, act = fresh()
say(sup, "call mom", clock, seq=4); g.run("t", safety.WRITE, {"n": 1}, desc, act); say(sup, "yes please", clock, seq=5)
g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("seq+1 yes runs", box["ran"] == 1)

sup, clock, g, box, act = fresh(chat="chatA")
g.run("t", safety.EXTERNAL, {"n": 1}, desc, act); say(sup, "yes", clock, chat="chatB")
r = g.run("t", safety.EXTERNAL, {"n": 1}, desc, act)
check("yes from a different chat is refused", box["ran"] == 0 and "different chat" in r and len(g.pending()) == 1)
say(sup, "yes", clock, chat="chatA")
g.run("t", safety.EXTERNAL, {"n": 1}, desc, act)
check("the asking chat can still confirm", box["ran"] == 1)

sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act); pid = g.pending()[0]["id"]
clock.adv(2); g.answer(pid, True)
g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("clicked yes on the card runs it", box["ran"] == 1 and any(e.get("confirmation", {}).get("via") == "click" for e in g.audit.read()))
sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act); pid = g.pending()[0]["id"]; g.answer(pid, False)
r = g.run("t", safety.WRITE, {"n": 1}, desc, act)
check("clicked no cancels", box["ran"] == 0 and r.startswith("Cancelled"))

sup, clock, g, box, act = fresh()
state = {"who": "Mom"}
d2 = lambda n=1: f"Call {state['who']}?"
g.run("t", safety.EXTERNAL, {"n": 1}, d2, act); state["who"] = "Dad"; say(sup, "yes", clock)
r = g.run("t", safety.EXTERNAL, {"n": 1}, d2, act)
check("target changed after the ask: yes is void, asks about the new target", box["ran"] == 0 and "Call Dad?" in r)

sup, clock, g, box, act = fresh()
g.run("t", safety.WRITE, {"n": 1}, desc, act); r = g.run("t", safety.WRITE, {"n": 2}, desc, act)
check("a different action replaces the open question", box["ran"] == 0 and len(g.pending()) == 1 and "Do thing 2?" in r)

for t, want in (("yes", "yes"), ("yeah sure", "yes"), ("go ahead", "yes"), ("no", "no"), ("no don't", "no"), ("not yet", "no"),
                ("cancel", "no"), ("yes but not that one", "no"), ("tell me about the weather and also yes", "other"), ("", "other")):
    check(f"parse_reply({t!r})", safety.parse_reply(t) == want)

# audit: append-only, summary, undo
sup, clock, g, box, _a = fresh()
act = lambda n=1, password="": f"did {n}"
desc = lambda n=1, password="": f"Do thing {n}?"
g.run("t", safety.EXTERNAL, {"n": 1, "password": "hunter2"}, desc, act, undo=lambda r: "reverse it in the app")
before = g.audit.path.read_bytes()
say(sup, "yes", clock); g.run("t", safety.EXTERNAL, {"n": 1, "password": "hunter2"}, desc, act, undo=lambda r: "reverse it in the app")
after = g.audit.path.read_bytes()
check("audit is append-only (old bytes untouched)", after.startswith(before) and len(after) > len(before))
check("audit file is private (0600)", oct(g.audit.path.stat().st_mode & 0o777) == "0o600")
ev = [e["event"] for e in g.audit.read()]
check("audit has requested then ran", ev == ["requested", "ran"])
ran = g.audit.read()[-1]
check("audit records who/what/when/confirmation/outcome/undo", all(k in ran for k in ("ts", "actor", "chat", "tool", "risk", "description", "confirmation", "outcome", "undo")) and ran["confirmation"]["state"] == "confirmed")
check("audit hides secrets in args", "hunter2" not in g.audit.path.read_text())
check("summary is human readable with undo hint", any("Do thing 1?" in l and "done" in l and "undo: reverse it in the app" in l for l in g.audit.summary()))

# fail closed + wiring on a real FastMCP
mcp = FastMCP("t")
ran_tools = []
@mcp.tool()
def clipboard() -> str:
    """read"""; ran_tools.append("clipboard"); return "clip"
@mcp.tool()
def mystery_tool(x: str = "a") -> str:
    """not in the table"""; ran_tools.append("mystery"); return "m"
@mcp.tool()
def chat_clear() -> str:
    """deletes"""; ran_tools.append("chat_clear"); return "cleared"
sup, clock, g, box, act = fresh()
safety.apply(mcp, g)
T = mcp._tool_manager._tools
check("unknown tool is treated as write (fail closed)", safety.classify("mystery_tool") == safety.WRITE and "CONFIRMATION NEEDED" in T["mystery_tool"].fn(x="a") and "mystery" not in ran_tools)
check("chat_clear (deletes) is external", safety.classify("chat_clear") == safety.EXTERNAL and "CONFIRMATION NEEDED" in T["chat_clear"].fn())
check("read tool still runs, and is audited", T["clipboard"].fn() == "clip" and any(e["tool"] == "clipboard" for e in g.audit.read()))

# every real tool is classified (tandem_tools imported with the flag OFF; it only reads projects.json and registers)
r = _real_run([sys.executable, "-c", "import sys; sys.path[:0]=[%r,%r]; import tandem_tools as t; import safety; print(json.dumps([n for n in t.mcp._tool_manager._tools if n not in safety.CLASSIFICATION and not n.startswith('computer_')])) if (json:=__import__('json')) else 0" % (str(HERE), str(HERE / "mcp"))],
              capture_output=True, text=True, env=dict(os.environ, TANDEM_SUPPORT_DIR=str(TMP / "s2")))
try: unclassified = json.loads(r.stdout.strip().splitlines()[-1])
except Exception: unclassified = None; print(r.stderr[-400:])
check("tandem_tools imports with the flag off", unclassified is not None)
if unclassified: print("note: unclassified real tools default to write:", unclassified)

# flag off: nothing changes
r = _real_run([sys.executable, "-c", "import sys; sys.path[:0]=[%r,%r]; import tandem_tools as t; print(sorted(t.mcp._tool_manager._tools).count('call_contact'), 'personal_tools' in sys.modules)" % (str(HERE), str(HERE / "mcp"))],
              capture_output=True, text=True, env=dict(os.environ, TANDEM_SUPPORT_DIR=str(TMP / "s3")))
check("flag off: connectors not registered, layer not loaded", r.stdout.strip().endswith("0 False"))

# ----------------------------------------------------------------------------- 2. contacts + calls (fake provider, dry-run sink)
people = [
    cc.Contact("Jane Doe", "", [cc.Phone("mobile", "+1 555 010 4321"), cc.Phone("home", "+1 555 010 9999")]),
    cc.Contact("Sam Lee", "", [cc.Phone("mobile", "+1 555 020 1111")]),
    cc.Contact("Sam Park", "", [cc.Phone("mobile", "+1 555 030 2222")]),
    cc.Contact("Alex Roe", "Boss", [cc.Phone("work", "+1 555 040 3333")]),
    cc.Contact("No Number", "", []),
]
prov = cc.FakeContacts(people)
os.environ["TANDEM_SUPPORT_DIR"] = str(TMP / "support")
aliases = {"mom": "Jane Doe", "dentist": {"number": "+1 555 777 0000"}, "work sam": {"name": "Sam Lee", "label": "mobile"}}
check("alias: mom -> Jane (two numbers: ambiguity on the number, not guessed)", cc.resolve("mom", prov, aliases).status == "ambiguous")
res = cc.resolve("mom", prov, aliases, label="mobile")
check("alias + label narrows to one", res.status == "one" and res.candidates[0].phone.last4 == "4321")
check("alias + number ending narrows", cc.resolve("mom", prov, aliases, suffix="9999").candidates[0].phone.label == "home")
check("two Sams are ambiguous, listed with last four", (lambda r: r.status == "ambiguous" and {c.phone.last4 for c in r.candidates} == {"1111", "2222"})(cc.resolve("sam", prov, {})))
check("full name resolves", cc.resolve("Sam Park", prov, {}).status == "one")
check("nickname resolves", cc.resolve("boss", prov, {}).candidates[0].contact.name == "Alex Roe")
check("alias to a saved number", cc.resolve("dentist", prov, aliases).candidates[0].phone.last4 == "0000")
check("unknown name -> none", cc.resolve("zelda", prov, {}).status == "none")
check("contact without a number -> none", cc.resolve("No Number", prov, {}).status == "none")
check("same number saved twice is not ambiguous", cc.resolve("dup", cc.FakeContacts([cc.Contact("Dup", "", [cc.Phone("a", "555-1234"), cc.Phone("b", "(555) 1234")])]), {}).status == "one")

sup, clock, g, box, act = fresh()
sink = cc.DryRunSink()
conn = cc.ContactsCalls(prov, sink, g, aliases=aliases)
m2 = FastMCP("c"); cc.register(m2, conn=conn, gate=g)
tools = m2._tool_manager._tools
check("tools registered", {"contact_lookup", "contact_alias_set", "call_contact"} <= set(tools))
r = tools["call_contact"].fn(name="sam")
check("ambiguous call: candidates returned, nothing pending, nothing dialed", "AMBIGUOUS" in r and "1111" in r and "2222" in r and not g.pending() and not sink.calls)
r = tools["call_contact"].fn(name="mom", label="mobile")
check("call asks with the exact sentence", "Call Jane Doe (mom) at the number ending 4321?" in r and not sink.calls)
say(sup, "no thanks", clock)
tools["call_contact"].fn(name="mom", label="mobile")
check("an unrelated reply does not dial", not sink.calls)
tools["call_contact"].fn(name="mom", label="mobile"); say(sup, "yes", clock)
r = tools["call_contact"].fn(name="mom", label="mobile")
check("yes dials exactly one tel: URL (dry run)", sink.calls == ["tel:+15550104321"] and "number ending 4321" in r)
tools["call_contact"].fn(name="Alex Roe", via="facetime"); say(sup, "yes", clock)
tools["call_contact"].fn(name="Alex Roe", via="facetime")
check("facetime audio uses facetime-audio:", sink.calls[-1] == "facetime-audio://+15550403333")
check("call is audited with a no-undo hint", any(e["tool"] == "call_contact" and e["event"] == "ran" and "cannot be undone" in (e.get("undo") or "") for e in g.audit.read()))
check("lookup never reveals a full number", "5550104321" not in tools["contact_lookup"].fn(name="mom", label="mobile") and "4321" in tools["contact_lookup"].fn(name="mom", label="mobile"))
# alias table is a plain editable file
cc.save_alias("pops", "Sam Park", path=TMP / "al.json"); (TMP / "al.json").write_text(json.dumps({**json.loads((TMP / "al.json").read_text()), "bff": "Alex Roe"}))
check("alias file round trips and hand edits load", cc.load_aliases(TMP / "al.json") == {"pops": "Sam Park", "bff": "Alex Roe"})
tools["contact_alias_set"].fn(alias="gran", name="Jane Doe")
check("alias_set is a write: asks first, saves only after yes", "gran" not in cc.load_aliases() and ((say(sup, "yes", clock), tools["contact_alias_set"].fn(alias="gran", name="Jane Doe"))[0] is None) and cc.load_aliases().get("gran") == "Jane Doe")

# ----------------------------------------------------------------------------- 3. private file index
folder = TMP / "docs"; (folder / "sub").mkdir(parents=True); outside = TMP / "outside"; outside.mkdir()
def pdf(text, flate=False):
    stream = f"BT /F1 12 Tf 72 700 Td ({text}) Tj ET".encode()
    if flate: stream = zlib.compress(stream)
    return b"%PDF-1.4\n1 0 obj\n<< /Length " + str(len(stream)).encode() + b" >>\nstream\n" + stream + b"\nendstream\nendobj\ntrailer\n<< >>\n%%EOF"
(folder / "IMG_4412.png").write_bytes(b"\x89PNG fake SCAN: PASSPORT No 482915637 Surname ZZTESTSON")
(folder / "sub" / "scan0007.pdf").write_bytes(pdf("Lease agreement monthly rent 1200 landlord Baker Street flat", flate=True))
(folder / "notes.txt").write_text("Grocery plan: tomatoes, basil, pasta night on Friday. Call 555-0100 about delivery.")
(folder / "doc1.txt").write_text("Form 1040 filing. SSN 078-05-1120. Refund 2210 dollars.")
(folder / "id_rsa_backup.txt").write_text("-----BEGIN OPENSSH " "PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHI=\n-----END OPENSSH " "PRIVATE KEY-----")
(folder / "recipes.md").write_text("# Tomato soup\nRoast tomatoes with basil and garlic. Serves four.")
(folder / ".hidden.txt").write_text("hidden tomato secret")
(outside / "tomato_outside.txt").write_text("tomatoes outside the chosen folder")
os.symlink(str(outside / "tomato_outside.txt"), str(folder / "link.txt"))
fake_ocr = lambda p: p.read_bytes().decode("latin-1").split("SCAN:", 1)[1] if b"SCAN:" in p.read_bytes() else ""
idx = fi.FileIndex(db_path=TMP / "idx.db", roots_path=TMP / "roots.json", ocr=fake_ocr)
try: idx.index(folder); check("indexing a folder that was not chosen is refused", False)
except PermissionError: check("indexing a folder that was not chosen is refused", True)
idx.add_root(folder); st = idx.index()
check("indexed the 6 visible regular files (hidden and symlink skipped)", st["added"] == 6)
check("second pass is incremental", idx.index()["unchanged"] == 6)

r = idx.find("where is my passport scan")
check("useless filename found by OCR text", r and r[0]["path"].endswith("IMG_4412.png") and r[0]["kind"] == "image")
check("passport hit is sensitive, location only", r[0].get("sensitive") == "passport" and "482915637" not in json.dumps(r) and "ZZTESTSON" not in json.dumps(r) and "withheld" in r[0]["snippet"])
r = idx.find("lease rent")
check("PDF text (flate) is searched", r and r[0]["path"].endswith("scan0007.pdf") and r[0]["kind"] == "pdf" and 0 < r[0]["confidence"] < 1)
check("snippet is short", all(len(x["snippet"]) <= fi.SNIPPET_MAX for q in ("tomato", "lease", "pasta", "friday basil") for x in idx.find(q)))
cats = {x["path"].split("/")[-1]: x.get("sensitive") for x in idx.find("1040 refund private key openssh", limit=10)}
check("tax/SSN and key files are sensitive", cats.get("doc1.txt") == "social security number" and cats.get("id_rsa_backup.txt") == "key or secret")
canaries = ["482915637", "ZZTESTSON", "078-05-1120", "078", "b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHI", "2210", "BEGIN OPENSSH"]
blob = ""
for q in ("passport", "tax refund 1040", "ssn", "private key", "openssh", "refund", "everything", "tomato", "lease rent", "pasta delivery 555", "scan", "surname", "key"):
    blob += fi.format_results(idx.find(q, limit=10)) + json.dumps(idx.find(q, limit=10))
check("cloud contract: no canary from sensitive files ever appears in tool output", not any(c in blob for c in canaries))
check("cloud contract: non-sensitive snippets are masked (digits)", "555" not in fi.format_results(idx.find("pasta delivery")) and "0100" not in fi.format_results(idx.find("pasta delivery")))
loc = idx.find("pasta delivery", egress="local")
check("local-only egress shows the raw fragment of a non-sensitive file", "555-0100" in json.dumps(loc) or "555" in json.dumps(loc))
check("local egress still withholds sensitive files", "482915637" not in json.dumps(idx.find("passport", egress="local")))
check("files outside chosen folders, hidden files and symlink escapes are never returned", not any(("outside" in x["path"] or ".hidden" in x["path"] or x["path"].endswith("link.txt")) for x in idx.find("tomato", limit=10)))
(folder / "notes.txt").unlink(); st = idx.index()
check("deleted files leave the index", st["removed"] == 1 and not any(x["path"].endswith("notes.txt") for x in idx.find("grocery pasta")))
idx2 = fi.FileIndex(db_path=TMP / "idx2.db", roots_path=TMP / "roots2.json", ocr=fake_ocr, embedder=fi.HashEmbedder()); idx2.add_root(folder); idx2.index()
r = idx2.find("tomato soup basil")
check("embedding rerank (local hash embedder) still ranks the recipe first", r and r[0]["path"].endswith("recipes.md"))
idx.remove_root(folder)
check("removing a folder forgets everything in it", idx.find("tomato") == [] and idx.find("passport") == [])
# the tool wrapper
sup, clock, g, box, act = fresh()
idx3 = fi.FileIndex(db_path=TMP / "idx3.db", roots_path=TMP / "roots3.json", ocr=fake_ocr); idx3.add_root(folder); idx3.index()
m3 = FastMCP("f"); fi.register(m3, index=idx3, gate=g)
out = m3._tool_manager._tools["find_file"].fn(query="passport")
check("find_file tool: read, no confirmation, location only", "IMG_4412.png" in out and "482915637" not in out and not g.pending())
out = m3._tool_manager._tools["index_folder"].fn(folder=str(outside))
check("index_folder is a write: asks, and the folder is not indexed before a yes", "CONFIRMATION NEEDED" in out and str(outside) not in idx3.roots())

shutil.rmtree(TMP, ignore_errors=True)
print(f"personal selftest: {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
