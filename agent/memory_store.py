#!/usr/bin/env python3
"""Cross-chat user memory for the voice agent (TANDEM_MEMORY=1, default OFF). Stdlib only (runs under /usr/bin/python3 3.9 too).
Storage: <support>/memory.sqlite (shared file with memory_graph.py's chat-compaction nodes; tables here are prefixed m_).
  m_entity  one row per canonical entity (person | project | document | preference | other); the user themself is entity 'user'
  m_fact    one atomic fact: text, optional single-valued slot (attr), confidence, status (active|superseded), hits, last_seen, superseded_by
  m_prov    provenance, one row per time a fact was (re)observed: chat id, turn index, timestamp, source (rule|llm|note|roll)
  m_tomb    forget tombstones: facts whose source turn is older than the tombstone are dropped on re-extraction
  m_state   watermarks and counters
Rules: secrets are never stored (redact() drops the fact and masks text sent to the LLM); newer facts for the same slot supersede older ones
(history kept, hidden from recall unless the query asks about the past); confidence decays with a per-kind half-life; 'forget' hard-deletes.
Only the LLM extraction step leaves the machine (DeepSeek, same endpoint as memory_graph.py): redacted user turns, assistant turns cut to 200 chars.
CLI: agent/memory_cli.py. MCP tools: memory_graph.register(mcp, confirm) -> memory_recall / memory_expand / memory_note / memory_export / memory_forget."""
import os, re, sys, json, math, time, sqlite3, urllib.request
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "core"))
import boop_config

def support():
    return boop_config.support_dir()
def tok(s): return max(1, round(len(s) / 4))
def now_iso(t=None): return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t if t is not None else time.time()))
def parse_iso(s):
    try: return time.mktime(time.strptime(s[:19], "%Y-%m-%dT%H:%M:%S")) - time.timezone
    except Exception: return time.time()

# ------------------------------------------------------------------ db
def db():
    d = support(); d.mkdir(parents=True, exist_ok=True)
    c = sqlite3.connect(d / "memory.sqlite", timeout=10); c.row_factory = sqlite3.Row
    c.executescript("""
    CREATE TABLE IF NOT EXISTS m_entity(id INTEGER PRIMARY KEY, key TEXT UNIQUE, name TEXT, kind TEXT, created TEXT, updated TEXT);
    CREATE TABLE IF NOT EXISTS m_fact(id INTEGER PRIMARY KEY, entity INTEGER, attr TEXT, value TEXT, text TEXT, conf REAL, status TEXT DEFAULT 'active',
        hits INTEGER DEFAULT 1, pinned INTEGER DEFAULT 0, created TEXT, last_seen TEXT, superseded_by INTEGER, superseded_at TEXT, src TEXT);
    CREATE INDEX IF NOT EXISTS m_fact_ent ON m_fact(entity, status);
    CREATE TABLE IF NOT EXISTS m_prov(fact INTEGER, chat TEXT, turn INTEGER, ts TEXT, src TEXT);
    CREATE TABLE IF NOT EXISTS m_tomb(key TEXT PRIMARY KEY, ts TEXT);
    CREATE TABLE IF NOT EXISTS m_state(k TEXT PRIMARY KEY, v TEXT);
    CREATE VIRTUAL TABLE IF NOT EXISTS m_fts USING fts5(name, text, tokenize='porter unicode61');""")
    return c
def state_get(c, k, default=None):
    r = c.execute("SELECT v FROM m_state WHERE k=?", (k,)).fetchone(); return r["v"] if r else default
def state_set(c, k, v): c.execute("INSERT OR REPLACE INTO m_state VALUES(?,?)", (k, str(v)))

# ------------------------------------------------------------------ secrets: never stored, never sent out
_SECRET_RES = [
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)", re.S),
    re.compile(r"\b(?:sk|pk|rk)[-_][A-Za-z0-9_\-]{16,}"), re.compile(r"\b(?:ghp|gho|ghs|ghu|github_pat)_[A-Za-z0-9_]{16,}"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"), re.compile(r"\bxox[abprs]-[A-Za-z0-9\-]{10,}"), re.compile(r"\bAIza[0-9A-Za-z_\-]{30,}"),
    re.compile(r"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]*"), re.compile(r"(?i)\bbearer\s+[A-Za-z0-9._\-]{16,}"),
    re.compile(r"\b\d{3}-\d{2}-\d{4}\b"),
    re.compile(r"(?i)\b(?:pass(?:word|wd|code|phrase)?|pwd|secret|api[ _\-]?key|access[ _\-]?key|auth[ _\-]?token|token|pin|cvv|cvc|ssn|social security(?: number)?|"
               r"routing number|account number|card number|recovery code|2fa code|otp)\b[\"']?\s*(?:is|are|was|=|:|->)\s*[\"']?[^\s\"',;]+"),
]
_LONG = re.compile(r"\b[A-Za-z0-9_\-]{32,}\b")
_CARD = re.compile(r"\b(?:\d[ \-]?){13,19}\b")
def _luhn(d):
    s, alt = 0, False
    for ch in reversed(d):
        n = int(ch)
        if alt: n = n * 2 - 9 if n * 2 > 9 else n * 2
        s += n; alt = not alt
    return s % 10 == 0
