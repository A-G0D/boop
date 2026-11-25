import sys, os, time, resource, json, wave
stage, threads = sys.argv[1], int(sys.argv[2])
cap_mb = int(sys.argv[3]) if len(sys.argv)>3 else 0
for v in ("OMP_NUM_THREADS","OPENBLAS_NUM_THREADS","VECLIB_MAXIMUM_THREADS","MKL_NUM_THREADS"): os.environ[v]=str(threads)
capped="none"
if cap_mb:
    try:
        resource.setrlimit(resource.RLIMIT_AS,(cap_mb<<20,cap_mb<<20)); capped=f"RLIMIT_AS {cap_mb}MB"
    except Exception as e: capped=f"setrlimit failed: {e}"
import numpy as np, soundfile as sf
M="models/"
def rss(): return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1048576
def wav(p):
    a,sr=sf.read(p,dtype="float32"); a=a if a.ndim==1 else a[:,0]; return a,sr
out={"stage":stage,"threads":threads,"cap":capped}
base=rss()
try:
  if stage=="vad":
    import sherpa_onnx as so
    cfg=so.VadModelConfig(); cfg.silero_vad.model=M+"silero_vad.onnx"; cfg.silero_vad.threshold=0.5
    cfg.sample_rate=16000; cfg.num_threads=threads
    t=time.time(); v=so.VoiceActivityDetector(cfg,buffer_size_in_seconds=30); out["load_s"]=time.time()-t
    a,sr=wav(M+"sherpa-onnx-whisper-tiny.en/test_wavs/0.wav")
    a=np.tile(np.concatenate([a,np.zeros(16000,np.float32)]),12)  # long clip
    dur=len(a)/16000; w=512; segs=0; lat=[]
    t=time.time()
    for i in range(0,len(a)-w,w):
        t0=time.perf_counter(); v.accept_waveform(a[i:i+w]); lat.append(time.perf_counter()-t0)
        while not v.empty(): segs+=1; v.pop()
    el=time.time()-t
    out.update(audio_s=dur,proc_s=el,rtf=el/dur,per_frame_ms_p50=np.percentile(lat,50)*1e3,p99_ms=np.percentile(lat,99)*1e3,frame_ms=32,segments=segs)
  elif stage in("moonshine","whisper"):
    import sherpa_onnx as so
    t=time.time()
    if stage=="moonshine":
        d=M+"sherpa-onnx-moonshine-tiny-en-int8/"
        r=so.OfflineRecognizer.from_moonshine(preprocessor=d+"preprocess.onnx",encoder=d+"encode.int8.onnx",uncached_decoder=d+"uncached_decode.int8.onnx",cached_decoder=d+"cached_decode.int8.onnx",tokens=d+"tokens.txt",num_threads=threads)
        wd=d+"test_wavs/"
    else:
        d=M+"sherpa-onnx-whisper-tiny.en/"
        r=so.OfflineRecognizer.from_whisper(encoder=d+"tiny.en-encoder.int8.onnx",decoder=d+"tiny.en-decoder.int8.onnx",tokens=d+"tiny.en-tokens.txt",num_threads=threads,language="en")
        wd=d+"test_wavs/"
    out["load_s"]=time.time()-t
    fs=sorted(f for f in os.listdir(wd) if f.endswith(".wav"))
    tot=0;el=0;res=[]
    for rep in range(2):
      for f in fs:
        a,sr=wav(wd+f); s=r.create_stream(); s.accept_waveform(sr,a)
        t0=time.perf_counter(); r.decode_stream(s); dt=time.perf_counter()-t0
        if rep==1: tot+=len(a)/sr; el+=dt; res.append((f,round(len(a)/sr,1),round(dt,3),s.result.text[:70]))
    out.update(audio_s=tot,proc_s=el,rtf=el/tot,utts=res)
  elif stage=="kokoro":
    import onnxruntime as ort
    from kokoro_onnx import Kokoro
    so_=ort.SessionOptions(); so_.intra_op_num_threads=threads; so_.inter_op_num_threads=1
    t=time.time(); sess=ort.InferenceSession(M+"kokoro-v1.0.int8.onnx",so_,providers=["CPUExecutionProvider"])
    k=Kokoro.from_session(sess,M+"voices-v1.0.bin"); out["load_s"]=time.time()-t
    txt=["Sure, I can do that for you.","I found three files that match, and the newest one was edited this morning around nine.","Okay, done."]
    k.create(txt[0],voice="af_heart",speed=1.0,lang="en-us") # warm
    res=[]
    for s in txt:
        t0=time.perf_counter(); a,sr=k.create(s,voice="af_heart",speed=1.0,lang="en-us"); dt=time.perf_counter()-t0
        res.append((len(s),round(len(a)/sr,2),round(dt,3),round(dt/(len(a)/sr),3)))
    out.update(utts_chars_audio_proc_rtf=res,rtf=sum(r[2] for r in res)/sum(r[1] for r in res),first_audio_latency_s_whole_sentence=res[0][2])
  elif stage=="piper":
    import sherpa_onnx as so
    d=M+"vits-piper-en_US-amy-low/"
    cfg=so.OfflineTtsConfig(model=so.OfflineTtsModelConfig(vits=so.OfflineTtsVitsModelConfig(model=d+"en_US-amy-low.onnx",tokens=d+"tokens.txt",data_dir=d+"espeak-ng-data"),num_threads=threads,provider="cpu"))
    t=time.time(); tts=so.OfflineTts(cfg); out["load_s"]=time.time()-t
    txt=["Sure, I can do that for you.","I found three files that match, and the newest one was edited this morning around nine.","Okay, done."]
    tts.generate(txt[0]); res=[]
    for s in txt:
        t0=time.perf_counter(); g=tts.generate(s); dt=time.perf_counter()-t0; du=len(g.samples)/g.sample_rate
        res.append((len(s),round(du,2),round(dt,3),round(dt/du,3)))
    out.update(utts_chars_audio_proc_rtf=res,rtf=sum(r[2] for r in res)/sum(r[1] for r in res),sr=g.sample_rate)
except MemoryError as e: out["error"]="MemoryError under cap"
except Exception as e: out["error"]=f"{type(e).__name__}: {e}"[:300]
out["rss_base_mb"]=round(base*1.0,1) if False else None
out["peak_rss_mb"]=round(rss(),1)
print(json.dumps(out))
