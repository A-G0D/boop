"""Warm streaming voice server for Tandem: text in, the user's cloned voice out, as it is generated.

Protocol (binary, little-endian) on stdout: 4-byte kind, u32 job id, u32 length, payload.
  kind 'RDY ' server is ready                kind 'PCM ' float32 mono samples at the model's rate
  kind 'END ' job finished (or cancelled)    kind 'RATE' payload = u32 sample rate (sent once)
Commands on stdin, one JSON object per line:  {"op":"speak","id":1,"text":"..."}  {"op":"cancel"}
  {"op":"render","id":2,"key":"k","text":"..."} (store in cache, reply END)  {"op":"phrase","id":3,"key":"k"} (play cached)
"""
import sys, os, re, json, struct, threading, queue, time
import numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "core"))
import boop_config
try:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import prosody
except Exception:          # without Praat the voice still works, only the question rise is skipped
    prosody = None
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
import mlx.core as mx
from mlx_audio.tts.utils import load_model

HERE = os.path.dirname(os.path.abspath(__file__))
SUPPORT = boop_config.support_dir()
VOICE = os.environ.get("TANDEM_VOICE", "kokoro:af_heart")   # kokoro:<voice> | qwen:<speaker> | clone
SPEED = float(os.environ.get("TANDEM_TTS_SPEED", "1.25"))
INSTRUCT = os.environ.get("TANDEM_TTS_INSTRUCT", "")   # style prompts made Qwen giggle and ham it up; the plain voice is the professional one
TEMP = float(os.environ.get("TANDEM_TTS_TEMP", "0.5"))
# ONE pace setting (TANDEM_TTS_SPEED, the menu's speed): Kokoro applies it natively; Qwen ignores its speed argument, so the
# same factor is applied as a pitch-preserving time-stretch on every streamed segment of every piece (first and later alike).
STRETCH = float(os.environ.get("TANDEM_TTS_STRETCH", "") or SPEED)
STREAM_RTF = float(os.environ.get("TANDEM_TTS_STREAM_RTF", "0.7"))   # stream later pieces only while generation is faster than this
WARM_AFTER = float(os.environ.get("TANDEM_TTS_WARM_AFTER", "90"))    # seconds idle before a dummy generation keeps the model hot
CLONE_REPO = "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit"
CUSTOM_REPO = "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit"
KOKORO_REPO = "mlx-community/Kokoro-82M-bf16"
REF = os.environ.get("TANDEM_TTS_REF", str(SUPPORT / "voice" / "reference.wav"))
REF_TEXT = os.environ.get("TANDEM_TTS_REF_TEXT",
    "Hello, this is a voice sample for a local speech system. I can speak slowly, clearly, and naturally. "
    "Today the schedule is full. A meeting at 9,")

mx.set_memory_limit(16 * 1024**3)
out = sys.stdout.buffer
sys.stdout = sys.stderr      # libraries print progress text; keep stdout for the binary protocol only
def send(kind: bytes, job: int, payload: bytes = b""):
    out.write(struct.pack("<4sII", kind, job, len(payload)) + payload); out.flush()

kind, _, name = VOICE.partition(":")
if kind == "kokoro":
    model = load_model(KOKORO_REPO)
    lang = "b" if name.startswith("b") else "a"
    def speak(text):
        for r in model.generate(text=text, voice=name or "af_heart", speed=SPEED, lang_code=lang):
            yield np.asarray(r.audio, dtype=np.float32)
elif kind == "flow":
    # Qwen3-TTS CustomVoice at its own pace ("flow:aiden"). Measured (ttsres/, Oct 2026): the per-segment 1.25x Praat stretch
    # plus 45 ms gap squeezing is what made the "qwen" voice choppy (UTMOS 4.34 raw -> 4.01 after the chain, word-onset
    # loudness jump 1.25 -> 2.72 dB), and the "ryan" speaker itself is slow (2.6 words/s) and unstable (spontaneous laughs,
    # garbled short phrases). "aiden" talks at ~3.6 words/s natively, so here nothing is stretched and only long pauses are capped.
    model = load_model(CUSTOM_REPO)
    FLOW_TEMP = float(os.environ.get("TANDEM_FLOW_TEMP", "0.6"))
    # 2 codec frames per chunk: ~70 ms to the first chunk and a cancel is seen within ~80 ms, at the same RTF (~0.37) as 0.4
    FLOW_INTERVAL = float(os.environ.get("TANDEM_FLOW_INTERVAL", "0.16"))
    def speak(text):
        for r in model.generate(text=text, voice=name or "aiden", stream=True, streaming_interval=FLOW_INTERVAL,
                                lang_code="english", temperature=FLOW_TEMP):
            yield np.asarray(r.audio, dtype=np.float32)
