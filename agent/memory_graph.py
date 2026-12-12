#!/usr/bin/env python3
"""Conversation memory graph (prototype). Old turns are compacted into (1) one frozen summary block per chat and (2) a small graph
of entities and facts in SQLite; the agent pulls what it needs through three tiny MCP tools instead of carrying old turns.
  memory_graph.py compact CHAT_ID_OR_FILE   summarise + extract entities/facts with DeepSeek (key from env, keychain or config.env at runtime)
  memory_graph.py recall "query"            what the agent would get back from memory_recall
  memory_graph.py block CHAT_ID             the frozen summary block that replaces the raw history after a roll
  memory_graph.py brief CHAT_ID_OR_FILE     rolling <=35-word summary of one chat (the router's candidate text); prints it, stores a 'brief' node
  memory_graph.py stats
Wire-in (not done, other agents own those files): pill_tools.register(mcp) pattern -> `import memory_graph; memory_graph.register(mcp)`.
Design notes live in the final report; storage: <support dir>/memory.sqlite (see core/boop_config.py)."""
import os, re, sys, json, sqlite3, time, urllib.request
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "core"))
import boop_config
SUPPORT = boop_config.support_dir()
DB = SUPPORT / "memory.sqlite"
def tok(s): return max(1, round(len(s) / 4))   # rough: 4 chars per token

def db():
    SUPPORT.mkdir(parents=True, exist_ok=True)
    c = sqlite3.connect(DB); c.row_factory = sqlite3.Row
    c.executescript("""
    CREATE TABLE IF NOT EXISTS nodes(id INTEGER PRIMARY KEY, kind TEXT, name TEXT, text TEXT, chat TEXT, ts TEXT, src TEXT);
    CREATE TABLE IF NOT EXISTS edges(src INTEGER, dst INTEGER, rel TEXT, UNIQUE(src,dst,rel));
    CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(name, text, content='nodes', content_rowid='id', tokenize='porter unicode61');
    CREATE UNIQUE INDEX IF NOT EXISTS ent_name ON nodes(name) WHERE kind='entity';""")
    return c

def add(c, kind, name, text, chat, ts="", src=""):
    cur = c.execute("INSERT INTO nodes(kind,name,text,chat,ts,src) VALUES(?,?,?,?,?,?)", (kind, name, text, chat, ts, src))
    c.execute("INSERT INTO fts(rowid,name,text) VALUES(?,?,?)", (cur.lastrowid, name, text)); return cur.lastrowid

def entity(c, name, chat):
    r = c.execute("SELECT id FROM nodes WHERE kind='entity' AND name=?", (name.lower(),)).fetchone()
    return r["id"] if r else add(c, "entity", name.lower(), name, chat)

# ---------------------------------------------------------------- compaction (the only LLM call; runs when a chat is rolled, not per turn)
def _key():
    k = boop_config.deepseek_key()
    if boop_config.local_mode(): raise RuntimeError("local mode: no cloud model is called")
    if not k: raise RuntimeError("no DeepSeek key: set DEEPSEEK_API_KEY or ~/.config/boop/config.env")
    return k, boop_config.setting("DEEPSEEK_MODEL", "deepseek-flash")

PROMPT = """You compact a voice-assistant conversation into memory. Return ONLY JSON:
{"summary": "<=90 words: what the user is doing, decisions made, open threads, user preferences. Present tense, no filler.",
 "entities": [{"name": "short canonical name", "type": "person|project|file|app|topic|place|number|preference",
               "facts": ["one atomic sentence each, self-contained, with exact values (numbers, paths, dates, names)"]}],
 "relations": [["entity name","verb phrase","entity name"]]}
Never invent dates or years: use only what the text states, with the message timestamps given. Keep only durable information (decisions, values, preferences, names, results). Drop greetings, chit-chat and anything that is trivially
re-derivable. At most 12 entities, 3 facts each."""

