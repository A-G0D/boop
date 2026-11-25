#!/usr/bin/env python3
"""Long-lived privacy / routing gate helper (Swift: PrivacyGate.swift / PrivacyHelper), same JSONL pattern as route_server.py and prefire_server.py.
stdin:  {"op":"gate","id":N,"text":"what the user said or is about to send"}     {"op":"ping","id":N}
stdout: {"ready":true,"backend":"student","t_cloud":0.94}                           (once, after warm-up)
        {"id":N,"action":"cloud|cloud_redacted|local|ask|skip_command|skip_chitchat","why":"..","text":"what may be sent","p":{10 probabilities},"p_safe":x,"ms":..}
        {"id":N,"error":"..."}
Everything is local: the 10 questions are answered in ONE pass (trained student heads on the Qwen3-0.6B MLX trunk, ~12 ms; or
PRIVACY_BACKEND=clef for clef-text-0.6b via torch, ~125 ms GPU). Nothing leaves the Mac here. If the text needs redaction the redacted text is
scored again before it may be sent. Start with <repo>/.venv-decider/bin/python (student) or <repo>/.venv/bin/python (clef)."""
import sys, os, json, time
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)

def load():
    import backends, schema_privacy as sp, privacy_policy as PP
    kind = os.environ.get("PRIVACY_BACKEND", "student")
    data = os.path.join(HERE, "data")
    try: thr = {"t_cloud": json.load(open(os.path.join(data, "privacy_thresholds.json")))["t_cloud"]}
    except Exception: thr = {"t_cloud": 0.95}                    # fail closed if the fit file is missing
    if kind == "clef":
        d = backends.ClefLocal(path=os.environ.get("CLEF_PATH", os.path.join(os.path.dirname(HERE), "models", "clef-text-0.6b")))
        qs, post = sp.CLEF_QUESTIONS, sp.clef_to_standard
    else:
        d = backends.Student(heads_path=os.path.join(data, "privacy_heads.npz")); qs, post = sp.PRIVACY_QUESTIONS, (lambda x: x)
    def probs(text): return {q: v["true"] for q, v in post(d.decide({"state": text, "questions": qs})).items()}
    def gate(text):
        p = probs(text); dec = PP.decide(p, text, thr)
        if dec["action"] == "need_rescore": dec = PP.decide(p, text, thr, redacted_p_safe=PP.p_safe(probs(dec["text"])))
        if dec["action"] == "need_rescore": dec = {"action": "ask", "why": "redaction did not pass", "text": text}
        return {**dec, "p": {k: round(v, 4) for k, v in p.items()}, "p_safe": round(PP.p_safe(p), 4)}
    return kind, thr, gate

def main():
    kind, thr, gate = load()
    gate("warm up"); print(json.dumps({"id": 0, "ready": True, "backend": kind, "t_cloud": thr["t_cloud"]}), flush=True)
    for line in sys.stdin:
        try: q = json.loads(line)
        except Exception: continue
        i = q.get("id")
        try:
            if q.get("op") == "gate":
                t0 = time.time(); out = gate(str(q.get("text", ""))[:4000]); out["ms"] = round((time.time() - t0) * 1000, 1)
            else: out = {"pong": True}
            out["id"] = i
        except Exception as e: out = {"id": i, "error": str(e)[:120]}
        print(json.dumps(out), flush=True)
if __name__ == "__main__": main()
