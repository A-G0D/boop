# Tandem portable voice core: plan (2026-10-12)

Evidence tags: [P] primary page fetched 2026-10-12, [M] measured on this M5 Pro, [S] secondary/unverified, [O] opinion.
Full dated source list: research notes were gathered by a web agent; key URLs inline.

## 1. Recommendation

**Rust voice-core + sherpa-onnx (ONNX Runtime) for VAD/ASR/TTS, Tauri v2 shell, WebRTC AEC3 bundled on both OSes.**
Keep the Swift app as the macOS shell until the Tauri shell reaches parity; do not port Swift to Windows.

| Choice | Why | Rejected |
|---|---|---|
| Rust core (cdylib/in-proc crate) | one binary for desktop client and hosted server; no Python runtime (~150 MB+, slow cold start on 8 GB) [O] | Python+ONNX: fastest prototype, worst packaging; Swift-on-Windows: toolchain exists (Swift 6.4, swift.org/install/windows [P]) but no verified audio/ONNX ecosystem |
| sherpa-onnx (v1.13.8, 2026-09-10 [P]) | one runtime covering Silero VAD, Moonshine, Whisper, Parakeet, Kokoro, Piper, KWS; Rust crate exists [P](k2-fsa.github.io/sherpa/onnx/rust-api) ; Windows x64 builds shipped [P] | raw ort 2.0.0-rc.13 (still RC, 2026-07-28 [P]) for custom models only (Smart Turn) |
| Tauri v2 | global-shortcut plugin with Pressed/Released, tray icon, NSIS+WiX, WebView2 (small RAM vs Electron [O, not measured]) [P] v2.tauri.app | Electron (heavier); native WinUI (second UI codebase) |
| Own AEC3 via loopback reference | OS AEC is OEM-dependent: Communications mode only gives AEC if the driver implements it; IAcousticEchoCancellationControl needs Win11 22H2+ [P] learn.microsoft.com audio-signal-processing-modes, IAcousticEchoCancellationControl | Voice Capture DMO (legacy, 2018 page, 16 kHz max [P]); keep as fallback only |

Audio I/O: cpal 0.18.2 (WASAPI/CoreAudio, 2026-08-16 [P]) for streams. cpal does not expose SetClientProperties/communications category, so Windows-specific bits use windows-rs. Render-endpoint loopback (AUDCLNT_STREAMFLAGS_LOOPBACK, shared mode only, "primarily to support AEC" [P]) is the AEC reference. AEC3 source: tonarino/webrtc-audio-processing (BSD-3, builds with meson; README silent on Windows = risk [P]) or pure-Rust aec3 crate (0.4.0, license unclear [S]). Decide after a 1-day spike.
macOS keeps VoiceProcessingIO (AEC for free) [S, Apple pages not retrievable].

Hotkey/tray: Tauri tray + global-shortcut. Push-to-talk hold needs key-up: RegisterHotKey has no key-up [P]; verify plugin Released on Windows, else WH_KEYBOARD_LL hook. Tray icons hide in overflow by default [S].

### Model tiers (what to ship)
| Tier | VAD | ASR | TTS | Turn | Notes |
|---|---|---|---|---|---|
| lite (i5/8 GB) | Silero ONNX (verify LICENSE: page shows MIT and CC BY-NC badge [P]; TEN VAD alt, Apache-2.0 + conditions [P]) | Moonshine tiny int8 | Piper amy-low (GPL concern below) or Kokoro int8 at 4 threads | Smart Turn v3.2 (8 MB int8 CPU, BSD-2 [P]) | cloud for big brain |
| standard | same | Moonshine base / Whisper base / Parakeet v3 int8 | Kokoro int8 | same | 16 GB machines |
| pro (Mac) | existing Qwen3-ASR MLX / Kyutai | | | | stay as today |

Licenses: Piper is archived (rhasspy/piper, 2025-08-26); successor piper1-gpl is GPL-3.0 and espeak-ng is GPL [P]; a closed app that bundles it needs counsel [O]. Kokoro is Apache-2.0 but uses espeak-ng phonemizer too (same check). Moonshine models MIT except non-English legacy (non-commercial) [P]. Kitten TTS 2 (1.7B, ~6 GB RAM) is unsuitable; use nano/micro only [P]. Pocket TTS (Kyutai, MIT, ~2.3-2.5x real-time on 4 vCPU x86 [P]) is a candidate lite TTS to bench next.

## 2. Measured footprint (CPU-only, this Mac) [M]

Host: Apple M5 Pro, python 3.12, onnxruntime 1.31.0, sherpa-onnx 1.13.8, kokoro-onnx 0.6.1. Each stage in its own process, threads fixed via config + OMP env. macOS ignores RLIMIT_AS (setrlimit fails), so the "cap" is an RSS watchdog that hard-kills the process; the full stack survives a 1536 MB cap and is killed at 400 MB (proves it is real and that the floor is between). Raw data: `portable/bench/results.jsonl`, scripts `bench.py`, `combo.py`.

