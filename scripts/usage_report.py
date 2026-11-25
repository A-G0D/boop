#!/usr/bin/env python3
"""Reads ~/Library/Application Support/Tandem/usage.jsonl (written by UsageLog.swift, one line per lead-agent turn) and prints
per-hour cost at official DeepSeek prices, prompt-cache hit rate and the top sources of fresh (uncached) prompt tokens.
usage: usage_report.py [--file PATH] [--hours N] [--chat ID]"""
import json, os, sys, argparse, collections, datetime as dt
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "core"))
import boop_config

# ---- the ONE place prices live. USD per 1M tokens, (off-peak, peak). Source: api-docs.deepseek.com/quick_start/pricing (checked 2026-10-12).
PRICES = {
    "deepseek-flash":   {"hit": (0.003, 0.006), "miss": (0.15, 0.30), "out": (0.60, 1.20)},   # DeepSeek-V4.1-Flash
    "deepseek-v4-pro":  {"hit": (0.022, 0.044), "miss": (0.66, 1.32), "out": (1.98, 3.96)},
}
ALIASES = {"deepseek-v4-flash": "deepseek-flash", "deepseek-v4-flash-vision-exp": "deepseek-flash", "deepseek-pro": "deepseek-v4-pro"}
# Peak (UTC): Mon-Fri 01:00-04:00 and 06:00-10:00, excluding Chinese public holidays (not modelled: those hours are billed as off-peak
# by DeepSeek but shown as peak here, so the report can only OVER-estimate on a holiday).
PEAK_UTC_HOURS = [(1, 4), (6, 10)]

def is_peak(t):  # t: aware datetime
    u = t.astimezone(dt.timezone.utc)
    return u.weekday() < 5 and any(a <= u.hour < b for a, b in PEAK_UTC_HOURS)

def cost(row, t):
    """USD for one row, or None when the model has no price (e.g. a Claude fallback)."""
    p = PRICES.get(ALIASES.get(row.get("model", ""), row.get("model", "")))
    if not p: return None
    i = 1 if is_peak(t) else 0
    return (row["hit"] * p["hit"][i] + row["miss"] * p["miss"][i] + row["out"] * p["out"][i]) / 1e6

def nocache_cost(row, t):
    p = PRICES.get(ALIASES.get(row.get("model", ""), row.get("model", "")))
    if not p: return 0.0
    i = 1 if is_peak(t) else 0
    return ((row["hit"] + row["miss"]) * p["miss"][i] + row["out"] * p["out"][i]) / 1e6

def load(path, hours=None, chat=None):
    rows = []
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=hours) if hours else None
    for line in open(path):
        try: r = json.loads(line); t = dt.datetime.fromisoformat(r["ts"].replace("Z", "+00:00"))
        except Exception: continue
        if cutoff and t < cutoff: continue
        if chat and r.get("chat") != chat: continue
        rows.append((t, r))
    return rows

def pct(h, m): return 100.0 * h / (h + m) if h + m else 0.0

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=str(boop_config.support_dir() / "usage.jsonl"))
    ap.add_argument("--hours", type=float); ap.add_argument("--chat"); ap.add_argument("--top", type=int, default=8)
    a = ap.parse_args()
    if not os.path.exists(a.file): sys.exit(f"no usage log at {a.file} yet (the app writes it after each lead-agent turn)")
    rows = load(a.file, a.hours, a.chat)
    if not rows: sys.exit("no rows in range")
    hours = collections.OrderedDict(); unpriced = collections.Counter()
    for t, r in rows:
        k = t.astimezone().strftime("%Y-%m-%d %H:00")
        h = hours.setdefault(k, dict(turns=0, hit=0, miss=0, out=0, usd=0.0, nc=0.0, peak=False))
        c = cost(r, t)
        if c is None: unpriced[r.get("model", "?")] += 1; c = 0.0
        h["turns"] += 1; h["hit"] += r["hit"]; h["miss"] += r["miss"]; h["out"] += r["out"]; h["usd"] += c; h["nc"] += nocache_cost(r, t); h["peak"] |= is_peak(t)
    print(f"{'hour (local)':17} {'turns':>5} {'hit tok':>10} {'fresh tok':>10} {'out':>7} {'hit%':>6} {'$':>9} {'$ no-cache':>11}  peak")
    T = dict(turns=0, hit=0, miss=0, out=0, usd=0.0, nc=0.0)
    for k, h in hours.items():
        print(f"{k:17} {h['turns']:5d} {h['hit']:10d} {h['miss']:10d} {h['out']:7d} {pct(h['hit'], h['miss']):6.1f} {h['usd']:9.4f} {h['nc']:11.4f}  {'peak' if h['peak'] else ''}")
        for f in T: T[f] += h[f]
    print(f"{'TOTAL':17} {T['turns']:5d} {T['hit']:10d} {T['miss']:10d} {T['out']:7d} {pct(T['hit'], T['miss']):6.1f} {T['usd']:9.4f} {T['nc']:11.4f}")
    span = max(1e-9, (rows[-1][0] - rows[0][0]).total_seconds() / 3600)
    print(f"\nactive hours bucketed: {len(hours)}   $/active-hour {T['usd']/len(hours):.4f}   cache saved ${T['nc']-T['usd']:.4f}")
    if unpriced: print("unpriced models (cost shown as 0):", dict(unpriced))
    # ---- where do the fresh (uncached) tokens come from
    by_kind = collections.defaultdict(lambda: [0, 0]); by_tool = collections.defaultdict(lambda: [0, 0]); by_chat = collections.defaultdict(lambda: [0, 0])
    for _, r in rows:
        by_kind[r["kind"] + ("+deep" if r.get("deep") else "")][0] += r["miss"]; by_kind[r["kind"] + ("+deep" if r.get("deep") else "")][1] += 1
        for tool in (set(r.get("tools") or []) or {"(no tool)"}):
            by_tool[tool][0] += r["miss"]; by_tool[tool][1] += 1
        by_chat[r.get("chat") or "(none)"][0] += r["miss"]; by_chat[r.get("chat") or "(none)"][1] += 1
    def show(title, d):
        print(f"\nfresh tokens by {title}")
        tot = sum(v[0] for v in d.values()) or 1
        for k, (m, n) in sorted(d.items(), key=lambda kv: -kv[1][0])[:a.top]:
            print(f"  {k[:44]:44} {m:9d}  {100*m/tot:5.1f}%  over {n} turns ({m//max(n,1)}/turn)")
    show("turn kind (first_fresh = new chat, first_resumed = respawn/tier change/idle restart)", by_kind)
    show("tool used in the turn (a turn using several tools counts for each, so shares exceed 100%)", by_tool)
    show("chat", by_chat)
    big = sorted(rows, key=lambda tr: -tr[1]["miss"])[:5]
    print("\nlargest single fresh bursts")
    for t, r in big: print(f"  {t.astimezone():%H:%M:%S}  {r['miss']:7d} fresh / ctx {r.get('ctx',0):7d}  {r['kind']}{'+deep' if r.get('deep') else ''}  tools={','.join(r.get('tools') or []) or '-'}")

if __name__ == "__main__": main()
