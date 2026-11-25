#!/usr/bin/env python3
"""Headless voice-latency bench for Boop. Compiles the pure Swift Core (TurnTaking, BargeIn, SpeechChunker) with
swiftc plus bench/swift/main.swift, runs it on bench/utterances.txt and replies.txt, writes results/latency.json.
No mic, models, network or app build needed. Run under: nice -n 10 taskpolicy -b perl -e 'alarm shift; exec @ARGV' 300 python3 bench/bench_latency.py
"""
import json, subprocess, sys, tempfile, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
CORE = ROOT / "platform/macos/Sources/Tandem/Core"
# Repo-reported (docs/research/portable-core-plan.md:47-50), not measured here: Piper end-of-speech->audio, 4 threads.
TTS_FIRST_CHUNK_MS_REPORTED = 110
# Best cascade P50 from a third-party benchmark (search snippet, not independently verified); goal = 1.5x faster.
MARKET_MS = 410  # Pipecat + Claude + Cartesia cascade P50, dev.to page read 2026-11-24
GOAL_MS = MARKET_MS / 1.5

def main():
    with tempfile.TemporaryDirectory() as d:
        exe = pathlib.Path(d) / "bench"
        srcs = [str(ROOT / "bench/swift/main.swift")] + [str(CORE / f) for f in ("TurnTaking.swift", "BargeIn.swift", "SpeechChunker.swift")]
        subprocess.run(["swiftc", "-O", "-o", str(exe), *srcs], check=True)
        out = subprocess.run([str(exe), str(ROOT / "bench/utterances.txt"), str(ROOT / "bench/replies.txt")],
                             check=True, capture_output=True, text=True).stdout
    r = json.loads(out)
    t = r["turn_endpoint"]
    before = t["fixed_old_ms"]
    after = t["adaptive_ms"]["mean"]
    after_complete = t["adaptive_complete_only_ms"]["mean"]
    r["summary"] = {
        "endpoint_wait_before_ms": before,
        "endpoint_wait_after_mean_ms": after,
        "endpoint_wait_after_complete_sentence_ms": after_complete,
        "improvement_pct_mean": round(100 * (before - after) / before, 1),
        "budget_headless_ms": {"before": before + TTS_FIRST_CHUNK_MS_REPORTED, "after_complete": after_complete + TTS_FIRST_CHUNK_MS_REPORTED,
                               "includes": "endpoint wait + repo-reported Piper first chunk",
                               "missing": ["final STT", "DeepSeek first token", "audio playback start"]},
        "barge_in_cutoff_ms_by_user_level": {f"{b['user_rms']:.3f}": b["cutoff_ms"] for b in r["barge_in"]},
        "market_cascade_p50_ms": MARKET_MS, "goal_ms": round(GOAL_MS), "false_end_of_turn_synthetic": r["false_end_of_turn"], "goal_met": bool(after_complete + TTS_FIRST_CHUNK_MS_REPORTED <= GOAL_MS),
    }
    path = ROOT / "results/latency.json"
    path.write_text(json.dumps(r, indent=1, sort_keys=True) + "\n")
    print(json.dumps(r["summary"], indent=1))

if __name__ == "__main__":
    sys.exit(main())
