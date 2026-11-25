# What we are actually trying to do

Boop (working name Tandem until the rename) is a **local-first personal voice agent**. You say its name, talk to it the way you
would talk to a person sitting next to you, and it does real work on your computer while it keeps talking. It is not a smart
speaker, a dictation tool, or a chat window with a microphone button. The bar is a conversation that feels continuous.

## The experience

1. **It is always listening, and only to you.** A wake phrase ("hey tandem") is matched acoustically against your own recordings and
   then checked against your voiceprint, so a TV or another person does not wake it. Nothing leaves the machine until it is awake.
2. **It knows when you are done.** Voice-activity detection plus turn-taking heuristics decide whether a pause is the end of a
   thought, a hesitation, or a "wait". It starts preparing the answer while you are still finishing the sentence (prefire).
3. **It feels duplex.** It can say "let me check" while a tool runs, drop in a short backchannel, stop the moment you talk over it,
   remember how much of its sentence you actually heard, and resume or yield. Latency from your last word to its first word is
   the number everything is tuned against.
4. **It speaks well.** Streamed local text-to-speech with sentence-level pacing, a question rise, no markdown read aloud
   (`<display>` text is shown, `<voice>` text is spoken).
5. **Every chat has a warm agent.** One long-lived agent process per conversation (DeepSeek through the Claude Code harness, Claude
   Haiku as the alternative), already started and holding its context, so the first token is not paid for twice. A cheap router
   decides which open chat a spoken turn belongs to.
6. **It has hands, with gates.** MCP tools reach your projects, machine state, screen (OCR and vision), apps, the web, background
   jobs and a memory graph. Anything that changes something needs a spoken yes that is checked against what you really said.
   Screen and file tools redact secrets and refuse credential files. Models that hear raw audio run locally.
7. **It remembers.** Old turns are compacted into a per-chat summary and a small entity/fact graph, so a conversation can be long
   and cheap.
8. **It has a face.** A notch pill with a mascot (a white pebble with two ears) whose mood follows what the agent is doing, a
   chat history view, and a details view (thinking, tool steps, screenshots) behind each reply. Monochrome liquid glass, no
   decoration.

## What is deliberately local, and what is not

| Local, always | Cloud, by choice |
|---|---|
| Wake word, VAD, voiceprint, barge-in detection | The big brain (DeepSeek default, Claude Haiku optional) |
| Speech recognition (Qwen3-ASR on MLX) | Vision model for screenshots, only on request |
| Text-to-speech (Kokoro, Kyutai, Qwen3-TTS) | Web search and fetch tools |
| Memory graph, chat history, voiceprint, takes | |

## Non-goals right now

No account system, no hosted service, no multi-user mode, no mobile app. A Windows shell is planned but not started
(`docs/PORTING.md`). Everything that is not on the path from "you speak" to "it answers and acts" is optional and lives behind a
flag or outside the repo.
