#!/usr/bin/env python3
"""The `route` head of the local decider: which open chat does this spoken turn belong to?
Same recipe as the other heads (frozen Qwen3-0.6B trunk, no decoding, small trained head, temperature-calibrated), but the answer set
is the TYPED CHOICE LIST of candidate chats given at call time (+ "new"), so it is a pairwise scorer instead of a fixed softmax:
    u = trunk("recent turns + what the user just said")          (one prefill, ~10 ms)
    c_i = trunk("chat title: rolling summary")                   (cached per chat text, so routing never re-reads other chats)
    s_i = MLP([P_u(u) * P_c(c_i), is_current, recency_i]) ;  new = MLP([P_u(u), mean_i P_c(c_i), max_i s_i])
    p = softmax([s_1..s_n, new] / T)      T fitted on the validation worlds
Policy (thresholds fitted on validation, stored in the heads file): stay when p(current) >= t_stay; else switch silently when the best
other option has p >= t_switch; else ask a spoken check about it.
  route.py train        features + head + calibration + thresholds -> data/route_heads.npz, data/route_report.json
  route.py eval         offline eval on held-out worlds and the scripted multi-chat conversations (route_scripts.json): accuracy,
                        calibration, check rate, latency.   One MLX job at a time, 8 GB cap (backends._load_trunk)."""
import sys, os, json, time, hashlib, random, re
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
DATA = os.path.join(HERE, "data")
KMAX = 8
HEADS = os.path.join(DATA, "route_heads.npz")

# ----------------------------------------------------------------------------------- text + features
def short(s, n): w = s.split(); return " ".join(w[:n])
def plain(t): return f"<|im_start|>user\n{short(t, 60)}<|im_end|>\n<|im_start|>assistant\nTopic:"
def cand_str(title, summary): return f"{short(title, 12)}. {short(summary, 45)}" if summary else short(title, 12)
def recent_str(recent): return " ".join(r[1] for r in (recent or [])[-3:])

STOP = set("a an the and or but if then so to of in on at for with from by about as is are was were be been being am do does did done have has had it its this that these those i me my we our you your he she they them his her their what which who whom how why when where can could should would will shall may might must not no yes ok okay just also too very more most some any all one two let lets please tell give make get got go going want need like again another other next back now here there than into out up down over s t".split())
def stem(w): return re.sub(r"(ing|ed|es|s)$", "", w) if len(w) > 4 else w
def toks(t): return [stem(w) for w in re.findall(r"[a-z0-9']+", t.lower().replace("'", "")) if w not in STOP and len(w) > 1]
def lexical(utt, recent, chats):
    """(n,3): idf-weighted share of the utterance's content words found in [title+summary, title, recent turns (current chat only)]."""
    docs = [set(toks(c["title"] + " " + c.get("summary", ""))) for c in chats]; titles = [set(toks(c["title"])) for c in chats]
    rec = set(toks(recent_str(recent))); n = len(chats)
    idf = lambda t: np.log(1 + (n + 1) / (1 + sum(t in d for d in docs)))
    u = list(dict.fromkeys(toks(utt))); den = 2.0 + sum(idf(t) for t in u)
    out = np.zeros((n, 3), np.float32)
    for i in range(n):
        out[i, 0] = sum(idf(t) for t in u if t in docs[i]) / den; out[i, 1] = sum(idf(t) for t in u if t in titles[i]) / den
        out[i, 2] = (sum(idf(t) for t in u if t in rec) / den) if chats[i].get("current") else 0.0
    return out

class Embedder:
    """Frozen trunk features of a text: [mean of the layer-14 states, mean of the final states, last-token final state] = 3 x 1024. One prefill."""
    TAP = 14
    def __init__(self, model=None, tok=None):
        import mlx.core as mx
        self.mx = mx
        if model is None:
            from backends import _load_trunk
            model, tok = _load_trunk()
        self.model, self.tok = model, tok; self.cache = {}
        self.disk = os.path.join(DATA, "route_emb_cache.npz"); self.dirty = False
        if os.path.exists(self.disk):
            z = np.load(self.disk); self.cache = {k: z[k] for k in z.files}
    def embed(self, text):
        k = hashlib.md5(text.encode()).hexdigest()
        if k in self.cache: return self.cache[k]
        mx = self.mx; m = self.model.model
        from mlx_lm.models.base import create_attention_mask
        h = m.embed_tokens(mx.array(self.tok.encode(text))[None]); mask = create_attention_mask(h, None); mid = None
        for i, layer in enumerate(m.layers):
            h = layer(h, mask, None)
            if i == self.TAP: mid = h
        h = m.norm(h)[0]
        f = mx.concatenate([mid[0].mean(axis=0), h.mean(axis=0), h[-1]]).astype(mx.float32); mx.eval(f)
        self.cache[k] = np.array(f); self.dirty = True; return self.cache[k]
    def save(self):
        if self.dirty: np.savez(self.disk, **self.cache); self.dirty = False