def redact(text):
    t = text
    for r in _SECRET_RES: t = r.sub("[REDACTED]", t)
    t = _CARD.sub(lambda m: "[REDACTED]" if 13 <= len(re.sub(r"\D", "", m.group())) <= 19 and _luhn(re.sub(r"\D", "", m.group())) else m.group(), t)
    t = _LONG.sub(lambda m: "[REDACTED]" if re.search(r"\d", m.group()) and re.search(r"[A-Za-z]", m.group()) else m.group(), t)
    return t
def has_secret(text): return redact(text) != text

# ------------------------------------------------------------------ normalisation
SELF = {"user", "me", "i", "myself", "the user", "self", "you"}
def ekey(name):
    n = re.sub(r"\s+", " ", (name or "").strip().lower()); n = re.sub(r"^(the|my|a|an)\s+", "", n).strip(" .,:;\"'")
    return "user" if n in SELF else n
def vnorm(v): return re.sub(r"[^a-z0-9 ]", "", re.sub(r"\s+", " ", (v or "").lower())).strip()
def anorm(a): return re.sub(r"[^a-z0-9 ]", "", re.sub(r"\s+", " ", (a or "").lower().replace("_", " "))).strip()
def _toks(s): return set(w for w in re.findall(r"[a-z0-9]+", s.lower()) if len(w) > 2)
HALF_LIFE_DAYS = {"person": 365, "preference": 365, "project": 120, "document": 90, "other": 60}
KINDS = ("person", "project", "document", "preference", "other")
def eff_conf(f, kind, now=None):
    now = now or time.time(); age = max(0.0, (now - parse_iso(f["last_seen"])) / 86400.0)
    hl = HALF_LIFE_DAYS.get(kind, 60) * (3 if f["pinned"] else 1)
    return f["conf"] * (0.5 ** (age / hl))
MIN_EFF = 0.15      # below this a fact is not shown (still stored until pruned)

# ------------------------------------------------------------------ write path
def get_entity(c, name, kind="other", ts=None):
    key = ekey(name); ts = ts or now_iso()
    r = c.execute("SELECT * FROM m_entity WHERE key=?", (key,)).fetchone()
    if r:
        if kind in KINDS and kind != "other" and r["kind"] == "other": c.execute("UPDATE m_entity SET kind=? WHERE id=?", (kind, r["id"]))
        return r["id"]
    disp = "user" if key == "user" else re.sub(r"\s+", " ", name.strip())[:60]
    cur = c.execute("INSERT INTO m_entity(key,name,kind,created,updated) VALUES(?,?,?,?,?)", (key, disp, kind if kind in KINDS else "other", ts, ts))
    return cur.lastrowid
def _fts_put(c, fid, ename, text):
    c.execute("DELETE FROM m_fts WHERE rowid=?", (fid,)); c.execute("INSERT INTO m_fts(rowid,name,text) VALUES(?,?,?)", (fid, ename, text))
def _slot_from_text(ename, text):
    """'launch date is the 12th' -> ('launch date','the 12th'); only the unambiguous '<noun phrase> is <value>' shape, so supersession stays conservative."""
    t = re.sub(r"^" + re.escape(ename) + r"('s)?\s+", "", text.strip(), flags=re.I)
    m = re.match(r"^(?:the |their |his |her |my |our )?([a-z][a-z' ]{1,28}?)(?: is now| is| are now| =|:) (.{1,100})$", t, re.I)
    if not m: return None
    a = anorm(m.group(1))
    if not a or len(a.split()) > 4 or a.split()[0] in {"he", "she", "it", "they", "this", "that", "there", "who", "what", "which", "i", "we", "you"}: return None
    return a, m.group(2).strip(" .")

