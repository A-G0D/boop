import sys, os, time, resource, json, threading
th=int(sys.argv[1]); cap=int(sys.argv[2]); tts=sys.argv[3]
for v in ("OMP_NUM_THREADS","OPENBLAS_NUM_THREADS","VECLIB_MAXIMUM_THREADS"): os.environ[v]=str(th)
CAP_MB=int(os.environ.get("CAP_MB","0"))
if CAP_MB:  # macOS ignores RLIMIT_AS; enforce with a RSS watchdog that hard-kills the process
    import psutil
    def _wd():
        p=psutil.Process()
        while True:
            if p.memory_info().rss>>20>CAP_MB: print("CAP EXCEEDED",flush=True); os._exit(9)
            time.sleep(0.02)
    threading.Thread(target=_wd,daemon=True).start()
import numpy as np, soundfile as sf, sherpa_onnx as so, onnxruntime as ort
M="models/"
def rss(): return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1048576
cfg=so.VadModelConfig(); cfg.silero_vad.model=M+"silero_vad.onnx"; cfg.sample_rate=16000; cfg.num_threads=1
vad=so.VoiceActivityDetector(cfg,buffer_size_in_seconds=30)
d=M+"sherpa-onnx-moonshine-tiny-en-int8/"
asr=so.OfflineRecognizer.from_moonshine(preprocessor=d+"preprocess.onnx",encoder=d+"encode.int8.onnx",uncached_decoder=d+"uncached_decode.int8.onnx",cached_decoder=d+"cached_decode.int8.onnx",tokens=d+"tokens.txt",num_threads=th)
if tts=="kokoro":
    from kokoro_onnx import Kokoro
    o=ort.SessionOptions(); o.intra_op_num_threads=th
    k=Kokoro.from_session(ort.InferenceSession(M+"kokoro-v1.0.int8.onnx",o,providers=["CPUExecutionProvider"]),M+"voices-v1.0.bin")
    synth=lambda s:k.create(s,voice="af_heart",lang="en-us")
else:
    p=M+"vits-piper-en_US-amy-low/"
    t=so.OfflineTts(so.OfflineTtsConfig(model=so.OfflineTtsModelConfig(vits=so.OfflineTtsVitsModelConfig(model=p+"en_US-amy-low.onnx",tokens=p+"tokens.txt",data_dir=p+"espeak-ng-data"),num_threads=th)))
    def synth(s): g=t.generate(s); return np.array(g.samples),g.sample_rate
a,sr=sf.read(M+"sherpa-onnx-whisper-tiny.en/test_wavs/0.wav",dtype="float32")
a=np.concatenate([np.zeros(8000,np.float32),a,np.zeros(16000,np.float32)])
synth("Warm up.")
# end-of-speech -> first reply audio, simulated turn: stream through VAD at real-time pace for the tail only
t0=None; seg=None
for i in range(0,len(a)-512,512):
    vad.accept_waveform(a[i:i+512])
t_vad=time.perf_counter()
while vad.empty(): vad.flush(); break
seg=vad.front.samples; vad.pop()
t1=time.perf_counter(); s=asr.create_stream(); s.accept_waveform(16000,seg); asr.decode_stream(s); t2=time.perf_counter()
w,_=synth("Sure, I can do that for you."); t3=time.perf_counter()
print(json.dumps(dict(threads=th,cap_gb=cap,tts=tts,asr_s=round(t2-t1,3),tts_whole_sentence_s=round(t3-t2,3),eos_to_reply_audio_s=round(t3-t1,3),text=s.result.text[:50],peak_rss_mb=round(rss(),1))))
