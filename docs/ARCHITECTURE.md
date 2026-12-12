# Architecture

Read `PURPOSE.md` first. This file says where things live, why, and the rules that keep them there.

## Principles

1. **One module per concern, small files, plain names.** A file is named for what it does (`TurnTaking`, `ReplyScrubber`), never for
   who wrote it or when. Target: under 400 lines per file; anything larger is split at its natural seams (see "Large files").
2. **Dependencies point down.** Layers are ranked; a file may use its own layer and lower ones, never a higher one. There are no
   cycles because there is no upward edge. `scripts/check_layers.py` enforces this in `scripts/test.sh`, and its debt list may only shrink.
3. **Platform code is quarantined.** Anything that touches the OS (microphone, screen, permissions, login item, tray, global hotkey,
   app control, keychain) lives in `platform/<os>/` or behind one small interface. Logic that does not need an OS lives in
   Core, in Python helpers, or in a language-neutral spec.
4. **Process boundaries are the portability seam.** The expensive and model-bound parts run as separate helper processes that talk
   JSON lines (and binary audio frames) over stdio: the voice servers, the prefire drafter, the directedness judge, the router.
   A Windows shell reuses all of them unchanged. Contracts are written down in `core/spec/PROTOCOLS.md`.
5. **Config is data, not code.** Model pins, prompts for helper processes, tool groups, project registry templates live in
   `config/`. Machine-specific values (paths, keys, project lists, voiceprints) never live in the repo: see "State and secrets".
6. **No hard-coded home paths.** Swift finds the repo through `Repo.root`, Python through `core/boop_config.py`, shell through
   `core/boop_env.sh`. All three honour `BOOP_ROOT`, `BOOP_STATE`, `BOOP_CONFIG_DIR`, `TANDEM_SUPPORT_DIR`.
7. **Experiments stay out.** Benches, evals, training data, A/B prototypes and one-off probes are not migrated; they are listed
   in `INVENTORY.md` and remain in the old tree. Flag-gated features that are part of the product (router, lean prompt) stay,
   marked as such.

## Layout

```
core/                 portable by construction
  boop_config.py      Python: root, state, support dir, key lookup (env > keychain > config.env), venv paths. macOS + Windows aware.
  boop_env.sh         the same for shell helpers
  spec/               language-neutral contracts and golden vectors (PROTOCOLS.md, interject_eval.json)
config/               models.toml (pinned download manifest), model_catalog.json (first-run chooser), helper prompts, projects.example.json
voice/                text-to-speech servers (Kokoro/Qwen3 batch, Kyutai streaming), prosody. Python, run as child processes.
agent/                the lead-agent harness and everything it calls
  lead.sh delegate.sh task_worker.sh   headless Claude Code on DeepSeek/Haiku/a local server: lead, read-only worker, background coding worker
  judge.py            "is this speech for me?" classifier call
  prefire_server.py   drafts an opening while you are still speaking
  memory_store.py     cross-chat user memory: entities, facts, supersession, provenance (flag TANDEM_MEMORY=1)
  memory_graph.py     per-chat roll-up summary + entity graph (older prototype, still used by the router and memory_store)
  safety.py           confirm-before-act gate and audit log for write/external tools (flag TANDEM_PERSONAL_AGENT=1)
  connectors/         contacts and calls, private file index
  mcp/                the MCP tool server (tandem_tools.py) and its groups: pill, computer, vision, app, research, async, personal, lean
decider/              local decision helpers: chat router (route_*), privacy gate (privacy_*). Flag-gated; trained weights not in git.
platform/
  macos/              SwiftPM package: the app. Layers below. Build: scripts/build.sh
  windows/            not started: the contract a Windows shell must satisfy (README only)
ui/                   DESIGN.md: the design language (tokens are in the Swift UI layer today)
scripts/              setup.sh, build.sh, test.sh, check_layers.py, fetch_models.py, gen_mcp_config.py, usage_report.py
tests/                Python tests and fixtures (fake_claude.py is the stream-json stub the Swift `warm` suite runs against)
docs/                 PURPOSE, ARCHITECTURE, INVENTORY, MIGRATION, PORTING, research/
requirements/         pinned Python environments (main, kyutai)
vendor/               git-ignored: speech-swift, cloned and patched by setup.sh
```

## The macOS app, by layer

