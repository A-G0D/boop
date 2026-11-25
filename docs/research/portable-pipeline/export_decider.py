#!/usr/bin/env python3
"""Export the frozen Qwen3-0.6B trunk + the six decider heads (tools/decider/data/heads.npz) to ONNX.

Source weights are the SAME mlx-community/Qwen3-0.6B-4bit checkpoint the MLX decider uses; they are dequantized
(group 64, 4 bit) to fp32 and run through a small hand-written Qwen3 forward (export-friendly, no HF masking code).
Outputs in OUT (default ./models/portable/decider/):
  trunk.fp32.onnx / trunk.int8.onnx   inputs_embeds (1,T,1024) -> features (2048,) = concat(h[-1], h.mean(0)) of final-norm states
  heads.onnx                          features -> six softmax vectors (speak, tool, escalate, intent, act, complete)
  embed.fp16.npy                      embedding table, looked up outside the graph (mmap: only touched rows count toward RSS)
  heads_meta.json, tokenizer.json
Run once with the export venv (torch, onnx, mlx). Not needed at runtime.
"""
import os, sys, json, glob, shutil
import numpy as np, torch, torch.nn as nn, torch.nn.functional as F
import mlx.core as mx
OUT = os.path.expanduser(sys.argv[1] if len(sys.argv) > 1 else "./models/portable/decider")
os.makedirs(OUT, exist_ok=True)
SNAP = glob.glob(os.path.expanduser("~/.cache/huggingface/hub/models--mlx-community--Qwen3-0.6B-4bit/snapshots/*"))[0]
cfg = json.load(open(f"{SNAP}/config.json")); D, L, H, KV, HD = 1024, 28, 16, 8, 128

w = mx.load(f"{SNAP}/model.safetensors"); P = {}
for k in list(w):
    if k.endswith(".scales"):
        b = k[:-7]
        P[b + ".weight"] = np.array(mx.dequantize(w[b + ".weight"], w[b + ".scales"], w[b + ".biases"], group_size=64, bits=4).astype(mx.float32))
for k, v in w.items():
    if k.endswith(".weight") and k not in P and not k.endswith(".biases"): P[k] = np.array(v.astype(mx.float32))
np.save(f"{OUT}/embed.fp16.npy", P["model.embed_tokens.weight"].astype(np.float16))

class RMS(nn.Module):
    def __init__(s, w): super().__init__(); s.w = nn.Parameter(torch.tensor(w), requires_grad=False)
    def forward(s, x): return s.w * (x * torch.rsqrt(x.pow(2).mean(-1, keepdim=True) + 1e-6))
def lin(w): l = nn.Linear(w.shape[1], w.shape[0], bias=False); l.weight = nn.Parameter(torch.tensor(w), requires_grad=False); return l
def rope(x, cos, sin):
    x1, x2 = x[..., :HD // 2], x[..., HD // 2:]
    return x * cos + torch.cat([-x2, x1], -1) * sin
class Layer(nn.Module):
    def __init__(s, i):
        super().__init__(); p = f"model.layers.{i}."
        s.q, s.k, s.v, s.o = (lin(P[p + f"self_attn.{n}_proj.weight"]) for n in "qkvo")
        s.qn, s.kn = RMS(P[p + "self_attn.q_norm.weight"]), RMS(P[p + "self_attn.k_norm.weight"])
        s.g, s.u, s.d = (lin(P[p + f"mlp.{n}_proj.weight"]) for n in ("gate", "up", "down"))
        s.n1, s.n2 = RMS(P[p + "input_layernorm.weight"]), RMS(P[p + "post_attention_layernorm.weight"])
    def forward(s, x, cos, sin):
        T = x.shape[1]; h = s.n1(x)
        q = s.qn(s.q(h).view(1, T, H, HD)).transpose(1, 2); k = s.kn(s.k(h).view(1, T, KV, HD)).transpose(1, 2)
        v = s.v(h).view(1, T, KV, HD).transpose(1, 2)
        q, k = rope(q, cos, sin), rope(k, cos, sin)
        k = k.repeat_interleave(H // KV, 1); v = v.repeat_interleave(H // KV, 1)
        a = F.scaled_dot_product_attention(q, k, v, is_causal=True).transpose(1, 2).reshape(1, T, H * HD)
        x = x + s.o(a); h = s.n2(x)
        return x + s.d(F.silu(s.g(h)) * s.u(h))
class Trunk(nn.Module):
    def __init__(s):
        super().__init__(); s.layers = nn.ModuleList(Layer(i) for i in range(L)); s.norm = RMS(P["model.norm.weight"])
        inv = 1.0 / (cfg["rope_theta"] ** (torch.arange(0, HD, 2).float() / HD)); s.register_buffer("inv", inv)
    def forward(s, e):
        T = e.shape[1]; f = torch.arange(T).float()[:, None] * s.inv[None]; emb = torch.cat([f, f], -1)
        cos, sin = emb.cos()[None, None], emb.sin()[None, None]
        for l in s.layers: e = l(e, cos, sin)
        h = s.norm(e)[0]
        return torch.cat([h[-1], h.mean(0)])
class Heads(nn.Module):
    def __init__(s, z, meta):
        super().__init__(); s.names = list(meta["heads"]); g = lambda k: torch.tensor(np.asarray(z[k], np.float32))
        s.mu, s.sd = g("mu"), g("sd")
        s.p = {q: [g(f"{q}.W1"), g(f"{q}.b1"), g(f"{q}.W2"), g(f"{q}.b2"), float(z[f"{q}.T"])] for q in s.names}
    def forward(s, f):
        x = (f - s.mu) / s.sd; out = []
        for q in s.names:
            W1, b1, W2, b2, T = s.p[q]; out.append(torch.softmax((torch.relu(x @ W1 + b1) @ W2 + b2) / T, -1))
        return tuple(out)

trunk = Trunk().eval()
e = torch.tensor(P["model.embed_tokens.weight"][:7])[None]
torch.onnx.export(trunk, (e,), f"{OUT}/trunk.fp32.onnx", input_names=["inputs_embeds"], output_names=["features"],
                  dynamic_axes={"inputs_embeds": {1: "T"}}, opset_version=17, dynamo=False)
z = np.load(os.path.expanduser("decider/data/heads.npz"), allow_pickle=True)
meta = json.loads(str(z["meta"])); json.dump(meta, open(f"{OUT}/heads_meta.json", "w"))
hd = Heads(z, meta).eval()
torch.onnx.export(hd, (torch.zeros(2048),), f"{OUT}/heads.onnx", input_names=["features"], output_names=hd.names, opset_version=17, dynamo=False)
shutil.copy(f"{SNAP}/tokenizer.json", f"{OUT}/tokenizer.json")
from onnxruntime.quantization import quantize_dynamic, QuantType
quantize_dynamic(f"{OUT}/trunk.fp32.onnx", f"{OUT}/trunk.int8.onnx", weight_type=QuantType.QInt8, per_channel=True, use_external_data_format=False)
print({f: os.path.getsize(f"{OUT}/{f}") >> 20 for f in os.listdir(OUT)})