| Stage (model) | Threads | Peak RSS | RTF (lower=better) | Load |
|---|---|---|---|---|
| Silero VAD (32 ms frame) | 1 | 67 MB | 0.005 (0.10 ms/frame p50, 0.21 p99) | 0.02 s |
| Moonshine tiny int8 | 1 / 4 | 395 / 409 MB | 0.022 / 0.010 | 0.65 s |
| Whisper tiny.en int8 | 1 / 4 | 642 / 637 MB | 0.034 / 0.033 | 0.25 s |
| Piper amy-low | 1 / 4 | 290 MB | 0.045 / 0.022 | 0.5 s |
| Kokoro v1.0 int8 | 1 / 4 | 337 / 347 MB | 0.31 / 0.15 | 0.36 s |

Whole stack in ONE process (VAD + Moonshine + TTS), end-of-speech to first synthesized reply audio (whole-sentence synth, no streaming, "Sure, I can do that for you."):
| TTS | Threads | Peak RSS | ASR | TTS | EOS->reply audio |
|---|---|---|---|---|---|
| Kokoro int8 | 1 | 491 MB | 53 ms | 479 ms | 532 ms |
| Kokoro int8 | 4 | 505-517 MB | 53-60 ms | 222-244 ms | 274-304 ms |
| Piper | 1 | 414 MB | 52 ms | 95 ms | 147 ms |
| Piper | 4 | 409 MB | 60 ms | 49 ms | 110 ms |

**Fit estimate for i5/8 GB (extrapolation, unverified):** RAM is fine: ~0.5 GB for the whole local stack, so well inside an 8 GB machine even with Windows + WebView2 (~1 GB budget for us is generous). Compute is the question. An older mobile i5 (4C/8T) is roughly 3-4x slower than M5 single-thread [S, assumption, not measured]. That gives Piper RTF ~0.15-0.2 (comfortable), Moonshine tiny ASR ~0.04-0.1 (comfortable), Kokoro int8 ~1.2 at 1 thread (NOT real-time) and ~0.5-0.6 at 4 threads (real-time but contends with ASR/AEC). So: **Piper-class or Pocket TTS for lite tier; Kokoro only with 4 free threads or cloud TTS.** Needs a real i5 run (a $0 GitHub windows-latest runner can run the same bench in CI; its CPU is a server core so also only a proxy).
Not measured: Parakeet v3, Qwen3-ASR, Smart Turn, AEC3 CPU cost, streaming TTS time-to-first-chunk, accuracy (WER) of any model on our speech.

## 3. Cloud side

Topology: thin client (mic -> AEC -> VAD -> optional local ASR) streams to a hosted voice-core (same Rust crate in server mode) that runs the decider, brain (Claude/DeepSeek agent) and optional cloud ASR/TTS, and streams audio/text back.

Transport: start with **WebSocket** (Opus 20 ms frames up, PCM/Opus down, JSON control for barge-in/turn events) for the MVP; move to **WebRTC** (LiveKit or Cloudflare Realtime SFU) for production: Pipecat's docs say WebSocket suits prototyping/controlled networks and WebRTC is recommended in production, and its WebsocketServerTransport is deprecated since v1.4.0 [P] docs.pipecat.ai. Audio bandwidth is tiny (Opus ~32 kbps ~ 0.24 MB/min); Cloudflare SFU egress $0.05/GB after 1000 GB free [P], i.e. effectively $0.

Per-session-minute cost (user talks ~50%, assistant ~50% [assumption]; LLM tokens excluded) [P] prices fetched 2026-10-12:
| Stack | ASR | TTS | Total /min conversation |
|---|---|---|---|
| All local (lite tier) | $0 | $0 | $0 + brain tokens |
| Cloudflare Workers AI whisper + MeloTTS | $0.0005 | $0.0002 | ~$0.001 |
| Local ASR + Deepgram Aura-2 | $0 | $0.03/1k chars, ~400 chars/min = ~$0.012 | ~$0.012 |
| Deepgram Nova-3 + Aura-2 | $0.0048 | ~$0.012 | ~$0.017 |
| Cartesia Ink + Sonic | ~$0.0065 (3 credits/s) | Sonic ~$0.03 (LiveKit list) | ~$0.03 |
| LiveKit Cloud transport | WebRTC $0.0005/min over 150k incl.; agent session $0.01/min on Ship | | +$0.0005-0.01 |
| OpenAI Realtime (all-in-one) | token priced (audio in $32/M, out $64/M; mini $10/$20) | | highest; not converted |
Hosted voice-core CPU for VAD/turn only is ~one core per ~tens of sessions [O], on the order of $0.001/min.

