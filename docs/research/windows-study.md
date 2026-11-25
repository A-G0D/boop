# Boop (Tandem) on Windows: module-by-module analysis (2026-10-12)

Builds on `portable/docs/PLAN.md` (benchmarks and the Rust + sherpa-onnx + Tauri recommendation are taken as given and not redone). Analysis from code reading only; the Windows machine was off, nothing here was run on Windows.
Evidence tags: [C] read in this repo today, [P] primary doc fetched 2026-10-12, [PLAN] from PLAN.md, [K] my own knowledge, not re-verified (treat as a to-check), [O] opinion.

## 0. What Boop actually is (the part PLAN.md under-weights)

Boop is four things glued together, and only the first two are hard on Windows:

1. **Audio/ML front end** (Swift + speech-swift on CoreML/MLX): mic with echo cancellation, VAD, KWS wake word + voiceprint gate, ASR, turn taking, streaming TTS, barge-in. [C]
2. **Overlay UI** (SwiftUI/AppKit): notch pill, mascot rig, chat view, rich text, status item. [C]
3. **Agent brain**: Swift spawns `tools/lead.sh` -> headless `claude` CLI pointed at DeepSeek's Anthropic-compatible endpoint, speaking stream-json, with `tools/tandem_tools.py` (+ computer/app/pill/vision/research/async/memory tools) as an MCP server. [C: AgentSession.swift, lead.sh, delegate.sh]
4. **Mac control tools**: AppleScript, `screencapture`, `lsappinfo`, `osascript`, `launchctl`, `pbpaste`, Vision OCR. [C]

Key facts that change the plan:

- **No Keychain, no TCC-gated global hotkey, no Accessibility API use in the Swift app.** `grep` finds no Keychain/`SecItem`, no `CGEvent` taps, no `AXIsProcessTrusted`. API keys are read by shell/Python from `~/local-graph-backend/.env` [C]. So "Credential Manager instead of Keychain" is a new feature to build, not a port. Wake is voice-only; the only "hotkey-like" entry is right-click on the menu bar icon (manual mode) [C]. A Windows global hotkey is therefore an addition, not a port.
- **The mac permission surface is just three**: Microphone (`AVCaptureDevice.requestAccess`), Screen Recording (`CGPreflightScreenCaptureAccess`/`CGRequestScreenCaptureAccess`), Automation (AppleScript per app) [C]. Windows has a much smaller one (section 5).
- **Claude Code itself runs natively on Windows 10 1809+ / x64 and ARM64**, installs with `irm https://claude.ai/install.ps1 | iex` or `winget install Anthropic.ClaudeCode`, uses Git Bash for its Bash tool if Git for Windows is present, otherwise a PowerShell tool; native Windows has no sandboxing (WSL2 only) [P: code.claude.com/docs/en/setup, fetched 2026-10-12]. So the brain loop is portable; only `lead.sh`/`delegate.sh` (bash, `PATH` with `/opt/homebrew/bin`, `exec env -u ...`) need a Windows launcher.
- **TTS and "local decider" are MLX Python sidecars today** (`tts_server.py` Qwen3-TTS/Kokoro on MLX, `tts_stream_server.py`+`kyutai_stream.py` Kyutai on `moshi_mlx`, `interject_server.py` Qwen3-0.6B-4bit MLX, `route_server.py` mlx_lm) [C]. None of these run on Windows. This is where the model decisions in section 3 matter.
- Much of the 24k lines is **test/demo code**: ~25 `*Checks.swift`/`*Demo.swift`/`SelfTest` files and ~15 bench/check Python tools. These are dev scaffolding; they port only as needed to regression-test the Rust logic (they are also the best executable spec for it).

## 1. Inventory: Swift (`TandemApp/Sources/Tandem`, 79 files)

Legend: **L** = pure logic, port mechanically (agent translates Swift -> Rust or TS; no platform API). **A(x)** = portable with adapter x. **W(x)** = needs Windows reimplementation using x. **Spec** = dev test/demo code; do not port, use as test vectors. Line counts [C].

### 1a. Audio, speech, wake
| File | Lines | Class | Notes |
|---|---|---|---|
| MicCapture | 142 | **W**: WASAPI capture (cpal) + AEC3 with render-loopback reference | Uses `AVAudioEngine` + `setVoiceProcessingEnabled`, and only enables AEC on built-in speakers (headphones skip it, because VPIO makes BT audio thin). Windows rule should be the same: probe the default render endpoint form factor (`PKEY_AudioEndpoint_FormFactor`) and enable AEC only for Speakers/Laptop speakers. `AVAudioEngineConfigurationChange` -> `IMMNotificationClient` device-change events. Mic permission: see section 5 |
| VoiceStream | 860 | **W** (playback) + **A** (protocol) | Spawns the python voice server, reads binary frames `RATE/RDY/PCM/END`, plays PCM through a shared engine so AEC sees the render signal. Windows: playback via WASAPI shared-mode render (cpal/rodio), same Rust process as AEC so the reference is sample-aligned. The wire protocol is already clean (`kind,u32 job,u32 len,payload`) and can stay as the in-process trait boundary. `~/voice-agent/.venv*/bin/python` paths go away |
| Transcriber | 24 | **W**: sherpa-onnx ASR (Moonshine / Parakeet) | Qwen3-ASR is MLX. See section 3 |
| WakeEngine | 513 | **A** (model runtime) + **L** (state machine) | Always-on KWS + voiceprint gate + command listening. State logic is pure; the model calls change to ONNX |
| WakeProcessor | 420 | **A**: ONNX Silero VAD + sherpa-onnx KWS | VAD gate + template match |
| AcousticMatcher, WakeScoring, WakeBank, WakeStore, EnrollmentTuner, PhraseMatcher | 121, 97, 184, 128, 120, 111 | **L** (Accelerate -> `ndarray`/plain loops; 320-dim cosine/DTW style math) | `Accelerate` vDSP calls (3 files) become simple Rust; the 320-dim encoder frames come from the KWS Zipformer encoder, so the **template encoder must be the same model in ONNX or all enrolled templates are invalid** (they are, by design, per-machine anyway) |
| Enrollment | 402 | **L** + UI | Voice enrollment flow; UI part moves to the web UI. `NSWindow level .floating` for the panel |
| Profile | 52 | **L** | JSON, per-user |
| BargeIn | 164 | **L**, **needs re-tune** | Echo-floor based thresholds tuned on Mac VPIO residual; AEC3 residual on laptop speakers differs. Keep algorithm, re-run `BargeInChecks` sweep on Windows recordings |
| TurnTaking, Directedness (97), LiveInterjection (408), CueTimer, SpeechChunker, SpokenStream (290), VoiceTags (214), ReplyScrubber (415), ThinkingTier, PromptLean/PromptLibrary/PromptOutput/ComputerPrompt/ControlPrompt/VisionPrompt | | **L** | Pure text/logic (stated as such in file headers: "no audio", "< 1 ms", "Pure"). Directedness shells out to `judge.py` (DeepSeek HTTP call) -> becomes a direct HTTPS call in Rust |
| Prefire (515), PrefireGlue | | **L** + **A** | Voice side of prefire; helper is `prefire_server.py` (DeepSeek HTTP, not MLX) so the helper becomes an in-process HTTP call |
| ChatRouter (562) | | **L** | Feature flag default OFF; shells to `route_server.py` (MLX decider). Either skip (OFF) or reimplement the decider call as cloud/ONNX |
| ReplyVoice | 20 | cut | "placeholder until duplex voice is wired" [C] |