`platform/macos/Sources/Tandem/`, one SwiftPM module (so layering is a rule checked by script, not by the compiler; see decisions).

| Layer | Contents | May use |
|---|---|---|
| **Core** | Pure logic, `import Foundation` only: `TurnTaking` (is this a finished thought, what does a short utterance mean), `PhraseMatcher`, `VoiceTags` + `SpokenStream` + `SpeechChunker` (what is shown vs spoken, in pieces), `ReplyScrubber` (deterministic AI-tell removal), `RichMarkdown`, `BargeIn` (decision rule), `FollowUpQueue` (what speech during running work means, and the waiting line), `MascotCue`, `CueTimer` | nothing |
| **Platform** | `Paths`/`Repo`, `MicCapture`, `ScreenGrab`, `ScreenOCR`, `AppWatch`, `LoginItem`, `WavFile` | Core |
| **Wake** | `WakeEngine` (VAD + acoustic match + voiceprint gate), `WakeProcessor`, `WakeBank`, `WakeScoring`, `WakeStore`, `AcousticMatcher`, `EnrollmentTuner`, `Profile` | Core, Platform |
| **Voice** | `VoiceStream` (client of the TTS servers, playback, jitter buffer, heard/unheard split), `Transcriber` (Qwen3-ASR) | Core, Platform |
| **Agent** | `AgentSession` (warm lead process per chat, stream-json), prompts, `Directedness`, `Prefire`, `PrivacyGate`, `MemoryHook`, `ControlBus`, `BackgroundResults`, `Trace`, `UsageLog`, `ThinkingTier`, `LiveInterjection` | Core, Platform, Wake, Voice |
| **Setup** | First-run flow: hardware detection, model catalog, resumable installer, permission reads and requests, step model | Core, Platform |
| **State** | `AppState` (phase, transcript, mascot mood), `ChatStore` (history, one agent per chat), `ChatRouter`, `PersonalAgent` (confirm-card bridge) | all below |
| **UI** | Overlay pill, island, chat view, mascot + poses, rich text, trace view, confirm card, enrollment and setup windows, design tokens | State and below; never starts engines |
| **App** | `AppController` (the only wiring of engines to UI), `main.swift` (entry point and dev flags) | everything |
| Checks, Dev | Self-test suites (`--selftest`), demo flags (`--mascot-demo` and friends), setup-flow fakes | everything |

The turn pipeline, end to end: `MicCapture` (echo-cancelled, 16 kHz) feeds `WakeEngine` (idle) or the listening path; `Transcriber` yields
partial text; `TurnTaking` decides when the thought is finished while `Prefire` drafts an opening; `Directedness` rejects speech that
is not for the assistant; `ChatRouter` (if enabled) picks the chat; `AgentSession` streams the reply; `VoiceTags`/`SpokenStream`/
`SpeechChunker` split it into display and speech; `VoiceStream` plays it and reports what was heard; `BargeIn` stops it when you speak.
Speech while the agent works silently does not stop it: the output is held until the words are understood, then they are queued, replace
the work, or stop it (`AppController+FollowUp`).
`AppController` is the only file that knows this order.

## Large files

The three monoliths are split with a mechanical, behaviour-preserving move (`MARK` sections into `extension` files, stored
properties kept in the main declaration, `private` on members relaxed to internal so the pieces see each other):

* `AppController` (1.6k lines) into `AppController` (state + lifecycle, 270), `+Turn`, `+Chats`, `+Interrupt`, `+Control`, `+Debug`, `+Menu`.
* `VoiceStream` (860) into core (280) + `+Text`, `+Server`, `+Playback`, `+Fallback`.
* `AgentSession` (641) into core (230) + `+Warm`, `+OneShot`, `+Events`; `ScreenshotMarkerFilter` into its own file.

Still over 400 lines and worth a real (non-mechanical) refactor next: `ChatRouter` (562), `OverlayView` (525), `Prefire` (518),
`WakeEngine` (513), `WakeProcessor`, `ReplyScrubber` (mostly rule tables), `LiveInterjection`, `SetupFlowView`, and the data-heavy
self-test files.

## Overlaps to resolve (not done here, on purpose)

* Four "decide what to do with this speech" helpers, each its own process and Swift client: `Directedness` + `judge.py` (is it for me),
  `Prefire` (draft an opening), `ChatRouter` + `route_server.py` (which chat), `PrivacyGate` + `privacy_server.py` (may it leave).
  One decision service with one model load would remove three warm-up costs; it needs measurements first.