def compact(chat_ref):
    p = Path(chat_ref) if os.path.exists(chat_ref) else SUPPORT / "chats" / f"{chat_ref}.json"
    d = json.load(open(p)); msgs = d["messages"]; chat = d.get("id", p.stem)
    import memory_store   # redact before anything leaves the machine; secrets never reach DeepSeek or the graph
    convo = "\n".join(f"[{i}] {m.get('date', '')[:16]} {m['role']}: {memory_store.redact(m['text'])}" for i, m in enumerate(msgs))
    key, model = _key()
    body = {"model": model, "messages": [{"role": "system", "content": PROMPT}, {"role": "user", "content": convo}],
            "response_format": {"type": "json_object"}, "max_tokens": 1800, "temperature": 0,
            "thinking": {"type": "disabled"}}
    req = urllib.request.Request(os.environ.get("DEEPSEEK_CHAT_URL", "https://api.deepseek.com/chat/completions"), json.dumps(body).encode(),
                                 {"Content-Type": "application/json", "Authorization": "Bearer " + key})
    r = json.load(urllib.request.urlopen(req, timeout=120)); out = json.loads(r["choices"][0]["message"]["content"]); u = r["usage"]
    c = db(); now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    c.execute("DELETE FROM nodes WHERE kind='summary' AND chat=?", (chat,))
    add(c, "summary", "summary", out["summary"], chat, now, f"0-{len(msgs)-1}")
    for i, m in enumerate(msgs): add(c, "turn", f"turn {i}", memory_store.redact(m["text"]), chat, m.get("date", ""), str(i))   # raw turns stay retrievable (memory_expand)
    for e in out.get("entities", []):
        eid = entity(c, e["name"], chat)
        for f in e.get("facts", []):
            if memory_store.has_secret(f): continue
            fid = add(c, "fact", e["name"], f, chat, now); c.execute("INSERT OR IGNORE INTO edges VALUES(?,?,?)", (eid, fid, "has_fact"))
    for a, rel, b in out.get("relations", []):
        c.execute("INSERT OR IGNORE INTO edges VALUES(?,?,?)", (entity(c, a, chat), entity(c, b, chat), rel))
    c.commit()
    if os.environ.get("TANDEM_MEMORY") == "1" or os.environ.get("TANDEM_MEMORY_INGEST") == "1": memory_store.ingest_compaction(chat, out.get("entities", []), now)   # roll facts also feed the cross-chat store
    return {"chat": chat, "turns": len(msgs), "raw_tokens": tok(convo), "summary_tokens": tok(out["summary"]),
            "facts": c.execute("SELECT count(*) n FROM nodes WHERE kind='fact' AND chat=?", (chat,)).fetchone()["n"],
            "compactor_tokens": u, "usd": (u.get("prompt_cache_miss_tokens", u["prompt_tokens"]) * 0.30 + u["completion_tokens"] * 1.20) / 1e6}

# ---------------------------------------------------------------- per-chat rolling brief (feeds the voice router's candidate list)
BRIEF_PROMPT = ("You keep a ONE-sentence rolling summary (max 35 words) of a chat between a user and a voice assistant, used to decide which chat a "
                "later spoken request belongs to. Given the previous summary and the newest turns, return ONLY the updated summary: the topic, "
                "concrete names/numbers/decisions, and the open question. Present tense, no filler, no quotes.")
def _extractive(title, prev, turns):
    """No network: keep the previous brief and append the newest user topic (cheap, deterministic)."""
    users = [t[1] for t in turns if t and t[0] == "user"]
    last = " ".join(users[-1].split()[:14]) if users else ""
    base = " ".join((prev or title or "").split()[:22])
    return (base + (" Latest: " + last if last and last.lower() not in base.lower() else "")).strip()
def brief(title, prev, turns, chat=None):
    """Rolling summary for a chat: DeepSeek when a key is available (one tiny call, only this chat's last turns), else extractive."""
    turns = [[str(t[0]), str(t[1])[:300]] for t in (turns or [])][-6:]
    try:
        key, model = _key()
        convo = "\n".join(f"{r}: {x}" for r, x in turns)
        body = {"model": model, "messages": [{"role": "system", "content": BRIEF_PROMPT},
                {"role": "user", "content": f"Chat title: {title}\nPrevious summary: {prev or '(none)'}\nNewest turns:\n{convo}"}],
                "max_tokens": 90, "temperature": 0, "thinking": {"type": "disabled"}}
        req = urllib.request.Request(os.environ.get("DEEPSEEK_CHAT_URL", "https://api.deepseek.com/chat/completions"), json.dumps(body).encode(),
                                     {"Content-Type": "application/json", "Authorization": "Bearer " + key})
        out = json.load(urllib.request.urlopen(req, timeout=15))["choices"][0]["message"]["content"].strip().strip('"')
        out = " ".join(out.split()[:40])
    except Exception:
        out = _extractive(title, prev, turns)
    if chat:
        try:
            c = db(); c.execute("DELETE FROM nodes WHERE kind='brief' AND chat=?", (chat,))
            add(c, "brief", "brief", out, chat, time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())); c.commit()
        except Exception: pass
    return out

# ---------------------------------------------------------------- what the agent sees
def block(chat):
    """The frozen summary that replaces the raw history after a roll. Byte-stable until the next roll (cache friendly)."""
    c = db(); r = c.execute("SELECT text FROM nodes WHERE kind='summary' AND chat=?", (chat,)).fetchone()
    if not r: return ""
    ents = [x["name"] for x in c.execute("SELECT name FROM nodes WHERE kind='entity' AND chat=? ORDER BY id", (chat,))]
    return f"Earlier in this chat (compacted): {r['text']}\nMemory topics you can look up with memory_recall: {', '.join(ents)}."

