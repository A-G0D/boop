"""Text-streaming voice server for Tandem (Kyutai DSM TTS). Same binary stdout protocol as voice/tts_server.py
(4-byte kind, u32 job id, u32 length, payload) plus a few frames the batch server never sends:

  RATE  u32 sample rate (once)          RDY   ready
  PCM   float32 mono samples            END   job finished (or cancelled)
  WORD  u32 sample offset of the word's start inside the job's audio, then the word (utf-8). Sent before the PCM
        that contains the word, so the client knows exactly which words were heard when it stops playback.
  IDLE  the open turn has said every word it was given and is waiting for more text (not an underrun; nothing playing)
  STAT  f32 realtime factor of the recent full steps (step time / 80 ms), f32 slowest step ms, f32 first-audio ms
        (0 when not a first frame). Sent ~once a second while generating, and once with the first audio of a turn.

Commands on stdin (one JSON object per line):
  {"op":"feed","id":7,"text":"The build "}   append LLM text to turn 7 (the first feed starts the turn)
  {"op":"end","id":7}                        no more text: finish the last words, then END 7
  {"op":"speak","id":7,"text":"..."}         feed + end (batch callers)
  {"op":"cancel"}                            stop now (within one 80 ms model step), END for the running job
  {"op":"phrase","id":3,"key":"checking"}    play a cached phrase / prefire render now (renders it first if missing)
  {"op":"render","id":2,"key":"k","text":"..."}  synthesize into the cache, do not play, END 2 when stored
  {"op":"warm","id":4}                       keep the model hot (cheap: a few steps, interrupted by any real work)
  {"op":"voice","name":"developer-1"}        switch speaker (between turns)

Run with <repo>/.venv-kyutai/bin/python (moshi_mlx pins mlx < 0.27, so it cannot share voice/tts_server.py's venv).
Env: TANDEM_VOICE=kyutai:<name> (or TANDEM_KY_VOICE), TANDEM_KY_Q (8|4|0), TANDEM_KY_TEMP (0.6), TANDEM_KY_CFG (2.0, steps of 0.5),
TANDEM_KY_LEAD (0.5 s generated ahead of playback), TANDEM_KY_PAD_BONUS (0; negative = shorter pauses between words),
TANDEM_KY_WARM_AFTER (60 s idle before a keep-hot run), TANDEM_KY_PHRASES (1 = pre-render the standard phrases when idle).
The client must treat a turn as live audio (play as it arrives)."""
import sys, os, json, struct, threading, queue, time, hashlib
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "core"))
import boop_config
import numpy as np
import mlx.core as mx
from kyutai_stream import KyutaiStream, resolve_voice

env = os.environ.get
VOICE = env("TANDEM_KY_VOICE") or (env("TANDEM_VOICE", "") if env("TANDEM_VOICE", "").startswith("kyutai:") else "") or "developer-1"
LEAD = float(env("TANDEM_KY_LEAD", "0.5"))
WARM_AFTER = float(env("TANDEM_KY_WARM_AFTER", "60"))
HOLD = float(env("TANDEM_KY_HOLD", "0.25"))     # wait up to this long for 3 words before the first (the model needs 2 words of lookahead)
mx.set_memory_limit(int(float(env("TANDEM_KY_MEM_GB", "8")) * 1024**3))
out = sys.stdout.buffer
sys.stdout = sys.stderr
wlock = threading.Lock()
def send(kind, job, payload=b""):
    with wlock: out.write(struct.pack("<4sII", kind, job, len(payload)) + payload); out.flush()
def _peak():
    f = getattr(mx, "get_peak_memory", None) or getattr(mx.metal, "get_peak_memory", None)
    return f() if f else 0
def log(*a): print(time.strftime("%H:%M:%S"), *a, file=sys.stderr, flush=True)

s = KyutaiStream(voice=VOICE, quantize=int(env("TANDEM_KY_Q", "8")), temp=float(env("TANDEM_KY_TEMP", "0.6")),
                 cfg=float(env("TANDEM_KY_CFG", "2.0")), pad_bonus=float(env("TANDEM_KY_PAD_BONUS", "0")))
SR = s.sample_rate; FR = s.frame
SHIFT = s.word_shift   # measured: a word is audible ~120 ms before the frame of its text step (Whisper alignment)
s.render("Okay, let me check.")                    # warm-up: compiles every graph (cheap and full steps, decoder)
send(b"RATE", 0, struct.pack("<I", SR)); send(b"RDY ", 0)
log("ready, voice", s.voice)

