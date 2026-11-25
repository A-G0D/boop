"""Decision-layer interface, identical in shape to Clef/Jev: a `state` plus typed `questions`, answered with probabilities.
record = {"state": str|json, "questions": {qid: {"type": "noul"|"choice"|"score", "instructions": str, "criteria": ...}}}
  noul   -> true/false           (criteria optional: {"true": desc, "false": desc})
  choice -> one of named options (criteria: {option_id: description})
  score  -> ordered options      (criteria: [desc0, desc1, ...], option ids "0".."n-1")
answer = {qid: {option_id: probability}}  (each sums to 1; noul options are "true" / "false")"""
import json

# The Tandem questions the distilled student is trained on (fixed head ids). Any other question goes through the zero-shot path.
QUESTIONS = {
    "speak": {"type": "choice", "instructions": "Should Tandem say something before the main agent has checked anything?",
              "criteria": {"speak": "The request is complete, needs no tool, and a true one-sentence answer is certain.",
                           "hold": "Wait for the main agent: tools, data, opinion, or the request may be cut off.",
                           "backchannel": "The user is mid-thought and has not asked anything yet; a short mm-hm fits."}},
    "tool": {"type": "noul", "instructions": "Does answering need a tool or the user's own data (files, calendar, machine, web, action)?"},
    "escalate": {"type": "choice", "instructions": "How much reasoning does the answer need?",
                 "criteria": {"none": "Quick answer.", "think_harder": "Needs real reasoning (debugging, comparing, design, multi-step).",
                              "stronger_model": "Needs deep expertise or heavy code/analysis work for a stronger worker."}},
    "intent": {"type": "choice", "instructions": "What kind of request is it?",
               "criteria": {"factual": "General knowledge, arithmetic, definitions, time.", "lookup": "Needs user data, machine state, web, news.",
                            "command": "Asks Tandem to do or change something.", "chat": "Greeting, thanks, small talk.", "unclear": "Too little to tell."}},
    "act": {"type": "choice", "instructions": "Dialogue act of the turn.",
            "criteria": {k: k for k in ("lookup", "command", "question", "good_news", "bad_news", "thanks", "greeting", "correction", "chat")}},
    "complete": {"type": "noul", "instructions": "Is the utterance a finished request or remark (not cut off)?"},
}

def options(q):
    t = q["type"]
    if t == "noul": return ["true", "false"]
    if t == "choice": return list(q["criteria"].keys())
    return [str(i) for i in range(len(q["criteria"]))]

def default_record(state, ids=None):
    ids = ids or list(QUESTIONS)
    return {"state": state, "questions": {i: QUESTIONS[i] for i in ids}}

def validate_answer(record, ans):
    for qid, q in record["questions"].items():
        p = ans[qid]
        assert set(p) == set(options(q)), qid
        assert abs(sum(p.values()) - 1) < 1e-3, qid
    return True