elif kind == "qwen":
    model = load_model(CUSTOM_REPO)
    def speak(text):
        for r in model.generate(text=text, voice=name or "serena", stream=True, streaming_interval=0.4,
                                lang_code="english", speed=SPEED, temperature=TEMP, **({"instruct": INSTRUCT} if INSTRUCT else {})):
            yield np.asarray(r.audio, dtype=np.float32)
else:   # the user's cloned voice
    model = load_model(CLONE_REPO)
    def speak(text):
        for r in model.generate(text=text, ref_audio=REF, ref_text=REF_TEXT, stream=True, streaming_interval=0.4,
                                speed=max(SPEED, 1.15)):
            yield np.asarray(r.audio, dtype=np.float32)

send(b"RATE", 0, struct.pack("<I", int(model.sample_rate)))
SR = int(model.sample_rate)
_raw_speak = speak

# Boundary pauses. Total audible gap at a piece boundary = this pause + the next piece's ~15 ms lead. Targets:
# sentence end <= 250 ms, comma <= 120 ms, a cut inside a clause adds nothing. Measured with a gap bench (archived outside this repo).
GAP_MS = {"ellipsis": 330, "sentence": 235, "comma": 110, "other": 18}
LEAD_MS = 15
def _pause_ms(text):
    t = text.strip()
    if t.endswith(("...", "…")): k = "ellipsis"
    elif t[-1:] in ".!?": k = "sentence"
    elif t[-1:] in ",;:": k = "comma"
    else: k = "other"
    return max(0, GAP_MS[k] - LEAD_MS - 3)

class Shaper:
    """Streaming silence shaping. TTS engines leave breath pauses in odd places (Kokoro: ~380 ms after 7 words
    with no comma; Qwen: scattered 100-200 ms). Real inter-word gaps are 20-60 ms, so: gaps under 60 ms are kept
    as they are; the piece's text allows as many longer pauses as it has commas/semicolons/dashes (up to 150 ms);
    every other longer gap is squeezed to 45 ms. Leading and trailing silence is dropped (the caller adds the pause)."""
    def __init__(self, text):
        self.budget = len(re.findall(r"[,;:—]|\s-\s", text)) + max(0, len(re.findall(r"[.!?](?:\s|$)", text)) - 1)
        self.started = False; self.peak = 0.0; self.pend = []; self.carry = np.zeros(0, np.float32)
        self.lead = int(LEAD_MS / 1000 * SR)

    # (keep verbatim below, punctuation pause cap, squeeze others to); "flow" keeps the engine's own phrasing and only caps
    # hesitations, because squeezing every 60-100 ms phrase gap to 45 ms is what made speech sound clipped word by word.
    KEEP, PUNCT, SQUEEZE = (0.17, 0.26, 0.15) if kind == "flow" else (0.06, 0.15, 0.045)
    def _gap(self, n):
        ms = n / SR * 1000
        if ms < self.KEEP * 1000: return n
        if ms >= 100 and self.budget > 0:
            self.budget -= 1
            return int(min(ms, self.PUNCT * 1000) / 1000 * SR)
        return int(self.SQUEEZE * SR)

    def feed(self, a):
        """Quiet stretches are found on a 3 ms peak envelope (never per sample: a waveform crosses zero all the
        time, and zeroing low samples is a noise gate that makes speech crackle). Speech is passed through untouched;
        only the quiet stretch between sounds is shortened, using its own samples."""
        if len(self.carry): a = np.concatenate([self.carry, a])
        F = max(1, int(0.003 * SR)); n = len(a) // F * F
        self.carry = a[n:]
        a = a[:n]
        if n == 0: return None
        self.peak = max(self.peak, float(np.max(np.abs(a))))
        env = np.abs(a).reshape(-1, F).max(axis=1)
        quiet = env < max(0.006, 0.03 * self.peak)
        out = []; i = 0; nf = len(quiet)
        while i < nf:
            j = i
            while j < nf and quiet[j] == quiet[i]: j += 1
            seg = a[i * F:j * F]
            if quiet[i]:
                self.pend.append(seg)
            else:
                if self.pend:
                    out.append(self._shape(np.concatenate(self.pend))); self.pend = []
                self.started = True
                out.append(seg)
            i = j
        return np.concatenate(out) if out else None

    def _shape(self, q):
        """The quiet run q between two sounds, shortened to what the text allows (kept verbatim when short)."""
        if not self.started: return q[-self.lead:]
        target = self._gap(len(q))
        if target >= len(q): return q
        h = target // 2; t = target - h; x = max(1, int((0.010 if kind == "flow" else 0.004) * SR))
        head, tail = q[:h].copy(), q[len(q) - t:].copy()
        if len(head) > x: head[-x:] *= np.linspace(1, 0, x, dtype=np.float32)
        if len(tail) > x: tail[:x] *= np.linspace(0, 1, x, dtype=np.float32)
        return np.concatenate([head, tail])

