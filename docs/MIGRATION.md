# Migration record

How `~/voice-agent` (plus `~/voice-agent/portable` and `~/boop`) became this repository, so the move can be reviewed and repeated.

Last sync from the working tree: 2026-10-12 11:02 (other agents were still editing it; later changes there are not here).

## Method

1. **Copy, never move.** A script holds the old-path to new-path table below and copies each file; the old trees are untouched.
2. **Re-sync with a 3-way merge.** The old tree kept changing while this was built. A baseline copy of each file as last taken lets `git merge-file` carry both the source changes and the edits made here.
3. **Mechanical post-edits, each a small idempotent script:** rewrite hard-coded `~/voice-agent/...` paths to `Repo.path(...)`; lift `WavFile` out of the enrollment view; lift the setup-flow fakes and demo into `Dev/`; patch `build_app.sh`; split three oversized classes at their `MARK` sections.
4. **Verify after every stage:** `scripts/check_layers.py`, `swift build`, `scripts/test.sh` (Python tests plus 16 Swift self-test suites).
5. **Review the delta.** `diff` of every migrated file against its source shows only: path rewrites, comment path updates, `Repo`/`WavFile`/`SetupFlowDemo` extraction, the key-lookup and support-folder changes in Python, and the removal of personal pieces listed in `INVENTORY.md`.

## Swift: old file to layer (`platform/macos/Sources/Tandem/<Layer>/`)

The old location was flat: `TandemApp/Sources/Tandem/<File>.swift`.

| Layer | Files |
|---|---|
| Core | BargeIn, CueTimer, MascotCue, PhraseMatcher, ReplyScrubber, RichMarkdown, SpeechChunker, SpokenStream, TurnTaking, VoiceTags |
| Platform | AppWatch, LoginItem, MicCapture, Paths, ScreenGrab, ScreenOCR |
| Wake | AcousticMatcher, EnrollmentTuner, Profile, WakeBank, WakeEngine, WakeProcessor, WakeScoring, WakeStore |
| Voice | Transcriber, VoiceStream |
| Agent | AgentSession, BackgroundResults, ComputerPrompt, ControlBus, ControlPrompt, Directedness, LiveInterjection, MemoryHook, Prefire, PrefireGlue, PrivacyGate, PromptLean, PromptLibrary, PromptOutput, ThinkingTier, Trace, UsageLog, VisionPrompt |
| Setup | SetupFlowModel, SetupFlowPermissions, SetupHardware, SetupModelChooser, SetupModelInstaller, SetupModels |
| State | AppState, ChatRouter, ChatStore, PersonalAgent |
| UI | ChatListView, ChatView, ConfirmUI, DesignTokens, Enrollment, IslandView, LiveStatus, Mascot, MascotChoreography, MascotPoses, OverlayView, RichText, ScreenshotPreview, SetupFlowView, SetupFlowWindow, Theme, TraceView, VoiceIcon |
| App | AppController, main |
| Checks | BargeInChecks, ChannelChecks, ChatsChecks, ComputerChecks, ControlChecks, MascotChecks, PersonalChecks, PrefireChecks, PrefireInterjectChecks, PrefirePlanChecks, PrivacyChecks, ReplyScrubberChecks, RouterChecks, SelfTest, SetupFlowChecks, StreamTTSChecks, TurnChecks, UIChecks, VoiceChecks, WakeChecks, WarmChecks |
| Dev | ChatsDemo, DemoShot, IslandDemo, MascotDemo, RichDemo |

Split during the move: `AppController` into `AppController`, `+Turn`, `+Chats`, `+Interrupt`, `+Control`, `+Debug`, `+Menu`; `VoiceStream` into `VoiceStream`, `+Text`, `+Server`, `+Playback`, `+Fallback`; `AgentSession` into `AgentSession`, `+Warm`, `+OneShot`, `+Events`, plus `ScreenshotMarkerFilter`. Extracted: `WavFile` (from `Enrollment`) and `SetupFlowDemo` + fakes (from `SetupFlowWindow`). Dropped: `ReplyVoice` (unreferenced).

## Everything else: old path to new path