* Two memory stores: `memory_graph.py` (per-chat summary and graph, used by the router) and `memory_store.py` (cross-chat user memory).
  `memory_store` already imports `memory_graph` for compaction; the end state is one store.
* Two model manifests: `config/models.toml` (what setup downloads, pinned revisions) and `config/model_catalog.json` (what the first-run
  chooser offers by hardware). The catalog should become the single source and generate the TOML.
* Prompt text is spread over `PromptLibrary`, `PromptLean`, `PromptOutput`, `ControlPrompt`, `ComputerPrompt`, `VisionPrompt`.

## Decisions, briefly

* **Keep Swift for the macOS shell; do not translate Core to Python now.** Core is already pure and covered by ~38k assertions in the
  self-tests that run in seconds. A Python port would add an interpreter hop on the audio-latency path and a second place for bugs.
  The cheap way to make it portable is the golden vectors: the self-test cases are the spec, and a port (Rust or Swift-on-Windows,
  see `docs/research/portable-core-plan.md`) is accepted when it passes the same vectors. `core/spec/` is where those vectors move.
* **Python for everything model-bound or tool-shaped.** Kokoro/Qwen3-TTS/Kyutai (MLX today, ONNX later), MCP tools, the judge and
  prefire. Already process-isolated, already cross-platform apart from MLX and the macOS-only tool bodies.
* **One SwiftPM module, folders as layers.** Splitting into several targets would force `public` on hundreds of declarations for no
  runtime gain. Folders plus `check_layers.py` give the same dependency discipline at no cost; promote `Core` to its own target
  when the Windows port needs it (it already imports only Foundation, which also exists on Windows).
* **Name stays Tandem inside the code for now.** Module, support folder (`~/Library/Application Support/Tandem`, which holds the
  voiceprint and chats) and bundle id are unchanged so nothing already enrolled breaks. The rename to Boop is one commit
  (`CFBundleName`, bundle id, support-folder migration) and is not mixed into this restructuring.
* **Privacy gate.** Several gates, by design not one: the voiceprint gate (only your voice wakes it), the directedness judge (speech
  not for it is dropped), the spoken-confirmation gate for risky tools (`agent/safety.py`, `Agent/PrivacyGate`), the secret and
  credential filters in the screen and file tools, and the local text classifier that decides whether an utterance may go to the cloud
  at all (`decider/privacy_*`, flag `TANDEM_PRIVACY_GATE=1`, default off). Its trained heads are not in git; train with the scripts in the
  old tree or ask for the weights.

## State and secrets (what is never in the repo)

| What | Where it lives | How code finds it |
|---|---|---|
| API keys | macOS Keychain (`service boop`, account `deepseek`/`anthropic`), or `~/.config/boop/config.env` (0600) | `boop_config.deepseek_key()` / `boop_load_deepseek_key` |
| Voiceprint, wake takes, enrollment profile | `<support dir>/profile.json`, `takes/` | `Paths.support` / `boop_config.support_dir()` |
| Chats, memory graph, usage log, caches | `<support dir>` (`chats/`, `memory.sqlite`, `usage.jsonl`, `voice-cache/`) | same |
| Agent MCP config (paths, optional graph token) | `.boop/agent-home/mcp.json`, generated by `scripts/gen_mcp_config.py` | `Repo.agentHome` |
| Project registry (your folders) | `~/.config/boop/projects.json`; the repo ships `config/projects.example.json` | `boop_config.projects_file()` |
| Models | Hugging Face cache and `~/Library/Caches/qwen3-speech`, pinned in `config/models.toml` | `scripts/fetch_models.py` |
| Test recordings | `tests/data/` (git-ignored) or `BOOP_TEST_DATA` | `Repo.testData` |

## Adding things

* A new helper process: put it in `voice/`, `agent/` or `decider/`, speak JSON lines on stdio, document the frames in `core/spec/PROTOCOLS.md`, add a fixture under `tests/`.
* A new agent tool: add a module under `agent/mcp/` with `register(mcp)` and one line in `tandem_tools.py`; mention it in `tools_guide`.
* New Swift logic with no framework needs: Core, with a `*Checks.swift` suite. If it needs AppKit/SwiftUI/AVFoundation it is not Core.