def _stretch(a, factor):
    """Speed up speech without changing pitch (Praat overlap-add). ~5-10 ms for a 0.5 s segment."""
    if prosody is None or factor <= 1.02 or len(a) < int(0.12 * SR): return a
    try:
        import parselmouth
        from parselmouth.praat import call
        snd = parselmouth.Sound(a.astype(np.float64), sampling_frequency=SR)
        return call(snd, "Lengthen (overlap-add)", 75, 450, 1.0 / factor).values[0].astype(np.float32)
    except Exception:
        return a

XF = int(0.006 * SR)      # 6 ms equal-power crossfade at every internal join
def _xfade(a_tail, b_head):
    n = min(len(a_tail), len(b_head))
    t = np.linspace(0, np.pi / 2, n, dtype=np.float32)
    return a_tail[-n:] * np.cos(t) + b_head[:n] * np.sin(t)

class Stretcher:
    """Streaming version of the pace stretch: speech is cut at quiet word gaps (>= 15 ms below 3% of the peak), each
    piece of at least 0.22 s is time-stretched on its own, and neighbours are joined with a 6 ms crossfade. Cutting
    inside silence is what makes per-chunk stretching click-free and gives the same pace as stretching a whole piece."""
    MIN = int(0.15 * SR); FORCE = int(0.22 * SR); HARD = int(0.6 * SR)
    def __init__(self, factor): self.f = factor; self.buf = np.zeros(0, np.float32); self.held = None
    def _join(self, seg, final=False):
        seg = _stretch(seg, self.f)
        if self.held is not None and len(seg) > XF:
            seg = np.concatenate([_xfade(self.held, seg[:XF]), seg[XF:]])
        elif self.held is not None:
            seg = np.concatenate([self.held, seg])
        self.held = None
        if final or len(seg) <= 2 * XF: return seg
        self.held = seg[-XF:].copy()
        return seg[:-XF]
    def feed(self, a, peak):
        if a is not None and len(a): self.buf = np.concatenate([self.buf, a])
        F = max(1, int(0.003 * SR)); n = len(self.buf) // F * F
        if n < self.MIN + 6 * F: return None
        env = np.abs(self.buf[:n]).reshape(-1, F).max(axis=1)
        q = env < max(0.006, 0.03 * peak)
        edges = np.flatnonzero(np.diff(np.concatenate([[0], q.astype(np.int8), [0]])))
        cut = None
        for s, e in zip(edges[0::2], edges[1::2]):
            if e - s >= 5 and (s + e) // 2 * F >= self.MIN: cut = (s + e) // 2 * F
        if cut is None and n >= self.FORCE:
            # no real pause in sight: cut at the quietest point (a word edge, a stop closure) so audio is not held back
            sm = np.convolve(env, np.ones(3, np.float32) / 3, mode="same")
            lo = self.MIN // F; hi = n // F - 2
            if hi > lo:
                k = lo + int(np.argmin(sm[lo:hi]))
                if sm[k] < 0.18 * peak or n >= self.HARD: cut = k * F
        if cut is None: return None
        seg, self.buf = self.buf[:cut], self.buf[cut:]
        return self._join(seg)
    def flush(self):
        seg, self.buf = self.buf, np.zeros(0, np.float32)
        out = self._join(seg, final=True) if len(seg) else None
        if self.held is not None:        # nothing followed: emit the held tail
            out = self.held if out is None else np.concatenate([out, self.held])
            self.held = None
        return out

