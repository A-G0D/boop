#!/usr/bin/env python3
"""Long-lived prefire helper: the fast drafting layer.
stdin:  JSON lines {"op":"prefire","id":N,"text":"partial transcript","last_reply":"","age":s,"prev":{draft}|null}
        {"op":"ping","id":N}
stdout: JSON lines {"id":N,"text":"<validated spoken sentence or ''>","ack":"<validated acknowledgement or ''>",
        "draft":{intent,idea,spoken,ack,facts,needs_tools,uncertain,confidence,complete,revisable}|null,
        "plan":{goal,intent,dialogue_act,speak:{decision,text,ack},plan:[{step,tool}],facts,uncertain,confidence,revisable,escalate}|null
        (request field "schema":"plan" selects the plan prompt; default "draft", or env PREFIRE_SCHEMA; the plan is also flattened into "draft"),
        "confidence":c,"reason":"why spoken is empty","ms":latency}
        (or {"id":N,"text":"","draft":null,"error":"..."}).
The draft is the model's structured idea JSON after strict validation (schema, lengths, no markdown); `text` is the
draft's `spoken` part only when it is safe to say before the main agent has checked anything.
Keeps one HTTPS connection to DeepSeek open, thinking disabled. The key is read here (env, keychain or config.env), never printed."""
import os, re, json, time, http.client
import sys
from pathlib import Path as _P
sys.path.insert(0, str(_P(__file__).resolve().parents[1] / "core"))
import boop_config

HOST, PATH = "api.deepseek.com", "/anthropic/v1/messages"
MODEL = os.environ.get("DEEPSEEK_MODEL", "deepseek-flash")

api_key = boop_config.deepseek_key

_PROMPTS = str(boop_config.ROOT / "config" / "prompts")
SYSTEMS = {"draft": open(os.path.join(_PROMPTS, "prefire_system.txt")).read().strip(),
           "plan": open(os.path.join(_PROMPTS, "prefire_plan_system.txt")).read().strip()}
SYSTEM = SYSTEMS["draft"]
# Default schema for requests that do not say ("schema":"draft"|"plan"). The app sends it per request (feature flag, default off).
DEFAULT_SCHEMA = os.environ.get("PREFIRE_SCHEMA", "draft")

conn = None
def connect():
    global conn
    try:
        if conn: conn.close()
    except Exception: pass
    conn = http.client.HTTPSConnection(HOST, timeout=6)

def user_message(text, last_reply=None, age=None, prev=None):
    ctx = "Current local time: " + time.strftime("%A, %B %d, %Y, %I:%M %p") + "\n"
    if last_reply and age is not None and age < 150:
        ctx += f'Tandem said {int(age)} seconds ago: "{last_reply[:200]}". The user may be following up.\n'
    if prev:
        ctx += "Your previous draft or plan (from fewer words): " + json.dumps(prev, ensure_ascii=False) + "\n"
    return ctx + 'The user\'s words so far: "' + text + '"\n\nYour JSON:'

STR_FIELD = lambda k: re.compile(r'"' + k + r'"\s*:\s*"((?:[^"\\]|\\.)*)"')
EARLY = {k: STR_FIELD(k) for k in ("intent", "spoken", "ack")}
NUM_FIELD = re.compile(r'"confidence"\s*:\s*([0-9.]+)')
BOOL_FIELD = re.compile(r'"complete"\s*:\s*(true|false)')

PLAN_EARLY = {k: STR_FIELD(k) for k in ("intent", "dialogue_act", "decision", "text", "ack")}

def early_plan_fields(out):
    """Plan schema: intent, dialogue_act, confidence, speak.{decision,text,ack} are the leading keys; once all are closed,
    return them in the draft-shaped dict the early path already understands."""
    m = {k: r.search(out) for k, r in PLAN_EARLY.items()}
    c = NUM_FIELD.search(out)
    if not all(m.values()) or not c: return None
    try:
        g = {k: json.loads('"' + v.group(1) + '"') for k, v in m.items()}
        return {"intent": g["intent"], "spoken": g["text"] if g["decision"] == "speak" else "", "ack": g["ack"],
                "confidence": float(c.group(1)), "complete": g["decision"] == "speak"}
    except Exception:
        return None

