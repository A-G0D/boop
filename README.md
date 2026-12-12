# Boop

A voice agent for macOS. Interrupt a reply or queue a new request.

[![Boop · Scripted interaction](demo/preview.gif)](https://github.com/A-G0D/boop/raw/refs/heads/main/demo/index.html)

[Download scripted demo](https://github.com/A-G0D/boop/raw/refs/heads/main/demo/index.html) · [Local model setup](IMPLEMENTATION.md#usage)

## Quickstart (macOS 15+, Apple silicon, Xcode)

```sh
git clone https://github.com/A-G0D/boop.git && cd boop
scripts/setup.sh                                    # speech-swift (pinned, patched), Python envs, agent config, models, app build
security add-generic-password -s boop -a deepseek -w   # paste your DeepSeek key when asked (or put DEEPSEEK_API_KEY in ~/.config/boop/config.env)
scripts/test.sh                                     # layer check, Python tests, 16 Swift self-test suites (no mic or models; needs the built app, see Limits)
platform/macos/.build/release/Tandem                # run the dev build (menu-bar app); platform/macos/build_app.sh installs Tandem.app
```

`scripts/setup.sh --check` reports what is missing without changing anything; `--full` adds the Kyutai streaming voice.

The build target is called Tandem. Boop uses DeepSeek by default, which requires a paid API key. Voice interruption requires an enrolled voice profile.

## Where things are

| | |
|---|---|
| `docs/PURPOSE.md` | what this is for, in one page |
| `docs/ARCHITECTURE.md` | layout, layers, rules, decisions |
| `core/spec/PROTOCOLS.md` | how the app talks to its helper processes |
| `platform/macos/` | the Swift app, in layers: Core, Platform, Wake, Voice, Agent, Setup, State, UI, App |
| `agent/`, `voice/`, `decider/` | Python: lead-agent harness and MCP tools, TTS servers, local decision helpers |
| `config/` | pinned models, helper prompts, project registry template |
| `docs/PERSONAL_AGENT.md` | the confirm-before-act gate, contacts/calls and file-index connectors |
| `docs/INVENTORY.md`, `docs/MIGRATION.md` | what came from the old trees, what was dropped and why |

Nothing personal or heavy is stored here: models, audio, voiceprints, chats, screenshots, venvs, logs and keys live outside the
repository (`docs/ARCHITECTURE.md`, "State and secrets") and are excluded by `.gitignore`.

## Latency

Across 20 phrases, Boop waited 768 ms for silence by default and 592 ms on average with adaptive timing. [Measurements](results/INDEX.md) exclude microphone input, transcription, model response and playback.
