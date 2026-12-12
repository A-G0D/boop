# Protocols between the app and its helper processes

These are the stable seams. The authoritative text is the docstring at the top of each server; this page is the index and the rules.

| Seam | Transport | Direction | Authoritative description |
|---|---|---|---|
| Voice server (batch) | stdin JSON lines; stdout binary frames `kind[4] jobid[u32] len[u32] payload` (little-endian) | app to server: `speak`, `cancel`, `render`, `phrase`; server to app: `RATE`, `RDY`, `PCM` (float32 mono), `END` | `voice/tts_server.py` |
| Voice server (streaming) | same frames plus `WORD`, `IDLE`, `STAT`; commands `feed`, `end`, `warm`, `voice` | same | `voice/tts_stream_server.py` |
| Prefire | JSON lines `{"op":"prefire","text","last_reply","age","prev","schema"}` to `{"id","text","ack","draft"|"plan","confidence","ms"}` | app to helper | `agent/prefire_server.py` |
| Directedness judge | one JSON object on stdin, `YES` / `NO` / `UNKNOWN` on stdout | one-shot | `agent/judge.py` |
| Router | JSON lines `route`, `brief`, `ping` | app to helper | `decider/route_server.py` |
| Privacy gate | JSON lines `{"op":"gate","id","text"}` to `{"id","action":"cloud / cloud_redacted / local / ask / skip_command / skip_chitchat","text","p","ms"}`; a `ready` line first | app to helper | `decider/privacy_server.py`, policy in `decider/privacy_policy.py` |
| Confirm gate | the tool layer writes `<support>/confirm/pending.json` when a write or external tool asks; the app shows the confirm card and records the answer; unanswered requests expire (`TANDEM_CONFIRM_TIMEOUT`, 30 s) | tool to app | `agent/safety.py`; app side `State/PersonalAgent.swift`, `UI/ConfirmUI.swift` |
| Control bus | files `<epoch_ms>-<uuid>.json` `{"cmd","args"}` in `<support>/control/`; result in `<same>.result.json` `{"ok","message"}`; the app polls at 5 Hz | agent tools to app | `platform/macos/Sources/Tandem/Agent/ControlBus.swift`, `agent/mcp/pill_tools.py` |
| Lead agent | headless Claude Code, stream-json in and out, `--resume` per chat, MCP servers from `.boop/agent-home/mcp.json` | app to agent | `agent/lead.sh`, `Agent/AgentSession.swift`, stub: `tests/fixtures/fake_claude.py` |
| Engine choice | environment `TANDEM_LEAD` = `deepseek` (default), `haiku`, `local`. Under `local` every helper refuses cloud models and keys; the endpoint is `BOOP_LOCAL_URL` (loopback only) with `BOOP_LOCAL_MODEL`, Anthropic Messages API | app to all helpers | `Agent/LeadEngine.swift`, `core/boop_env.sh` (`boop_local_exec`), `core/boop_config.py` (`local_mode`) |
| Voice tags | text markup in the model reply: `<display>..</display>` shown only, `<voice>..</voice>` spoken only, untagged both; streaming-safe, unknown tags degrade to text | model to app | `Core/VoiceTags.swift`, prompt in `Agent/PromptLibrary.swift` |
| Spoken confirmation | risky tools answer "would do X" on the first call and run only if `last_user.json` (written by the app) post-dates it and says yes; `time` is when the user said it, so a follow-up that waited in the queue never answers a later question | tool to app state | `agent/mcp/tandem_tools.py` |

Rules: a helper must start with a `ready` line or `RDY` frame, must never print secrets, must exit when stdin closes, and
must be killable by pid without leaving child processes. Adding a field is allowed; changing the meaning of one is a version bump.

## Golden vectors

`interject_eval.json` (dialogue-act and interjection cases) is consumed by the Swift `interject` suite. The Swift self-tests for
Core (`turn`, `scrub`, `voice tags`, `mascot`, `channels`) are the executable spec for the portable logic; a port must reproduce
their outputs. Moving those cases into JSON files in this folder, so any language can load them, is the next step of the portability work.
