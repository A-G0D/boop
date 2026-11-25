"""Decider backends: one interface, swappable slot.   decide(record) -> {qid: {option: prob}}   (see schema.py)
Select with env DECIDER_BACKEND = student | zeroshot | clef_local | clef_api | jev   (default student). Nothing here spends money
unless the matching API key is set; the hosted backends are stubs (documented request shape, not verified against a live key)."""
import os, json, time, math
import schema

class Decider:
    name = "base"
    def decide(self, record): raise NotImplementedError

# ----------------------------------------------------------------------------------- local 0.6B (MLX)
def _load_trunk(model_id=None):
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    import mlx.core as mx
    mx.set_memory_limit(8 * 1024 ** 3); mx.set_cache_limit(1 * 1024 ** 3)       # cap MLX at ~8 GB
    from mlx_lm import load
    return load(model_id or os.environ.get("DECIDER_MODEL_ID", "mlx-community/Qwen3-0.6B-4bit"))

def student_text(state):
    return f"<|im_start|>user\nThe user is speaking to a voice assistant. Words so far: {state}<|im_end|>\n<|im_start|>assistant\nDecision:"

class Student(Decider):
    """Shared Qwen3-0.6B trunk (one prefill, no decoding) + one small head per known question id, trained in train_heads.py
    on DeepSeek labels with a Brier + label-smoothing loss. Unknown question ids are routed to ZeroShot."""
    name = "student"
    def __init__(self, heads_path=None, model_id=None):
        import mlx.core as mx
        self.mx = mx
        self.model, self.tok = _load_trunk(model_id)
        hp = heads_path or os.path.join(os.path.dirname(os.path.abspath(__file__)), "data", "heads.npz")
        import numpy as np
        z = np.load(hp, allow_pickle=True)
        self.meta = json.loads(str(z["meta"]))
        self.mu, self.sd = mx.array(z["mu"]), mx.array(z["sd"])
        self.params = {q: {"W1": mx.array(z[f"{q}.W1"]), "b1": mx.array(z[f"{q}.b1"]), "W2": mx.array(z[f"{q}.W2"]), "b2": mx.array(z[f"{q}.b2"]),
                           "T": float(z[f"{q}.T"])} for q in self.meta["heads"]}
        self.zs = None
    def features(self, state):
        mx = self.mx
        ids = mx.array(self.tok.encode(student_text(state)))[None]
        h = self.model.model(ids)[0]                       # (T, d), final-norm hidden states
        f = mx.concatenate([h[-1], h.mean(axis=0)])
        return f
    def head(self, q, f):
        mx = self.mx; p = self.params[q]
        x = (f - self.mu) / self.sd
        x = mx.maximum(x @ p["W1"] + p["b1"], 0)
        return mx.softmax((x @ p["W2"] + p["b2"]) / p["T"], axis=-1)
    def decide(self, record):
        mx = self.mx
        out, rest = {}, {}
        known = {q: v for q, v in record["questions"].items() if q in self.params and v.get("type") == self.meta["heads"][q]["type"]
                 and schema.options(v) == self.meta["heads"][q]["options"]}
        if known:
            f = self.features(record["state"] if isinstance(record["state"], str) else json.dumps(record["state"]))
            for q, v in known.items():
                p = self.head(q, f); mx.eval(p)
                out[q] = dict(zip(schema.options(v), [float(x) for x in p.tolist()]))
        rest = {q: v for q, v in record["questions"].items() if q not in known}
        if rest:
            if self.zs is None: self.zs = ZeroShot(self.model, self.tok)
            out.update(self.zs.decide({"state": record["state"], "questions": rest}))
        return out

class ZeroShot(Decider):
    """Any question, no training: lettered options, ONE prefill, softmax over the option-letter logits at the answer position."""
    name = "zeroshot"
    LET = "ABCDEFGHIJ"
    def __init__(self, model=None, tok=None):
        import mlx.core as mx
        self.mx = mx
        self.model, self.tok = (model, tok) if model is not None else _load_trunk()
        self.letter_ids = [self.tok.encode(" " + c)[-1] for c in self.LET]
    def prompt(self, state, qid, q):
        opts = schema.options(q)
        if q["type"] == "noul": desc = {"true": (q.get("criteria") or {}).get("true", "Yes."), "false": (q.get("criteria") or {}).get("false", "No.")}
        elif q["type"] == "choice": desc = q["criteria"]
        else: desc = {str(i): d for i, d in enumerate(q["criteria"])}
        lines = "\n".join(f"{self.LET[i]}. {o}: {desc[o]}" for i, o in enumerate(opts))
        s = state if isinstance(state, str) else json.dumps(state)
        return (f"<|im_start|>user\nState: {s}\nQuestion: {q.get('instructions', qid)}\n{lines}\nAnswer with the letter only.<|im_end|>\n"
                f"<|im_start|>assistant\n<think>\n\n</think>\n\nAnswer:")
    def decide(self, record):
        mx = self.mx; out = {}
        for qid, q in record["questions"].items():
            opts = schema.options(q)
            ids = mx.array(self.tok.encode(self.prompt(record["state"], qid, q)))[None]
            logits = self.model(ids)[0, -1]
            lg = mx.stack([logits[self.letter_ids[i]] for i in range(len(opts))]).astype(mx.float32)
            p = mx.softmax(lg); mx.eval(p)
            out[qid] = dict(zip(opts, [float(x) for x in p.tolist()]))
        return out