def upsert_fact(c, entity, text, kind="other", attr=None, value=None, exclusive=None, conf=0.7, chat="", turn=-1, ts=None, src="llm", pinned=0, source_ts=None):
    """-> (action, fact_id). action: added | merged | superseded | secret | tombstoned | empty."""
    ts = ts or now_iso(); text = re.sub(r"\s+", " ", (text or "").strip())
    if attr and value and not text: text = value if (vnorm(attr) in vnorm(value) or vnorm(value).startswith(("prefer", "like", "love", "hate", "always", "never", "dislike"))) else f"{attr}: {value}"
    if attr and value and text and vnorm(text).startswith(vnorm(attr)) is False and vnorm(value) == vnorm(text): text = value
    if not text: return "empty", None
    if has_secret(text) or has_secret(entity) or has_secret(value or "") or has_secret(attr or ""): return "secret", None
    key = ekey(entity)
    for tk in (key, "*"):                                     # forget tombstones: drop facts that come from before the user said forget
        r = c.execute("SELECT ts FROM m_tomb WHERE key=?", (tk,)).fetchone()
        if r and parse_iso(source_ts or ts) <= parse_iso(r["ts"]): return "tombstoned", None
    eid = get_entity(c, entity, kind, ts); ename = c.execute("SELECT name FROM m_entity WHERE id=?", (eid,)).fetchone()["name"]
    if not attr:
        s = _slot_from_text(ename, text)
        if s: attr, value, exclusive = s[0], s[1], True if exclusive is None else exclusive
    attr = anorm(attr) if attr else None; conf = max(0.2, min(0.99, conf))
    active = c.execute("SELECT * FROM m_fact WHERE entity=? AND status='active'", (eid,)).fetchall()
    def touch(f, newtext=None):
        c.execute("UPDATE m_fact SET hits=hits+1, conf=?, last_seen=?, pinned=MAX(pinned,?), text=? WHERE id=?",
                  (min(0.99, f["conf"] + 0.08 * (1 - f["conf"]) + 0.02), ts, pinned, newtext or f["text"], f["id"]))
        c.execute("INSERT INTO m_prov VALUES(?,?,?,?,?)", (f["id"], chat, turn, ts, src))
        if newtext: _fts_put(c, f["id"], ename, newtext)
        return "merged", f["id"]
    same_slot = [f for f in active if attr and f["attr"] == attr]
    for f in same_slot:
        if vnorm(f["value"]) == vnorm(value or text): return touch(f)
    for f in [x for x in active if attr and x["attr"] is None and vnorm(x["text"]) in (vnorm(value or ""), vnorm(f"{attr}: {value}"))]: return touch(f)   # same fact first stored without a slot
    if not attr:
        for f in active:
            a, b = _toks(f["text"]), _toks(text)
            if vnorm(f["text"]) == vnorm(text) or (a and b and (len(a & b) / len(a | b) >= 0.6 or (min(len(a), len(b)) >= 2 and (a <= b or b <= a)))): return touch(f, text if len(text) > len(f["text"]) else None)
    cur = c.execute("INSERT INTO m_fact(entity,attr,value,text,conf,status,hits,pinned,created,last_seen,src) VALUES(?,?,?,?,?,'active',1,?,?,?,?)",
                    (eid, attr, value, text, conf, pinned, ts, ts, src)); fid = cur.lastrowid
    c.execute("INSERT INTO m_prov VALUES(?,?,?,?,?)", (fid, chat, turn, ts, src)); _fts_put(c, fid, ename, text)
    c.execute("UPDATE m_entity SET updated=? WHERE id=?", (ts, eid))
    action = "added"
    if same_slot and exclusive is not False:                  # contradiction: newer value for a single-valued slot wins, old kept as history
        for f in same_slot:
            c.execute("UPDATE m_fact SET status='superseded', superseded_by=?, superseded_at=? WHERE id=?", (fid, ts, f["id"])); c.execute("DELETE FROM m_fts WHERE rowid=?", (f["id"],))
        action = "superseded"
    return action, fid

# ------------------------------------------------------------------ read path
STOP = set('what when where who whom which does did the and for that this with from have has are was were you your tell about know remember how many much'.split())
PAST = re.compile(r"\b(used to|before|previous|previously|earlier|changed|history|formerly|old|was|were|ago)\b", re.I)
def _age(ts):
    d = (time.time() - parse_iso(ts)) / 86400
    return "today" if d < 1 else f"{int(d)}d ago" if d < 60 else f"{int(d / 30)}mo ago"
def recall(query, k=6, chat=None, include_legacy=True):
    c = db(); words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 1 and w not in STOP]
    if not words: return "Give me something to look up."
    q = " OR ".join(f'"{w}"' for w in words); lines = []; seen = set(); now = time.time()
    rows = c.execute("SELECT f.*, e.name ename, e.kind ekind FROM m_fts JOIN m_fact f ON f.id=m_fts.rowid JOIN m_entity e ON e.id=f.entity "
                     "WHERE m_fts MATCH ? AND f.status='active' ORDER BY bm25(m_fts) LIMIT ?", (q, k * 3)).fetchall()
    for e in c.execute("SELECT * FROM m_entity").fetchall():   # entity named in the query -> its best facts, even if the words differ
        if e["key"] != "user" and e["key"] in query.lower():
            rows += c.execute("SELECT f.*, e.name ename, e.kind ekind FROM m_fact f JOIN m_entity e ON e.id=f.entity WHERE f.entity=? AND f.status='active' ORDER BY f.last_seen DESC LIMIT 4", (e["id"],)).fetchall()
    for f in rows:
        if f["id"] in seen: continue
        ec = eff_conf(f, f["ekind"], now)
        if ec < MIN_EFF: continue
        seen.add(f["id"]); lines.append((ec, f"- [m{f['id']}] {f['ename']}: {f['text']} (conf {ec:.2f}, seen {_age(f['last_seen'])})"))
    lines = [l for _, l in sorted(lines, key=lambda x: -x[0])[:k]]
    if PAST.search(query):                                     # asked about the past: show superseded history too
        for f in c.execute("SELECT f.*, e.name ename FROM m_fact f JOIN m_entity e ON e.id=f.entity WHERE f.status='superseded' ORDER BY f.superseded_at DESC LIMIT 40").fetchall():
            if _toks(query) & (_toks(f["text"]) | _toks(f["ename"])): lines.append(f"- [m{f['id']}] (outdated, replaced {_age(f['superseded_at'])}) {f['ename']}: {f['text']}")
    out = lines[:k + 3]
    if include_legacy:
        try:
            import memory_graph
            leg = memory_graph.recall(query, k=max(2, k - len(out)), chat=chat)
            if not leg.startswith(("Nothing in memory", "Give me")): out += leg.splitlines()
        except Exception: pass
    return "\n".join(out) if out else f"Nothing in memory about '{query}'."