def early_fields(out):
    """The leading fields of a draft still being streamed, once intent, confidence, complete, spoken and ack are all closed."""
    m = {k: r.search(out) for k, r in EARLY.items()}
    c, b = NUM_FIELD.search(out), BOOL_FIELD.search(out)
    if not all(m.values()) or not c or not b: return None
    try:
        return {"intent": json.loads('"' + m["intent"].group(1) + '"'), "spoken": json.loads('"' + m["spoken"].group(1) + '"'),
                "ack": json.loads('"' + m["ack"].group(1) + '"'), "confidence": float(c.group(1)), "complete": b.group(1) == "true"}
    except Exception:
        return None

def call(text, last_reply, age, key, prev=None, on_early=None, schema="draft"):
    """Streams the draft; `on_early(fields)` runs once, as soon as the leading fields are complete (~TTFT + 20 tokens)."""
    body = json.dumps({"model": MODEL, "max_tokens": 420 if schema == "plan" else 260, "temperature": 0, "thinking": {"type": "disabled"}, "stream": True,
                       "system": SYSTEMS.get(schema, SYSTEM),
                       "messages": [{"role": "user", "content": user_message(text, last_reply, age, prev)}]})
    headers = {"content-type": "application/json", "anthropic-version": "2023-06-01", "x-api-key": key, "authorization": "Bearer " + key}
    last = None
    for attempt in range(2):
        try:
            if conn is None: connect()
            conn.request("POST", PATH, body, headers)
            r = conn.getresponse()
            if r.status != 200: r.read(); raise RuntimeError(f"http {r.status}")
            out = ""; fired = False
            while True:
                line = r.readline()
                if not line: break
                line = line.decode("utf-8", "replace").strip()
                if not line.startswith("data:"): continue
                try: ev = json.loads(line[5:])
                except Exception: continue
                if ev.get("type") == "content_block_delta" and ev.get("delta", {}).get("type") == "text_delta":
                    out += ev["delta"].get("text", "")
                    if on_early and not fired:
                        f = (early_plan_fields if schema == "plan" else early_fields)(out)
                        if f is not None: fired = True; on_early(f)
                elif ev.get("type") == "message_stop": break
            r.read()
            return out
        except Exception as e:
            last = e; connect()
    raise last

MIN_CONF = 0.8
INTENTS = ("factual", "lookup", "command", "chat", "unclear")
# Openers that acknowledge or narrate instead of answering.
ACK_START = re.compile(r"^(sure|okay|ok|alright|all right|absolutely|certainly|of course|great|good|nice|got it|right|yes sir|yep|yeah|no problem|happy to|glad to|well|so|hmm+|um+|uh+|oh|ah|let me|let's|lets|i'll|i will|i can|i'd|i am going|i'm going|one moment|one sec|hang on|hold on|just a|give me|checking|looking|on it|working|thinking|hey|hi|hello|thanks|thank you|sorry|please)\b", re.I)
# Filler or AI tells anywhere in the sentence.
FILLER_ANY = re.compile(r"\b(let me|let's see|i'll (check|take|look|see|find|pull|dig|get|run)|i will (check|look)|looking into|take a look|pull up|one moment|one sec|hold on|hang on|give me a|bear with|great question|good question|happy to|glad to|hope (this|that)|let me know|feel free|as an ai|delve|certainly|absolutely|of course)\b", re.I)
HEDGE = re.compile(r"\b(i think|i believe|probably|maybe|perhaps|might be|not sure|i guess)\b", re.I)
MARKDOWN = re.compile(r"[*`#>\[\]{}<>|]|https?://|__")          # tool names may contain single underscores
# An acknowledgement may announce the work, never its outcome.
ACK_CLAIM = re.compile(r"\b(done|finished|found|passed|failed|fixed|sent|set|opened|closed|created|deleted|is|are|was|were|it's|that's right|there's|yes|no|correct|wrong|\d+)\b", re.I)