def recall(query, k=6, chat=None):
    c = db(); words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 2]
    if not words: return "Give me something to look up."
    q = " OR ".join(f'"{w}"' for w in words)
    rows = c.execute("SELECT n.id,n.kind,n.name,n.text,n.chat FROM fts JOIN nodes n ON n.id=fts.rowid WHERE fts MATCH ? AND n.kind='fact' "
                     + ("AND n.chat=? " if chat else "") + "ORDER BY bm25(fts) LIMIT ?", (q,) + ((chat,) if chat else ()) + (k,)).fetchall()
    if not rows: return f"Nothing in memory about '{query}'."
    seen, lines = set(), []
    for r in rows:
        if r["text"] in seen: continue
        seen.add(r["text"]); lines.append(f"- [{r['id']}] {r['name']}: {r['text']}")
    ids = [r["id"] for r in rows]   # one hop: related entities, names only (cheap), so the agent can chain a second lookup
    rel = c.execute(f"SELECT DISTINCT a.name an, e.rel, b.name bn FROM edges e JOIN nodes a ON a.id=e.src JOIN nodes b ON b.id=e.dst WHERE e.rel!='has_fact' "
                    f"AND (e.src IN ({','.join('?'*len(ids))}) OR e.dst IN ({','.join('?'*len(ids))}) OR lower(a.name) IN ({','.join('?'*len(words))}) OR lower(b.name) IN ({','.join('?'*len(words))})) LIMIT 4",
                    ids + ids + words + words).fetchall()
    lines += [f"~ {r['an']} {r['rel']} {r['bn']}" for r in rel]
    return "\n".join(lines)

def expand(id):
    c = db(); r = c.execute("SELECT chat,src,kind FROM nodes WHERE id=?", (int(id),)).fetchone()
    if not r: return "No such memory id."
    if r["kind"] != "turn": return c.execute("SELECT text FROM nodes WHERE id=?", (int(id),)).fetchone()["text"]
    i = int(r["src"]); rows = c.execute("SELECT src,text FROM nodes WHERE kind='turn' AND chat=? AND CAST(src AS INT) BETWEEN ? AND ? ORDER BY CAST(src AS INT)", (r["chat"], i - 1, i + 1))
    return "\n".join(f"[{x['src']}] {x['text'][:600]}" for x in rows)

def register(mcp, confirm=None):
    """TANDEM_MEMORY=1 only (tandem_tools.py). confirm = tandem_tools.need_confirmation, used for delete-all."""
    import memory_store as ms
    @mcp.tool()
    def memory_recall(query: str) -> str:
        """Look up what is remembered about the user, their people, projects, files and preferences, from earlier chats or this one. Use when the user refers to something not in view: 'what was that file', 'who is my manager', 'my usual'. Short facts with ids."""
        return ms.recall(query)
    @mcp.tool()
    def memory_expand(id: str) -> str:
        """Full record and original words behind a memory id (like m12) from memory_recall. Only when the fact alone is not enough."""
        return ms.expand(id)
    @mcp.tool()
    def memory_note(entity: str, fact: str) -> str:
        """Remember a durable fact the user told you (a person, project, file or preference). entity = who/what it is about ('user' for them). fact = one sentence; for a single value write 'launch date is the 12th' so a newer value replaces it. Never secrets."""
        return ms.note(entity, fact)
    @mcp.tool()
    def memory_export(format: str = "markdown") -> str:
        """Everything remembered about the user (for 'what do you know about me'). format: markdown or json. Summarize it aloud briefly; do not read it all."""
        return ms.export("json" if format.lower() == "json" else "markdown")[:3800]
    @mcp.tool()
    def memory_forget(what: str) -> str:
        """Delete memory when the user asks to forget: what = an entity name, a memory id like m12, or ALL for everything (ALL needs a spoken yes first)."""
        if what.strip().lower() in ("all", "*", "everything") and confirm:
            gate = confirm("memory:forget-all", "permanently delete everything remembered about the user across all chats")
            if gate: return gate
        return ms.forget(what)

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "stats"
    if cmd == "compact": print(json.dumps(compact(sys.argv[2]), indent=1))
    elif cmd == "recall": print(recall(" ".join(sys.argv[2:])))
    elif cmd == "block": print(block(sys.argv[2]))
    elif cmd == "brief":
        ref = sys.argv[2]; p = Path(ref) if os.path.exists(ref) else SUPPORT / "chats" / f"{ref}.json"; d = json.load(open(p))
        print(brief(d.get("title", ""), "", [[m["role"], m["text"]] for m in d["messages"]], d.get("id", p.stem)))
    else:
        c = db(); print({r["kind"]: r["n"] for r in c.execute("SELECT kind,count(*) n FROM nodes GROUP BY kind")})