def expand(fid):
    """Full fact record with provenance and the original words (the user turn it came from, with its neighbours) when the chat file is still there."""
    c = db(); s = str(fid).strip()
    if not s.lower().startswith("m"):
        try:
            import memory_graph; return memory_graph.expand(int(s))
        except Exception: return "No such memory id."
    f = c.execute("SELECT f.*, e.name ename, e.kind ekind FROM m_fact f JOIN m_entity e ON e.id=f.entity WHERE f.id=?", (int(s[1:]),)).fetchone()
    if not f: return "No such memory id."
    out = [f"{f['ename']} ({f['ekind']}): {f['text']}  [status {f['status']}, confidence {f['conf']:.2f}, seen {f['hits']}x, first {f['created'][:10]}, last {f['last_seen'][:10]}]"]
    if f["superseded_by"]: out.append(f"replaced by m{f['superseded_by']}")
    hist = c.execute("SELECT id,text,created FROM m_fact WHERE entity=? AND attr IS NOT NULL AND attr=? AND id!=? ORDER BY created", (f["entity"], f["attr"], f["id"])).fetchall() if f["attr"] else []
    for h in hist: out.append(f"same slot, m{h['id']} ({h['created'][:10]}): {h['text']}")
    for p in c.execute("SELECT * FROM m_prov WHERE fact=? ORDER BY ts LIMIT 3", (f["id"],)).fetchall():
        out.append(f"source: {p['src']}, chat {p['chat'][:8]}, turn {p['turn']}, {p['ts'][:16]}")
        cf = support() / "chats" / f"{p['chat']}.json"
        if p["turn"] is not None and p["turn"] >= 0 and cf.exists():
            try:
                ms = json.load(open(cf))["messages"]
                for i in range(max(0, p["turn"] - 1), min(len(ms), p["turn"] + 2)): out.append(f"  [{i}] {ms[i]['role']}: {redact(ms[i]['text'])[:300]}")
            except Exception: pass
    return "\n".join(out)[:2500]

# ------------------------------------------------------------------ the stable prompt block
BLOCK_HEAD = "Remembered about the user from earlier chats (may be stale; do not recite it unprompted; memory_recall for more, memory_note to save something new):"
def block_text(cap_tokens=300):
    """Deterministic, byte-stable for identical DB content. Facts are chosen by priority under the token cap, then rendered in a fixed order
    (user first, then kind, then name; facts alphabetically) so adding a low-priority fact never reorders the rest."""
    c = db(); now = time.time(); cand = []
    for f in c.execute("SELECT f.*, e.name ename, e.kind ekind, e.key ekey FROM m_fact f JOIN m_entity e ON e.id=f.entity WHERE f.status='active'").fetchall():
        ec = eff_conf(f, f["ekind"], now)
        if ec < 0.45: continue
        score = ec * (1 + 0.3 * math.log(f["hits"])) + (0.5 if f["ekey"] == "user" else 0) + (0.3 if f["pinned"] else 0) + {"preference": .2, "person": .15}.get(f["ekind"], 0)
        cand.append((score, f))
    cand.sort(key=lambda x: (-x[0], x[1]["id"]))
    budget = cap_tokens * 4 - len(BLOCK_HEAD) - 4; chosen = []; used = 0
    for score, f in cand:
        cost = len(f["text"]) + len(f["ename"]) + 4
        if used + cost > budget: continue
        chosen.append(f); used += cost
    def render(fs):
        by = {}
        for f in fs: by.setdefault((0 if f["ekey"] == "user" else 1, KINDS.index(f["ekind"]) if f["ekind"] in KINDS else 9, f["ekey"]), (f["ename"], f["ekind"], []))[2].append(f["text"])
        lines = [BLOCK_HEAD]
        for k in sorted(by):
            n, kind, ts = by[k]; lines.append(("- " + ("user" if k[0] == 0 else f"{n} ({kind})")) + ": " + "; ".join(sorted(ts)))
        return "\n".join(lines)
    while chosen and tok(render(chosen)) > cap_tokens: chosen.pop()          # chosen is in priority order: drop the weakest until it fits
    return render(chosen) if chosen else ""
def write_block():
    """Refresh <support>/known_block.txt only when the content changed (the app reads it once per launch; see MemoryHook.swift)."""
    t = block_text(); p = support() / "known_block.txt"
    old = p.read_text() if p.exists() else None
    if old != t:
        if t: p.write_text(t)
        elif p.exists(): p.unlink()
    return t