| Old | New |
|---|---|
| `tools/connectors/__init__.py` | `agent/connectors/__init__.py` |
| `tools/connectors/contacts_calls.py` | `agent/connectors/contacts_calls.py` |
| `tools/connectors/file_index.py` | `agent/connectors/file_index.py` |
| `tools/delegate.sh` | `agent/delegate.sh` |
| `tools/judge.py` | `agent/judge.py` |
| `tools/lead.sh` | `agent/lead.sh` |
| `tools/app_tools.py` | `agent/mcp/app_tools.py` |
| `tools/async_tools.py` | `agent/mcp/async_tools.py` |
| `tools/computer_tools.py` | `agent/mcp/computer_tools.py` |
| `tools/lean_tools.py` | `agent/mcp/lean_tools.py` |
| `tools/personal_tools.py` | `agent/mcp/personal_tools.py` |
| `tools/pill_tools.py` | `agent/mcp/pill_tools.py` |
| `tools/research_tools.py` | `agent/mcp/research_tools.py` |
| `tools/tandem_tools.py` | `agent/mcp/tandem_tools.py` |
| `tools/vision_tools.py` | `agent/mcp/vision_tools.py` |
| `tools/memory_cli.py` | `agent/memory_cli.py` |
| `tools/memory_graph.py` | `agent/memory_graph.py` |
| `tools/memory_store.py` | `agent/memory_store.py` |
| `tools/prefire_server.py` | `agent/prefire_server.py` |
| `tools/safety.py` | `agent/safety.py` |
| `tools/task_worker.sh` | `agent/task_worker.sh` |
| `TandemApp/model_catalog.json` | `config/model_catalog.json` |
| `tools/prompts/lean/config.example.json` | `config/prompts/lean_config.example.json` |
| `tools/prompts/lean/tools.json` | `config/prompts/lean_tools.json` |
| `tools/prompts/prefire_plan_system.txt` | `config/prompts/prefire_plan_system.txt` |
| `tools/prompts/prefire_system.txt` | `config/prompts/prefire_system.txt` |
| `tools/prompts/interject_eval.json` | `core/spec/interject_eval.json` |
| `tools/decider/backends.py` | `decider/backends.py` |
| `tools/decider/data/privacy_thresholds.json` | `decider/data/privacy_thresholds.json` |
| `tools/decider/privacy_policy.py` | `decider/privacy_policy.py` |
| `tools/privacy_server.py` | `decider/privacy_server.py` |
| `tools/decider/route.py` | `decider/route.py` |
| `tools/decider/route_scripts.json` | `decider/route_scripts.json` |
| `tools/route_server.py` | `decider/route_server.py` |
| `tools/decider/schema.py` | `decider/schema.py` |
| `tools/decider/schema_privacy.py` | `decider/schema_privacy.py` |
| `docs/PERSONAL_AGENT.md` | `docs/PERSONAL_AGENT.md` |
| `portable/bench/README.md` | `docs/research/portable-bench/README.md` |
| `portable/bench/bench.py` | `docs/research/portable-bench/bench.py` |
| `portable/bench/combo.py` | `docs/research/portable-bench/combo.py` |
| `portable/docs/PLAN.md` | `docs/research/portable-core-plan.md` |
| `portable/pipeline/bench_pipeline.py` | `docs/research/portable-pipeline/bench_pipeline.py` |
| `portable/pipeline/export_decider.py` | `docs/research/portable-pipeline/export_decider.py` |
| `portable/pipeline/parity.py` | `docs/research/portable-pipeline/parity.py` |
| `portable/pipeline/results_pipeline.jsonl` | `docs/research/portable-pipeline/results_pipeline.jsonl` |
| `portable/pipeline/voice_pipeline.py` | `docs/research/portable-pipeline/voice_pipeline.py` |
| `docs/SETUP_STUDY.md` | `docs/research/setup-study.md` |
| `docs/WINDOWS.md` | `docs/research/windows-study.md` |
| `TandemApp/Package.resolved` | `platform/macos/Package.resolved` |
| `TandemApp/Package.swift` | `platform/macos/Package.swift` |
| `TandemApp/build_app.sh` | `platform/macos/build_app.sh` |
| `tools/usage_report.py` | `scripts/usage_report.py` |
| `tools/fake_claude.py` | `tests/fixtures/fake_claude.py` |
| `tools/pill_tools_fakeapp.py` | `tests/fixtures/pill_tools_fakeapp.py` |
| `tools/memory_selftest.py` | `tests/test_memory.py` |
| `tools/personal_selftest.py` | `tests/test_personal.py` |
| `tools/plan_check.py` | `tests/test_plan_schema.py` |
| `docs/DESIGN.md` | `ui/DESIGN.md` |
| `tools/kyutai_stream.py` | `voice/kyutai_stream.py` |
| `tools/prosody.py` | `voice/prosody.py` |
| `tools/tts_server.py` | `voice/tts_server.py` |
| `tools/tts_stream_server.py` | `voice/tts_stream_server.py` |

New files with no old counterpart: `core/boop_config.py`, `core/boop_env.sh` (from `~/boop`, adapted), `config/models.toml`, `config/projects.example.json`, `requirements/*.txt`, `.python-version`, `platform/macos/patches/` (from `~/boop`), everything in `scripts/` except `usage_report.py`, `tests/test_config.py`, all of `docs/` except `research/`, `core/spec/PROTOCOLS.md`, `platform/windows/README.md`.

## Not migrated

See `INVENTORY.md` for the reason per item: build output and venvs, `speech-swift/` (re-cloned), all audio and recordings, screenshots, benches and evals, training data and trained weights, `agent-home/mcp.json` (secret), `tools/projects.json` (personal), the empty Rust crates under `portable/`, `AGENT_BRIEF.md` (folded into `ARCHITECTURE.md` and `core/spec/PROTOCOLS.md`), the `~/boop` shell UX and stale copies.