### 1b. Agent, state, storage
| File | Lines | Class | Notes |
|---|---|---|---|
| AgentSession | 641 | **A**: process spawn + stream-json | `Process()` + `/bin/bash lead.sh` -> `tokio::process::Command` launching `claude.exe` (or a small `lead.ps1`/Rust launcher) with the same env (`ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, ...). Kill-tree on cancel needs a **Job Object** (`start_new_session`/process group on mac -> `CREATE_NEW_PROCESS_GROUP` + job object on Windows) |
| ChatStore, ChatListView/ChatView (UI), BackgroundResults, UsageLog, Trace, Paths, ControlBus | 254, 78, 133, 111, 62, 172, 32, 130 | **A**: path adapter | `~/Library/Application Support/Tandem` -> `%APPDATA%\Tandem` (`dirs` crate / Tauri `app_data_dir`). ControlBus is a **file-based channel** between MCP tools and the app [C]; works as-is on NTFS if atomic rename is used (Windows rename-over-open-file semantics differ: use `MoveFileEx(REPLACE_EXISTING)` / retry). BackgroundResults is a folder watcher: `notify` crate |
| AppState, AppWatch (35) | | **L** / **W** | AppWatch logs app launch/quit/focus via `NSWorkspace` -> `SetWinEventHook(EVENT_SYSTEM_FOREGROUND)` + process snapshot. Optional (debug event log only); can cut |
| LoginItem | 25 | **W**: HKCU `...\CurrentVersion\Run` value (Tauri autostart plugin writes it) or Task Scheduler "At log on" | Not `SMAppService`. Registry Run key is simplest, no UAC; Task Scheduler needed only for delayed start/retry [K] |
| main.swift | 156 | **W** | Argument dispatch for `--selftest`, `--windows` (used by computer_tools to list windows!), `--no-audio`. Replace with the Rust binary's CLI. Note `computer_tools.py` calls the Tandem binary for `--windows`/screen capture because TCC permission belongs to Tandem.app; on Windows no such coupling is needed |

### 1c. Screen
| File | Lines | Class | Windows |
|---|---|---|---|
| ScreenGrab | 47 | **W** | ScreenCaptureKit -> Windows.Graphics.Capture (WGC) or DXGI Desktop Duplication/GDI BitBlt. WGC via window/monitor interop (`IGraphicsCaptureItemInterop::CreateForWindow/Monitor`) for an unpackaged desktop app needs no picker; the system draws a yellow border (can be disabled on Win11 with the borderless capture permission, `ms-settings:privacy-graphicscapturewithoutborder`) [P: learn.microsoft.com screen-capture 2026-08; the picker-less interop path is [K]]. For a silent still screenshot GDI `BitBlt`/DXGI duplication shows no border and needs no consent [K]; use `xcap` / `windows-capture` crate. DRM/protected and some GPU-accelerated windows come out black with GDI; WGC is better there |
| ScreenOCR | 75 | **W**: `Windows.Media.Ocr.OcrEngine` | On-device, Win10+, languages from user profile (`TryCreateFromUserProfileLanguages`), returns lines/words with bounding boxes; needs an OCR language pack installed [P: learn.microsoft.com OcrEngine, updated 2025-11]. Bonus: max image dimension via `MaxImageDimension`, so downscale/tile large screens. Alternative with no language-pack dependency: Tesseract or an ONNX OCR (PaddleOCR via sherpa/ort) [O] |
| ScreenshotPreview | 149 | **W**: UI | Floating non-activating window, see section 4 |
| DemoShot | 34 | Spec | |

### 1d. UI (SwiftUI/AppKit)
| File | Lines | Class | Notes |
|---|---|---|---|
| OverlayView | 525 | **W**: Tauri overlay window + web UI | NSPanel .statusBar level, `.nonactivatingPanel`, `ignoresMouseEvents` toggled by a global mouse monitor over `interactiveRect`, `.canJoinAllSpaces/.fullScreenAuxiliary`, notch geometry from `safeAreaInsets/auxiliaryTopLeftArea`. See section 4 |
| IslandView | 228 | **W**: re-implement as HTML/CSS/TS | |
| Mascot (331), MascotPoses (376), MascotChoreography (141), MascotCue (147) | | **L** (rig math, damped springs) + **W** (drawing) | Poses are "animated channels... each a damped spring chasing the pose target"; the springs are portable math, the drawing is SwiftUI Shapes/Canvas and needs a re-render in SVG/Canvas2D/WebGL. See mascot options in section 4 |
| VoiceIcon | 131 | **W** | Lucide `audio-lines`/`loader`: just use `lucide` icons in web |
| Theme | 36 | **A**: CSS variables | DESIGN.md tokens; Inter font bundled |
| RichText (187), RichMarkdown (270) | | RichMarkdown **L** (pure parser); RichText **W** | Trivially replaced by a markdown renderer in the web UI (the Swift parser exists because SwiftUI lacks one) |
| TraceView | 211 | **W** | Details disclosure; ImageIO thumbnailing -> web `<img>` |
| LiveStatus | 217 | **L** | "Pure: derived from the ..." status line |
| MascotDemo, IslandDemo, ChatsDemo, RichDemo | | Spec | Useful as scripted UI states for Windows screenshot tests |
| AppController | 1577 | **W** (shell) over **L** (flow) | The hub: status item (`NSStatusItem` + NSMenu) -> Tauri tray + menu; wake flow, timers, dismissal are logic to re-express in Rust. This is the single largest piece of re-expression work (about 1.5k lines of mixed UI glue) |

### 1e. Dev/test only (do not port; keep as specs)
AppState-adjacent `*Checks.swift` (BargeInChecks, ChannelChecks, ChatsChecks, ComputerChecks, ControlChecks, MascotChecks, PrefireChecks, PrefireInterjectChecks, PrefirePlanChecks, ReplyScrubberChecks, RouterChecks, StreamTTSChecks, TurnChecks, UIChecks, VoiceChecks, WakeChecks, WarmChecks), SelfTest. About 3.8k lines. Agents should port the **case tables** (inputs/expected outputs) into Rust `#[test]`s; this is how parity with the Mac behaviour is proven without a Mac running in CI.

Rough totals [C estimate]: ~35% of Swift lines are pure logic (port by translation), ~25% are tests/demos (spec only), ~40% are UI/audio/platform glue (rewrite).

## 2. Inventory: Python tools

### 2a. MCP/agent tools (what the lead agent can call) [C]
Total 55 registered tools in the five files below, plus research (keyless web), async (background job) and memory tools. Recommendation: **one Rust (or single-file, `uv`-bundled Python) MCP server** exposing a Windows-appropriate tool set; do not ship a 100+ MB Python runtime for 30 small tools [O]. If the server stays Python, all `/bin/bash -c`, `lsof`, `ps`, `launchctl`, `pbpaste` calls must be rewritten anyway.

**tandem_tools.py** (456 lines, `sh()` = `/bin/bash -c` with `ENV` PATH)
| Tool | Class | Windows |
|---|---|---|
| projects_list, project_overview, project_read, project_search, project_changes, project_todos | A | Reads project registry JSON + files + `git -C`; works if `git.exe` on PATH. `project_overview` calls `lsof -nP -iTCP:PORT` -> `Get-NetTCPConnection -State Listen` / `netstat -ano` |
| project_ask, project_task, project_action | A | Spawn `delegate.sh`/`task_worker.sh` -> PowerShell/Rust launcher for `claude.exe`; project "actions" are user-defined shell strings, need `cmd /c` vs bash decision (Git Bash if installed) |
| jobs, job_result, job_cancel | A | Folder-based jobs, process-group kill -> Job Object |
| system_status, processes | W | `ps` -> `Get-Process` / `sysinfo` crate (CPU%, RSS, uptime) |
| services, service_control | W/cut | `launchctl` for two personal LaunchAgents (`com.localgraph.dev`, `com.researchagent.daily`) = the owner's own services. Cut for consumer build; for the owner's Windows box use `sc.exe` / Task Scheduler (`schtasks /run`) |
| usage_status, github_overview | A | Reads own usage log / `gh` CLI. `gh` has a Windows build. github_overview scans local repos |
| notes_search | W/cut | Uses Mac notes location (check); cut unless a Windows notes source (OneNote, Obsidian vault folder) is chosen |
| disk_report | W | `df`/`du` -> `GetDiskFreeSpaceEx` / `sysinfo`; `du` tree sizes via a Rust walker |
| mac_notify | W | `osascript display notification` -> Windows toast: WinRT `ToastNotificationManager` (`tauri-plugin-notification` / `winrt-notification`). Unpackaged apps need an AppUserModelID shortcut in Start menu for toasts to show (installer creates it) [K] |
| mac_open | W | `open` -> `ShellExecuteW` (`opener` crate). App-by-name `open -a` -> resolve via Start Menu shortcuts (`Get-StartApps`) |
| clipboard | W | `pbpaste` -> Win32 `GetClipboardData(CF_UNICODETEXT)` (`arboard` crate). Note Windows clipboard history/cloud sync can expose secrets, same as mac |
| deep_think, tools_guide | L | HTTP/text |

**app_tools.py** (205; `lsappinfo`, AppleScript `tell application`, `.app` bundles)
| Tool | Class | Windows |
|---|---|---|
| apps_running | W | `EnumWindows` + `IsWindowVisible` + `GetWindow(GW_OWNER)` filtering tool windows / cloaked (`DwmGetWindowAttribute DWMWA_CLOAKED`) for "regular apps"; names from process `FileDescription` |
| app_launch | W | `ShellExecuteW`, or AppsFolder `shell:AppsFolder\<AUMID>` for Store apps; name resolution from Start Menu .lnk + `Get-StartApps` (replaces `/Applications/*.app` scan in `_installed`) |
| app_focus, window_focus | W, with caveats | `SetForegroundWindow` is restricted: only succeeds if the caller is the foreground process, received the last input event, foreground lock timeout expired, was started by the foreground process, etc.; otherwise Windows flashes the taskbar button [P: learn.microsoft.com SetForegroundWindow, 2025-10]. Because Boop is triggered by voice (no input event), expect failures. Workarounds: (a) `AllowSetForegroundWindow` is unavailable since the *target* must be granted; (b) synthesize a harmless ALT key via `SendInput` before the call (widely used hack [K]); (c) `AttachThreadInput` to the foreground thread (fragile [K]); (d) UI Automation `SetFocus` / `WindowPattern.SetWindowVisualState`; (e) minimize/restore trick. Plan: implement (b)+restore, then verify by re-reading the foreground window and **report honestly** if it failed (tool already has `_wait_front`) |
| app_hide | W | `ShowWindow(SW_MINIMIZE)`/`SW_HIDE` (Windows has no per-app "hide"; minimize all windows of the pid) |

**computer_tools.py** (298)
| Tool | Class | Windows |
|---|---|---|
| screen_text | W | WGC/BitBlt capture + `Windows.Media.Ocr`; crop `top/window` via `GetWindowRect`/`DwmGetWindowAttribute(EXTENDED_FRAME_BOUNDS)`; replaces `screencapture -l`, `sips` |
| frontmost | W | `GetForegroundWindow` + title (`GetWindowTextW`) + process; **browser tab title/URL**: no AppleScript. Options: UI Automation read of the address bar (`IUIAutomation`, Chrome/Edge expose `Edit` named "Address and search bar"; needs `--force-renderer-accessibility` in some Chromium versions [K]), or a browser extension, or Chrome DevTools Protocol if the user starts the browser with a debug port (invasive). Recommend UIA address bar read, title-only fallback (window title already contains the tab title) |
| open_apps | W | as apps_running, plus window titles via `EnumWindows` (replaces `--windows` from the Tandem binary) |
| browser_tabs | W/degrade | Full tab list: only via CDP/extension. UIA can read the tab strip of Chrome/Edge (TabItem elements) in practice [K, fragile]. Realistic v1: return the active tab only; mark the full list cut |
| finder_selection | W | Explorer selection: `Shell.Application` COM `Windows()` -> `Document.SelectedItems()` for the foreground Explorer window. Works without UIA [K]; Desktop selection is a separate special case |
| recent_files | A | `os.scandir` mtime walk of home; skip list (`.Trash`, `Pods`, ...) gains `AppData`, `$Recycle.Bin`, `node_modules`. Windows also has `%APPDATA%\Microsoft\Windows\Recent` .lnk files (cheap) |
| file_preview | A | Plain file read; `_denied` secrets list must add Windows credential locations (`%APPDATA%\Microsoft\Credentials`, `.ssh` still applies) |

**pill_tools.py** (238; talks to the app over ControlBus files, not macOS APIs)
All 15 tools (pill_extend, pill_close, pill_show, chat_open/new/list/close/clear/search/recent, trace_open, voice_stop/say/speed, listen_extend): **A**, only `support_dir()` path change. These are the app's own control plane and port with the ControlBus.

**vision_tools.py** (207)
| Tool | Class | Windows |
|---|---|---|
| look_at_screens, screenshot_only | W | per-monitor capture (`screencapture -D n` -> enumerate monitors via `EnumDisplayMonitors`; `xcap::Monitor::all()`), `_shrink` via `sips` -> `image` crate resize; `ask_vision` is an HTTP call to a vision model (check which): portable |
| look_at_window | W | window capture: WGC `CreateForWindow`, or `PrintWindow(PW_RENDERFULLCONTENT)` which also handles layered/GPU windows better than BitBlt [K] |

**Other tool-side Python** (not in the 5 requested files, for completeness)
| File | Class | Notes |
|---|---|---|
| research_tools.py (496) | A | HTTP only; cache dir path; one `subprocess` call at 331 (check which binary) |
| async_tools.py (230) | A | `delegate.sh` via `/bin/bash`, `start_new_session=True` -> `CREATE_NEW_PROCESS_GROUP|DETACHED_PROCESS` + Job Object. `signal` kill group -> `taskkill /T` |
| memory_graph.py (158) | A | sqlite + HTTP (DeepSeek); portable as-is |
| lean_tools.py | L | tool-schema trimming |
| lead.sh, delegate.sh, task_worker.sh, build.sh | W | bash. Replace with Rust launcher or `.ps1`. If Git for Windows is installed they run under Git Bash, but do not depend on that for end users |

### 2b. Model servers and benches
| File | Class | Windows |
|---|---|---|
| tts_server.py (388), tts_stream_server.py (252), kyutai_stream.py (249), kyutai_voices.py | **W (MLX-only)** | `mlx`, `mlx_audio`, `moshi_mlx`: no Windows build. Replace by in-process sherpa-onnx TTS (Piper/Kokoro) for local tier, hosted GPU/cloud TTS for quality tier (section 3). Reusable: `Shaper` (silence squeeze), phrase cache, the binary frame protocol, `-38 dB` tail trim logic: port to Rust |
| interject_server.py, route_server.py | **W (MLX-only)** | Qwen3-0.6B-4bit MLX / mlx_lm. Replace by llama.cpp / onnxruntime-genai small model, or a rules + tiny classifier, or cloud (PLAN routing table). prefire_server.py is HTTP-only (DeepSeek): portable |
| judge.py, prefire_server.py, prefire_eval/check, plan_check, cache_proxy.py, cache_bench/model, usage_report.py, quality_*.py | A | Pure HTTP/json; keep as Python dev tools or drop. `~/local-graph-backend/.env` key lookup -> Credential Manager/env (section 5) |
| fake_claude.py, bargein_render.py, mascot_shots.py (uses screencapture), pill_tools_fakeapp.py, tts_*_check/metrics/bench, voice_*_check/bench, lead_bench, warm_probe, interject_bench, kyutai_bench, prosody.py, tts_files_metrics.py, vision_app_check.py, arm_probe.py (empty) | Spec/dev | Not shipped. `fake_claude.py` is valuable: it lets CI test the agent loop on Windows without keys |

## 3. Models: what is MLX/CoreML-locked and what replaces it

| Today (Mac) | Backend | Windows replacement | Notes / numbers |
|---|---|---|---|
| Qwen3-ASR (Transcriber, WakeEngine command capture) | MLX | **Moonshine tiny int8** (lite), Moonshine base / Parakeet v3 int8 (standard) via sherpa-onnx; cloud ASR as dynamic fallback | Measured on M5 Pro, 1 thread: Moonshine tiny RTF 0.022, 395 MB; Whisper tiny.en RTF 0.034, 642 MB [PLAN results.jsonl] |
| Parakeet / ParakeetStreaming (speech-swift) | CoreML | sherpa-onnx has Parakeet ONNX exports [PLAN] | Not benchmarked |
| Silero VAD (CoreMLSileroInference) | CoreML | Silero ONNX in ORT | 0.1 ms/frame p50 (32 ms frame), 67 MB [PLAN]. Check Silero licence note in PLAN section 5.10 |
| KWS Zipformer 3M "aufklarer/KWS-Zipformer-3M-CoreML-INT8" (icefall, gigaspeech) | CoreML | **sherpa-onnx has KWS for the same icefall Zipformer family** [K: sherpa-onnx KeywordSpotter] -> use the original ONNX export, not the CoreML conversion | Need to confirm token/BPE and keyword-boost parity; and the AcousticMatcher uses *encoder frames* (320-dim), so the exact encoder must be exposed |
| WeSpeaker / ReDimNet2 voiceprint gate | CoreML | WeSpeaker ONNX originals exist; sherpa-onnx speaker-embedding extractor [K] | Not benchmarked |
| SmartTurn (SpeechVAD) | CoreML | Smart Turn v3.2 ONNX (8 MB int8) [PLAN] | |
| Qwen3-TTS 1.7B (clone voice) / Kokoro MLX / Kyutai DSM 1.6B (streaming) | MLX | Local: **Piper-class** (RTF 0.045 at 1 thread, 0.022 at 4 threads, 290 MB) or **Kokoro int8** (RTF 0.31/0.15; 337-347 MB) [PLAN results.jsonl]. Cloud: hosted TTS | **The "user's cloned voice" feature does not exist locally on a CPU i5**. Qwen3-TTS 1.7B and Kyutai 1.6B are GPU-class. Voice cloning on Windows = cloud TTS (Cartesia/ElevenLabs/hosted Kyutai on a GPU box) or ship a stock voice. This is a product decision, flagged below |
| Qwen3-0.6B-4bit interjection / mlx_lm router | MLX | llama.cpp (Qwen3-0.6B Q4 ~ 400 MB, runs on CPU) or just a rules + cloud call | On an i5/8 GB it competes with ASR/TTS for cores; PLAN's recommendation (rules + <100M classifier locally, cloud for anything contextual) stands |

**i5 / 8 GB budget** (PLAN extrapolation: i5 ~3-4x slower than M5, unverified): lite stack = Silero + Moonshine tiny + Piper-low + KWS + speaker-embed + Smart Turn + AEC3 ~ 0.6 GB RSS, RTF well under 1 on one core. Kokoro int8 is real-time only with 4 free threads (~0.5-0.6 estimated). Because AEC3, KWS and VAD run continuously on the same cores as TTS during barge-in, cap TTS threads at 2 and make Kokoro opt-in. Wake-word always-on cost is the unmeasured item that matters most for battery (Mac figure not in results.jsonl) [O].

**Models not measured anywhere yet**: KWS Zipformer ONNX on CPU, WeSpeaker ONNX, Smart Turn, AEC3, Parakeet, streaming (first-chunk) TTS time. All are cheap to bench in the Windows CI runner first, then once on the real i5.

## 4. UI on Windows

### 4a. Framework choice (decide: Tauri v2 + web UI; keep PLAN's choice)
| Option | For | Against |
|---|---|---|
| **Tauri v2 / WebView2** (PLAN choice) | Same Rust process as audio core; web tech suits the mascot + rich text; transparent, frameless, always-on-top, click-through APIs exist (`set_ignore_cursor_events`, `set_always_on_top`, `set_skip_taskbar`, `set_focusable`) [P: docs.rs tauri WebviewWindow, 2026-10-12]; global-shortcut plugin reports `Pressed` and `Released` states [P: v2.tauri.app/plugin/global-shortcut] | WebView2 adds ~100-200 MB RAM in practice [O, unmeasured]; per-window `set_effects` (acrylic/mica) has known Windows quirks with decorations/shadow, see issue linked from docs [P]; animation smoothness at 60 fps in WebView2 on integrated GPU needs testing |
| WinUI 3 (C#/C++) | Native Mica/Acrylic, best Windows feel | Second UI codebase, and the Rust core would need FFI; no code shared with a future macOS/Linux shell |
| Flutter | Good custom drawing, one codebase | Second language; Windows overlay/click-through needs plugins or native code |
| Compose Multiplatform | Kotlin shared UI | JVM footprint on 8 GB; weakest Windows overlay story |
| Slint / egui / iced (pure Rust) | Smallest footprint, no WebView2 | Rich text, glass blur and mascot rig take more work; pre-built components fewer. Revisit only if WebView2 RAM is a blocker on the i5 |

**Effect on the brief's "DESIGN.md/no slop" rule**: the web route makes the monochrome-glass spec easiest to hit and screenshot-verify with a headless Chromium on the Mac (the user's preference) before Windows is even available. [O]

### 4b. Mascot runtime
SwiftUI mascot = white pebble + two ears, damped-spring channels per pose (Mascot/MascotPoses/Choreography, ~1k lines). Options, in order of recommendation:
1. **Port the rig as TypeScript spring math driving SVG (or Canvas2D)**: it is a few shapes and springs, no skeletal art. Smallest, fully matches current behaviour, testable (`MascotChecks` cases transfer). [O]
2. Rive: good for state machines, but the poses are procedural springs today; art/authoring step needed, runtime is a WASM blob.
3. Lottie: bad fit (pre-baked, can't react to live mic level and cue overlays).
4. Native WebGL/Three: overkill.

### 4c. Notch pill on Windows
There is no notch. Windows equivalent: a **top-centre borderless, transparent, always-on-top, non-activating window** that grows out of the top edge (animation already starts from `notchWidth/Height`; on Macs without a notch the code already uses the top edge [C OverlayView header]).
- Window styles: topmost + `WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW` (no taskbar button, never takes focus) [K]; Tauri `set_focusable(false)`, `set_skip_taskbar(true)` cover these [P]. Needs a native Win32 tweak via `windows-rs` for exact `WS_EX_NOACTIVATE` on show.
- Click-through: mac code toggles `ignoresMouseEvents` from a global mouse monitor. Windows: either `WS_EX_TRANSPARENT|WS_EX_LAYERED` toggled on hover (same pattern; hover detection by a low-rate `GetCursorPos` poll, no hook needed), or shrink the window to the pill's rect (simplest, avoids polling; resize cost is cheap). Tauri `set_ignore_cursor_events` is a whole-window toggle only [P], so per-region click-through needs the poll or window-resize approach.
- Glass: Mica is an **opaque** wallpaper-sampled material for long-lived app windows, Win11 22000+, solid fallback when transparency is off, battery saver, low-end hardware, inactive window, or Windows < 22000 [P: learn.microsoft.com Mica, 2026-07]. It is the wrong material for a floating pill. Use **Acrylic** (transient surfaces; `DWMWA_SYSTEMBACKDROP_TYPE = DWMSBT_TRANSIENTWINDOW` on Win11 22621+, `SetWindowCompositionAttribute` ACCENT_ENABLE_ACRYLICBLURBEHIND on Win10 1803+, which is laggy while dragging [K]) or fake glass: a translucent dark fill + 1 px white-alpha border + soft shadow in CSS, no real blur. **Recommended for the i5: CSS faux-glass by default, acrylic opt-in**, because backdrop blur costs GPU on integrated graphics and also disappears under Battery Saver [P for the fallback list; O for the recommendation].
- Per-monitor DPI: the Tauri/tao layer handles DPI awareness; test 125/150 % and mixed-DPI multi-monitor. Place on the monitor with the cursor/foreground window; respect the taskbar if it is on top (work area, `SPI_GETWORKAREA`).
- Full-screen apps/games: topmost windows do not draw over exclusive full-screen; over borderless-windowed they do. Windows also has Focus Assist/Do Not Disturb, which does not affect windows but affects toasts [K].
- Screen readers / UIA: expose the pill as `aria-live` regions in the web view.

### 4d. Focus-stealing rules (matters twice: overlay and `app_focus`)
- The overlay must **never** call `SetForegroundWindow`/`SetFocus`; show with `SW_SHOWNOACTIVATE`/`SWP_NOACTIVATE`. The existing mac pill is built the same way ("does not take focus from the app you are in until you click it" [C ScreenshotPreview]). For typed reply, the pill becomes focusable only on click.
- Foreground rules (summarised above): a background process generally cannot take the foreground; the taskbar button flashes instead [P]. Important consequence: the "type into the reply box with a hotkey" flow works (the hotkey press counts as input to our process? **No**: RegisterHotKey delivers `WM_HOTKEY` to our thread, and Windows does treat the process as having received the last input event in practice [K, verify on the box]).
- UIPI: `SendInput` is blocked into higher-integrity windows (elevated apps, Task Manager, UAC) and fails silently, with no error code distinguishing it [P: SendInput docs]. Boop must not run elevated; it cannot control elevated windows; tools should detect (`GetWindowThreadProcessId` + token elevation of the target) and say so.

### 4e. Hotkey / tray
- Tray: Tauri tray icon + menu (replaces NSStatusItem). New Windows 11 icons are hidden in the overflow area by default; the first-run screen must ask the user to pin it (cannot be done programmatically) [PLAN, S].
- Hotkey: `RegisterHotKey` only gives key-down; push-to-talk-hold needs key-up. Tauri's global-shortcut plugin exposes `Released` [P], so verify on Windows; fallback `WH_KEYBOARD_LL` hook (works without elevation, but some AV flag keyboard hooks, and the hook thread must be fast [K]). Add a hotkey as a **new feature** (mac has none), default Ctrl+Alt+Space and conflict-detect (RegisterHotKey fails if taken).

## 5. Permissions and setup flow

### 5a. What exists on Windows
| macOS (today) | Windows reality |
|---|---|
| Microphone TCC prompt via `AVCaptureDevice.requestAccess` | Settings > Privacy & security > Microphone has three layers: master "Microphone access", "Let apps access your microphone", and for desktop apps one single toggle "Let desktop apps access your microphone" (no per-app toggle for unpackaged desktop apps; Store/MSIX apps get an individual toggle). A microphone icon shows in the tray while in use [P: support.microsoft.com camera/microphone privacy, fetched 2026-10-12]. **There is no OS prompt for an unpackaged desktop app**; capture simply returns silence/error (cpal/WASAPI: `E_ACCESSDENIED` on activation, or zero-filled buffers) when blocked. Packaged (MSIX) apps get a prompt [K] |
| Screen Recording TCC | **No permission.** Windows has no screen-recording consent for desktop apps. WGC from a picker shows a system UI and yellow border [P]; programmatic/borderless WGC has its own privacy page `ms-settings:privacy-graphicscaptureprogrammatic` / `privacy-graphicscapturewithoutborder` listed in the ms-settings table [P: learn.microsoft.com launch-settings, 2026-09]. GDI/DXGI duplication need nothing |
| Automation TCC per target app | **No equivalent.** Any same-integrity process can read other windows through UI Automation, send input, and use COM automation. Only UIPI (higher integrity) and secure desktop block it. So the Mac "Automation was denied" messaging (`PERM_AUTO`) is replaced by "elevated window" and "app not accessible" errors |
| Accessibility (not used) | UIA needs no permission; Narrator-like access is open by default |
| Notifications | Per-app toggle in Settings; toasts need an AUMID (installer shortcut) [K] |
| Login item (SMAppService) | Registry Run key (user-visible in Settings > Apps > Startup, `ms-settings:startupapps` [P]); user can disable there |
| Keychain | Credential Manager (`CredWriteW`/`CredReadW`, per-user, DPAPI-protected; blob size limit is small, about 2.5 KB [K]) or the `keyring` crate; for larger secrets store a key in Credential Manager and encrypt a file with it [K] |
| Gatekeeper/notarization | SmartScreen + Authenticode signature, section 7 |
| Admin / UAC | None needed: install per-user (`%LOCALAPPDATA%\Programs\Boop`), no HKLM writes, no services. Never ask for elevation. Do not run `claude` elevated either |

### 5b. Deep links for the setup flow [P: learn.microsoft.com launch-settings, updated 2026-09-30]
`ms-settings:privacy-microphone`, `ms-settings:sound-defaultinputproperties` (default mic), `ms-settings:sound-defaultoutputproperties`, `ms-settings:startupapps`, `ms-settings:notifications`, `ms-settings:privacy-graphicscaptureprogrammatic`, `ms-settings:privacy-speech` (online speech recognition, not used by us). Launch with `ShellExecuteW("open","ms-settings:...")` or Tauri opener.

### 5c. How the setup flow should differ from the Mac one
1. **Mic check is empirical, not a permission query**: open the default capture endpoint, read 1 s, test level > noise floor; if zero/denied, show "Windows is blocking microphone access for desktop apps" with a button to `ms-settings:privacy-microphone`. Also detect hardware mute (some laptops) and a muted/zero-volume endpoint. [O]
2. **Drop the Screen Recording and Automation steps**; replace with one "Screen reading" info line (no permission needed, tell user what is captured and that nothing is kept).
3. **Add**: pick/confirm microphone and speakers (Bluetooth headsets switch to the 16 kHz hands-free profile when the mic opens; detect and recommend the laptop mic + headset output or warn) [K]; AEC mode auto (speakers) vs off (headphones) mirroring the mac rule.
4. **Add**: tray pinning hint, optional hotkey choice, start-at-login, API key entry into Credential Manager (or sign-in if cloud-hosted).
5. **Add**: Windows-specific blockers to surface plainly: OCR language pack missing; Claude Code not installed (offer `winget install Anthropic.ClaudeCode` or bundle the install step) [P]; AV/SmartScreen prompt on first run; corporate-managed mic policy.
6. Voice enrollment (record wake phrase takes) is OS-independent in flow; templates and voiceprint must be re-recorded on Windows since the encoder runtime differs and mic hardware differs.

## 6. Windows-specific engineering items (module list)
1. **Audio I/O + AEC3** (biggest technical risk): cpal capture/render + render-loopback reference (shared mode only, loopback "primarily to support AEC", pre-1703 event-driven caveat irrelevant on Win10 1809+ [P: learn.microsoft.com loopback-recording, 2025-04]); AEC3 must be sample-aligned with what is actually rendered, so render and AEC live in the same process with a shared clock/delay estimator; Bluetooth latency (200 ms+) breaks naive alignment [K]. Fallback chain: OEM AEC if the driver advertises it (communications category / `IAcousticEchoCancellationControl`, Win11 22H2+ [PLAN P]) -> AEC3 -> "headphones only" mode. Per-process loopback exclusion (capture system mix minus Boop) exists on Win10 20348+/Win11 via `AUDIOCLIENT_ACTIVATION_PARAMS` [K, verify]; it would let AEC reference exclude other apps, but we want the actual rendered Boop signal anyway: capture it from our own render buffer, not from loopback, when possible (cheaper, exact).
2. **Process control for the agent**: Job Objects, `CREATE_NO_WINDOW` (otherwise every tool call flashes a console window), UTF-8 console code page, long paths, `.cmd` shims. Claude Code stream-json parsing is OS-independent.
3. **Paths and encodings**: `~/voice-agent` hardcodes in Swift/Python (about 8 places [C]) -> resolve via config; Windows reserved names, backslashes in tool outputs (the scrubber must not read paths aloud), `\r\n`.
4. **Tools**: section 2a.
5. **Installer**: Tauri bundlers NSIS or WiX; per-user install; WebView2 bootstrapper (Win11 has it, Win10 may not); first-run model download (100-400 MB) with hash verify. MSIX is not produced by the Tauri bundler [PLAN P]; MSIX would give a microphone consent prompt, identity (reliable toast AUMID), clean uninstall and Store distribution, at the cost of packaging tooling (`makeappx`, or Rust-friendly `cargo-packager`/hand-rolled) [O/K]. Inno Setup is an acceptable non-Tauri alternative for a small installer [K].
6. **Signing / SmartScreen** per PLAN section 5.7: Azure Artifact Signing (from $9.99/month, eligibility limits), SmartScreen reputation builds over time, EV no longer bypasses [PLAN P]. Unsigned beta: testers click "More info > Run anyway" or use `winget`/zip. Defender may also false-positive a keyboard-hook or screen-capture binary [K].
7. **Auto-update**: tauri-updater with signature keys (human must create and store the key).
8. **Telemetry/crash**: opt-in only; minidump via `minidump-writer`/Sentry [O].

## 7. Phased plan and effort (focused agent hours)

Calibration: the earlier 150-200 h figure (PLAN section 6) bundled hosted voice-core, signing, and 40+ h of tool porting as "scope dependent". Realistic agent-driven numbers, given that (a) ~35% of the Swift code is mechanical logic translation with ready-made test tables, (b) the Mac Swift app stays the shell for Mac so no regression-parity burden, (c) no human-in-the-loop UI iteration is needed for logic, and (d) the Windows machine is only needed at defined gates: **~50-75 focused agent hours to a working unsigned Windows beta, ~65-100 h to a signed, auto-updating beta**. Estimates are per-phase focused hours of agent work, not wall-clock; they assume the agent can build and run Rust/web tests on the Mac and on a GitHub `windows-latest` runner. [O: my estimate; ranges are wide where marked.]

| Phase | Work | Agent hours | Needs Windows human/hardware? |
|---|---|---|---|
| 0. Spike, Mac+CI only | Cross-compile/CI check: cpal + sherpa-onnx + tonarino AEC3 build on `windows-latest` MSVC; Tauri overlay window demo (frameless, transparent, topmost, no-activate, click-through); global-shortcut Released test | 4-6 | CI only. Gate: AEC3 builds on MSVC. If it fails, fallback to pure-Rust `aec3` crate or OEM AEC |
| 1. Rust voice core (logic) | Translate pure-logic Swift to Rust with ported test tables: TurnTaking, Directedness (HTTP), SpeechChunker, SpokenStream, VoiceTags, ReplyScrubber, LiveStatus, LiveInterjection, PhraseMatcher, WakeScoring/AcousticMatcher/WakeBank, BargeIn, Prefire, ChatStore/Trace/Usage, AgentSession (stream-json) | 14-20 | No |
| 2. Models + audio plumbing | sherpa-onnx VAD/KWS/speaker-embed/ASR/TTS behind traits, file-driven (no mic) end-to-end on recorded wavs; AEC3 offline test with synthetic echo; streaming TTS chunker; barge-in sweep on recorded data | 12-18 | Bench on the real i5 for RTF/RSS: **1 h of human time** with a script |
| 3. Windows audio + AEC live | WASAPI capture/render, render reference, device change handling, AEC-on-speakers rule, mic-denied detection | 8-12 | **Yes**: mic + speakers, laptop speakers and BT headset sessions, 2-3 h human; agent iterates from logs/wav dumps |
| 4. Tauri shell + UI | Overlay pill, mascot (TS springs), chat, rich text, tray, hotkey, autostart, setup/enrollment flow, settings, deep links | 14-20 | **Yes**: visual check at 100/125/150 % DPI, multi-monitor, full-screen app, focus behaviour; screenshots can be taken by the agent through the Windows machine if remote access exists, otherwise 2-3 human sessions of ~30 min |
| 5. Windows tool set | New Rust MCP server: ~30 tools (apps, windows, focus, screen OCR, vision capture, clipboard, notify, open, files, processes, disk, projects, jobs, pill control, research, memory); `lead`/`delegate` launcher | 10-14 | **Yes** for focus, UIA browser URL, Explorer selection, OCR language packs: ~1-2 h testing |
| 6. Packaging | NSIS/WiX per-user installer, WebView2 bootstrapper, model downloader with hashes, updater, CI release workflow | 5-8 | Clean-VM install test (Win10 + Win11); **human** for signing certificate/Azure account/identity validation (1-20 business days lead [PLAN P]) |
| 7. Hardening | Barge-in retune on Windows speakers, battery/CPU profile, long-run soak, crash logs | 6-10 | Yes, an evening soak test on the i5 |
| **Total** | | **~73-108** with signing & hardening; **~50-75** to unsigned dev beta (phases 0-5 minus part of 2/3 tuning) | |

Not included: hosted voice-core / WebSocket-WebRTC cloud (PLAN section 3), voice cloning in the cloud, a macOS Tauri shell, Linux. Cloud mode, if built, is a separate +20-30 h and is the only part that benefits both platforms.

### Human-only items (cannot be done by an agent)
1. A Windows 10 and a Windows 11 machine (or VMs) + the target i5/8 GB for benchmarks; a real BT headset and laptop speakers.
2. Authenticode/Azure Artifact Signing account and identity validation; updater signing key custody; Apple account unaffected.
3. Decide product questions: voice cloning on Windows (cloud TTS cost or stock voice?), is the DeepSeek key bundled, per-user, or proxied (a bundled key in an installer is extractable [K]); which tools are consumer-facing vs the owner's personal (`lg-core`, `research-agent`, notes) tools.
4. Windows Defender/SmartScreen first-run verdict on a signed and unsigned build.
5. Confirm Claude Code licensing/auth path for end users (the app launches `claude`; users need their own account or a gateway) [P: setup page lists Pro/Max/Team/Enterprise/Console accounts or third-party providers].

## 8. Risks (ranked)
1. **AEC quality/barge-in on Windows speakers** (high): no VPIO equivalent; OEM AEC varies; AEC3 delay estimation with Bluetooth/USB latency; the barge-in thresholds depend on echo floor behaviour. Mitigation: headphones-first default (no AEC needed), AEC3 for speakers, strict half-duplex fallback ("Boop stops listening while it speaks, until it detects you louder than echo").
2. **Local TTS quality/cloning gap** (high, product): Mac plays a cloned voice from 1.6-1.7B models; Windows CPU tier will sound like Piper/Kokoro. Needs an explicit product decision.
3. **Foreground/focus tools unreliable** (medium): `app_focus`/`window_focus` can fail by design [P]; set expectations and verify after acting.
4. **Browser URL/tab access without AppleScript** (medium): UIA address bar read is fragile across Chromium versions and requires accessibility enabled in some builds [K]; Firefox same as mac (cut).
5. **WebView2 memory and animation smoothness on 8 GB / iGPU** (medium); acrylic/blur cost. Mitigation: faux-glass, 30 fps idle cap, pause animations when hidden.
6. **SmartScreen/Defender friction** (medium): unsigned beta triggers warnings; signing lead time up to 20 business days [PLAN P].
7. **AV false positives** on global keyboard hook/screen capture/`SendInput` (low-medium) [K].
8. **Claude Code on Windows**: native Windows has no sandbox [P]; the tool set that lets a voice-triggered agent run shell commands needs an approval gate. The Mac `need_confirmation` spoken gate [C] must be kept and tested with ASR errors. PowerShell tool vs Git Bash path differences change quoting in project actions [P].
9. **Model licences** (low-medium): Silero (MIT vs CC BY-NC badge), espeak-ng (GPL) in Piper/Kokoro phonemizers, Moonshine non-English models [PLAN]. Resolve before shipping, not before the beta.
10. **Wake-word + voiceprint portability** (medium): re-implementing against ONNX encoder must give the same 320-dim features class; fail-safe is to re-enroll; false-accept rate must be re-measured (the Mac numbers do not transfer). 
11. **Unverified claims in this doc** are marked [K]; the ones that gate decisions: picker-less WGC for desktop apps, AEC3 MSVC build, Released event on Windows, Credential Manager blob limit, sherpa-onnx KWS parity with the CoreML conversion, Chromium UIA behaviour, `WS_EX_NOACTIVATE` interplay with Tauri/tao.

## 9. Suggested first three actions (no Windows machine needed)
1. Add a Windows CI job that builds `cpal + sherpa-onnx + AEC3 + tauri` and runs `bench/` (kills risk 1's build half and gives CPU numbers for a server core).
2. Extract the case tables from the `*Checks.swift` files into JSON fixtures; this is the portable behaviour spec and makes phase 1 largely mechanical.
3. Decide cloud TTS / voice cloning for Windows and the DeepSeek key distribution model (product questions above) before phase 4.

## Sources fetched 2026-10-12
- Claude Code setup (Windows): https://code.claude.com/docs/en/setup
- Windows microphone privacy: https://support.microsoft.com/en-us/windows/windows-camera-microphone-and-privacy-a83257bc-e990-d54a-d212-b5e41beba857
- Screen capture (WGC, doc date 2026-08): https://learn.microsoft.com/en-us/windows/uwp/audio-video-camera/screen-capture
- Mica (doc date 2026-07): https://learn.microsoft.com/en-us/windows/apps/design/style/mica
- SetForegroundWindow (2025-10): https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setforegroundwindow
- SendInput / UIPI (2025-07): https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput
- OcrEngine (2025-11): https://learn.microsoft.com/en-us/uwp/api/windows.media.ocr.ocrengine
- ms-settings URIs (2026-09): https://learn.microsoft.com/en-us/windows/uwp/launch-resume/launch-settings-app
- WASAPI loopback (2025-04): https://learn.microsoft.com/en-us/windows/win32/coreaudio/loopback-recording
- Tauri window API: https://docs.rs/tauri/latest/tauri/webview/struct.WebviewWindow.html
- Tauri global shortcut: https://v2.tauri.app/plugin/global-shortcut/
- Credential Manager page fetched did not contain the API limits, so those are [K].