# ------------------------------------------------------------------ user-facing: export / forget
def export(fmt="markdown", include_history=True):
    c = db(); ents = c.execute("SELECT * FROM m_entity ORDER BY (key='user') DESC, kind, key").fetchall(); data = []
    for e in ents:
        fs = c.execute("SELECT * FROM m_fact WHERE entity=? ORDER BY status, created", (e["id"],)).fetchall()
        facts = []
        for f in fs:
            if f["status"] != "active" and not include_history: continue
            pv = c.execute("SELECT chat,turn,ts,src FROM m_prov WHERE fact=? ORDER BY ts", (f["id"],)).fetchall()
            facts.append({"id": f"m{f['id']}", "fact": f["text"], "status": f["status"], "confidence": round(eff_conf(f, e["kind"]), 2), "seen": f["hits"], "first": f["created"], "last": f["last_seen"],
                          "replaced_by": f"m{f['superseded_by']}" if f["superseded_by"] else None, "sources": [dict(p) for p in pv]})
        if facts: data.append({"entity": e["name"], "kind": e["kind"], "facts": facts})
    legacy = [dict(r) for r in c.execute("SELECT kind,name,text,chat,ts FROM nodes WHERE kind IN ('fact','summary')").fetchall()] if _has(c, "nodes") else []
    if fmt == "json": return json.dumps({"exported": now_iso(), "entities": data, "chat_compaction_notes": legacy}, indent=1, ensure_ascii=False)
    out = [f"# What I know about you\n\nExported {now_iso()[:16].replace('T', ' ')} UTC. Everything below is stored only on this Mac. Ask me to forget anything.\n"]
    for d in data:
        out.append(f"## {d['entity']} ({d['kind']})")
        for f in d["facts"]:
            if f["status"] == "active": out.append(f"- {f['fact']}  _(confidence {f['confidence']}, seen {f['seen']}x, last {f['last'][:10]}, {f['id']})_")
        old = [f for f in d["facts"] if f["status"] != "active"]
        if old: out.append("  Earlier values (replaced): " + "; ".join(f"{f['fact']} (until {f['last'][:10]})" for f in old))
        out.append("")
    if legacy: out.append("## Notes from long-chat compaction\n" + "\n".join(f"- {x['name']}: {x['text']}" for x in legacy if x["kind"] == "fact")[:3000])
    if not data and not legacy: out.append("Nothing stored yet.")
    return "\n".join(out)
def _has(c, t): return c.execute("SELECT 1 FROM sqlite_master WHERE name=?", (t,)).fetchone() is not None

def _legacy_delete(c, where, args):
    if not _has(c, "nodes"): return 0
    rows = c.execute(f"SELECT id,name,text FROM nodes WHERE {where}", args).fetchall()
    for r in rows:
        c.execute("INSERT INTO fts(fts,rowid,name,text) VALUES('delete',?,?,?)", (r["id"], r["name"], r["text"]))
        c.execute("DELETE FROM nodes WHERE id=?", (r["id"],)); c.execute("DELETE FROM edges WHERE src=? OR dst=?", (r["id"], r["id"]))
    return len(rows)
def _purge_fact(c, fid):
    c.execute("DELETE FROM m_fts WHERE rowid=?", (fid,)); c.execute("DELETE FROM m_prov WHERE fact=?", (fid,)); c.execute("DELETE FROM m_fact WHERE id=?", (fid,))

def forget(what, c=None):
    """what = 'm12' (one fact), an entity name (all its facts and history), or '*' / 'all' (everything, including chat-compaction notes). Hard delete + tombstone."""
    c = c or db(); w = (what or "").strip(); ts = now_iso(); n = 0
    if w.lower() in ("*", "all", "everything"):
        for t in ("m_fact", "m_prov", "m_entity"): c.execute(f"DELETE FROM {t}")
        c.execute("DELETE FROM m_fts"); n += _legacy_delete(c, "1=1", ())
        c.execute("DELETE FROM m_state WHERE k LIKE 'learned:%' OR k LIKE 'llm:%'"); c.execute("INSERT OR REPLACE INTO m_tomb VALUES('*',?)", (ts,))
        msg = "Everything I remembered about you is deleted."
    elif re.fullmatch(r"m\d+", w, re.I):
        r = c.execute("SELECT f.entity, e.key FROM m_fact f JOIN m_entity e ON e.id=f.entity WHERE f.id=?", (int(w[1:]),)).fetchone()
        if not r: c.commit(); return "No such memory id."
        _purge_fact(c, int(w[1:])); n = 1; msg = "Deleted that fact."
    else:
        key = ekey(w)
        for e in c.execute("SELECT id, key FROM m_entity").fetchall():       # exact key, or the word is one token of a fuller name ('Lena' -> 'Lena Ortiz')
            if e["key"] == key or (key != "user" and e["key"] != "user" and key in e["key"].split()):
                for f in c.execute("SELECT id FROM m_fact WHERE entity=?", (e["id"],)).fetchall(): _purge_fact(c, f["id"]); n += 1
                c.execute("DELETE FROM m_entity WHERE id=?", (e["id"],))
        n += _legacy_delete(c, "kind IN ('fact','entity') AND lower(name) IN (?, ?)", (key, key))
        # facts of other entities that merely mention it (e.g. "manager: Priya" on the user) go too
        if key != "user" and len(key) > 2:
            for f in c.execute("SELECT id FROM m_fact WHERE lower(text) LIKE ? OR lower(value) LIKE ?", (f"%{key}%", f"%{key}%")).fetchall(): _purge_fact(c, f["id"]); n += 1
        c.execute("INSERT OR REPLACE INTO m_tomb VALUES(?,?)", (key, ts))
        msg = f"Forgot {w} ({n} item{'s' if n != 1 else ''})." if n else f"I had nothing stored about {w}."
    c.commit(); write_block(); return msg