def example_arrays(emb, utt, recent, chats, titles=True):
    """Everything the head needs for one routing call. chats: [{title, summary, current}]"""
    return {"u": emb.embed(plain(utt)), "r": emb.embed(plain(recent_str(recent) or "nothing yet")),
            "C": np.stack([emb.embed(plain(cand_str(c["title"], c.get("summary", "")))) for c in chats]),
            "Ct": np.stack([emb.embed(plain(cand_str(c["title"], ""))) for c in chats]) if titles else None, "lex": lexical(utt, recent, chats)}

# ----------------------------------------------------------------------------------- model (numpy for serving, mlx for training)
def sm(z): z = z - z.max(-1, keepdims=True); e = np.exp(z); return e / e.sum(-1, keepdims=True)

class Head:
    """Parameters live in a flat dict of numpy arrays (saved in route_heads.npz)."""
    def __init__(self, P, meta): self.P, self.meta = P, meta; self.T = float(meta["T"])
    def logits(self, a, cur, rank, title_only=False):
        P = self.P; C = a["Ct"] if title_only else a["C"]
        proj = lambda x: ((x - P["mu"]) / P["sd"]) @ P["Wp"] + P["bp"]
        pu, pr, pc = proj(a["u"]), proj(a["r"]), proj(C)
        lex = a["lex"].copy()
        if title_only: lex[:, 0] = lex[:, 1]
        cu = cur[:, None] * pu[None] * pr[None]
        z = np.concatenate([pu[None] * pc, cur[:, None], rank[:, None], lex, cu], 1)
        s = (np.maximum(z @ P["W1"] + P["b1"], 0) @ P["W2"] + P["b2"])[:, 0] + P["alpha"] * (pc @ pu) / np.sqrt(len(pu))
        g = np.concatenate([pu, pc.mean(0), [s.max(), lex[:, 0].max()]])
        new = (np.maximum(g @ P["V1"] + P["c1"], 0) @ P["V2"] + P["c2"])[0]
        return np.concatenate([s, [new]])
    def probs(self, a, cur, rank): return sm(self.logits(a, cur, rank) / self.T)

def load_head(path=HEADS):
    z = np.load(path, allow_pickle=True); meta = json.loads(str(z["meta"]))
    return Head({k: z[k] for k in z.files if k != "meta"}, meta)

def policy(p, cur_idx, thr):
    """p over n chats + new (last). Returns (action, target_index): action in stay|switch|check. target n = new chat."""
    if cur_idx is None or cur_idx < 0:                      # no active chat: take the best option, check when unsure
        j = int(np.argmax(p)); return ("switch" if p[j] >= thr["t_switch"] else "check"), j
    if p[cur_idx] >= thr["t_stay"]: return "stay", cur_idx
    q = p.copy(); q[cur_idx] = -1; j = int(np.argmax(q))
    return ("switch" if p[j] >= thr["t_switch"] else "check"), j

# ----------------------------------------------------------------------------------- data
def split_of(w): return "test" if w % 8 == 0 else ("val" if w % 8 == 4 else "train")
def load_worlds():
    ws = [json.loads(l) for l in open(os.path.join(DATA, "route_worlds.jsonl"))]
    for w in ws: w["split"] = split_of(w["world"])
    return ws

def build(ws, emb, log=True):
    t0 = time.time(); rows = []
    for w in ws:
        for e in w["examples"]:
            chats = [dict(c, current=(i == e["cur"])) for i, c in enumerate(w["chats"])]
            rows.append({"w": w["world"], "split": w["split"], "kind": e["kind"], "cur": e["cur"], "target": e["target"], "utt": e["utt"],
                         "n": len(chats), "a": example_arrays(emb, e["utt"], e["recent"], chats)})
    emb.save()
    if log: print(f"features for {len(rows)} examples in {time.time() - t0:.0f}s", flush=True)
    return rows