### Routing table
| Piece | Default | Go local when | Go cloud when |
|---|---|---|---|
| AEC, VAD, wake word | local always | always (latency, privacy, free) | never |
| Turn detection | local Smart Turn v3.2 (~10 ms best case CPU [P vendor]) | CPU idle >30% | local too slow or ambiguous turn: send last audio to cloud turn model (Cloudflare smart-turn-v2 $0.00034/min [P]) |
| Decider (command vs chat vs ignore, route) | cloud Clef-flash 9B (38.8 ms median [P Cloudflare's own], announced 2026-10-01) or Jev (secondary info only) on typed options | tiny local classifier (rules + <100M model) for hot-path fast intents | anything needing context; Clef 9B cannot run on 8 GB CPU [O] |
| ASR | local Moonshine tiny (lite) / Parakeet (std) | English, clean mic, battery or offline | noisy, accents, non-English, long-form dictation, CPU busy |
| Big brain | cloud | never on lite tier | always |
| TTS | local Piper-class (lite) | short acks, latency critical, offline | long/expressive replies, quality voice, Kokoro would exceed RTF 0.5 on this CPU |
Dynamic rule: measure rolling RTF and CPU; if local TTS RTF > 0.6 or first-chunk >400 ms, flip that piece to cloud for the session. Short ack phrases ("one sec") pre-rendered locally to hide cloud latency.

## 4. Repo layout (scaffold at `~/voice-agent/portable`, nothing built, not committed)

`crates/voice-core` (traits Vad/Asr/Tts/TurnDetector, Router), `crates/audio-io` (capture/playback/AEC backends), `crates/models` (hash-pinned manifest, tiers), `apps/desktop/src-tauri` (Tauri shell), `platform/{macos,windows}`, `cloud/`, `bench/` (the runnable proof), `.github/workflows/{ci,release}.yml` (matrix macos-15 arm64 + windows-latest; tauri-action v1.0.0 released 2026-06-29 [P]; macos-14 runners are deprecated, macos-latest is macOS 26 [P]).

## 5. Gap list for a real Windows build

1. Rust core implementing the traits over sherpa-onnx; streaming ASR/TTS (not whole-sentence) and chunker port from Swift (SpeechChunker, BargeIn, Prefire logic is Swift today and must be re-implemented).
2. Windows audio: cpal streams + windows-rs for communications category; render loopback capture; AEC3 build on MSVC (unknown difficulty); device hot-swap, Bluetooth HFP 16 kHz mode, exclusive-mode apps, sample-rate conversion.
3. Barge-in tuning on speakers: reuse existing Mac thresholds only after re-tuning with AEC residual on real laptop speakers.
4. Tauri shell: tray, hotkey (verify key-up), overlay window (the Swift notch/island UI has no Windows equivalent; redesign as a floating always-on-top window), autostart, single instance.
5. Agent runtime: today headless Claude Code on DeepSeek via Mac paths/shell scripts (tools/*.sh, computer_tools, screen OCR, AppleScript). Windows needs PowerShell/UIA equivalents or a cloud-hosted agent; this is the largest unknown and is product scope.
6. Model delivery: first-run download (~100-400 MB), resume, hash check, per-tier choice; CPU feature detect (AVX2).
7. Installer/signing: Tauri NSIS/WiX (no MSIX in Tauri bundler [P]); WebView2 bootstrapper; Windows signing with Azure Artifact Signing (renamed Trusted Signing, from $9.99/month; individuals only in US/Canada, orgs in listed countries, 1-20 business days validation [P]); SmartScreen still warns until reputation, EV no longer bypasses [P]; Store is the only no-warning path [P]. macOS: Developer ID + notarytool (secrets in release.yml).
8. Accounts/secrets: Apple Developer ID, Azure subscription (paid), GitHub secrets, cloud hosting, API keys per vendor.
9. Testing on real hardware: an i5/8 GB machine, plus mic/speaker matrix; accuracy (WER) tests on our own audio.
10. Licensing review: Silero LICENSE, espeak-ng/Piper GPL, Smart Turn ONNX packaging, Moonshine model licenses.
11. Telemetry/crash reporting, auto-update (tauri updater signatures).

## 6. Effort (focused hours, rough)
Spike week (AEC3 on Windows, Tauri hotkey key-up, real i5 bench): 12-16 h. Rust core MVP with VAD+ASR+TTS+turn, Windows+macOS audio: 40-60 h. Tauri shell + overlay + tray: 20-30 h. Cloud voice-core WS + routing: 20-30 h. Installers/signing/CI: 12-20 h. Port of agent tooling for Windows: 40+ h (scope dependent). Total to a signed Windows beta: ~150-200 h.

## 7. Unverified
Real i5 performance (3-4x factor is an assumption); Parakeet v3/Qwen3-ASR/Smart Turn CPU speed; AEC3 Windows build + Windows loopback AEC quality; Tauri key-up on Windows; Jev claims (secondary only); Clef accuracy for our decisions (a search summary flagged weak scores on some benchmarks [S]); Azure Artifact Signing exact tiers; Apple notarization/VoiceProcessingIO specifics (Apple pages did not load); ElevenLabs/Deepgram promo prices change (ElevenLabs discounts ended 2026-10-12).
