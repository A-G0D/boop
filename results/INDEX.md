# Results index

Each README number and the file it comes from. Regenerate with `python3 bench/bench_latency.py` (needs only `swiftc`).

| README number | File |
|---|---|
| Endpoint wait 768 ms -> 592 ms mean (416 ms for a finished sentence) | `latency.json`, `turn_endpoint` (20 utterances in `bench/utterances.txt`) |
| Barge-in cut-off 480 ms (user clearly above echo), 704 ms (quiet user) | `latency.json`, `barge_in` (synthetic noise, stub VAD and voiceprint) |
| First TTS piece 7.3 words vs 14.3 words | `latency.json`, `first_piece_words` (6 replies in `bench/replies.txt`) |
| Headless budget 878 -> 526 ms (goal 273 ms = 410/1.5, not met) | `latency.json`, `summary.budget_headless_ms` (adds the repo-reported Piper 110 ms) |
| False end-of-turn, fixed 0% vs adaptive 20% at 500-700 ms pauses (synthetic, relative) | `latency.json`, `false_end_of_turn` |