# ------------------------------------------------------------------ explicit note (agent tool)
def note(entity, fact, chat="agent", kind="other"):
    if has_secret(fact) or has_secret(entity): return "Not saved: that looks like a secret (password, key or card number). I never store those."
    c = db(); a, fid = upsert_fact(c, entity, fact, kind=kind, conf=0.9, chat=chat, src="note", pinned=1); c.commit(); write_block()
    return {"added": "Saved.", "merged": "Already known; reinforced.", "superseded": "Updated; the older value is kept as history.",
            "tombstoned": "Not saved (you asked me to forget this earlier).", "empty": "Nothing to save."}.get(a, a) + (f" [m{fid}]" if fid else "")

# ------------------------------------------------------------------ extraction: rules pass (free, every turn)
NAME = r"([A-Z][\w'\-]+(?: [A-Z][\w'\-]+){0,2})"
PLACE = r"([A-Z][\w'\-]+(?: [A-Z][\w'\-]+){0,2}(?:, ?[A-Z][\w]+)?)"
REL_EXCL = {"manager", "boss", "partner", "wife", "husband", "girlfriend", "boyfriend", "cofounder", "co-founder"}
RELS = REL_EXCL | {"sister", "brother", "friend", "dog", "cat", "colleague", "teammate", "mentor", "roommate", "mom", "dad", "son", "daughter"}
RULES = [
    (re.compile(r"\b[Mm]y name is " + NAME), lambda m: ("user", "person", "name", m.group(1), True)),
    (re.compile(r"\bcall me " + NAME), lambda m: ("user", "person", "name", m.group(1), True)),
    (re.compile(r"\bI(?: now)? live in " + PLACE), lambda m: ("user", "person", "lives in", m.group(1), True)),
    (re.compile(r"\bI(?:'m| am) based in " + PLACE), lambda m: ("user", "person", "lives in", m.group(1), True)),
    (re.compile(r"\bI(?:'ve| have)? moved to " + PLACE), lambda m: ("user", "person", "lives in", m.group(1), True)),
    (re.compile(r"\bI(?: now)? work (?:at|for) " + NAME), lambda m: ("user", "person", "works at", m.group(1), True)),
]
REL_RE = re.compile(r"\b[Mm]y (?:new |old )?(" + "|".join(sorted(RELS, key=len, reverse=True)) + r")(?: is| is called| is named| named|,)? (?:now |new )*" + NAME)
PREF_RE = re.compile(r"\bI (prefer|like|love|hate|dislike|always use|never use|always|never) ([^.!?\n]{3,70})", re.I)
REMEMBER_RE = re.compile(r"\b(?:please )?remember (?:that )?(.{5,200}?)(?:[.!?]|$)", re.I)
FORGET_RE = re.compile(r"\bforget (?:about |that |everything about |all about |what I (?:said|told you) about )?(?:my |the )?(.{2,50}?)(?:[.!?,]|$)", re.I)
FORGET_ALL = re.compile(r"\b(forget everything|forget all|delete (?:all|everything)|wipe (?:your |my )?memory|clear (?:your |my )?memory|forget what you know)", re.I)
QUESTION = re.compile(r"^\s*(do|did|can|could|what|who|where|when|why|how|is|are|will|would|should)\b", re.I)

def rules_extract(utterance):
    """-> list of dicts(entity, kind, attr, value, text, exclusive, pinned, conf), plus forget requests. User turns only."""
    out = []; forgets = []; t = utterance.strip()
    if FORGET_ALL.search(t): return out, ["*"]
    m = FORGET_RE.search(t)
    if m and not QUESTION.match(t):
        tgt = re.sub(r"^(that|it|this)$", "", m.group(1).strip(), flags=re.I)
        if tgt and not re.match(r"(what|everything|all)\b", tgt, re.I): forgets.append(tgt)
        return out, forgets
    if QUESTION.match(t) and t.endswith("?"): return out, forgets
    for rx, fn in RULES:
        for m in rx.finditer(t):
            e, kd, a, v, ex = fn(m); out.append(dict(entity=e, kind=kd, attr=a, value=v.strip(" ,."), text=f"{a}: {v.strip(' ,.')}", exclusive=ex, conf=0.85, pinned=0))
    for m in REL_RE.finditer(t):
        rel, nm = m.group(1).lower(), m.group(2)
        out.append(dict(entity="user", kind="person", attr=rel, value=nm, text=f"{rel}: {nm}", exclusive=rel in REL_EXCL, conf=0.85, pinned=0))
        out.append(dict(entity=nm, kind="person", attr=None, value=None, text=f"is the user's {rel}", exclusive=None, conf=0.85, pinned=0))
    for m in PREF_RE.finditer(t):
        out.append(dict(entity="user", kind="preference", attr=None, value=None, text=f"{m.group(1).lower()} {m.group(2).strip(' ,')}", exclusive=None, conf=0.7, pinned=0))
    m = REMEMBER_RE.search(t)
    if m and not QUESTION.match(t): out.append(dict(entity="user", kind="other", attr=None, value=None, text=m.group(1).strip(" ,"), exclusive=None, conf=0.9, pinned=1))
    return out, forgets

