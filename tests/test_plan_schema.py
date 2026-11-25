#!/usr/bin/env python3
"""Offline checks for the plan schema validation in agent/prefire_server.py (no network). usage: python tests/test_plan_schema.py"""
import sys, os, json
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "agent"))
import prefire_server as ps

GOOD = {"intent": "factual", "dialogue_act": "question", "confidence": 0.97,
        "speak": {"decision": "speak", "text": "Canberra is the capital of Australia.", "ack": ""},
        "goal": "Canberra is the capital of Australia.", "plan": [], "facts": ["Canberra is the capital"], "uncertain": [],
        "escalate": "none", "revisable": True}
n = bad = 0
def check(name, cond):
    global n, bad
    n += 1
    if not cond: bad += 1
    print(("ok   " if cond else "FAIL ") + name)
def mut(**kw):
    o = json.loads(json.dumps(GOOD)); 
    for k, v in kw.items():
        if k.startswith("speak_"): o["speak"][k[6:]] = v
        elif v is None: o.pop(k, None)
        else: o[k] = v
    return json.dumps(o)

p, why = ps.parse_plan(json.dumps(GOOD)); check("good plan parses", p is not None and p["speak"]["decision"] == "speak")
check("fenced tolerated + reported", ps.parse_plan("```json\n" + json.dumps(GOOD) + "\n```")[1] == "fenced")
check("prose around JSON rejected", ps.parse_plan("Here: " + json.dumps(GOOD))[0] is None)
check("unknown intent rejected", ps.parse_plan(mut(intent="weather"))[0] is None)
check("unknown act rejected", ps.parse_plan(mut(dialogue_act="joke"))[0] is None)
check("unknown decision rejected", ps.parse_plan(mut(speak_decision="shout"))[0] is None)
check("unknown escalate rejected", ps.parse_plan(mut(escalate="max"))[0] is None)
check("speak without text rejected", ps.parse_plan(mut(speak_text=""))[0] is None)
check("hold with text is coerced to empty", ps.parse_plan(mut(speak_decision="hold"))[0]["speak"]["text"] == "")
check("markdown in goal rejected", ps.parse_plan(mut(goal="**Canberra**"))[0] is None)
check("confidence string rejected", ps.parse_plan(mut(confidence="high"))[0] is None)
check("confidence clamped", ps.parse_plan(mut(confidence=7))[0]["confidence"] == 1.0)
check("plan not a list rejected", ps.parse_plan(mut(plan="calendar"))[0] is None)
check("plan step not an object rejected", ps.parse_plan(mut(plan=["calendar"]))[0] is None)
check("plan steps capped at 4", len(ps.parse_plan(mut(plan=[{"step": f"s{i}", "tool": ""} for i in range(6)]))[0]["plan"]) == 4)
check("missing keys rejected", ps.parse_plan('{"intent": "chat"}')[0] is None)
check("not JSON rejected", ps.parse_plan("sure thing")[0] is None)
check("empty rejected", ps.parse_plan("")[0] is None)
# decide_plan safety gates
sp, ack, d, conf, why, pl = ps.decide_plan(json.dumps(GOOD)); check("confident factual speaks", sp.startswith("Canberra") and pl["speak"]["decision"] == "speak")
sp, ack, d, conf, why, pl = ps.decide_plan(mut(confidence=0.5)); check("low confidence downgraded to hold", sp == "" and pl["speak"]["decision"] == "hold")
sp, ack, d, conf, why, pl = ps.decide_plan(mut(intent="lookup")); check("lookup never speaks", sp == "" and pl["speak"]["decision"] == "hold")
sp, ack, d, conf, why, pl = ps.decide_plan(mut(plan=[{"step": "check weather", "tool": "weather"}])); check("tool step blocks speaking", sp == "" and pl["speak"]["decision"] == "hold")
sp, ack, d, conf, why, pl = ps.decide_plan(mut(speak_text="Sure, it is Canberra.")); check("filler opener downgraded", sp == "" and pl["speak"]["decision"] == "hold")
sp, ack, d, conf, why, pl = ps.decide_plan("garbage"); check("garbage -> no draft, no plan (safe fallback)", sp == "" and d is None and pl is None)
dd = ps.plan_to_draft(ps.parse_plan(mut(plan=[{"step": "check", "tool": "calendar"}]))[0]); check("draft flattening carries tools", dd["needs_tools"] == ["calendar"] and dd["idea"] == GOOD["goal"])
bc = json.dumps({**GOOD, "intent": "unclear", "dialogue_act": "chat", "confidence": 0.4, "speak": {"decision": "backchannel", "text": "", "ack": ""}, "goal": ""}); check("backchannel plan valid", ps.parse_plan(bc)[0] is not None)
f = ps.early_plan_fields('{"intent": "factual", "dialogue_act": "question", "confidence": 0.95, "speak": {"decision": "speak", "text": "Four.", "ack": ""}, "goal": "x')
check("early plan fields once speak closed", f is not None and f["spoken"] == "Four." and f["complete"])
check("early plan fields wait while open", ps.early_plan_fields('{"intent": "factual", "dialogue_act": "question", "confidence": 0.95, "speak": {"decision": "speak", "text": "Fo') is None)
print(f"\n{n - bad} passed, {bad} failed"); sys.exit(1 if bad else 0)