# ----------------------------------------------------------------------------------- big models (stubs, no spend without keys)
class ClefLocal(Decider):
    """FluidInference/clef-text-0.6b (Qwen3-0.6B + Clef joint schema head, Apache-2.0) run with PyTorch: MPS (GPU) or CPU.
    Weights live in CLEF_PATH (default <repo>/models/clef-text-0.6b, not in git; download with huggingface_hub.snapshot_download).
    The whole schema is encoded into ONE sequence, so N questions cost one prefill (it grows with the schema tokens). Needs a venv with
    torch + transformers + safetensors (<repo>/.venv). Env: CLEF_DEVICE=mps|cpu (default mps if available), CLEF_THREADS (cpu), CLEF_DTYPE=float16|float32."""
    name = "clef_local"
    def __init__(self, path=None, device=None, dtype=None, threads=None):
        import sys, torch
        from pathlib import Path
        path = os.path.expanduser(path or os.environ.get("CLEF_PATH", os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "models", "clef-text-0.6b")))
        self.torch = torch
        device = device or os.environ.get("CLEF_DEVICE") or ("mps" if torch.backends.mps.is_available() else "cpu")
        threads = threads or os.environ.get("CLEF_THREADS")
        if threads: torch.set_num_threads(int(threads))
        dtype = dtype or os.environ.get("CLEF_DTYPE") or ("float16" if device == "mps" else "float32")
        self.device, self.dtype = torch.device(device), getattr(torch, dtype)
        if path not in sys.path: sys.path.insert(0, path)
        import joint_schema_model as J
        from safetensors.torch import load_file
        from transformers import AutoModelForCausalLM, AutoTokenizer
        self.J = J
        self.tok = AutoTokenizer.from_pretrained(path)
        backbone = AutoModelForCausalLM.from_pretrained(path, dtype=self.dtype)
        head = J.JointSchemaHead(**json.loads((Path(path) / "joint_head_config.json").read_text()))
        head.load_state_dict(load_file(str(Path(path) / "joint_head.safetensors")))
        self.model = J.ClefModel(backbone, head.to(self.dtype)).to(self.device).eval()
    def sync(self):
        if self.device.type == "mps": self.torch.mps.synchronize()
    def decide(self, record):
        J, torch = self.J, self.torch
        enc = J.encode_record(self.tok, record)
        batch = J.collate_records([enc], self.tok.pad_token_id, self.device)
        with torch.inference_mode():
            logits = self.model(batch)[0]
            probs = [l.float().softmax(-1).cpu().tolist() for l in logits]
        return {q.question_id: dict(zip(q.option_ids, p)) for q, p in zip(enc.questions, probs)}

class ClefAPI(Decider):
    """Cloudflare-hosted Clef (Jev-compatible schema). Stub: reads CLEF_API_URL and CLEF_API_KEY; the request body is the record
    unchanged. Endpoint/response format NOT verified (no key)."""
    name = "clef_api"
    def __init__(self):
        self.url, self.key = os.environ.get("CLEF_API_URL"), os.environ.get("CLEF_API_KEY")
        if not (self.url and self.key): raise RuntimeError("clef_api: set CLEF_API_URL and CLEF_API_KEY (no key, not called)")
    def decide(self, record):
        import urllib.request
        req = urllib.request.Request(self.url, json.dumps(record).encode(), {"content-type": "application/json", "authorization": "Bearer " + self.key})
        return json.loads(urllib.request.urlopen(req, timeout=5).read())["probabilities"]

class JevAPI(Decider):
    """TypeSafe AI Jev (closed, API only, ~$0.042 / M input tokens). Stub: JEV_API_URL / JEV_API_KEY; same record schema.
    Real endpoint and SDK per docs.typesafe.ai were NOT checked; response parsing is a guess."""
    name = "jev"
    def __init__(self):
        self.url, self.key = os.environ.get("JEV_API_URL"), os.environ.get("JEV_API_KEY")
        if not (self.url and self.key): raise RuntimeError("jev: set JEV_API_URL and JEV_API_KEY (no key, not called)")
    def decide(self, record):
        import urllib.request
        req = urllib.request.Request(self.url, json.dumps(record).encode(), {"content-type": "application/json", "authorization": "Bearer " + self.key})
        return json.loads(urllib.request.urlopen(req, timeout=5).read())["probabilities"]

BACKENDS = {"student": Student, "zeroshot": ZeroShot, "clef_local": ClefLocal, "clef_api": ClefAPI, "jev": JevAPI}
def load_backend(name=None):
    name = name or os.environ.get("DECIDER_BACKEND", "student")
    return BACKENDS[name]()

if __name__ == "__main__":      # JSONL: {"id":1,"state":"...","questions":{...}|omitted for the default set}  ->  {"id":1,"p":{...},"ms":..}
    import sys
    d = load_backend()
    for line in sys.stdin:
        try: r = json.loads(line)
        except Exception: continue
        t0 = time.time()
        rec = {"state": r["state"], "questions": r.get("questions") or schema.QUESTIONS}
        try: print(json.dumps({"id": r.get("id"), "p": d.decide(rec), "ms": round((time.time() - t0) * 1000, 1)}), flush=True)
        except Exception as e: print(json.dumps({"id": r.get("id"), "error": str(e)[:80]}), flush=True)