def tidy(s):
    s = re.sub(r"[*_`#>\[\]\"“”]", "", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s

def validate(answer):
    """Spoken sentence -> (cleaned, reason). cleaned is "" when rejected."""
    a = tidy(answer)
    if not a: return "", "empty"
    if "?" in a: return "", "question"
    first = re.split(r"(?<=[.!])\s", a)[0]
    if len(a.split()) > 26: a = first
    if len(a.split()) < 2: return "", "too short"
    if ACK_START.search(a): return "", "acknowledgement opener"
    if FILLER_ANY.search(a): return "", "filler phrase"
    if HEDGE.search(a): return "", "hedged"
    if re.search(r"https?://|[{}<>]", a): return "", "not speakable"
    return a, ""

def validate_ack(ack):
    """Acknowledgement -> cleaned or "". 1-6 words, no question, no claimed result, no markdown."""
    a = tidy(ack or "")
    if not a: return ""
    n = len(a.split())
    if n > 6 or "?" in a or MARKDOWN.search(a) or ACK_CLAIM.search(a): return ""
    if not re.search(r"[.!,]$", a): a += "."
    return a

def _str(o, k, maxw, required=True):
    v = o.get(k, "")
    if not isinstance(v, str): raise ValueError(k + " not a string")
    v = re.sub(r"\s+", " ", v).strip()
    if MARKDOWN.search(v): raise ValueError(k + " has markdown")
    if len(v.split()) > maxw: raise ValueError(f"{k} too long")
    if required and not v: raise ValueError(k + " empty")
    return v

def _list(o, k, maxn=3, maxw=20):
    v = o.get(k, [])
    if v is None: v = []
    if not isinstance(v, list): raise ValueError(k + " not a list")
    out = []
    for x in v[:maxn + 1]:
        if not isinstance(x, str): raise ValueError(k + " item not a string")
        x = re.sub(r"\s+", " ", x).strip()
        if not x: continue
        if MARKDOWN.search(x): raise ValueError(k + " item has markdown")
        if len(x.split()) > maxw: continue          # an overlong item is dropped, the draft is kept
        out.append(x)
    return out[:maxn]

def parse_draft(raw):
    """Model output -> (draft dict, problem). Strict: one JSON object, the schema, lengths, no markdown inside.
    A ```json fence around the object is tolerated (and reported) because it carries no meaning."""
    s = (raw or "").strip()
    fenced = s.startswith("```")
    if fenced: s = re.sub(r"^```(?:json)?\s*|\s*```$", "", s).strip()
    if not s.startswith("{") or not s.endswith("}"): return None, "not a single JSON object"
    try: o = json.loads(s)
    except Exception: return None, "invalid JSON"
    if not isinstance(o, dict): return None, "not an object"
    try:
        intent = o.get("intent")
        if intent not in INTENTS: raise ValueError(f"intent {intent!r}")
        d = {"intent": intent,
             "idea": _str(o, "idea", 30, required=intent != "unclear"),
             "spoken": _str(o, "spoken", 26, required=False),
             "ack": _str(o, "ack", 8, required=False),
             "facts": _list(o, "facts"), "needs_tools": _list(o, "needs_tools", maxw=8), "uncertain": _list(o, "uncertain")}
        c = o.get("confidence", 0)
        if isinstance(c, bool) or not isinstance(c, (int, float)): raise ValueError("confidence not a number")
        d["confidence"] = round(max(0.0, min(1.0, float(c))), 2)
        d["complete"] = bool(o.get("complete", False))
        d["revisable"] = True
    except ValueError as e:
        return None, str(e)
    return d, ("fenced" if fenced else "")

def decide(raw):
    """-> (spoken text, ack, draft, confidence, reason). spoken is "" unless substantive, confident, complete, filler-free."""
    d, problem = parse_draft(raw)
    if d is None: return "", "", None, 0.0, "draft rejected: " + problem
    return decide_draft(d)

def decide_draft(d):
    ack = validate_ack(d["ack"])
    d["ack"] = ack
    conf = d["confidence"]
    if not d["spoken"]: return "", ack, d, conf, "nothing safe to say yet"
    if d["intent"] in ("lookup", "command", "unclear"): d["spoken"] = ""; return "", ack, d, conf, f"intent {d['intent']}"
    if conf < MIN_CONF: return "", ack, d, conf, f"low confidence {conf:.2f}"
    if not d["complete"]: return "", ack, d, conf, "question may continue"
    if d["needs_tools"]: return "", ack, d, conf, "needs tools"
    cleaned, why = validate(d["spoken"])
    if not cleaned: d["spoken"] = ""; return "", ack, d, conf, "spoken rejected: " + why
    d["spoken"] = cleaned
    return cleaned, ack, d, conf, ""


# ---------------------------------------------------------------- plan schema
ACTS = ("lookup", "command", "question", "good_news", "bad_news", "thanks", "greeting", "correction", "chat")
DECISIONS = ("speak", "hold", "backchannel")
ESCALATE = ("none", "think_harder", "stronger_model")

def _enum(o, k, allowed):
    v = o.get(k)
    if v not in allowed: raise ValueError(f"{k} {v!r}")
    return v

def _fix_json(s):
    """Tolerated damage only: a ```json fence. Anything else is rejected."""
    s = (s or "").strip()
    fenced = s.startswith("```")
    if fenced: s = re.sub(r"^```(?:json)?\s*|\s*```$", "", s).strip()
    return s, fenced

def parse_plan(raw):
    """Model output -> (plan dict, problem). plan = {goal, intent, dialogue_act, speak:{decision,text,ack}, plan:[{step,tool}],
    facts, uncertain, confidence, revisable, escalate}. Strict: one JSON object, closed enums, lengths, no markdown, and
    cross-field consistency (only a 'speak' decision carries text). Returns (None, reason) on any violation."""
    s, fenced = _fix_json(raw)
    if not s.startswith("{") or not s.endswith("}"): return None, "not a single JSON object"
    try: o = json.loads(s)
    except Exception: return None, "invalid JSON"
    if not isinstance(o, dict): return None, "not an object"
    try:
        intent = _enum(o, "intent", INTENTS)
        act = _enum(o, "dialogue_act", ACTS)
        sp = o.get("speak")
        if not isinstance(sp, dict): raise ValueError("speak not an object")
        decision = _enum(sp, "decision", DECISIONS)
        text = _str(sp, "text", 26, required=False)
        ack = _str(sp, "ack", 8, required=False)
        if decision == "speak" and not text: raise ValueError("speak without text")
        if decision != "speak" and text: text = ""            # only a spoken decision carries a sentence
        goal = _str(o, "goal", 30, required=intent != "unclear")
        steps = o.get("plan", [])
        if steps is None: steps = []
        if not isinstance(steps, list): raise ValueError("plan not a list")
        plan = []
        for st in steps[:5]:
            if not isinstance(st, dict): raise ValueError("plan step not an object")
            sstep = _str(st, "step", 14, required=True)
            tool = _str(st, "tool", 5, required=False)
            plan.append({"step": sstep, "tool": tool})
        plan = plan[:4]
        c = o.get("confidence", 0)
        if isinstance(c, bool) or not isinstance(c, (int, float)): raise ValueError("confidence not a number")
        esc = o.get("escalate", "none")
        if esc not in ESCALATE: raise ValueError(f"escalate {esc!r}")
        p = {"goal": goal, "intent": intent, "dialogue_act": act,
             "speak": {"decision": decision, "text": text, "ack": ack}, "plan": plan,
             "facts": _list(o, "facts"), "uncertain": _list(o, "uncertain"),
             "confidence": round(max(0.0, min(1.0, float(c))), 2), "revisable": True, "escalate": esc}
    except ValueError as e:
        return None, str(e)
    return p, ("fenced" if fenced else "")

def plan_to_draft(p):
    """The plan in the draft shape the rest of the pipeline (decide, early path, Swift PrefireDraft) already uses."""
    tools = []
    for st in p["plan"]:
        if st["tool"] and st["tool"] not in tools: tools.append(st["tool"])
    return {"intent": p["intent"], "idea": p["goal"], "spoken": p["speak"]["text"], "ack": p["speak"]["ack"],
            "facts": p["facts"], "needs_tools": tools[:3], "uncertain": p["uncertain"], "confidence": p["confidence"],
            "complete": p["speak"]["decision"] == "speak", "revisable": True}

def decide_plan(raw):
    """-> (spoken, ack, draft, confidence, reason, plan). The plan is normalised by the same safety gates as decide(): a
    'speak' decision survives only for a confident factual/chat plan with no tool steps and a filler-free sentence;
    otherwise it is downgraded to 'hold' in the returned plan so the agent is never told something was safe to say."""
    p, problem = parse_plan(raw)
    if p is None: return "", "", None, 0.0, "plan rejected: " + problem, None
    p["speak"]["ack"] = validate_ack(p["speak"]["ack"])
    d = plan_to_draft(p)
    d["ack"] = p["speak"]["ack"]
    spoken, ack, dd, conf, why = decide_draft(d)
    if p["speak"]["decision"] == "speak" and not spoken:
        p["speak"]["decision"] = "hold"; p["speak"]["text"] = ""
    elif spoken:
        p["speak"]["text"] = spoken
    return spoken, ack, dd, conf, why, p

def early_decide(f):
    """Spoken sentence and acknowledgement from the leading fields (the rest of the draft is still streaming).
    The final line can still retract the sentence (e.g. needs_tools turns out non-empty)."""
    ack = validate_ack(f.get("ack", ""))
    sp = (f.get("spoken") or "").strip()
    if not sp: return "", ack, "nothing safe to say yet"
    if f["intent"] in ("lookup", "command", "unclear"): return "", ack, "intent " + f["intent"]
    if f["confidence"] < MIN_CONF: return "", ack, "low confidence"
    if not f["complete"]: return "", ack, "question may continue"
    cleaned, why = validate(sp)
    return cleaned, ack, ("" if cleaned else "spoken rejected: " + why)

def main():
    key = api_key()
    for line in sys.stdin:
        try: req = json.loads(line)
        except Exception: continue
        rid = req.get("id")
        if req.get("op") == "ping":
            print(json.dumps({"id": rid, "text": "", "pong": True}), flush=True); continue
        if req.get("op") != "prefire": continue
        t0 = time.time()
        try:
            if not key: raise RuntimeError("no key")
            prev = req.get("prev") if isinstance(req.get("prev"), dict) else None
            def early(f, rid=rid, t0=t0):
                sp, ack, why = early_decide(f)
                if sp or ack:
                    print(json.dumps({"id": rid, "early": True, "text": sp, "ack": ack, "reason": why,
                                      "ms": int((time.time() - t0) * 1000)}, ensure_ascii=False), flush=True)
            schema = req.get("schema") if req.get("schema") in SYSTEMS else DEFAULT_SCHEMA
            raw = call(req.get("text", ""), req.get("last_reply"), req.get("age"), key, prev, on_early=early, schema=schema)
            plan = None
            if schema == "plan":
                out, ack, draft, conf, why, plan = decide_plan(raw)
            else:
                out, ack, draft, conf, why = decide(raw)
            print(json.dumps({"id": rid, "text": out, "ack": ack, "draft": draft, "plan": plan, "confidence": conf, "reason": why,
                              "error": "" if out else why, "ms": int((time.time() - t0) * 1000)}, ensure_ascii=False), flush=True)
        except Exception as e:
            print(json.dumps({"id": rid, "text": "", "draft": None, "error": type(e).__name__ + ": " + str(e)[:80],
                              "ms": int((time.time() - t0) * 1000)}), flush=True)

if __name__ == "__main__":
    main()
