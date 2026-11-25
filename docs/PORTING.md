# Moving between macOS and Windows

Status: the Python layers, `config/`, `core/spec/` and the contracts run on both. The Swift app is macOS-only. Nothing for Windows is
built yet; this is the checklist, ordered by value.

## What already works cross-platform

* `core/boop_config.py`: support dir (`~/Library/Application Support/Tandem`, `%APPDATA%\Tandem`, `~/.local/share/Tandem`), venv paths
  (`bin/python` vs `Scripts\python.exe`), key lookup (env, config file, Keychain on macOS).
* `agent/mcp/*` tools: pure Python. Bodies that call macOS tools (`osascript`, `screencapture`, `pgrep`, the Tandem binary for OCR) need a Windows branch each; they are isolated in `computer_tools.py`, `vision_tools.py`, `app_tools.py`.
* Helper-process protocols (`core/spec/PROTOCOLS.md`).

## Steps

1. **Secrets**: implement `_keychain()` for Windows Credential Manager (`keyring` or `cmdkey`). One function.
2. **Harness launchers**: `agent/lead.sh`, `delegate.sh`, `task_worker.sh` are bash. Rewrite as one `agent/harness.py` (they share ~80% of their flags) or run under Git Bash. Keep the flags identical: they encode measured behaviour (thinking off, startup diet, tool allow-lists).
3. **TTS backend**: `voice/tts_server.py` is MLX. Add an ONNX backend behind the same frames (Kokoro int8 or Piper; measured in `docs/research/portable-core-plan.md`: Piper RTF 0.02-0.05 on this Mac, Kokoro needs 4 threads).
4. **Audio front end**: echo-cancelled mic, VAD, wake word, voiceprint. These are the real work (`platform/windows/README.md` table).
5. **Core logic**: build `Sources/Tandem/Core` with Swift on Windows (Foundation only, no other dependency) or port against the self-test vectors.
6. **Shell**: tray, hotkey, overlay. Tauri was the chosen candidate in the research doc; the mascot and tokens are code, not assets.

## Rules that keep the door open

* No new `import AppKit`/`AVFoundation` in Core. `check_layers.py` fails the build.
* No `~/Library/...` string outside `Platform/Paths.swift` and `core/boop_config.py`.
* A macOS-only tool or script says so in its first docstring line and degrades to a polite "not available here" answer.
