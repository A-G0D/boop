# Personal agent: safety model and connectors

First slice. Everything is behind `TANDEM_PERSONAL_AGENT=1` (default off). With the flag off, `agent/safety.py`,
`agent/mcp/personal_tools.py` and the connectors are never imported, the toolset is unchanged, and the app does not write the
extra `seq` field.

## Safety model (`agent/safety.py`, `ConfirmUI.swift`, `PersonalAgent.swift`)

Every tool has a risk class (`CLASSIFICATION`, fail closed: an unlisted tool counts as `write`).

| class | meaning | rule |
|---|---|---|
| read | looks, searches, lists, UI-only effects on Tandem | runs freely, audited |
| write | changes something on this Mac or in Tandem's data | explicit yes first |
| external | sends, calls, spends, deletes, shares | explicit yes first; the card's primary uses the danger text colour |

Confirmation protocol (the first call only asks, nothing happens):

1. The tool is called. The gate builds the exact sentence ("Call Mom at the number ending 4321?"), stores a pending request in
   `<support>/confirm/pending.json` (id, tool, args hash, sentence, chat, issued, expires) and returns `CONFIRMATION NEEDED`, telling
   the agent to ask that sentence and stop.
2. The user answers by voice (their next message, written to `last_user.json` by the app) or by clicking the card
   (`confirm/response.json`). The agent calls the same tool again with the same arguments. It runs only on a yes within
   `TANDEM_CONFIRM_TIMEOUT` seconds (default 30). A no cancels. A yes is single use.
3. No carry-over. If anything other than a plain yes/no arrives, the request is dropped and a later yes cannot revive it. With
   `seq` in `last_user.json` (written when the flag is on) a yes is accepted only when it is exactly the next user message after
   the question. The sentence is rebuilt at confirm time, so if the target changed since the ask (the alias now points elsewhere) the
   old yes is void.
4. Different chat. The app side uses the router's own pending-question rule, not a copy of it: `ConfirmStore.noteAsked` calls
   `RouterBrain.noteAssistantReply` with the question, so `RouterBrain.awaiting` makes a bare yes belong to the asking chat; a yes in
   another chat becomes "I asked that in the X chat. Go back there to answer." (ChatRouter.swift, unchanged). The gate additionally
   refuses a yes whose `chat` in `last_user.json` differs from the asking chat (`TANDEM_CHAT_ID` of the tool's process).
5. Existing self-gated tools (`project_action`, `project_task`, `service_control`) are audited but not asked twice.

### Audit log
`<support>/audit/actions.jsonl`, append-only (opened `O_APPEND`, mode 0600, never rewritten). One line per event:
`requested`, `denied`, `timeout`, `dropped`, `refused`, `ran`, `failed`, `read`, with `ts`, actor, chat, tool, risk,
description, redacted args (anything named password/token/secret/key is `***`), confirmation (`state`, `via` voice or click),
outcome and an `undo` hint where one exists (calls cannot be undone, and say so). `AuditLog.summary()` and the `audit_recent` tool give
viewer lines such as `Oct 12 09:14  [external] Call Jane Doe (mom) at the number ending 4321? -> done: ...  (undo: ...)`.

### Confirm card
`ConfirmCard` (ConfirmUI.swift) follows docs/DESIGN.md "Confirm dialog" with DesignTokens only. `ConfirmStore` polls the pending file
and writes the click response. Not yet mounted in the pill (AppController owns the overlay); mounting is one `ConfirmCard` in the
pill plus `store.start()`. To get the chat check, AgentSession should export `TANDEM_CHAT_ID` and AppController add `chat` to
`last_user.json`; until then the gate relies on the router refusing cross-chat answers and on `seq`.

## Contacts and calling (`agent/connectors/contacts_calls.py`)

- Tools: `contact_lookup` (read), `contact_alias_set` (write), `call_contact` (external).
- Resolution: alias table first, then exact name or nickname, first name, word prefixes, close spelling. Several people or numbers
  are never guessed between: the tool returns `AMBIGUOUS` with candidates ("Sam Lee, mobile ending 1111; Sam Park ... 2222") and
  the agent asks, then calls again with `number_ending` (or `label`). The same number saved twice is not ambiguous. Full numbers are
  never read out, only the last four.
- Aliases: `<support>/contact_aliases.json`, plain JSON, hand-editable:
  `{"mom": "Jane Doe", "work sam": {"name": "Sam Lee", "label": "mobile"}, "dentist": {"number": "+15551230000"}}`.
- Calling: after the yes, opens `tel:<number>` or `facetime-audio://<number>` (`via="facetime"`) with `open`. The first real contacts read
  makes macOS show the Contacts permission prompt (AppleScript provider). `TANDEM_CALLS_DRYRUN=1` records the URL instead.
- Tests inject `FakeContacts` and `DryRunSink`; the test process refuses to start `osascript`, `open` or `tesseract`.

## Private file index (`agent/connectors/file_index.py`)

- Indexes only folders the user added (`index_folder`, a write that asks first; roots in `<support>/file_index/roots.json`). Hidden
  files, symlinks, `node_modules` and similar are skipped. Stored locally in SQLite FTS5 (`index.db`): name, kind, size, mtime,
  sensitivity and extracted text. Incremental by size and mtime; removed files leave the index.
- Extraction: text and code, PDF text (pypdf if installed, else a built-in stream reader), docx, images via OCR
  (`ocrmac`, then `tesseract`, then `TANDEM_OCR_BIN --ocr`, which is the app's own Vision OCR).
- Query: `find_file(query)` returns path, kind, a snippet of at most 160 characters and a confidence. Optional rerank
  (`TANDEM_FILE_RERANK=1`) mixes in a small local embedding; the default embedder is a dependency-free hashing one, and any object with
  `embed(text)` (for example the 0.6B trunk behind route_server.py) can replace it.
- Sensitive classes: passport, ID documents, SSN, tax, medical, keys and secrets, bank or card numbers. A sensitive hit returns the
  location, kind, class and `[redacted ... contents withheld]`, never any text from the file.

### Cloud contract
Tool results enter the model's context, which may be a cloud model. Therefore:

1. Nothing outside the chosen folders is read; nothing is sent anywhere by this module.
2. A result never contains more than a 160-character fragment, never full contents.
3. Sensitive files return location and a redacted label only, in every mode.
4. By default (`egress=cloud`) every non-sensitive snippet is masked too (digit runs, emails, long mixed tokens). Only
   `TANDEM_FILE_EGRESS=local`, meant for a model running on this Mac, shows the raw fragment, and still never for sensitive hits.

`tests/test_personal.py` plants canary strings (a passport number, an SSN, a key body) in sensitive files and asserts none appears
in any `find_file` output across many queries.

## Run the tests
```
.venv/bin/python tests/test_personal.py      # gate, audit, contacts+calls (fake), file index (synthetic folder)
Tandem --selftest personal                       # pending parsing, click response, router cross-chat rule, card render
```
