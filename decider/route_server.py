#!/usr/bin/env python3
"""Long-lived helper for the single-voice-chat router (Swift: ChatRouter.swift / RouterHelper), same JSONL pattern as prefire_server.py.
stdin:  {"op":"route","id":N,"utt":"...","recent":[["user","..."],["assistant","..."]],
         "chats":[{"id":"<uuid>","title":"...","summary":"...","current":true,"updated":epoch}, ...]}
        {"op":"brief","id":N,"chat":"<id>","title":"...","prev":"<previous summary>","turns":[["user","..."],["assistant","..."]]}   (rolling summary)
        {"op":"ping","id":N}
stdout: {"id":N,"p":{"<chat id>":prob,...,"new":prob},"thr":{"t_stay":..,"t_switch":..},"ms":..}   (probabilities sum to 1)
        {"id":N,"summary":"..."}   {"id":N,"error":"..."}
Local only for `route` (Qwen3-0.6B trunk + route head, MLX capped at 8 GB). `brief` calls DeepSeek through memory_graph.py (titles/turn text
of that one chat; same API path as the app's other helpers) and falls back to an extractive summary if there is no key or no network.
Start with the venv that has mlx_lm: <repo>/.venv-decider/bin/python."""
import sys, os, json, time
HERE = os.path.dirname(os.path.abspath(__file__)); ROOT = os.path.dirname(HERE)
for p in (HERE, os.path.join(ROOT, "core"), os.path.join(ROOT, "agent")): sys.path.insert(0, p)

def main():
    import route, memory_graph
    r = route.Router()
    r.route("warm up", [], [{"id": "a", "title": "warm", "summary": "up", "current": True}])      # compile / warm
    print(json.dumps({"id": 0, "ready": True, "thr": r.thr}), flush=True)
    for line in sys.stdin:
        try: q = json.loads(line)
        except Exception: continue
        i = q.get("id"); op = q.get("op")
        try:
            if op == "route": out = r.route(q.get("utt", ""), q.get("recent") or [], q.get("chats") or [])
            elif op == "brief": out = {"summary": memory_graph.brief(q.get("title", ""), q.get("prev", ""), q.get("turns") or [], q.get("chat"))}
            else: out = {"pong": True}
            out["id"] = i
        except Exception as e: out = {"id": i, "error": str(e)[:120]}
        print(json.dumps(out), flush=True)
if __name__ == "__main__": main()
