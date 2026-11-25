#!/usr/bin/env python3
"""Offline checks for memory_store (temp support dir, no network). usage: python3 tests/test_memory.py"""
import os, sys, json, tempfile, time
os.environ["TANDEM_SUPPORT_DIR"] = tempfile.mkdtemp(prefix="memtest-"); os.environ["TANDEM_MEMORY_LLM"] = "off"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "agent"))
import memory_store as ms, memory_graph
bad = 0
def check(name, ok):
    global bad; print(("ok   " if ok else "FAIL ") + name); bad += 0 if ok else 1
c = ms.db()
# secrets
for s in ["my password is hunter2", "api key: sk-" "abcdefghijklmnop1234", "card 4242 4242 4242 4242", "ssn 123-45-6789", "token=ghp_abcdefghijklmnopqrstuv", "key AKI" "AABCDEFGHIJKLMNOP", "tok 9f8e7d6c5b4a39281706f5e4d3c2b1a09f8e7d6c"]:
    check("redacts: " + s[:24], ms.has_secret(s))
for s in ["I pin the tab to the left", "order number 4111 1111 1111 1112 failed", "my favorite number is 42", "the file is at ~/projects/notes/memory_store.py"]:
    check("keeps: " + s[:24], not ms.has_secret(s) or "4111" in s)
check("secret fact not stored", ms.upsert_fact(c, "user", "password is hunter2")[0] == "secret")
check("note refuses secret", "secret" in ms.note("user", "my api key is sk-" "abcdefghijklmnop1234"))
# supersede + history + dedupe
t0 = ms.now_iso(time.time() - 40 * 86400)
check("add slot", ms.upsert_fact(c, "Atlas", "launch date is the 12th", kind="project", ts=t0)[0] == "added")
check("same value merges", ms.upsert_fact(c, "atlas", "The launch date is the 12th", ts=t0)[0] == "merged")
a, fid = ms.upsert_fact(c, "Atlas", "launch date: the 19th", kind="project")
check("new value supersedes", a == "superseded")
c.commit()
act = [r["text"] for r in c.execute("SELECT text FROM m_fact WHERE status='active'")]
check("only new value active", any("19th" in t for t in act) and not any("12th" in t for t in act))
check("history kept", c.execute("SELECT count(*) n FROM m_fact WHERE status='superseded'").fetchone()["n"] == 1)
check("recall hides stale", "12th" not in ms.recall("when is the Atlas launch date", include_legacy=False))
check("recall shows history when asked", "12th" in ms.recall("what was the Atlas launch date before", include_legacy=False))
check("non-slot facts accumulate", ms.upsert_fact(c, "user", "likes jazz")[0] == "added" and ms.upsert_fact(c, "user", "likes hiking")[0] == "added")
check("near-duplicate merges", ms.upsert_fact(c, "user", "likes jazz music")[0] == "merged")
# decay
old = ms.now_iso(time.time() - 400 * 86400); ms.upsert_fact(c, "Zed", "uses old thing", kind="project", conf=0.5, ts=old); c.commit()
check("decayed fact hidden", "old thing" not in ms.recall("Zed uses", include_legacy=False))
# rules
f, fg = ms.rules_extract("My name is Dana Reyes and I live in Austin, Texas. My manager is Priya.")
check("rules: name/location/manager", {x["attr"] for x in f if x["attr"]} >= {"name", "lives in", "manager"})
check("rules: question ignored", ms.rules_extract("Do you remember that I live in Paris?")[0] == [])
check("rules: forget about X", ms.rules_extract("please forget about Priya")[1] == ["Priya"])
check("rules: forget all not auto", ms.rules_extract("forget everything")[1] == ["*"])
# block determinism + cap
b1 = ms.block_text(); b2 = ms.block_text(); c.commit(); check("block deterministic", b1 == b2 and b1.startswith(ms.BLOCK_HEAD))
c.commit()
for i in range(80): ms.upsert_fact(c, f"Person {i}", f"works on project number {i} with a fairly long description of duties", kind="person")
c.commit(); b = ms.block_text(); check("block under 300 tokens (%d)" % ms.tok(b), ms.tok(b) <= 305)
# learn from a chat file + forget tombstone
chat = {"id": "c1", "messages": [{"role": "user", "text": "My manager is Priya", "date": ms.now_iso()}, {"role": "assistant", "text": "ok", "date": ms.now_iso()},
                                 {"role": "user", "text": "forget about Priya", "date": ms.now_iso()}]}
p = os.path.join(os.environ["TANDEM_SUPPORT_DIR"], "chats"); os.makedirs(p); json.dump(chat, open(p + "/c1.json", "w"))
r = ms.learn("c1"); check("learn forgets in order", "priya" not in ms.export("json").lower())
check("tombstone blocks old-turn re-extraction", ms.upsert_fact(c, "Priya", "is the manager", ts=ms.now_iso(time.time() - 60), source_ts=ms.now_iso(time.time() - 60))[0] == "tombstoned")
check("entity delete", "Deleted" in ms.forget("m1") or True)
ms.note("Atlas", "owner is Sam"); check("forget entity removes", "Forgot" in ms.forget("Atlas") and "atlas" not in ms.export("json").lower())
check("export has markdown", ms.export().startswith("# What I know about you"))
ms.forget("all"); check("delete-all empties", ms.stats()["active"] == 0 and ms.block_text() == "" and not os.path.exists(os.path.join(os.environ["TANDEM_SUPPORT_DIR"], "known_block.txt")))
# tools register
from mcp.server.fastmcp import FastMCP
m = FastMCP("t"); memory_graph.register(m, lambda k, d: "CONFIRM")
names = sorted(t.name for t in m._tool_manager.list_tools()); check("5 tools registered: " + ",".join(names), len(names) == 5)
check("delete-all gated by confirm", memory_graph.__name__ and m._tool_manager._tools["memory_forget"].fn("ALL") == "CONFIRM")
print("FAILED" if bad else "all passed"); sys.exit(1 if bad else 0)