# ---- phrase cache: standard phrases on disk (per voice + settings), prefire renders in memory ----
PHRASES = {
    "checking": "Checking.", "looking": "Looking into it.", "moment": "One moment.",
    "let_me_check": "Let me check.", "let_me_see": "Let me see.", "thinking": "Thinking about that.",
    "catch": "I didn't quite catch that.", "sample": "This is how I sound.", "still": "Still working on it.",
    "one_sec": "One sec.", "okay": "Okay.", "got_it": "Got it.", "on_it": "On it.",
}
def cache_dir():
    # "e2": engine fix (no onset hum at utterance start); phrases cached by the old engine are ignored, not reused
    tag = "e2-%s-q%s-t%s-c%s-p%s" % (s.voice, env("TANDEM_KY_Q", "8"), env("TANDEM_KY_TEMP", "0.6"), env("TANDEM_KY_CFG", "2.0"),
                                   env("TANDEM_KY_PAD_BONUS", "0"))
    d = os.path.join(str(boop_config.support_dir() / "voice-cache"),
                     "kyutai-" + tag.replace("/", "_").replace(".", "_"))
    os.makedirs(d, exist_ok=True); return d
cached = {}           # key -> (pcm, words[(word, sample_offset)], text)
def load_disk():
    cached.clear(); d = cache_dir()
    for key, text in PHRASES.items():
        p = os.path.join(d, key + ".npy")
        if os.path.exists(p):
            try:
                words = json.load(open(p[:-4] + ".json")) if os.path.exists(p[:-4] + ".json") else []
                cached[key] = (np.load(p), [tuple(w) for w in words], text)
            except Exception as e: log("cache read", key, e)
load_disk()

def store(key, text, pcm, words, disk):
    cached[key] = (pcm, words, text)
    if disk:
        d = cache_dir(); np.save(os.path.join(d, key + ".npy"), pcm.astype(np.float32))
        json.dump(words, open(os.path.join(d, key + ".json"), "w"))

# ---- command intake ----
cmds = queue.Queue(); gen_lock = threading.Lock(); generation = 0
def reader():
    global generation
    for line in sys.stdin:
        try: c = json.loads(line)
        except Exception: continue
        with gen_lock:
            if c.get("op") == "cancel": generation += 1
            c["gen"] = generation
        cmds.put(c)
    cmds.put({"op": "quit"})
threading.Thread(target=reader, daemon=True).start()
deferred = []         # commands for later jobs that arrived while a turn was running

def next_cmd(timeout):
    if deferred: return deferred.pop(0)
    try: return cmds.get(timeout=timeout)
    except queue.Empty: return None

def stale(c):
    """A cancel arrived after this command was sent: it must not play."""
    with gen_lock: return c.get("gen", 0) != generation

def busy():
    """Real work is waiting (used to interrupt warm-ups and background renders)."""
    return bool(deferred) or not cmds.empty()

# ---- a turn ----
prepared = False      # s.begin() done and the initial padding steps already run: a new turn starts 2 steps ahead
def prepare():
    global prepared
    s.begin()
    while s.offset < s.machine.initial_padding: s.step()
    prepared = True

def send_words(job, pending, upto_frame, pos):
    """WORD frames for the words whose audio starts at or before decoded frame `upto_frame` (job sample position `pos`)."""
    while pending and pending[0][1] <= upto_frame:
        w, i = pending.pop(0)
        off = max(0, pos + max(0, (i - upto_frame) * FR) - SHIFT)
        send(b"WORD", job, struct.pack("<I", off) + w.encode("utf-8"))

def play_cached(c):
    job, key = c.get("id", 0), c.get("key", "")
    item = cached.get(key)
    if item is None and key in PHRASES:
        pcm, words = s.render(PHRASES[key])
        global prepared; prepared = False
        if pcm is not None: store(key, PHRASES[key], pcm, words, True); item = cached[key]
    if item is not None and not stale(c):
        pcm, words, _ = item
        for w, off in words: send(b"WORD", job, struct.pack("<I", int(off)) + w.encode("utf-8"))
        send(b"PCM ", job, pcm.astype("<f4").tobytes())
    send(b"END ", job)