def batch(rows, rnd, augment):
    """Padded arrays for MLX."""
    B = len(rows); d = rows[0]["a"]["u"].shape[0]
    U = np.zeros((B, d), np.float32); R = np.zeros((B, d), np.float32); C = np.zeros((B, KMAX, d), np.float32); L = np.zeros((B, KMAX, 3), np.float32)
    cur = np.zeros((B, KMAX), np.float32); rank = np.zeros((B, KMAX), np.float32); mask = np.zeros((B, KMAX + 1), np.float32); y = np.zeros(B, np.int32)
    for b, r in enumerate(rows):
        a = r["a"]; idx = list(range(r["n"]))
        if augment:                                         # drop 0-2 distractors, shuffle order, random recency, sometimes title-only candidates
            drop = [i for i in idx if i != r["cur"] and i != r["target"]]; rnd.shuffle(drop)
            for i in drop[:rnd.choice([0, 0, 1, 2])]:
                if len(idx) > 3: idx.remove(i)
            rnd.shuffle(idx)
        others = [i for i in idx if i != r["cur"]]; rnd.shuffle(others)
        order = {r["cur"]: 0.0}; order.update({i: (k + 1) / max(1, len(idx)) for k, i in enumerate(others)})
        U[b] = a["u"]; R[b] = a["r"]
        for k, i in enumerate(idx):
            t_only = augment and rnd.random() < 0.15
            C[b, k] = (a["Ct"] if t_only else a["C"])[i]; L[b, k] = a["lex"][i]
            if t_only: L[b, k, 0] = L[b, k, 1]
            cur[b, k] = float(i == r["cur"]); rank[b, k] = order[i]
        mask[b, :len(idx)] = 1; mask[b, KMAX] = 1
        y[b] = KMAX if r["target"] < 0 else idx.index(r["target"])
    return U, R, C, L, cur, rank, mask, y

def np_eval_rows(head, rows):
    out = []
    for r in rows:
        cur = np.zeros(r["n"], np.float32); cur[r["cur"]] = 1; rank = np.zeros(r["n"], np.float32)
        for k, i in enumerate([i for i in range(r["n"]) if i != r["cur"]]): rank[i] = (k + 1) / r["n"]
        out.append((head.probs(r["a"], cur, rank), r["cur"], r["target"] if r["target"] >= 0 else r["n"]))
    return out

def ece(conf, ok, bins=10):
    e = 0
    for b in range(bins):
        m = (conf > b / bins) & (conf <= (b + 1) / bins)
        if m.any(): e += m.mean() * abs(ok[m].mean() - conf[m].mean())
    return float(e)

def metrics(res, thr):
    y = np.array([t for _, _, t in res]); pred = np.array([int(np.argmax(p)) for p, _, _ in res]); conf = np.array([p.max() for p, _, _ in res])
    ok = (pred == y).astype(float)
    brier = float(np.mean([((p - np.eye(len(p))[t]) ** 2).sum() for p, _, t in res]))
    act = [policy(p, c, thr) for p, c, _ in res]
    silent = [(j, t) for (a, j), (_, _, t) in zip(act, res) if a != "check"]
    checks = [(j, t) for (a, j), (_, _, t) in zip(act, res) if a == "check"]
    n = len(res)
    return {"n": n, "top1": float(ok.mean()), "ece": ece(conf, ok), "brier": brier, "mean_conf": float(conf.mean()),
            "stay_baseline": float(np.mean([c == t for _, c, t in res])),
            "silent_rate": len(silent) / n, "silent_acc": float(np.mean([j == t for j, t in silent])) if silent else float("nan"),
            "wrong_silent_rate": sum(j != t for j, t in silent) / n, "check_rate": len(checks) / n,
            "check_hit_rate": float(np.mean([j == t for j, t in checks])) if checks else float("nan"),
            # a check the user answers truthfully ("yes" when the guess is right, "no" -> stay) ends in the right chat when the guess is right or the current chat was right
            "final_correct_after_checks": (sum(j == t for j, t in silent) + sum((j == t) or (c == t) for (j, t), (_, c, _) in zip(checks, [x for x, a in zip(res, act) if a[0] == "check"]))) / n}

