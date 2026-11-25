# Windows shell (not started)

Everything outside `platform/macos` already runs on Windows except the MLX-based models and the macOS-only tool bodies. A Windows shell
has to provide, in any language, the same seams the Swift app has:

| Need | macOS today | Windows plan |
|---|---|---|
| Echo-cancelled 16 kHz mic stream | AVAudioEngine voice processing | WASAPI communications mode, or WebRTC AEC3 with loopback reference (`docs/research/portable-core-plan.md`) |
| VAD, wake word, voiceprint | Silero / KWS / WeSpeaker via CoreML (speech-swift) | the same models through ONNX Runtime (sherpa-onnx) |
| ASR | Qwen3-ASR on MLX | Moonshine or Parakeet via ONNX |
| TTS server | `voice/tts_server.py` (mlx-audio) | same protocol, ONNX backend (Kokoro/Piper) |
| Hotkey, tray, login item | NSStatusItem, SMAppService | Tauri tray + global shortcut, registry Run key |
| Secrets | Keychain (`security`) | Credential Manager (`core/boop_config.py:_keychain` is the one function to extend) |
| Turn-taking, scrubber, tags, markdown | `Sources/Tandem/Core` (Swift) | port against the self-test vectors, or build Core with Swift on Windows |
| UI | SwiftUI | `ui/DESIGN.md` tokens in whatever the shell uses |

The shell scripts in `agent/` (`lead.sh`, `delegate.sh`, `task_worker.sh`) need Git Bash or a Python rewrite on Windows; they are short
and keep all harness flags in one place on purpose. See `docs/PORTING.md`.