def serve_turn(first):
    """One turn: first command is feed/speak; keeps stepping until end + done or cancel."""
    global prepared
    job = first.get("id", 0)
    t_first_text = time.time()
    if not prepared: prepare()
    prepared = False
    pending_words = []; nwords = 0; t_words = None
    sent = 0; pos = 0; t_play = None; audible = False; idle_sent = False
    full_times = []; last_stat = time.time(); first_ms = 0.0
    def handle(c):
        op = c.get("op")
        if op in ("feed", "speak", "end") and c.get("id", job) != job: deferred.append(c); return
        if op == "feed": s.feed(c.get("text", ""))
        elif op == "speak": s.feed(c.get("text", "") + " "); s.end()
        elif op == "end": s.end()
        elif op in ("phrase", "render", "warm", "voice"): deferred.append(c)
        elif op == "quit": deferred.append(c)
    handle(first)
    cancelled = lambda: stale(first)
    while not s.done:
        if cancelled(): break
        try:
            while True: handle(cmds.get_nowait())
        except queue.Empty: pass
        if cancelled(): break
        st = s.state
        starting = s.last_word_step is None or idle_sent
        if st.entries and t_words is None: t_words = time.time()
        if not st.entries: t_words = None if starting else t_words
        if starting and not s.machine.closed and not st.queued and \
                (not st.entries or (len(st.entries) < 3 and time.time() - t_words < HOLD)):
            time.sleep(0.004); continue            # (re)starting: wait for a little lookahead, keeping the cheap steps for it
        if s.waiting:
            if not idle_sent and audible:
                send(b"IDLE", job); idle_sent = True
            if idle_sent or not audible:
                time.sleep(0.004); continue        # nothing to say yet: do not generate silence, wait for text
        if t_play is not None and not idle_sent and sent * 0.08 > time.time() - t_play + LEAD:
            time.sleep(0.003); continue            # stay at most LEAD seconds ahead of the playback clock
        cheap = s.cheap
        t0 = time.perf_counter(); pcm = s.step(); dt = time.perf_counter() - t0
        if not cheap: full_times.append(dt)
        while len(s.words) > nwords: pending_words.append(s.words[nwords]); nwords += 1
        if pcm is None: continue
        i = s.decoded - 1
        loud = float(np.abs(pcm).max()) > 0.01
        if not audible and not loud:
            continue                               # leading silence before the first word is not sent
        if idle_sent:
            if not loud: continue                  # silence while resuming after a wait for text: the wait was the pause
            idle_sent = False; t_play = time.time() - sent * 0.08   # playback clock restarts from here
        if not audible:
            audible = True; t_play = time.time(); first_ms = (time.time() - t_first_text) * 1000
        send_words(job, pending_words, i, pos)
        send(b"PCM ", job, pcm.astype("<f4").tobytes()); sent += 1; pos += len(pcm)
        now = time.time()
        if first_ms or (now - last_stat > 1.0 and len(full_times) >= 6):
            ft = full_times[-12:] or [0.0]
            send(b"STAT", job, struct.pack("<fff", float(np.mean(ft)) / 0.08, max(ft) * 1000, first_ms))
            first_ms = 0.0; last_stat = now
    was_cancel = cancelled()
    if not was_cancel: send_words(job, pending_words, 1 << 30, pos)
    send(b"END ", job)
    if full_times:
        log(f"job {job}: {'cancelled' if was_cancel else 'done'}, {sent * 0.08:.1f} s audio, rtf {np.mean(full_times) / 0.08:.2f}, "
            f"slowest step {max(full_times) * 1000:.0f} ms, gpu peak {_peak() / 1e9:.2f} GB")

# ---- main loop ----
last_active = time.time(); warms = 0; todo_phrases = [k for k in PHRASES if k not in cached] if env("TANDEM_KY_PHRASES", "1") == "1" else []
prepare()
while True:
    c = next_cmd(0.25)
    if c is None:
        if todo_phrases:                           # background pre-render, abandoned (and retried later) if real work arrives
            key = todo_phrases[0]
            pcm, words = s.render(PHRASES[key], abort=busy); prepared = False
            if pcm is not None: store(key, PHRASES[key], pcm, words, True); todo_phrases.pop(0); log("phrase cached:", key)
            if not busy(): prepare()
        elif time.time() - last_active > WARM_AFTER and warms < 10:
            s.render("Okay.", abort=busy); prepare()           # keep the GPU kernels and caches hot while idle (bounded)
            warms += 1; last_active = time.time() - WARM_AFTER + 60
        elif not prepared: prepare()
        continue
    op = c.get("op")
    if op == "quit": break
    if op != "warm": last_active = time.time(); warms = 0
    if op == "cancel": continue
    if op in ("feed", "speak", "phrase") and stale(c):
        send(b"END ", c.get("id", 0)); continue    # cancelled before it started
    if op == "voice":
        try: s.set_voice(c["name"]); load_disk(); todo_phrases = [k for k in PHRASES if k not in cached]; prepared = False
        except Exception as e: log("voice error", e)
    elif op in ("feed", "speak"):
        serve_turn(c)
    elif op == "end":
        send(b"END ", c.get("id", 0))              # end of a turn that never got text (or was cancelled already)
    elif op == "phrase":
        play_cached(c)
    elif op == "render":
        pcm, words = s.render(c.get("text", "")); prepared = False
        if pcm is not None: store(c.get("key", ""), c.get("text", ""), pcm, words, False)
        send(b"END ", c.get("id", 0))
    elif op == "warm":
        if not prepared: prepare()
        else:                                      # a few real steps keep the GPU clocks up; state stays prepared
            s.begin(); prepare()
        send(b"END ", c.get("id", 0))