class Post:
    """Everything between the raw engine chunks and the wire: silence shaping, pace stretch, question rise (holds back the
    last 0.8 s of a question only), a 4 ms fade-in at the start and a fade-out at the end so pieces join without clicks."""
    def __init__(self, text, stretch):
        self.sh = Shaper(text)
        # flow: no pace stretch unless TANDEM_TTS_STRETCH is set explicitly (stretching is what broke the qwen voice's flow)
        use_st = kind == "qwen" or (kind == "flow" and os.environ.get("TANDEM_TTS_STRETCH"))
        self.st = Stretcher(stretch) if (use_st and prosody and stretch > 1.02) else None
        self.target = prosody.question_target_semitones(text) if prosody else None
        # Kokoro renders whole segments at once, so a longer question tail costs no latency and gives the rise enough context
        self.q_tail = 1.0 if kind == "kokoro" else 0.65
        self.hold = int((self.q_tail if self.target is not None else 0.07) * SR)
        self.buf = np.zeros(0, np.float32); self.faded = False
    def _emit(self, o):
        if o is None or not len(o): return None
        if not self.faded:
            o = o.copy(); n = min(len(o), int(0.004 * SR)); o[:n] *= np.linspace(0, 1, n, dtype=np.float32); self.faded = True
        self.buf = np.concatenate([self.buf, o])
        if len(self.buf) > self.hold:
            r = self.buf[:-self.hold]; self.buf = self.buf[-self.hold:]; return r
        return None
    def push(self, raw):
        o = self.sh.feed(np.asarray(raw, dtype=np.float32))
        if o is None or not len(o): return None
        if self.st: o = self.st.feed(o, self.sh.peak)
        return self._emit(o)
    def finish(self):
        parts = []
        if self.st:
            r = self._emit(self.st.flush())
            if r is not None: parts.append(r)
        tail = self.buf; self.buf = np.zeros(0, np.float32)
        if self.target is not None and len(tail): tail = prosody.add_question_rise(tail, SR, self.target, tail_s=self.q_tail)
        if len(tail):                    # drop a faint decay at the very end (below -38 dB) so the pause is the one we chose
            # flow keeps the soft word ending (final s/f/breathy release) and fades it out instead of cutting it
            thr, keep_s, fade_s = (0.005, 0.030, 0.020) if kind == "flow" else (0.012, 0.008, 0.005)
            f = max(1, int(0.002 * SR)); m = len(tail) // f * f
            hot = np.flatnonzero(np.abs(tail[len(tail) - m:]).reshape(-1, f).max(axis=1) >= thr) if m else []
            if len(hot): tail = tail[:min(len(tail), (len(tail) - m) + (hot[-1] + 1) * f + int(keep_s * SR))]
            tail = tail.copy(); n = min(len(tail), int(fade_s * SR)); tail[-n:] *= np.linspace(1, 0, n, dtype=np.float32)
            parts.append(tail)
        return np.concatenate(parts) if parts else None

def render_audio(text):
    """Whole piece at once, no trailing pause (cache renders)."""
    p = Post(text, STRETCH); parts = []
    for a in _raw_speak(text):
        r = p.push(a)
        if r is not None: parts.append(r)
    r = p.finish()
    if r is not None: parts.append(r)
    return np.concatenate(parts).astype(np.float32) if parts else None

def speak_batch(text):
    a = render_audio(text)
    if a is None: return
    yield a
    yield np.zeros(int(_pause_ms(text) / 1000 * SR), dtype=np.float32)


# Short phrases are rendered once and kept on disk, so Tandem can say them instantly.
PHRASES = {
    "checking": "Checking.", "looking": "Looking into it.", "moment": "One moment.",
    "let_me_check": "Let me check.", "let_me_see": "Let me see.", "thinking": "Thinking about that.",
    "catch": "I didn't quite catch that.", "sample": "This is how I sound.", "still": "Still working on it.",
    "one_sec": "One sec.", "okay": "Okay.", "got_it": "Got it.", "on_it": "On it.",   # micro-acks (cache only; wiring is the turn-taking agent's)
}
slug = VOICE.replace(":", "-").replace("/", "_") + "-s%.2f" % SPEED
CACHE = os.path.join(str(SUPPORT / "voice-cache"), slug)
os.makedirs(CACHE, exist_ok=True)
cached = {}          # key -> (audio, pause_ms to add after it when something follows)
for key, text in PHRASES.items():
    path = os.path.join(CACHE, key + ".npy")
    if not os.path.exists(path):
        audio = np.concatenate([x for x in speak_batch(text)]) if text else np.zeros(1, np.float32)
        np.save(path, audio.astype(np.float32))
    cached[key] = (np.load(path), 0)      # disk phrases carry their own trailing pause

for _ in range(2): render_audio("Ready.")                    # compile kernels so the first real sentence is fast
render_audio("Okay, that sounds good to me, let me check.")  # and a longer shape
send(b"RDY ", 0)