def fit_thresholds(res, max_wrong=0.02):
    best = None
    for ts in np.arange(0.3, 0.96, 0.05):
        for tw in np.arange(0.4, 0.99, 0.03):
            m = metrics(res, {"t_stay": ts, "t_switch": tw})
            if m["wrong_silent_rate"] <= max_wrong and (best is None or m["check_rate"] < best[0] - 1e-9): best = (m["check_rate"], ts, tw)
    if best is None: best = (1, 0.8, 0.95)
    return {"t_stay": round(float(best[1]), 2), "t_switch": round(float(best[2]), 2)}

# ----------------------------------------------------------------------------------- training
def train(epochs=80, D=96, H=48, seed=0):
    import mlx.core as mx, mlx.nn as nn, mlx.optimizers as optim
    emb = Embedder(); ws = load_worlds(); rows = build(ws, emb)
    tr = [r for r in rows if r["split"] == "train"]; va = [r for r in rows if r["split"] == "val"]; te = [r for r in rows if r["split"] == "test"]
    print(f"train {len(tr)} val {len(va)} test {len(te)} examples; worlds {len({r['w'] for r in tr})}/{len({r['w'] for r in va})}/{len({r['w'] for r in te})}", flush=True)
    d = tr[0]["a"]["u"].shape[0]
    pool = np.stack([r["a"]["u"] for r in tr] + [r["a"]["r"] for r in tr] + [c for r in tr[::8] for c in r["a"]["C"]])
    mu, sd = pool.mean(0), pool.std(0) + 1e-4
    mx.random.seed(seed); rnd = random.Random(seed)
    class M(nn.Module):
        def __init__(s):
            super().__init__(); s.Wp = nn.Linear(d, D); s.l1 = nn.Linear(D + 2 + 3 + D, H); s.l2 = nn.Linear(H, 1)
            s.v1 = nn.Linear(2 * D + 2, H); s.v2 = nn.Linear(H, 1); s.alpha = mx.array(1.0); s.dr = nn.Dropout(0.3)
        def __call__(s, U, R, C, L, cur, rank, mask):
            pu = s.dr(s.Wp(U)); pr = s.dr(s.Wp(R)); pc = s.dr(s.Wp(C))
            cu = cur[..., None] * (pu * pr)[:, None, :]
            z = mx.concatenate([pu[:, None, :] * pc, cur[..., None], rank[..., None], L, cu], -1)
            sc = s.l2(nn.relu(s.l1(z)))[..., 0] + s.alpha * (pc * pu[:, None, :]).sum(-1) / np.sqrt(D)
            m = mask[:, :KMAX]
            pcm = (pc * m[..., None]).sum(1) / m.sum(1, keepdims=True)
            smax = mx.where(m > 0, sc, -1e9).max(1); lmax = (L[..., 0] * m).max(1)
            new = s.v2(nn.relu(s.v1(mx.concatenate([pu, pcm, smax[:, None], lmax[:, None]], -1))))[:, 0]
            lg = mx.concatenate([sc, new[:, None]], 1)
            return mx.where(mask > 0, lg, -1e9)
    mu_, sd_ = mx.array(mu), mx.array(sd)
    m = M(); opt = optim.AdamW(learning_rate=1e-3, weight_decay=0.05)
    def loss_fn(m, U, R, C, L, cur, rank, mask, y):
        lg = m(U, R, C, L, cur, rank, mask); lp = lg - mx.logsumexp(lg, -1, keepdims=True)
        n = mask.sum(-1, keepdims=True); tgt = mx.eye(KMAX + 1)[y] * 0.92 + 0.08 * mask / n       # label smoothing over live options
        return -(tgt * mx.where(mask > 0, lp, 0)).sum(-1).mean()
    vg = nn.value_and_grad(m, loss_fn)
    def tomx(b):
        U, R, C, L, cur, rank, mask, y = b
        return (mx.array(U) - mu_) / sd_, (mx.array(R) - mu_) / sd_, (mx.array(C) - mu_) / sd_, mx.array(L), mx.array(cur), mx.array(rank), mx.array(mask), mx.array(y)
    vb = tomx(batch(va, random.Random(1), False)); best = (9, None, 0)
    for ep in range(epochs):
        m.train(); rnd.shuffle(tr)
        for i in range(0, len(tr), 64):
            b = tomx(batch(tr[i:i + 64], rnd, True)); l, g = vg(m, *b); opt.update(m, g); mx.eval(m.parameters(), opt.state)
        m.eval(); vl = float(loss_fn(m, *vb))
        if vl < best[0]: best = (vl, dict(nn.utils.tree_flatten(m.parameters())), ep)
        if ep % 10 == 0: print(f"  epoch {ep} val loss {vl:.3f}", flush=True)
    m.load_weights(list(best[1].items())); m.eval(); print(f"best epoch {best[2]} val loss {best[0]:.3f}", flush=True)
    W = {k: np.array(v) for k, v in best[1].items()}
    P = {"mu": mu, "sd": sd, "Wp": W["Wp.weight"].T, "bp": W["Wp.bias"], "W1": W["l1.weight"].T, "b1": W["l1.bias"], "W2": W["l2.weight"].T, "b2": W["l2.bias"],
         "alpha": W["alpha"], "V1": W["v1.weight"].T, "c1": W["v1.bias"], "V2": W["v2.weight"].T, "c2": W["v2.bias"]}
    head = Head(P, {"T": 1.0})
    rv = np_eval_rows(head, va); lv = [np.log(np.maximum(p, 1e-12)) for p, _, _ in rv]
    def nll(T): return -np.mean([np.log(sm(l / T)[t] + 1e-12) for l, (_, _, t) in zip(lv, rv)])
    T = float(min(np.arange(0.1, 4.01, 0.05), key=nll)); head.T = T; head.meta["T"] = T
    rv = np_eval_rows(head, va); thr = fit_thresholds(rv); rt = np_eval_rows(head, te)
    rep = {"T": T, "thresholds": thr, "val": metrics(rv, thr), "test": metrics(rt, thr), "test_uncalibrated_ece": metrics(np_eval_rows(Head(P, {"T": 1.0}), te), thr)["ece"],
           "by_kind": {}, "n_examples": {"train": len(tr), "val": len(va), "test": len(te)}}
    for k in sorted({r["kind"] for r in te}):
        sub = [x for x, r in zip(rt, te) if r["kind"] == k]
        if len(sub) >= 5: rep["by_kind"][k] = {"n": len(sub), **{q: round(v, 3) for q, v in metrics(sub, thr).items() if q in ("top1", "final_correct_after_checks", "check_rate", "wrong_silent_rate")}}
    # baselines on the test worlds: lexical only (argmax idf overlap, stay when nothing overlaps) and always-stay
    lexb = []
    for r in te:
        l = r["a"]["lex"][:, 0]; j = int(np.argmax(l)) if l.max() > 0.12 else r["cur"]
        lexb.append(j == (r["target"] if r["target"] >= 0 else -9))
    rep["baseline_lexical_top1_non_new"] = float(np.mean([x for x, r in zip(lexb, te) if r["target"] >= 0]))
    rep["baseline_stay_top1"] = metrics(rt, thr)["stay_baseline"]
    np.savez(HEADS, **P, meta=np.array(json.dumps({"T": T, "thresholds": thr, "D": D})))
    json.dump(rep, open(os.path.join(DATA, "route_report.json"), "w"), indent=1)
    print(json.dumps(rep, indent=1), flush=True)

