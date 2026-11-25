#!/usr/bin/env python3
"""Stub for `claude -p --input-format stream-json` used by `Tandem --selftest warm` (no network, no keys).
Control words in the user text: SLOW (30 deltas, 40 ms apart, interruptible), LEAKY (keep emitting 3 deltas after an
interrupt before reporting), CRASH (exit 3), HANG (never answers), MARKER (screenshot marker + ack sentence), TOOL (a tool call)."""
import sys, os, json, time, threading, queue, re
log = os.environ.get("STUB_LOG")
def L(s):
    if log:
        with open(log, "a") as f: f.write(s + "\n")
argv = sys.argv[1:]
resume = argv[argv.index("--resume") + 1] if "--resume" in argv else None
sid = resume or "stub-session-" + str(os.getpid())
L(f"spawn pid={os.getpid()} resume={resume} thinking={os.environ.get('MAX_THINKING_TOKENS')} shots={os.environ.get('TANDEM_SHOTS_DIR')}")
def out(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
if resume == "bad-session":
    out({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": resume, "num_turns": 0, "result": ""})
    sys.exit(1)
if "--input-format" not in argv:   # one-shot: `-p <text>`, answer once and exit
    t = argv[argv.index("-p") + 1]; L(f"oneshot pid={os.getpid()} text={t!r}")
    final = f"Oneshot reply from pid {os.getpid()}."
    out({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "num_turns": 1, "result": final})
    sys.exit(0)
inq = queue.Queue(); interrupted = threading.Event()
def reader():
    for line in sys.stdin:
        try: o = json.loads(line)
        except Exception: continue
        if o.get("type") == "control_request":
            sub = o["request"]["subtype"]; L(f"control {sub} {json.dumps(o['request'])}")
            if sub == "interrupt": interrupted.set()
            out({"type": "control_response", "response": {"subtype": "success", "request_id": o.get("request_id")}})
        else: inq.put(o)
    inq.put(None)
threading.Thread(target=reader, daemon=True).start()
def delta(t): out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}})
n = 0
while True:
    o = inq.get()
    if o is None: L("stdin closed"); break
    text = o["message"]["content"][0]["text"]
    m = re.match(r"\[now: [^\]]*\]\n(.*)", text, re.S)
    L(f"recv pid={os.getpid()} clock={'yes' if m else 'no'} text={(m.group(1) if m else text)!r}")
    text = m.group(1) if m else text
    n += 1; interrupted.clear()
    out({"type": "system", "subtype": "init", "session_id": sid})
    mark = os.environ.get("STUB_MARK", "/nonexistent/mark")
    if "CRASH1" in text and not os.path.exists(mark): open(mark, "w").close(); L("crashing once"); os._exit(3)
    if "CRASH" in text and "CRASH1" not in text: L("crashing"); os._exit(3)
    if "HANG" in text: time.sleep(3600)
    out({"type": "stream_event", "event": {"type": "message_start", "message": {}}})
    if "TOOL" in text:
        out({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "tool_use", "id": f"t{n}", "name": "Read", "input": {"file_path": "/x"}}]}})
        out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"t{n}", "content": "ok"}]}})
    if "SLOW" in text:
        for i in range(30):
            if interrupted.is_set(): break
            delta(f"word{i} . "); time.sleep(0.04)
        if interrupted.is_set():
            if "LEAKY" in text:
                for i in range(3): delta(f"LATE{i} . "); time.sleep(0.02)
            out({"type": "stream_event", "event": {"type": "message_stop"}})
            out({"type": "result", "subtype": "error_during_execution", "is_error": True, "terminal_reason": "aborted_streaming", "session_id": sid, "result": ""})
            continue
        final = "slow done. "
    elif "MARKER" in text:
        delta("Sure, let me check that. "); delta("The branch is main [screen"); delta("shot: /tmp/x.png] today. ")
        final = "The branch is main today."
    else:
        final = f"Reply {n} from pid {os.getpid()}. "
        delta(final[:8]); delta(final[8:])
    out({"type": "stream_event", "event": {"type": "message_stop"}})
    out({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": final}]}})
    out({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "num_turns": 1, "result": final.strip(),
         "usage": {"input_tokens": 100 * n, "cache_read_input_tokens": 0}})