class Clock:
    """Estimates when the player runs dry (assuming it consumes in real time) so the pause between pieces is the
    punctuation's pause minus whatever dead air already happened because the next piece was late: gaps never add up."""
    def __init__(self): self.reset()
    def reset(self): self.end = None; self.pending = 0.0
    def lead_ms(self):
        now = time.monotonic()
        if self.end is None or now - self.end > 1.5: return 0
        return max(0.0, self.pending - max(0.0, now - self.end) * 1000)
    def sent(self, n):
        now = time.monotonic(); self.end = max(self.end or now, now) + n / SR

jobs: "queue.Queue[dict]" = queue.Queue()
generation = 0
lock = threading.Lock()

def reader():
    global generation
    for line in sys.stdin:
        try: msg = json.loads(line)
        except Exception: continue
        op = msg.get("op")
        if op == "cancel":
            with lock: generation += 1
        elif op in ("speak", "phrase", "render", "warm"):
            with lock: g = generation
            jobs.put({"id": msg.get("id", 0), "text": msg.get("text", ""), "key": msg.get("key"), "gen": g, "op": op})
    jobs.put(None)

threading.Thread(target=reader, daemon=True).start()
clock = Clock(); seen_gen = 0; ema_rtf = 0.3; last_active = time.monotonic(); warms = 0
def cancelled(job):
    with lock: return job["gen"] != generation

def send_pcm(job, a, lead):
    """a (float32) goes out, preceded by `lead` ms of silence when this is the first audio of a piece."""
    if lead > 1: 
        n = int(lead / 1000 * SR); send(b"SIL ", job["id"], struct.pack("<I", n)); clock.sent(n)
    send(b"PCM ", job["id"], a.tobytes()); clock.sent(len(a))

while True:                              # generation stays on this thread (MLX streams are per-thread)
    try: job = jobs.get(timeout=5)
    except queue.Empty:
        if time.monotonic() - last_active > WARM_AFTER and warms < 6:   # keep the model hot while idle (bounded)
            for _ in _raw_speak("Okay."): pass
            warms += 1; last_active = time.monotonic() - WARM_AFTER + 60   # next one in ~60 s
        continue
    if job is None: break
    last_active = time.monotonic(); warms = 0
    with lock: g_now = generation
    if g_now != seen_gen: clock.reset(); seen_gen = g_now
    op = job["op"]
    if op == "warm":
        if not cancelled(job):
            for _ in _raw_speak("Okay."): pass
        send(b"END ", job["id"]); continue
    if op == "render":                   # synthesize into the cache, play later via phrase
        a = render_audio(job["text"])
        if a is not None: cached[job["key"]] = (a, _pause_ms(job["text"]))
        send(b"END ", job["id"]); continue
    if cancelled(job):
        send(b"END ", job["id"]); continue
    if op == "phrase" or job.get("key"):
        item = cached.get(job["key"])
        if item is not None:
            send_pcm(job, item[0], clock.lead_ms()); clock.pending = item[1]
        send(b"END ", job["id"]); continue
    # speak: EVERY piece streams (first audio ~150-250 ms) while generation is faster than STREAM_RTF; if the engine is
    # slower than that (contention) later pieces are generated whole instead so playback does not stutter inside a piece.
    text = job["text"]; first_of_run = clock.end is None or time.monotonic() - clock.end > 1.5
    streaming = first_of_run or ema_rtf < STREAM_RTF
    post = Post(text, STRETCH); t0 = time.monotonic(); t_first = None; sent_n = 0; held = []; started = False; dead = False
    def emit_audio(a):
        global sent_n, t_first, started
        if a is None or not len(a): return
        if t_first is None: t_first = time.monotonic() - t0
        if streaming:
            send_pcm(job, a, 0 if started else clock.lead_ms())
        else: held.append(a)
        started = True; sent_n += len(a)
    for chunk in _raw_speak(text):
        if cancelled(job): dead = True; break
        emit_audio(post.push(chunk))
    if not dead:
        emit_audio(post.finish())
        if held: send_pcm(job, np.concatenate(held), clock.lead_ms())
        if started: clock.pending = _pause_ms(text)
        dur = sent_n / SR
        if dur > 0.5:
            gen_s = time.monotonic() - t0
            ema_rtf = 0.5 * ema_rtf + 0.5 * (gen_s / dur)
            print(f"job {job['id']}: first pcm {1000 * (t_first or 0):.0f} ms, gen {gen_s * 1000:.0f} ms for {dur:.2f} s audio (rtf {gen_s / dur:.2f}, ema {ema_rtf:.2f}) {'stream' if streaming else 'whole'}", file=sys.stderr, flush=True)
    send(b"END ", job["id"])