# ------------------------------------------------------------------ extraction: LLM pass (cheap DeepSeek, every N user turns)
def _key():
    k = boop_config.deepseek_key()
    if boop_config.local_mode(): raise RuntimeError("local mode: no cloud model is called")
    if not k: raise RuntimeError("no DeepSeek key: set DEEPSEEK_API_KEY or ~/.config/boop/config.env")
    return k, boop_config.setting("DEEPSEEK_MODEL", "deepseek-flash")
EXTRACT_PROMPT = """You maintain a private long-term memory about ONE user of a voice assistant. From the new conversation turns, extract durable facts the USER stated or confirmed about:
people (names, roles, relations), projects (goals, status, deadlines, decisions), documents/files (names, paths, what they contain), preferences (habits, likes, how they want things done), and the user themself.
Return ONLY JSON: {"facts":[{"entity":"canonical short name, 'user' for the user","type":"person|project|document|preference|other","attr":"short slot name for a single-valued property, e.g. 'launch date', 'lives in', 'manager', 'editor'; empty if the fact is not a slot",
 "value":"the value (exact numbers, dates, names, paths)","text":"one self-contained sentence (only when attr is empty)","exclusive":true if a new value REPLACES an old one (location, deadline, owner, status) false if values accumulate (likes, tools used),
 "turn":<index of the turn it came from>,"confidence":0.5-0.95}],
"forget":["entity names the user asked to forget"]}
Rules: reuse the exact entity and attr wording from EXISTING when it is the same thing (so updates replace old values). A changed value ("moved to X", "pushed to the 19th") is a new value for the same attr. Skip chit-chat, questions, assistant-only claims, anything trivially re-derivable, and anything secret (passwords, keys, card numbers). Never invent dates. At most 10 facts."""
def _deepseek(system, user, max_tokens=900, timeout=40):
    key, model = _key()
    body = {"model": model, "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}], "response_format": {"type": "json_object"},
            "max_tokens": max_tokens, "temperature": 0, "thinking": {"type": "disabled"}}
    req = urllib.request.Request(os.environ.get("DEEPSEEK_CHAT_URL", "https://api.deepseek.com/chat/completions"), json.dumps(body).encode(), {"Content-Type": "application/json", "Authorization": "Bearer " + key})
    r = json.load(urllib.request.urlopen(req, timeout=timeout)); u = r["usage"]
    usd = (u.get("prompt_cache_miss_tokens", u["prompt_tokens"]) * 0.30 + u.get("prompt_cache_hit_tokens", 0) * 0.03 + u["completion_tokens"] * 1.20) / 1e6
    return json.loads(r["choices"][0]["message"]["content"]), u, usd
LLM_FN = None   # tests/eval can inject: fn(system, user) -> (json, usage, usd)

def _existing_digest(c, limit=24):
    rows = c.execute("SELECT e.name ename, f.text FROM m_fact f JOIN m_entity e ON e.id=f.entity WHERE f.status='active' ORDER BY f.last_seen DESC LIMIT ?", (limit,)).fetchall()
    return "\n".join(f"{r['ename']} | {r['text']}" for r in rows) or "(none)"

def llm_extract(c, msgs, start, chat, now_ts=None):
    """msgs[start:] -> upserts. Sends redacted text only. Returns dict(facts, usd, tokens)."""
    lines = []
    for i in range(start, len(msgs)):
        m = msgs[i]; t = redact(m["text"]); t = t[:700] if m["role"] == "user" else t[:200]
        lines.append(f"[{i}] {m.get('date', '')[:16]} {m['role']}: {t}")
    user = "EXISTING (entity | fact):\n" + redact(_existing_digest(c)) + "\n\nNEW TURNS:\n" + "\n".join(lines)
    out, u, usd = (LLM_FN or _deepseek)(EXTRACT_PROMPT, user)
    n = {"added": 0, "merged": 0, "superseded": 0, "secret": 0, "tombstoned": 0}
    for f in (out.get("facts") or [])[:12]:
        try:
            tn = int(f.get("turn", start)); tn = tn if start <= tn < len(msgs) else start
            mts = msgs[tn].get("date") or now_iso()
            a, _ = upsert_fact(c, str(f["entity"]), str(f.get("text") or ""), kind=str(f.get("type") or "other"), attr=(f.get("attr") or None), value=(str(f["value"]) if f.get("value") not in (None, "") else None),
                               exclusive=f.get("exclusive"), conf=float(f.get("confidence") or 0.7), chat=chat, turn=tn, ts=mts if mts[:4].isdigit() else now_iso(), src="llm", source_ts=mts)
            n[a] = n.get(a, 0) + 1
        except Exception: continue
    for name in out.get("forget") or []:
        if isinstance(name, str) and name.strip(): forget(name, c)
    return {"facts": n, "usd": usd, "tokens": u}

