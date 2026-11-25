"""Compare ONNX decider (fp32 and int8 trunk) against MLX reference JSON on the 30 hand-labelled cases.
usage: parity.py mlx_ref.json [tol=0.05]"""
import sys, json, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import voice_pipeline as vp
vp.force_cpu_threads(4)
ref = json.load(open(sys.argv[1])); tol = float(sys.argv[2]) if len(sys.argv) > 2 else 0.05
res = {}
for trunk in (sys.argv[3].split(",") if len(sys.argv) > 3 else ("trunk.fp32.onnx", "trunk.nb8.onnx")):
    d = vp.Decider(trunk); worst = 0; agree = tot = 0; per = {}
    for r in ref:
        o = d.decide(r["text"])
        for q in r["p"]:
            diff = max(abs(o[q][k] - r["p"][q][k]) for k in r["p"][q])
            worst = max(worst, diff); per[q] = max(per.get(q, 0), diff)
            agree += max(o[q], key=o[q].get) == max(r["p"][q], key=r["p"][q].get); tot += 1
    res[trunk] = dict(max_abs_prob_diff=round(worst, 4), per_head_max={k: round(v, 4) for k, v in per.items()},
                      argmax_agree=f"{agree}/{tot}", within_tol=worst <= tol, tol=tol)
    print(trunk, json.dumps(res[trunk]), flush=True)
json.dump(res, open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "parity_result.json"), "w"), indent=1)