# ----------------------------------------------------------------------------------- serving
class Router:
    """Warm router: trunk + head. chats = [{"id","title","summary","current":bool,"updated":epoch}]  ->  {"p": {id|"new": prob}, "thr", "ms"}
    Candidate embeddings are cached by text, so only the utterance (+ recent turns) costs a prefill per call."""
    def __init__(self, emb=None, head=None):
        self.emb = emb or Embedder(); self.head = head or load_head(); self.thr = self.head.meta["thresholds"]
    def route(self, utt, recent, chats):
        t0 = time.perf_counter()
        if not chats: return {"p": {"new": 1.0}, "thr": self.thr, "ms": 0.0}
        chats = chats[:KMAX]
        a = example_arrays(self.emb, utt, recent, chats, titles=False)
        cur = np.array([1.0 if c.get("current") else 0.0 for c in chats], np.float32)
        order = sorted(range(len(chats)), key=lambda i: (not chats[i].get("current"), -float(chats[i].get("updated", 0))))
        rank = np.zeros(len(chats), np.float32)
        for k, i in enumerate(order): rank[i] = k / len(chats)
        p = self.head.probs(a, cur, rank)
        out = {c["id"]: float(p[i]) for i, c in enumerate(chats)}; out["new"] = float(p[-1])
        return {"p": out, "thr": self.thr, "ms": round((time.perf_counter() - t0) * 1000, 1)}

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "train"
    if cmd == "train": train()
    elif cmd == "eval":
        import route_eval; route_eval.main()
