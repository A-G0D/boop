# Interruption, follow-ups and a local engine (macOS)

Swift type-checking passed against cached speech modules. Python and shell syntax checked. Microphone, playback and model interactions remain unverified.

## Plan

1. Trace the real path: microphone, `WakeEngine`, `Transcriber`, `AppController`, `AgentSession`, `VoiceStream`.
2. Make cancellation safe first, so nothing from an old turn can show, speak or be saved.
3. Let the user interrupt an answer, and add a request while work is running without killing that work.
4. Keep both confirmation gates intact when messages wait in a queue.
5. Add an opt-in local engine that fails instead of falling back to a cloud model.

## What was done

| Area | Change | Where |
|---|---|---|
| Interrupt an answer | Voice and agent stop at once. The heard/unheard split is now read before the voice is cancelled; before, it was always empty, so "go on" had nothing to resume | `App/AppController+FollowUp`, `+Interrupt` |
| Talk while it works | Work continues with its output held until the words are understood, then: queue, replace, stop, or ignore | `App/AppController+FollowUp`, `+Turn`, `Core/FollowUpQueue` |
| Queue | Up to 3, oldest first, in memory. The next one starts when the turn is over and the voice is silent. Typed messages use the same path | same, `+Chats` |
| Old callbacks | Agent callbacks run only for the current turn, under the lock `cancel()` takes. Cancelled audio buffers no longer count as playing. Late router and draft results are dropped | `Agent/AgentSession*`, `Voice/VoiceStream*`, `+Chats`, `+Turn` |
| Microphone | Fixed two ways it could go deaf: a listening session the app never took up, and one ended while the app still waited on it | `Wake/WakeEngine` |
| Feedback | "Got it." or a tick when queued; a Next/Then list with remove buttons; a Stop button; "Still working on the last one" | `UI/QueuedFollowUps`, `IslandView`, `ChatView`, `LiveStatus` |
| Confirmations | `last_user.json` records when a message was said, not when it was sent, so an earlier "yes" cannot approve a later question. The queue waits while a question is open. The gates' code is unchanged | `+Turn`, `+FollowUp` |
| Local engine | `TANDEM_LEAD=local` or the menu. Covers the lead agent and its workers; cloud helpers are off or refuse | `Agent/LeadEngine`, `core/boop_env.sh`, `core/boop_config.py`, `agent/*` |

## Usage

While it is **speaking**, talk over it, press Esc, or press Stop. Then say something new, or "go on" for the part you missed.

While it is **working silently**, just talk; no wake phrase is needed while the pill is open:

| You say | Result |
|---|---|
| "Also check the weather" (any ordinary request) | waits, runs next |
| "No, I meant Tuesday", "actually ...", "... instead" | replaces the running work |
| "Stop", "wait", "never mind" | stops the work and clears the queue |
| "Yeah", "okay", "go on" | ignored, work continues |

### Local engine (off by default; DeepSeek stays the default)

You need the `claude` CLI and a server on this Mac that implements the Anthropic Messages API with streaming and tool use. In
`~/.config/boop/config.env`:

```sh
BOOP_LOCAL_MODEL=your-model-name            # required
BOOP_LOCAL_URL=http://127.0.0.1:11434       # default; only 127.0.0.1, localhost or [::1] is accepted
```

Pick **Answers from > Local model (this Mac only)**, or start with `TANDEM_LEAD=local`, which also locks the menu choice. If the server
is down or the model is not set, the turn fails and says so.

## Limits

- Stopping cannot undo a tool action that already ran, and does not stop background jobs already handed off.
- Talking over speech needs an enrolled voice profile. Without one use Stop, Esc, the wake phrase or a right-click on the menu icon.
- Queue, replace or ignore is decided by English keywords, so some phrasings will be misjudged. "Actually, ..." always replaces.
- A bare "yes" while a turn is still running is ignored; answer once it has finished asking.
- The queue is lost on quit, and cleared by Stop, by closing the pill and by changing chats.
- If a confirmation question goes unanswered until the pill would close, the queue moves on. That never counts as a yes.
- With the voice router on (off by default), speaking again in the moment a message is being routed drops that message.
- "Local" covers model calls only. Web research tools still use the network. Screen description is refused, drafts are off, and unclear
  speech is judged by the built-in rule alone.
- Chats are shared between engines: continuing a local chat after switching to a cloud engine can send its earlier text to that cloud model.
- Local speed and tool-use quality depend on the model. The turn limit is 10 minutes there, against 2 for the others.

## Next validation

1. `scripts/build.sh`, then `scripts/test.sh` (layer check, Python tests, Swift suites). Expect possible compile fixes first.
2. `bash -n` on `core/boop_env.sh`, `agent/lead.sh`, `agent/delegate.sh`, `agent/task_worker.sh`.
3. Without a microphone, but with a configured engine: `Tandem --no-audio --sim "..." --sim-interrupt "also check the weather"`, then with
   `"stop"` and `"no, I meant tomorrow"`. The simulator's own "go on" step was written for a stopped turn; read its output accordingly.
4. With microphone and speakers: interrupt early and late in an answer; queue two requests during a slow tool call; stop with one waiting;
   check that the microphone still responds after each.
5. Confirmation: say "yes" before a risky tool asks and check it does not run; say "yes" after it asks and check it does.
6. Local: watch outgoing connections during a turn, then stop the server and check that the turn fails with no cloud request.
7. Add test cases for `FollowUpRule.decide`, `FollowUpQueue` and cancelling during a stream (none were added, as instructed).