# ------------------------------------------------------------------ learn: called after a turn (Swift: MemoryHook.learn -> memory_cli.py learn CHAT_ID)
def _load_chat(ref):
    p = Path(ref) if os.path.exists(ref) else support() / "chats" / f"{ref}.json"
    d = json.load(open(p)); return d.get("id", p.stem), d["messages"]
def learn(chat_ref, every=4, force=False, use_llm=None):
    chat, msgs = _load_chat(chat_ref); c = db(); res = {"chat": chat, "turns": len(msgs), "rules": {}, "llm": None, "forget": []}
    wm = int(state_get(c, f"learned:{chat}", 0))
    if wm > len(msgs): wm = 0
    for i in range(wm, len(msgs)):                                    # rules: every user turn, free
        m = msgs[i]
        if m["role"] != "user": continue
        facts, forgets = rules_extract(m["text"])
        for f in forgets:
            if f == "*": res["forget"].append("*")                    # needs the agent's confirmed memory_forget; never auto-wipe from a phrase
            else: forget(f, c); res["forget"].append(f)
        ts = m.get("date") or now_iso()
        for f in facts:
            a, _ = upsert_fact(c, f["entity"], f["text"], kind=f["kind"], attr=f["attr"], value=f["value"], exclusive=f["exclusive"], conf=f["conf"], chat=chat, turn=i, ts=ts, src="rule", pinned=f["pinned"], source_ts=ts)
            res["rules"][a] = res["rules"].get(a, 0) + 1
    state_set(c, f"learned:{chat}", len(msgs))
    lw = int(state_get(c, f"llm:{chat}", 0)); pend = sum(1 for m in msgs[lw:] if m["role"] == "user")
    if use_llm is None: use_llm = os.environ.get("TANDEM_MEMORY_LLM", "on") != "off"
    if use_llm and pend and (pend >= every or force):
        try:
            r = llm_extract(c, msgs, lw, chat); res["llm"] = r; state_set(c, f"llm:{chat}", len(msgs))
            state_set(c, "spend_usd", float(state_get(c, "spend_usd", 0)) + r["usd"])
        except Exception as e: res["llm"] = {"error": str(e)[:100]}     # offline / no key: rules still ran; retry next turn (watermark not advanced)
    c.commit(); write_block()
    res["roll"] = maybe_roll(chat_ref, msgs, c); c.commit()
    return res

# ------------------------------------------------------------------ roll-up compaction for long chats (same flag)
ROLL_TOKENS = int(os.environ.get("TANDEM_ROLL_TOKENS", 40000)); KEEP_RAW = 6
def chat_tokens(msgs): return sum(tok(m["text"]) for m in msgs)
def maybe_roll(chat_ref, msgs, c):
    """Above ROLL_TOKENS the chat is compacted once (memory_graph.compact: summary + graph facts + raw turns kept for memory_expand) and a roll file is written:
    <support>/roll/<chat>.json {block, keep, at_turn}. The app starts a NEW agent session whose first message carries the block + last KEEP_RAW raw turns."""
    chat = _load_chat(chat_ref)[0]; n = chat_tokens(msgs)
    if n < ROLL_TOKENS or os.environ.get("TANDEM_MEMORY_LLM", "on") == "off": return None
    last = int(state_get(c, f"roll:{chat}", 0))
    if last and chat_tokens(msgs[last:]) < ROLL_TOKENS // 4: return None       # rolled recently
    try:
        import memory_graph; r = memory_graph.compact(chat_ref); blk = memory_graph.block(chat)
    except Exception as e: return {"error": str(e)[:100]}
    d = support() / "roll"; d.mkdir(exist_ok=True)
    (d / f"{chat}.json").write_text(json.dumps({"block": blk, "keep": KEEP_RAW, "at_turn": len(msgs), "tokens_before": n, "ts": now_iso()}))
    state_set(c, f"roll:{chat}", len(msgs)); state_set(c, "spend_usd", float(state_get(c, "spend_usd", 0)) + r.get("usd", 0))
    return {"rolled": True, "tokens_before": n, "block_tokens": tok(blk), "usd": r.get("usd")}

def ingest_compaction(chat, entities, ts):
    """Feed memory_graph.compact()'s entities/facts into the user-memory store (same redaction/dedupe/supersede rules)."""
    c = db()
    for e in entities:
        for f in e.get("facts", []):
            upsert_fact(c, e["name"], f, kind=str(e.get("type") or "other") if str(e.get("type")) in KINDS else "other", conf=0.6, chat=chat, ts=ts, src="roll")
    c.commit(); write_block()

def stats():
    c = db(); return {"entities": c.execute("SELECT count(*) n FROM m_entity").fetchone()["n"], "active": c.execute("SELECT count(*) n FROM m_fact WHERE status='active'").fetchone()["n"],
                      "superseded": c.execute("SELECT count(*) n FROM m_fact WHERE status='superseded'").fetchone()["n"], "spend_usd": round(float(state_get(c, "spend_usd", 0)), 5),
                      "block_tokens": tok(block_text())}
