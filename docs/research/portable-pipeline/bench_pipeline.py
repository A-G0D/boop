"""CPU-only whole-stack measurement in ONE process (VAD + Moonshine + TTS + decider all resident), RSS watchdog active.
usage: bench_pipeline.py THREADS TTS(piper|kokoro) [CAP_MB=1536] [TRUNK=trunk.nb8.onnx]   -> one JSON line (also appended to results_pipeline.jsonl)
Stress mode: STRESS=1 loads a 1.6 GB blob to prove the watchdog kills the process (exit 9)."""
import sys, os, time, json, resource, glob
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import voice_pipeline as vp
th, kind = int(sys.argv[1]), sys.argv[2]
cap = int(sys.argv[3]) if len(sys.argv) > 3 else 1536
trunk = sys.argv[4] if len(sys.argv) > 4 else "trunk.nb8.onnx"
vp.force_cpu_threads(th); wd = vp.start_watchdog(cap)
import numpy as np, soundfile as sf, psutil
proc = psutil.Process(); cur = lambda: round(proc.memory_info().rss / 1048576)
peak = lambda: round(max(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1048576, wd["peak_mb"]))
out = dict(threads=th, tts=kind, trunk=trunk, cap_mb=cap, rss_import_mb=cur()); pct = lambda a, p: float(np.percentile(a, p))

t = time.perf_counter(); vad = vp.Vad(); out["load_vad_s"] = round(time.perf_counter() - t, 3); out["rss_after_vad_mb"] = cur()
t = time.perf_counter(); asr = vp.Asr(); out["load_asr_s"] = round(time.perf_counter() - t, 3); out["rss_after_asr_mb"] = cur()
t = time.perf_counter(); tts = vp.Tts(kind); out["load_tts_s"] = round(time.perf_counter() - t, 3); out["rss_after_tts_mb"] = cur()
t = time.perf_counter(); dec = vp.Decider(trunk); out["load_decider_s"] = round(time.perf_counter() - t, 3); out["rss_after_decider_load_mb"] = cur()
if os.environ.get("STRESS"):
    blob = [np.ones(50_000_000, np.float64) for _ in range(5)]; time.sleep(1); print("NOT KILLED"); sys.exit(1)

wavs = [w for w in sorted(glob.glob(vp.M + "sherpa-onnx-moonshine-tiny-en-int8/test_wavs/*.wav")) if sf.info(w).samplerate == 16000]
def load(p):
    a, sr = sf.read(p, dtype="float32"); a = a if a.ndim == 1 else a[:, 0]; return a
# warm-ups
tts.synth("Warm up."); dec.decide("warm up"); asr.transcribe(load(wavs[0])[:16000])
out["rss_after_warm_mb"] = cur()

# --- VAD: stream 32 ms frames over all test audio + silence
audio = np.concatenate([np.concatenate([load(w), np.zeros(16000, np.float32)]) for w in wavs])
lat = []; segs = []
t0 = time.perf_counter()
for i in range(0, len(audio) - 512, 512):
    a = time.perf_counter(); segs += vad.accept(audio[i:i + 512]); lat.append(time.perf_counter() - a)
vt = time.perf_counter() - t0; segs += vad.flush()
out["vad"] = dict(rtf=round(vt / (len(audio) / 16000), 4), frame_ms_p50=round(pct(lat, 50) * 1e3, 3), frame_ms_p99=round(pct(lat, 99) * 1e3, 3), segments=len(segs))

# --- ASR on each file (2nd pass timed)
tot = el = 0; texts = []
for rep in range(2):
    for w in wavs:
        a = load(w); a0 = time.perf_counter(); txt = asr.transcribe(a); dt = time.perf_counter() - a0
        if rep: tot += len(a) / 16000; el += dt; texts.append(txt[:60])
out["asr"] = dict(rtf=round(el / tot, 4), audio_s=round(tot, 1), sample=texts[0])

# --- TTS RTF + first-audio latency (whole first sentence/clause, no streaming)
sents = ["Sure, I can do that for you.", "I found three files that match, and the newest one was edited this morning around nine.", "Okay, done."]
rs = []
for s in sents:
    a0 = time.perf_counter(); wv, sr = tts.synth(s); dt = time.perf_counter() - a0; rs.append((len(wv) / sr, dt))
out["tts"] = dict(rtf=round(sum(d for _, d in rs) / sum(a for a, _ in rs), 3), ack_synth_ms=round(rs[0][1] * 1e3), long_synth_ms=round(rs[1][1] * 1e3),
                  long_audio_s=round(rs[1][0], 2), sr=sr)
# first clause of the long reply (what a clause chunker would send first)
a0 = time.perf_counter(); tts.synth("I found three files that match,"); out["tts"]["first_clause_ms"] = round((time.perf_counter() - a0) * 1e3)

# --- decider latency over the 30 hand-labelled cases
sys.path.insert(0, os.path.abspath("agent")); os.environ["HF_HUB_OFFLINE"] = "1"
import prefire_eval as pe
dl = []
for text, _ in pe.CASES:
    a = time.perf_counter(); dec.decide(text); dl.append((time.perf_counter() - a) * 1e3)
out["decider_ms"] = dict(p50=round(pct(dl, 50), 1), p95=round(pct(dl, 95), 1), max=round(max(dl), 1))

# --- end of speech -> first reply audio: ASR + decider + first TTS sentence (serial worst case), VAD endpoint wait excluded
a = load(wavs[0]); s0 = time.perf_counter(); txt = asr.transcribe(a); s1 = time.perf_counter(); dec.decide(txt); s2 = time.perf_counter(); tts.synth(sents[0]); s3 = time.perf_counter()
out["eos_to_first_audio_ms"] = dict(asr=round((s1 - s0) * 1e3), decider=round((s2 - s1) * 1e3), tts_ack=round((s3 - s2) * 1e3),
                                    serial_total=round((s3 - s0) * 1e3), parallel_decider_total=round(((s1 - s0) + (s3 - s2)) * 1e3), utt_audio_s=round(len(a) / 16000, 1))
out["peak_rss_mb"] = peak()
print(json.dumps(out))
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "results_pipeline.jsonl"), "a").write(json.dumps(out) + "\n")
