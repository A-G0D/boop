"""Portable CPU-only voice stack: Silero VAD, Moonshine tiny ASR, Kokoro int8 / Piper TTS (all ONNX Runtime, VAD/ASR/Piper through
sherpa-onnx) and the local ONNX decider. Clean module interface; no GPU/CoreML provider is ever requested.

    import voice_pipeline as vp
    vp.force_cpu_threads(4); vp.start_watchdog(1536)          # call BEFORE creating models
    vad, asr, tts, dec = vp.Vad(), vp.Asr(), vp.Tts("piper"), vp.Decider()
"""
import os, sys, time, json, threading
M = os.path.expanduser(os.environ.get("VP_MODELS", "./models/portable")) + "/"
THREADS = 1


def force_cpu_threads(n):
    global THREADS
    THREADS = n
    for v in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "VECLIB_MAXIMUM_THREADS", "MKL_NUM_THREADS", "NUMEXPR_NUM_THREADS"):
        os.environ[v] = str(n)


def start_watchdog(cap_mb=1536, poll=0.02):
    """macOS ignores RLIMIT_AS, so poll RSS and hard-kill (exit 9) above cap_mb. Running peak is in the returned dict."""
    import psutil
    p = psutil.Process(); st = {"peak_mb": 0.0}

    def run():
        while True:
            r = p.memory_info().rss / 1048576
            st["peak_mb"] = max(st["peak_mb"], r)
            if r > cap_mb:
                print(f"WATCHDOG: RSS {r:.0f} MB > cap {cap_mb} MB, killing", flush=True); os._exit(9)
            time.sleep(poll)
    threading.Thread(target=run, daemon=True).start()
    return st


def _sess_opts():
    import onnxruntime as ort
    o = ort.SessionOptions(); o.intra_op_num_threads = THREADS; o.inter_op_num_threads = 1
    o.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
    # lean memory: no arena / mem-pattern cache, initializers on the plain allocator (cut decider RSS ~700 -> ~480 MB, same speed)
    o.enable_cpu_mem_arena = False; o.enable_mem_pattern = False
    o.add_session_config_entry("session.use_device_allocator_for_initializers", "1")
    return o


class Vad:
    """Silero v5 via sherpa-onnx. accept(frame of 512 samples) -> list of finished speech segments (float32, 16 kHz)."""
    def __init__(self, threshold=0.5, min_silence=0.4):
        import sherpa_onnx as so
        c = so.VadModelConfig(); c.silero_vad.model = M + "silero_vad.onnx"; c.silero_vad.threshold = threshold
        c.silero_vad.min_silence_duration = min_silence; c.sample_rate = 16000; c.num_threads = THREADS
        self.v = so.VoiceActivityDetector(c, buffer_size_in_seconds=30)

    def _drain(self):
        out = []
        while not self.v.empty():
            out.append(self.v.front.samples); self.v.pop()
        return out

    def accept(self, frame):
        self.v.accept_waveform(frame); return self._drain()

    def flush(self):
        self.v.flush(); return self._drain()


class Asr:
    """Moonshine tiny int8 via sherpa-onnx (offline, per VAD segment)."""
    def __init__(self):
        import sherpa_onnx as so
        d = M + "sherpa-onnx-moonshine-tiny-en-int8/"
        self.r = so.OfflineRecognizer.from_moonshine(preprocessor=d + "preprocess.onnx", encoder=d + "encode.int8.onnx",
            uncached_decoder=d + "uncached_decode.int8.onnx", cached_decoder=d + "cached_decode.int8.onnx",
            tokens=d + "tokens.txt", num_threads=THREADS)

    def transcribe(self, samples, sr=16000):
        s = self.r.create_stream(); s.accept_waveform(sr, samples); self.r.decode_stream(s)
        return s.result.text.strip()


class Tts:
    """kind = 'kokoro' (kokoro-onnx on ONNX Runtime CPU, int8) or 'piper' (sherpa-onnx VITS, amy-low). synth(text) -> (float32, sr)."""
    def __init__(self, kind="piper", voice="af_heart"):
        import numpy as np
        self.np, self.kind, self.voice = np, kind, voice
        pd = M + "vits-piper-en_US-amy-low/"
        if kind == "kokoro":
            import onnxruntime as ort
            os.environ.setdefault("ESPEAK_DATA_PATH", pd + "espeak-ng-data")
            from kokoro_onnx import Kokoro
            sess = ort.InferenceSession(M + "kokoro-v1.0.int8.onnx", _sess_opts(), providers=["CPUExecutionProvider"])
            self.k = Kokoro.from_session(sess, M + "voices-v1.0.bin")
        else:
            import sherpa_onnx as so
            self.t = so.OfflineTts(so.OfflineTtsConfig(model=so.OfflineTtsModelConfig(vits=so.OfflineTtsVitsModelConfig(
                model=pd + "en_US-amy-low.onnx", tokens=pd + "tokens.txt", data_dir=pd + "espeak-ng-data"),
                num_threads=THREADS, provider="cpu")))

    def synth(self, text):
        if self.kind == "kokoro":
            a, sr = self.k.create(text, voice=self.voice, speed=1.0, lang="en-us")
            return self.np.asarray(a, self.np.float32), sr
        g = self.t.generate(text)
        return self.np.array(g.samples, self.np.float32), g.sample_rate


class Decider:
    """Frozen Qwen3-0.6B trunk (ONNX, one prefill, no decoding) + six heads (ONNX). decide(state) -> {head: {option: prob}}.
    Same maths as tools/decider/backends.py Student. Embedding lookup is an mmap'd fp16 table outside the graph."""
    def __init__(self, trunk="trunk.int8.onnx"):
        import numpy as np, onnxruntime as ort
        from tokenizers import Tokenizer
        d = M + "decider/"; self.np = np
        self.trunk = ort.InferenceSession(d + trunk, _sess_opts(), providers=["CPUExecutionProvider"])
        self.heads = ort.InferenceSession(d + "heads.onnx", _sess_opts(), providers=["CPUExecutionProvider"])
        self.emb = np.load(d + "embed.fp16.npy", mmap_mode="r")
        self.tok = Tokenizer.from_file(d + "tokenizer.json")
        self.meta = json.load(open(d + "heads_meta.json"))["heads"]

    @staticmethod
    def text(state):
        return f"<|im_start|>user\nThe user is speaking to a voice assistant. Words so far: {state}<|im_end|>\n<|im_start|>assistant\nDecision:"

    def decide(self, state):
        np = self.np
        ids = self.tok.encode(self.text(state), add_special_tokens=False).ids
        e = np.asarray(self.emb[ids], np.float32)[None]
        f = self.trunk.run(None, {"inputs_embeds": e})[0]
        outs = self.heads.run(None, {"features": f})
        return {q: dict(zip(self.meta[q]["options"], map(float, o))) for q, o in zip(self.meta, outs)}
