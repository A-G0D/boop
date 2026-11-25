#!/usr/bin/env python3
"""Manage the voice agent's cross-chat memory (TANDEM_MEMORY=1 feature; data in <support>/memory.sqlite, TANDEM_SUPPORT_DIR overrides).
  memory_cli.py show [--json] [--out FILE] [--no-history]   what do you know about me (markdown or JSON)
  memory_cli.py recall "query"                              what the agent's memory_recall returns
  memory_cli.py note ENTITY "fact"                          add a fact by hand
  memory_cli.py forget ENTITY | mID                         delete one entity (with history) or one fact
  memory_cli.py forget-all [--yes]                          delete everything (asks first)
  memory_cli.py learn CHAT_ID_OR_FILE [--force] [--no-llm]  extract from a chat now (the app calls this after each reply)
  memory_cli.py block                                       the stable prompt block
  memory_cli.py stats"""
import sys, os, json, argparse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import memory_store as ms
def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("show"); s.add_argument("--json", action="store_true"); s.add_argument("--out"); s.add_argument("--no-history", action="store_true")
    s = sub.add_parser("recall"); s.add_argument("query", nargs="+")
    s = sub.add_parser("note"); s.add_argument("entity"); s.add_argument("fact")
    s = sub.add_parser("forget"); s.add_argument("what", nargs="+")
    s = sub.add_parser("forget-all"); s.add_argument("--yes", action="store_true")
    s = sub.add_parser("learn"); s.add_argument("chat"); s.add_argument("--force", action="store_true"); s.add_argument("--no-llm", action="store_true")
    sub.add_parser("block"); sub.add_parser("stats")
    a = ap.parse_args(argv)
    if a.cmd == "show":
        t = ms.export("json" if a.json else "markdown", include_history=not a.no_history)
        if a.out: open(a.out, "w").write(t); print(f"wrote {a.out}")
        else: print(t)
    elif a.cmd == "recall": print(ms.recall(" ".join(a.query)))
    elif a.cmd == "note": print(ms.note(a.entity, a.fact, chat="cli"))
    elif a.cmd == "forget": print(ms.forget(" ".join(a.what)))
    elif a.cmd == "forget-all":
        if not a.yes and input("Delete EVERYTHING remembered about you? type 'delete' to confirm: ").strip() != "delete": print("cancelled"); return
        print(ms.forget("*"))
    elif a.cmd == "learn": print(json.dumps(ms.learn(a.chat, force=a.force, use_llm=False if a.no_llm else None), default=str))
    elif a.cmd == "block": print(ms.block_text())
    else: print(json.dumps(ms.stats()))
if __name__ == "__main__": main()
