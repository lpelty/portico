# Portico protocol, version 1

The contract between the Portico app and a gateway. The gateway's Pydantic
models (`gateway/portico_gateway/messages.py`) are the source of truth;
`schema/portico.schema.json` and one example per message under `examples/`
are exported from them with `portico-gateway export-schema` and
`portico-gateway export-examples`. Both test suites decode every example, so
a message added on one side without the other fails a test.

Sections marked *(filled in at Task N)* carry the field list now and gain
their behaviour notes when that task lands.

## Transport

- One WebSocket from the app to the gateway: `ws://127.0.0.1:<port>/v1?token=<token>`.
  The gateway binds loopback only and refuses a connect without the
  per-launch token (missing or wrong) with HTTP 401 before the upgrade; a
  path other than `/v1` is 404. The token is the content of the `token`
  file in the state directory, rewritten on every gateway launch.
- One app at a time: a second connection that completes `hello` replaces
  the first, which receives `error code=session.replaced` and is closed
  (close code 1008). Events sent while no app is attached are not queued
  on the socket; the app catches up through `chat.open` with `since`.
- One HTTP endpoint for artifact producers, `POST /v1/artifact`, with
  `Authorization: Bearer <token>` (the same token file) and a JSON body
  `{"chat": <number>, "location": "<path or URL>", "title": "<optional>"}`.
  Any hook, skill, or script on the agent side can call it to say "show
  this". The gateway reports the artifact to the app at once as
  `artifact.created` with `source: producer` and `open: true`, records it
  in the chat's history, and answers `201` with `{"artifact": {...}}`.
  A relative `location` is resolved against the chat's folder; `http://`
  and `https://` locations are URLs. Refusals: `401` without the token,
  `404` for an unknown chat, `400` when `chat` or `location` is missing
  or the body is not JSON — each as `{"error": "..."}`. The call works
  while no app is attached; the artifact waits in the ring for `chat.open`.
- v0.30.1: two HTTP calls for a deployment's spend source, `POST /v1/spend`
  and `GET /v1/spend`, with the same `Authorization: Bearer <token>`. See
  [`spend.summary`](#spendsummary--spendsummary-v0301-spendv1).
- v0.38: four HTTP calls for a deployment's scheduled work and its runs
  outside a conversation, `PUT` and `GET /v1/board/schedule`,
  `POST /v1/board/run` and `POST /v1/board/run/answer`, with the same
  `Authorization: Bearer <token>`. See
  [Work outside a conversation](#work-outside-a-conversation-v038-boardv2).
- `GET /v1/health` answers `{"epoch": "...", "protocol": 1}` without a token,
  so the app can tell a live gateway from a stale ledger. Plain HTTP shares
  the WebSocket port; an unknown route is 404 with `{"error": "..."}`.
- The gateway prints `PORTICO_READY port=<n>` on stdout once it is listening
  and writes `ledger.json` (`host`, `port`, `pid`, `epoch`) in the state
  directory; the ledger is removed on a clean stop (close code 1001 to the app).

## Envelope

Every frame is one JSON object:

| field | type | when |
|---|---|---|
| `type` | string | always; the message name, e.g. `message.send` |
| `chat` | integer | on every chat-scoped message; absent on `hello`, `chat.list`, and an `error` without a chat |
| `id` | string | where a reply must correlate (requests), and the card id on `card.ask` / `card.answer` / `card.cancel` |
| `seq` | integer | on every chat-scoped gateway → app event: the chat's sequence number, for gapless reattach |
| `ts` | string | always; ISO-8601 UTC, e.g. `2026-10-27T12:00:00Z` |

Chats are integers from 1 and are never named; an `alias` is optional.
Ids are opaque strings. The `null` form of an optional field is never sent;
the field is left out.

The reference gateway in this version is strict: a frame with an unknown
`type` is answered with `error code=protocol.unknown_type`, and a known type
with an unknown field with `error code=protocol.invalid`. The schema is the
inventory of what each side may send.

## Version

`protocol` is the integer `1`. Both sides send it in `hello`; a mismatch is
shown in the app, not silently tolerated: the gateway answers an app's
`hello` with another version with `error code=protocol.version` ("the app
speaks protocol N; this gateway speaks protocol 1") and closes, and the
app refuses a gateway `hello` with another version and says so in its
status strip ("the gateway speaks protocol N, this app speaks 1") rather
than opening chats. `epoch` in the gateway's `hello`
is a UUID minted per gateway launch; a changed epoch tells the app its
sequence numbers are stale and it must re-fetch history.

v0.30.1 reshaped `spend.summary` under the same message name and the same
`spend.v1` capability, without a new version: v0.30.0 was out for a few
hours and announced nowhere. A v0.30.0 app cannot decode a v0.30.1
gateway's `spend.summary`, nor a v0.30.1 app a v0.30.0 gateway's; neither
shows a figure, and nothing else is affected. The two are installed
together.

## Direction vocabulary

- **client** = the app (app → gateway). Example files: `examples/client.<type>.json`.
- **server** = the gateway (gateway → app). Example files: `examples/server.<type>.json`.

`hello` and `files.list` exist in both directions with different fields.

## Messages: app → gateway

### `hello` — `HelloClient`
First frame on every connection. `protocol: 1`, `app_version: string`;
v0.10: `capabilities?: [string]`, what the app can show beyond the
messages every app reads: `agents.v1` (see Subagents and
workflows): without it the gateway sends none of those frames; v0.11:
`queue.v1` (see Messages while the agent works); v0.12: `viewer.v1`
(the app can carry out `viewer.act`; see The viewer and spaces) and
`spaces.v1` (it shows `spaces.list`); v0.14: `viewer.marks.v1` (it
can draw the agent's marks; see The viewer and spaces); v0.17:
`viewer.show.v1` (it answers `viewer.act` `show` once the page has
loaded; see The viewer and spaces); v0.18: `apps.v1` (it shows
`app.*` frames as cards; see [MCP Apps](#mcp-apps-v018)); v0.19:
`messages.attachments.v1` (it sends `attachments` apart from the text and
reads them in `user.text`) and `files.extra.v1` (it sends
`files.roots.set` and shows the added folders); v0.20: `files.edited.v1`
(it sends `files.edited` after each save in the viewer's editor); v0.21:
`tasks.v1` (it shows background commands and Monitors, `agent.started`
with `task`; see Subagents and workflows); v0.22: `messages.deployment.v1`
(it docks `deployment.message`; see Messages from the deployment); v0.23:
`comments.v1` (it shows and writes comments in Markdown files; see
[Comments](#comments-v023)), declared for future use; v0.25: `signin.v1`
(it docks the sign-in card from `signin.wait`; see
[Signing in again](#signing-in-again-v025)); v0.27: `team.v1` (it draws
team knowledge; see [Team knowledge](#team-knowledge-v027)); v0.30: `spend.v1`
(it shows the month's spend from `spend.summary`, and v0.30.1 sends
`spend.settings`); v0.35: `idle.v1` (it reads `idle.state` and sends
`idle.settings`); v0.36.3: `mcp.plugins.v1` (it knows the `plugin` group of
`mcp.servers`). Absent
(an older app) is the empty list. A gateway before v0.10 is strict about
fields and refuses a `hello` carrying `capabilities` with
`error code=protocol.invalid`; an app that may meet one sends it only to a
gateway it knows is v0.10 or later, or connects again without it after
that refusal.
Anything else first is answered with `error code=protocol.hello_required` and
the socket is closed (close code 1002); a first frame that does not parse
gets its `protocol.*` error and the same close. A second `hello` on an
open connection is `error code=protocol.invalid` and otherwise ignored.

### `chat.new` — `ChatNew`
`folder: string` (an absolute path to an existing directory; anything else
is `error code=chat.folder_invalid`), `id` to correlate. The gateway numbers
the chat, starts its engine in the folder with the configured
`setting_sources`, records it in the index, and replies `chat.state`
(`idle`, with the chat number and the request's `id`) followed by an
updated `chat.list`. If the engine cannot start the chat is dropped again
and the reply is `error code=engine.start_failed`.

When the deployment configures `before_first_chat`, the gateway runs that
command once per launch before honouring the first `chat.new`; each output
line (stdout and stderr, merged) is sent to the app as a chat-less
`status.set`. A non-zero exit, or no exit within `command_timeout_seconds`
(the whole process group is then killed), answers the request with
`error code=lifecycle.before_first_chat_failed` carrying the exit code or
the timeout and the command's last line, and no chat is created (no number
is consumed, no engine starts); the next `chat.new` runs the command again.
Once it has passed, later `chat.new`s in the same launch skip it. The
same preflight guards a `message.send` that starts an engine for a chat
restored from a previous launch (the first thing a person does after a
gateway restart is usually to continue a chat, not open one): it is
refused with the same `error code=lifecycle.before_first_chat_failed`,
carrying the send's `id`, and no turn starts. A `gateway.stop` (or a stop
signal) while the command is still running does not wait for it: the
command's process group is killed and the request waiting on it is
refused with the same error.

### `chat.open` — `ChatOpen`
`chat`, `since: integer | absent` (the last `seq` the app saw; absent, or
0, means from the beginning), `id` to correlate. Reply: `chat.history` carrying the
chat's events, then (after a transcript replay) the chat's stored
artifacts as `artifact.created` frames with `open: false` and no `seq`,
then `chat.live` with the chat's current `seq`, then the chat's open cards
again as `card.ask` frames exactly as first sent (same `id`, same `seq`,
so an app that already holds one de-duplicates by `id`; re-sending does
not advance `seq`). v0.3: right after `chat.live` comes a `chat.state`
with the chat's state word and `mode` — a direct reply carrying the
request's `id` and no `seq`, not kept in the ring. Opening a chat neither starts a turn nor advances `seq`; it
can be repeated at any time, including while a turn is running.

Where the history comes from: the gateway's ring buffer when it can serve
the request — `since` is inside the ring, or the chat was created in this
gateway launch and nothing has fallen off the ring yet. Otherwise — the
first open after a gateway restart (a new `epoch`), `since` older than
the ring, or a `since` beyond the chat's current `seq` (a number from an
earlier launch, which the ring cannot serve) — the gateway reads the
engine's transcript for the chat's
session and translates it into the same events a live turn produces,
with `user.text` for what the person sent; those events carry no `seq`
and `truncated` is false. User-role entries the engine writes for itself
(reminders, local command output, and the `[Request interrupted by user]`
marker it records after a stop) are not the person's words: they replay as
no event and start no turn, so turn numbers match the prompts the person
actually sent. A chat whose transcript cannot be found (no
session yet, or the engine's files are gone) opens with an empty history,
never an error. When the transcript is empty but the ring holds events,
the ring is sent; it is marked `truncated` only when the request named a
`since` the ring no longer reaches (the app then asks from the
beginning), never for a request from the beginning, which nothing could
serve better — so the app never loops.

### `chat.stop` — `ChatStop`
`chat`. Interrupts and closes the chat's engine. A turn in flight ends with
`turn.finished outcome=stopped` (emitted by the gateway), then the state
becomes `stopped`. The chat keeps its number, folder and session: the next
`message.send` starts a fresh engine that resumes the same session and the
chat goes `idle` → `working` as usual.

### `chat.alias` — `ChatAlias`
`chat`, `alias: string | absent` (absent or empty clears it). Reply: an
updated `chat.list`.

### `chat.retitle` — `ChatRetitle` *(v0.28, `chat.retitle.v1`)*
`chat`, `id`. "Name it for me": the gateway writes the session's name again
from its conversation so far (the first message since the gateway started,
the newest one and the start of the newest reply), sets it as `title` and
clears `alias`; answered with `chat.list`. Allowed while a turn runs. The
gateway lists `chat.retitle.v1` when `titles = "generated"`. Error:
`titles.unavailable` ("a name could not be written just now": nothing has
been said since the gateway started, or the call failed); the name stays.
A name the app wrote is otherwise set once (the first turn) and a typed
`alias` is never replaced.

### `chat.remove` — `ChatRemove`
`chat`. Closes the engine, forgets the chat (its number is never reused),
and replies with an updated `chat.list`.

### `message.send` — `MessageSend`
`chat`, `text: string`, `attachments: [string]` (absolute paths, default
empty), `id` to correlate a refusal. The gateway emits `turn.started` (the
chat's next `turn`), `user.text` (the text as the engine receives it,
attachments included), `chat.state working`, then streams the engine's events
(`text.delta`, `tool.started`, `tool.finished`, cards, artifacts) and ends
with `turn.finished` and `chat.state idle`. Slash text (`/review`) is passed
to the engine as typed and dispatches the folder's commands.

v0.7: the first three go out **before** the gateway starts or resumes the
chat's engine (a chat restored after a restart, or one whose engine was
closed, starts it with its next send), so the person's message shows at
once. An engine that cannot start then ends the turn: `turn.finished
outcome=error`, `chat.state idle`, and the refusal (`error
code=engine.start_failed`, or `lifecycle.before_first_chat_failed` when the
deployment's preflight refuses, or v0.22.1's `chat.folder_missing` when the
chat's folder no longer exists). The engine start and the send run after
the echo, while the gateway goes on reading frames, so a refusal from
them (`engine.start_failed`, `lifecycle.before_first_chat_failed`,
`engine.send_failed`) arrives later than the echo, still carrying the
`message.send`'s `id`. A `turn.stop` that arrives while the engine starts
ends the turn `stopped` without sending it; a `chat.stop` or `chat.remove`
then ends or removes it, and an engine that fails to start afterwards
adds nothing. A turn that never reached the engine is not a reply: it
leaves `last_reply` and `unlogged` as they were. A slash command
that only the engine might know is still checked against a started engine
first (below), so its echo waits for the engine.

v0.3: a message whose first word is a slash command (`/word`, or
`/plugin:word`; a path like `/Users/...` is not one) that nobody knows —
not Portico (`/new`, and `/log` from v0.4), not the deployment (`hello.commands`, or the first
word of an action's text), not the engine — is **not** sent to the agent.
It is an empty turn: `turn.started`, `user.text`, `chat.notice` ("No
command /word here"), `turn.finished outcome=done`, `chat.state idle`
(never `working`); the gateway logs it. The engine's commands are what it
lists when it starts (its initialize answer, and the `slash_commands` of
its `init` message), so a chat without a running engine has it started
first, exactly as the send would. An engine that cannot say what it knows
gets the message as typed.

A send while a turn is running (state `working` or `waiting on you`) is
refused with `error code=chat.busy` — v0.11: unless both sides list
`queue.v1`, when it is queued instead (see Messages while the agent works). Every attachment must be an absolute
path to an existing file: a path that does not exist, or names a
directory, is refused with `error code=attachment.missing` and nothing is
sent to the engine. A send on a `stopped` chat restarts its engine first.

Attachments reach the engine as their paths, appended to the text in
exactly this form (one `- ` line per path, in the order given; the block
is omitted when there are no attachments):

```
<text>

Attached files:
- /abs/path
- /abs/other
```

v0.19 (`messages.attachments.v1` in the gateway's `hello.capabilities`): an
attachment that is a png, jpeg, gif or webp (by its bytes, not its name) of
at most 3,000,000 bytes also goes to the engine as a base64 `image` content
block after the text; its path stays in the block above. One message carries
at most 4 images and 12,000,000 bytes of their base64. An image that goes as
a path only gets a `chat.notice` of `kind: "attachment.not_image"` in the
turn: "<name> is too large to show the agent as an image; it can still open
the file.", "<name> can't be read as an image; it can still open the file.",
or, past the message's caps, "<name> is past what one message can show the
agent as images; it can still open the file." Other files are paths only, and
a slash command's attachments are paths only (the command goes as a string).

### `turn.stop` — `TurnStop`
`chat`. Interrupts the running turn; it finishes with `outcome: stopped`
(the engine's own finish is reported as `stopped`; if none arrives within
the gateway's grace period, 15 seconds, the gateway ends the turn itself
and closes that engine, since one that ignored an interrupt is in no known
state; the next send then starts a fresh engine on the same session, as
after `chat.stop`) and the chat returns to `idle`. When the engine did
finish in time it stays up for the next send. A stop when nothing is
running does nothing and answers nothing. v0.11: messages queued for the
chat come back to the app (`chat.queue` with `returned`; see Messages
while the agent works), running or not.

### `card.answer` — `CardAnswer`
`chat`, `id` (the card's id), `answer: object`, `scope: once | chat | always | absent`,
`note: string | absent`. A permission answer is
`{"decision": "allow" | "deny"}` with `scope`; a question answer is
`{"answers": {<question text>: <label> | [labels]}}` (a label list for a
`multi_select` question; a question the person skipped is left out). A
question card may instead be declined (v0.16) with
`{"declined": "skipped" | "dismissed" | "replied"}`: every question
skipped, the card's ×, or a reply sent from the composer while the card
was up. The engine's question tool is then denied with, in turn, "The
person skipped the question.", "The person dismissed the question.", or
"The person replied in the conversation instead." For `replied` the app
sends the reply as an ordinary `message.send` first; it is queued
(`queue.v1`) and written into the turn right after the question's
`tool.finished`, so the agent reads the decline and then the reply. An
`answers` map with nothing in it is treated as `skipped`. Any
other `declined` value is `card.invalid_answer`. *Plug-in and engine
authors:* `EngineCallbacks.on_question` now receives the question tool's
`tool_use_id` (`on_question(questions, tool_use_id="")`), so an owner with the
old one-argument signature must add the parameter. An unknown, already-answered, or cancelled id is
refused with `error code=card.stale` and nothing else happens; an answer
whose shape does not fit the card's kind is refused with
`error code=card.invalid_answer` and the card stays open. An accepted
answer is recorded in the chat's history as `card.answered`. The answer
resolves the engine's request: `allow` with scope `once` (or no scope)
allows this use; scope `chat` also allows it for the rest of this chat,
so later requests it covers answer without a card (kept on the chat
record: it lasts as long as the session). It never covers more than the
person could read from the card, and the card's `scope_note` says what
it covers: for a file edit (`Write`, `Edit`, `MultiEdit`, `NotebookEdit`)
inside the session's folder, edits to files in that folder (symlinks
followed); outside it, that one file only; for a tool that runs a
command, the engine's suggested rule for that command (a prefix such as
`git status:*`, matched as whole words, every part of a compound command
on its own) or, when the engine suggests none, that exact command — so
allowing `ls` for the chat never allows `rm -rf /`. A part with a
background `&`, a `$(…)` or `${…}` substitution, backticks or a `<`/`>`
redirection is never covered by a prefix (the card asks); a `cd` alongside
covered parts is covered only as `cd <literal path>` into the session's
folder; for any other tool, the tool.
Scope `always` hands
the engine its own suggested permission rule, which lands in the folder's
local settings, the same place the engine's own prompt writes it — the
gateway keeps no permanent allow store. `deny` refuses the use, and
`note` is the message the agent sees (default `denied by the user`).

### `files.list` — `FilesListRequest`
`root: string` (a root name from `hello.roots`, or `chat` for the chat's
folder, with `chat` set), `path: string` (relative, default `""`), `id` to
correlate. Reply: `files.list` (server), or `error` with `files.unknown_root`
(no such root, or `chat` without a chat number), `files.outside_root` (the
path leaves the root once `..` and symlinks are resolved, or is absolute),
`files.not_found` (the path is not an existing directory under the root).

### `files.roots.set` — `FilesRootsSet`
v0.19 (`files.extra.v1` in the gateway's `hello.capabilities`): `paths:
[string]` (absolute; `~` is expanded), `id` to correlate. The folders the
person added to the Files pane; each send replaces the last list, and they
belong to the connection: they are gone when it closes, so the app sends
the list again on every connect. Reply: `files.roots`, or `error` with
`files.invalid_root` (a relative path; nothing is changed).

### `files.edited` — `FilesEdited`
v0.20 (`files.edited.v1` in the gateway's `hello.capabilities`): `chat`,
`path: string` (absolute; a relative one is taken from the chat's folder).
The person saved that file in the viewer's editor. No reply. The gateway
keeps the paths per chat, in the order first saved, each once, and tells the
agent with the person's next message: the engine receives

```
(Edited in the viewer since your last message: a.md, b.md)

<text>

Attached files:
- /abs/path
```

that is, the note, a blank line, the typed text, then the attachment block
(the apps' kept context, v0.18, still goes before all of it). A path inside
the chat's folder is named relative to it, any other absolute. The note goes
to the engine only: `user.text` stays what the person typed. A queued message
written into the running turn gets the note too. Either way the list is
cleared once the note is made. A slash command gets no note and leaves the
list for the next message. A path with a control character, a parenthesis or more than 1024
characters is dropped without a reply; paths are normalised, and the list
holds the 20 most recent. If the message never reaches the engine the paths
stay for the next one. The list lives in the gateway's memory (gone at
restart) and for an unknown `chat` the answer is `error` `chat.unknown`.

### `artifact.opened` — `ArtifactOpened`
`chat`, `artifact_id: string`. Optional telemetry: the app showed that
artifact. The gateway accepts it and answers nothing.

### `gateway.stop` — `GatewayStop`
No fields beyond the envelope. Stops the gateway: every running turn is
interrupted and reported (`turn.finished` with `outcome: stopped`, then
`chat.state idle`), after a chat-less `status.set` saying how many turns
are being interrupted when there are any; every engine is closed; the
deployment's `on_stop` command runs, if configured, with its lines as
chat-less `status.set` frames (a failure or timeout is one more
`status.set` line and does not block the stop); the index is persisted;
then the gateway closes the app's connection (close code 1001), removes
the ledger and exits 0. Quitting the app only detaches; this is the
explicit stop. SIGTERM or SIGINT to the gateway process takes the same
path. There is no reply frame: the close is the answer.

### `session.renew` — `SessionRenew`
`chat`, `log: bool` (default `true`), `id`. Ends session `chat` and opens
the next one in the same folder. With `log` and a log step configured
(`hello.can_log`), the gateway first runs it in the ending session as an
ordinary turn — `turn.started`, `user.text`, its events, any cards, and
`turn.finished` — and waits for it; the session is `logged` only when that
turn finished `done`. v0.36.2: a log step that does not finish cleanly (the
turn fails or is stopped, a hook blocks the log message, or a plug-in's
`on_renew` returns false) ends nothing: the session stays open, no session
follows, the conversation gets the `chat.notice` "The log step didn't
finish; the session isn't logged and stays open", and the request is
answered with `error` `session.not_logged`. Otherwise the engine is closed, the session gets `ended` and `chat.state
stopped`, the next session (a new number, `parent` = the ended one) gets
`chat.state idle`, and the gateway answers `session.renewed` (with the
`id`) followed by `chat.list`. The next session's engine starts with its
first `message.send`.

v0.7: the renewal is recorded in both conversations as `chat.notice`
lines. In the ending session, at once (before any log turn): "New —
logging, then ending this session" when the log step runs, else "New —
ending this session"; once it has ended, "Session ended · continues in
Session M". (v0.17: the next session no longer gets a "Continues Session N"
line; the divider already says it.) All are sent before `session.renewed`. A renewal refused before its log step writes none. Errors: `session.not_logged` (v0.36.2, above), `chat.unknown`, `chat.busy` (a turn or another
renew is running), `session.ended` (already ended), `thread.renew` (v0.16:
`chat` is a thread, which closes instead). v0.16: open threads stay open,
and the ending session's pending thread proposals become `dismissed`. While a renew runs,
`message.send` to that session is `chat.busy` (v0.11: queued, for an app
with `queue.v1`; one still held when the session ends goes to the next
session); `turn.stop` stops the log turn; `card.answer` answers its cards.

A log step that finishes `done` also sets the ending session's
`logged_at` (v0.4).

### `session.log` — `SessionLog` *(v0.4)*
`chat`, `id`. Runs the deployment's log step in the **live** session
without ending it — the same step `session.renew` runs with `log: true`:
a plug-in's `on_renew` (its `ctx.ending` is `false`), else `log_prompt`
sent as an ordinary turn (`turn.started`, `user.text`, its events, any
cards, `turn.finished`). When it finishes `done` the session's
`logged_at` is set to now and `unlogged` clears; a log step that errors
or is stopped still answers, with `logged_at` where it was. The session
is not ended, its engine stays up, and `logged` (the renewal's verdict)
is untouched. Answered with `chat.state` (carrying `unlogged`), then
`session.logged` (with the `id`), then `chat.list`. v0.7: recorded in the
conversation as `chat.notice` lines — "Log session — running the log step"
at once (before the log turn), and after it, before `session.logged`,
"Session logged" or "The log step didn't finish; the session isn't
logged". A refused `session.log` writes none. Errors: `chat.unknown`, `session.ended` (the session has
ended), `session.cannot_log` (the deployment has no log step:
`hello.can_log` is false), `chat.busy` (a turn, a renewal or another log
is running). While a log runs, `message.send`, `session.renew` and
`session.log` to that session are `chat.busy` (v0.11: `message.send` is
queued for an app with `queue.v1`, and can go into the log turn itself); `turn.stop` stops the log
turn; `card.answer` answers its cards. The app turns a typed `/log` into
this request; should `/log` arrive as message text, the gateway treats it
as a known command (like `/new`) and passes it to the engine as typed.

A plug-in's `on_renew` is the deployment's whole log step, and the
gateway (never the plug-in) ends a session, so the same hook serves both
requests. `RenewContext.ending` tells it which: `true` for a renewal (the
session ends afterwards), `false` for `session.log` (it carries on), so
its message to the agent can say so. Plug-ins written before v0.4 run
unchanged; they simply do not look at `ending`.

### `service.restart` — `ServiceRestart` *(v0.4)*
`service` (a service `id` from `services.status`), `id`. Runs that
service's `restart` command (with `/bin/sh -c`, in its own process
group, killed after `command_timeout_seconds`), then checks the service
again. The answer is the `services.status` frames that follow: the
service goes to `checking` (detail `restarting`) while the command runs,
then to what the check finds. A restart command that fails or times out
is logged; the re-check says how the service is, and (v0.8) after that
status an `error` with code `services.restart_failed`, the request's
`id` and the reason follows. Errors:
`service.unknown` (no service with that id), `service.no_restart` (the
service has no `restart` command: `can_restart` is false), v0.8:
`services.busy` (a `services.restart_all` is running: try again once its
`services.status` came).

v0.8: with a deployment status (see Services), the service is read
again through that status after its restart command, not through a check.

### `update.check` — `UpdateCheck` *(v0.35.2)*
`id`. Only when `hello.capabilities` has `update.check` (the config has
both `update.check` and `update.run`). Runs the deployment's update
check now, after one already running. Answered by `update.checked` with
the `id`; a version not found before also goes out as `update.available`,
first. Errors: `update.check_failed` (the check failed; the message says
why), `update.not_configured`.

### `services.restart_all` — `ServicesRestartAll` *(v0.8)*
`id`. Only when `hello.capabilities` has `services.restart_all`. Runs the
deployment's one restart for all its services (a plug-in's
`restart_services`, else config `[deployment] restart`, with
`/bin/sh -c`, killed after `command_timeout_seconds`), then reads every
service again. No `services.status` goes out between the request and the
end of the command (neither the periodic checks nor a `service.restart`):
the next `services.status` is the answer, sent once the services were
read again, changed or not. A restart that fails (a non-zero exit, a
timeout, a hook that raises or returns `false`) is answered by that
`services.status` and then `error code=services.restart_failed` with the
request's `id` and the reason. Errors before anything runs:
`services.no_restart_all` (the deployment has no restart for all its
services), `services.busy` (one is already running). An app that never
sends it is unaffected.

### `sessions.clear` — `SessionsClear` *(v0.11)*
Since 0.12 the reference app no longer sends it (the admin command
`portico-gateway sessions clear` does the same on a stopped gateway; see
Command line), and the message stays for compatibility.
`id`. Only when `hello.capabilities` has `sessions.clear` (the reference
gateway lists it in single presentation). The gateway forgets every ended
session, keeping the live one, and answers with `chat.list`. Only the
gateway's list is cleared: the engine's transcripts on disk stay, and the
numbers are never handed out again (`chat.list.next_chat` does not go
back). In multiple presentation it is refused with
`error code=sessions.not_single`. An app that never sends it is
unaffected.

### `files.search` — `FilesSearch`
`root` (named as for `files.list`; `chat` with `chat` set), `query`, `id`.
Reply: `files.results`, or `error` with the `files.list` root codes or
`files.search_failed`. The reference gateway asks Spotlight (`mdfind
-onlyin`): at most 50 hits, 5 seconds, names matching the query first,
hidden entries and anything outside the root dropped; a blank query has no
hits. A deployment plug-in may search instead.

### `session.mode` — `SessionMode` *(v0.3)*
`chat`, `mode: default | acceptEdits | auto`. Changes how the engine
decides on tool use for this session, at once if its engine is running
(the SDK's `set_permission_mode`) and for every later turn: `default`
asks each time (a `card.ask` per request), `acceptEdits` allows file edits
without asking, `auto` lets the engine's classifier allow or block each
step. Answered with `chat.state` carrying `mode`; the mode is kept on the
chat record (`ChatSummary.mode`). A new session starts with the
deployment's `permission_mode` (default `auto`). `bypassPermissions` and
`dontAsk` are not offered. Errors: `chat.unknown`, `session.ended`.
The answering `chat.state` is stamped (it is history) and carries the
request's `id`. A chat with no running engine records the mode for its
next engine; no engine is started to change it.

## Messages: gateway → app

### `hello` — `HelloServer`
`protocol: 1`, `gateway_version`, `epoch`, `brand {name, agent_name, accent?, icon?, header_image?, header_image_light?, version?, about?}`
(`name` goes in the title bar and the About panel, `agent_name` is how
the app refers to the agent, `accent` is a CSS hex colour — `#RRGGBB`,
`#RGB` or `#RRGGBBAA` — for the app's controls, `icon` an absolute path
to an image file for the Dock, the About panel, the sidebar header and
the mark beside the start screen's greeting, `header_image` (v0.7) an
absolute path to an image the toolbar shows in place of the mark and the
name, 28 points tall with its own proportions (an older app ignores it),
`header_image_light` (v0.26.7) the same for the light appearance, drawn
there in place of `header_image` when it is set and readable (an older
app ignores it and draws `header_image` in both),
`version` (v0.20.1) the deployment's version, which the About panel shows
in place of the app's own (macOS adds "Version" before it only when it
looks like a number), and `about` (v0.20.1) the About panel's text
under it, in which the app fills in `{app_version}` and `{built}` (an
older app ignores both);
absent or unreadable values fall back to the app bundle's own name (else "Portico") and the system
defaults), `actions: [{label, text}]`, `roots: [{name, path, extra?, missing?}]` (`path`
absolute, as configured with any `~` expanded; v0.19: `extra` and `missing`
are `false` in `hello` (the deployment's own roots) and are meaningful in
`files.roots`, where an added folder is `extra: true` and a path that is not a
directory is `missing: true`), `commands: [string]`
(Portico's own commands the deployment offers, without the `/`; empty in
v0.1–v0.3; v0.4: `["log"]` when the deployment can log, i.e. `can_log`),
`capabilities: [string]` (v0.1: `cards.form`,
`files`, `producer`; v0.8: `services.restart_all` when the deployment can
restart all its services at once, so the app offers Restart all
services; v0.35.2: `update.check` when config `update.check` and
`update.run` are both set, so the app offers Check for Updates; v0.10: `agents.v1` when the gateway sends subagent and workflow
frames to an app that lists the same in its own `hello`; v0.11:
`sessions.clear` in single presentation, so the app offers Clear earlier
sessions…; v0.11: `queue.v1` when it queues a send made during a turn for
an app that lists the same; v0.12: `spaces.v1` always (v0.14: with no
`[spaces] folder` the folder is `<state dir>/spaces`), and `spaces.refresh` as well when `[spaces] refresh` is, so the app
offers Refresh on a space; v0.15: `models.v1` always, for the model menu,
see [Models](#models-v015); v0.16: `threads.v1` in single presentation with
`[threads] max` above 0, see [Threads](#threads-v016) (v0.28: `threads.new.v1`
with it, so the person can open a thread, and `chat.retitle.v1` when
`titles = "generated"`); v0.18: `mcp.v1`
always, see [MCP servers](#mcp-servers-v018), `plugins.v1` always, see
[Plugins](#plugins-v018), and `apps.v1` when `[apps] enabled` (the
default), see [MCP Apps](#mcp-apps-v018); v0.19: `messages.attachments.v1`
always, so the app may send `attachments` on `message.send` and reads them in
`user.text`, and `files.extra.v1` always, so the app may send
`files.roots.set`; v0.20: `files.edited.v1` always, so the app may send
`files.edited`; v0.22: `messages.deployment.v1` always, so the gateway may
send `deployment.message` to an app that lists it too, and `spaces.act` as
well when `[spaces] act` is, so the app acts on `space-action:` links;
v0.25: `history.times.v1` always, so the app trusts the times of a
transcript replay, see `chat.history`, and `signin.v1` always, see
[Signing in again](#signing-in-again-v025); v0.30: `spend.v1` always, so the
gateway may send `spend.summary` to an app that lists it too and takes
`spend.settings`; v0.35: `idle.v1` always, so the gateway sends
`idle.state` to an app that lists it too and takes `idle.settings`).
Always followed by `chat.list`, so the app has the
sidebar before anything else arrives, and then (v0.4) `services.status`,
(v0.11) any kept `chat.commands` and (v0.15) a kept `models` per live session.

v0.2 added `presentation: single | multiple` and `can_log`. v0.3:
`presentation` defaults to `single`; `config_stale: bool` (the config file
changed after the gateway started, so a restart is needed to apply it; v0.24:
`config.toml` is newer than at start (or appeared), or the
`config.local.toml` beside it was created, changed or deleted);
`can_update: bool` (the deployment configured an update command, which
`portico-gateway update` runs); `default_folder?` (config `default_folder`,
`~` expanded: where a new session works when the person has not chosen a
folder; after the folder the person last used, before the first root);
`permission_mode?` (config `permission_mode`: the mode a new session
starts in — the start screen shows it, and a new session the person did
not pick a mode for runs in it).

v0.12: `viewer_defaults?: {agent_can_see: bool, agent_checks_html: bool,
act_hosts: [string]}` (config `[viewer]`): the deployment's defaults for
the app's two viewer switches, used until the person changes one, and the
outside sites the agent may click and type on (host names; each matches
that host and its subdomains; empty by default, so every outside site is
look and scroll only). `act_hosts` is the deployment's alone: no
`viewer.settings` field changes it. Local pages (`file://`, `localhost`,
`127.0.0.1`, `::1`) are always usable. Absent from an older gateway: the
app then uses `true` for both switches and an empty list.

v0.17: `viewer_defaults.properties?: "folded" | "open"` (config
`[viewer] properties`, default `"folded"`): how a front-matter Properties
block first opens, until the person folds or unfolds one (the app then
remembers the person's choice). Absent from an older gateway: `"folded"`.

v0.16: `threads_max?: int` (config `[threads] max`, 1 to 3; v0.38.1: 3, from 2): how many
threads may be open beside Main, sent with `threads.v1` and absent
otherwise. The app's proposal card asks to close a thread at this limit;
an app that gets none (an older v0.16 gateway) assumes 2.

v0.23: `person?: {name}` (config `[person] name`, or a plug-in's
`on_hello`): the person's real name, which the app writes as the author of
their comments. Absent: the app uses the computer's full user name.

v0.24: `voice?: {read_aloud: bool}` (config `[voice] read_aloud`, default
`false`): when `true`, the app's Settings shows the Read aloud switch; the
person's own on/off choice stays in the app. `false` or absent (an older
gateway): the app keeps its older machine flag (`voice.readAloudAvailable`).

v0.25: `labs?: [{key, title, detail, tag, source, home?}]`: the rows of the
app's Settings › Labs, for features being tried out on this machine.
`tag` is `preview` (built into the app, not yet released, off for everyone
unless turned on) or `local` (added by this machine's setup, a gateway
plug-in; not part of the app). `source` says where the item was turned on:
`config.toml` (the base file's name), `config.local.toml`, or
`plugin:<module>`. `home` is the Settings tab the item moves to once
released (`voice`, `general`...), when known. The gateway adds one
`preview` item for each built-in feature its config turns on (v0.25:
`voice.read_aloud`, with `[voice] read_aloud = true`); each plug-in's
`on_hello` may add its own items, which the gateway stamps `tag: "local"`
and `source: "plugin:<module>"` whatever the plug-in set. The app draws the
controls for keys it knows (`voice.read_aloud`) and an informational row for
any other. Absent when there are no items. An older app ignores it; an
older gateway sends none, so the app shows Labs only for its own machine
flag.

v0.26: the built-in items gain `voice.elevenlabs` ("ElevenLabs voices"),
listed after `voice.read_aloud` when `[voice.elevenlabs] enabled = true` and
Read aloud is on (it needs it; on alone, nothing is listed and the doctor
says so). The app draws it inside Read aloud's block (a Voice source
control), not as its own row. The gateway never sees the ElevenLabs key,
voice or text: the app keeps the key in the macOS Keychain and calls
ElevenLabs itself.

v0.11: `hide_session_folder: bool` (default `false`; config `[files]
hide_session_folder`): the app's Files pane leaves out the chat's own
folder (the `chat` root) when the deployment has roots of its own to show.
The `chat` root still resolves for `files.list` and paths in it still show.

v0.19: `lock_folder: bool` (default `false`; config `[sessions] lock_folder`):
the deployment fixes "Works in". The app shows the folder with a lock, offers
no picker, and ignores a folder saved earlier; sessions start in
`default_folder`, else the first root.

v0.19: `link_sites: {host suffix: name}` (default `{}`; config `[links] sites`):
the name a link chip shows for a site, added to the app's built-in names
(Slack, Google Docs, Sheets and Slides, GitHub, Figma, Notion); a deployment's
entry wins. The app matches the URL's host by suffix.

### `chat.list` — `ChatList`
`chats: [ChatSummary]`, each `{chat, folder, alias?, state, created}`
plus the session facts (v0.2: `title?`, `ended?`, `logged?`, `parent?`,
`compactions`, `context_percent?`; v0.3: `mode?`; v0.4: `logged_at?`,
`unlogged`; v0.6: `last_reply?`; v0.35: `context_compact_percent?`,
`work_since?`). Sent after `hello` and after every
change to the set of chats or their aliases (`chat.new`, `chat.alias`, `chat.remove`,
`session.renew`, `session.log`), and (v0.8) when a session's generated
title arrives. State changes alone travel as
`chat.state`. Not chat-scoped: no `seq`, not replayed in `chat.history`.

`next_chat?` *(v0.11)* is the number the next new chat will have, from
the gateway's own counter. Absent from an older gateway.

`next_session?` *(v0.37)* is the number the next new session will show,
so the app's welcome can name it ("Session 17") before it exists:
(reference gateway) what its `[sessions] next_number` command gave when
the gateway started with no live session. Absent when the deployment gave
none, and once a session has started since; the welcome then names
`next_chat`.

`ChatSummary.session_number?` *(v0.37)* is the number to show for the
session where it is not `chat`: what the deployment's `[sessions]
next_number` printed when the session started, or for a thread the number
its parent shows. It does not change afterwards. It may be below the
gateway's counter, and two chats may carry the same one; `chat` alone
addresses a chat, in every frame. An app shows `session_number` when
present and `chat` otherwise. Absent from an older gateway.

`ChatSummary.logged_at?` *(v0.4)* is when the session was last logged
(UTC, ISO 8601): a `session.log`, or a renewal's log step, that finished
`done`. `ChatSummary.unlogged` *(v0.4, default `false`)* is computed by the
gateway: `true` when the deployment can log (`hello.can_log`) **and** a
turn finished after `logged_at` — or, never logged, at least one turn
finished. A turn counts however it finished (done, stopped, error),
including a log turn that did not finish `done`; an unknown command's
empty turn does not (nothing reached the agent), nor (v0.7) a turn
whose engine could not start or that was stopped before its send. The app asks "log
first?" before New only when `unlogged` is true. Both are kept on the
chat record, so they survive a gateway restart; a session recorded before
v0.4 counts as unlogged when the engine had named it (it has had a turn)
and it was not logged by a renewal.

`ChatSummary.work_since?` *(v0.35)* is when the earliest turn since the
last log finished (UTC, ISO 8601), or the earliest of all when the session
was never logged; absent with no work since. It is there whether or not
the deployment can log, and kept on the chat record; a record from before
v0.35 gives its `last_reply`, which is the latest it can be. The app's
"log it and start fresh" offer shows when it is from an earlier day.

`ChatSummary.last_reply?` *(v0.6)* is when a turn last finished in the
session (UTC, ISO 8601), however it finished; absent before the first.
v0.7: a turn that never reached the engine (its engine could not start,
or a stop came first) does not move it.
Kept on the chat record, so it survives a gateway restart — unlike the
`ts` of events replayed from a transcript, which is the time of the
replay. The app's welcome says "last reply 12 min ago" from it.

`ChatSummary.title?` *(v0.2; generated in v0.8)* is the first line of the
session's first message (cut to 60 characters). v0.8: with config
`titles = "generated"` (the default), once the session's first turn
finishes `done` the gateway asks a small model for a title of at most six
words and, when one comes back within twenty seconds, replaces the first
line with it and sends `chat.list`. No new field or frame: an older app
simply shows the better title. Only a `message.send`'s first turn counts
(never a log step's turn, nor an unknown command's empty turn); a session
with an alias is not titled, an alias given meanwhile is kept, a
generated title is never replaced, and a session restored from the index
keeps the title it had. A failed or slow call leaves the first line.

### `chat.state` — `ChatState`
`chat`, `seq`, `state`: exactly `idle`, `working`, `waiting on you`, `stopped`;
`mode?` (v0.3): the session's permission mode, sent when the chat opens
and whenever it changes.
`unlogged?` *(v0.4)*: the session's `ChatSummary.unlogged` as of this
state. The gateway sets it on **every** `chat.state` it sends (always
present from a v0.4 gateway; absent from an older one), so the app learns
of unlogged work the moment a turn finishes: the turn's `chat.state idle`
already carries `unlogged: true`. After `session.log` the gateway sends
one more `chat.state` (the current word) with `unlogged` as the log step
left it, before `session.logged`: `false` when it finished `done`, `true`
when it errored or was stopped (the log turn itself counts as work).
`work_since?` *(v0.35)*: `ChatSummary.work_since` as of this state; absent
beside a present `unlogged` means no work since the log.
Stamped and kept in the ring like every chat-scoped event, so a replay
shows the state transitions in order. The one answering `chat.new` also
carries the request's `id`.

### `chat.history` — `ChatHistory`
`chat`, `id` (echoing `chat.open`), `events: [event]` (chat-scoped events,
oldest first; empty when the app is up to date), `truncated: bool` (true
when `since` fell behind the ring buffer and no transcript could fill the
gap, so the replay starts later than asked; the app should then refetch
from the beginning. Never true for a request from the beginning, and an
app that asked from the beginning applies what it got rather than asking
again). Not itself stamped. Events from the ring carry their
original `seq`; events from a transcript replay carry none (see
`chat.open`) and are: `turn.started`, `user.text`, `text.delta`,
`tool.started`, `tool.finished`, `turn.finished outcome=done` per turn.
Transcript turns count from 1 over the whole session; when no turn has
run yet in this launch, live turns continue from the last replayed one.
v0.10: ring events include the subagent and workflow frames and the rows
with `agent_id`, for an app that declared `agents.v1`; for any other app
they are left out of the replay as they were left out live (its `seq`
numbers then skip; nothing else changes). A transcript replay carries
none of them: after a gateway restart a past fan-out shows as its
`Agent` tool rows only.
v0.25 (`history.times.v1`): each event of a transcript replay carries its
transcript entry's real time as `ts` (`turn.started` its person's message's,
`turn.finished` its turn's last event's), read from the engine's own
transcript file by the entries' `uuid`. A `user.text` or `text.delta` no
entry matched carries today's `ts` and `no_time: true`, and the app shows no
time for it. An older gateway, which does not list `history.times.v1`, stamps
every transcript event with the time of the replay: the app shows no time
for a transcript event from it (a wrong time is worse than none). Events
from the ring carry their live times either way.

### `chat.live` — `ChatLive`
`chat`, `id` (echoing `chat.open`), `seq` (the chat's current sequence
number, not a new one). History is complete; what follows is live.

### `turn.started` — `TurnStarted`
`chat`, `seq`, `turn: integer` (counts from 1 per gateway launch). Always
followed by `user.text` and then `chat.state working` (v0.7: before the
engine starts, when it has to; see `message.send`) — except a turn
nobody sent.

*A turn nobody sent (v0.10).* The engine can speak on its own between
turns, typically when background work it started (a workflow, a
background subagent) finishes and it answers with what came of it. The
gateway gives that output a turn of its own: `turn.started` with the
chat's next `turn`, **no `user.text`**, `chat.state working`, then the
turn's events, its artifacts and `turn.finished`, then `chat.state idle`,
as for any turn. An app draws such a turn without a bubble (a transcript
replay already produces turns that begin with the agent's own output).
While it runs, `message.send` is refused with `chat.busy` as during any
turn, and `turn.stop` / `chat.stop` end it as any turn. A send echoed just
before the engine began speaking keeps its turn: what the engine says
joins it.

### `user.text` — `UserText`
`chat`, `turn`, `text`, `seq` when live. What the person sent to start
`turn`, as the engine receives it (attachments appear in the exact
`message.send` form). Sent live right after `turn.started`, stamped and
kept in the ring, so a replay from the ring shows the person's side of
the conversation; a transcript replay (`chat.history` after a gateway
restart or past the ring) carries it too, without `seq`. The app renders
the one `user.text` per turn as the bubble and does not add a second from
the `message.send` it sent. v0.11: a queued message written into a
running turn is a further `user.text` in that turn, at the point it went
(see Messages while the agent works); a transcript replay shows it as the
start of a turn of its own. v0.18: `via?: string` — the message came from an
MCP app's page (`app.message`); it is the app's server title, and the app
shows "via <title>" under the bubble. Absent for what the person typed, and
in a transcript replay. An older app ignores it. v0.19
(`messages.attachments.v1`): `attachments: [string]` (default empty), the
attached files' paths, and `text` is what the person typed, without the
"Attached files:" block, live and in a transcript replay (which recovers the
paths from the block's trailing form). Only to an app whose `hello` declared
`messages.attachments.v1`: any other app, and any older gateway, has the block
inside `text` and no `attachments`.
v0.25: `no_time?: true` on a transcript replay's message no transcript entry
gave a time to (see `chat.history`); never on a live one. The app shows the
time beside Copy on hover, and none when `no_time` is set. An older app
ignores it.

### `text.delta` — `TextDelta`
`chat`, `seq`, `turn`, `text`. A fragment of the agent's reply, in order;
the app appends. v0.25: the app shows the `ts` of a reply's first fragment
as its time, and `no_time?: true` (as on `user.text`) means a transcript
replay had no time for it.

### `tool.started` — `ToolStarted`
`chat`, `seq`, `turn`, `tool_use_id`, `tool`, `summary`, `input: object`. *(Task 4)*
v0.10: `agent_id?` — set when a subagent made the call (the `id` of its
`agent.started`), so the row belongs in that agent's steps, not in the
conversation. Rows with `agent_id` go only to an app that declared
`agents.v1`; their `turn` is the agent's.

### `tool.finished` — `ToolFinished`
`chat`, `seq`, `turn`, `tool_use_id`, `ok: bool`, `summary`; `agent_id?` (v0.10, as on
`tool.started`);
`permission?` and `note?` (v0.3): what happened to this use's permission,
drawn on the tool row — `once` (allowed once), `session` (allowed for this
session, by this answer or an earlier one), `auto` (auto mode allowed it;
only for tools that would otherwise ask), `declined` (with the person's
`note`), `blocked` (auto mode's classifier refused it). Absent when
nothing was decided (a read in `default` mode).
`answers?` (v0.16): on an answered `AskUserQuestion` row, what the person
chose, `{<question text>: <label> | [labels]}` as in the question card's
`card.answer` (skipped questions left out). Absent on any other row and
on a declined question, whose row has `ok: false` and the decline's
message as its `summary`. The gateway records each question's outcome by
`tool_use_id` on the chat record (the transcript's tool input holds only
the questions), so a row replayed from the transcript after a restart
carries its `answers` too; a session from before v0.16 has none.

How the reference gateway decides, by the session's mode when the tool
started: `blocked` when the tool started in `auto` mode, no person's
answer or allow was recorded for it, and the tool result is an error
saying it was denied by the engine's auto mode classifier; else the
answer to this use's card (`once`, `session`, `declined` with the note; a
card cancelled by a stop or by nobody being there is `declined` with the
reason as the note); else `session` when an earlier allow for this
session covered it (no card); else `auto` when the session's mode was
`auto` when the tool started and the tool is not a read-only one (Read, Glob, Grep, LS,
TodoWrite, ToolSearch, Task and the like get nothing). Outcomes are kept
on the chat record by `tool_use_id`, so rows replayed from the transcript
after a gateway restart carry them too. An allow for this session is
kept on the chat record as well (it survives a gateway restart; a new
session starts with none); what it covers is in `card.answer` and the
card's `scope_note`.

### `turn.finished` — `TurnFinished`
`chat`, `seq`, `turn`, `outcome: done | stopped | error`. Exactly one per
turn: `done` when the engine finished, `stopped` after `turn.stop` or
`chat.stop`, `error` when the engine reported a failure or refused the
message. Always followed by `chat.state` (`idle`, or `stopped` after
`chat.stop`). v0.25: `reason?: string`, why the turn ended when the
gateway knows a reason the app words: `signin.expired` when an `error`
turn failed on an expired sign-in (see [Signing in again](#signing-in-again-v025)).
Left open for future reasons; an app shows a reason it doesn't know as the
plain outcome. Sent to every app, whether or not it declared `signin.v1`, so
an app without the card still says "Sign-in ran out" on the marker. Absent
otherwise, and from an older gateway.

### `card.ask` — `CardAsk`
`chat`, `seq`, `id`, `kind: permission | question | form`, `title`, and one of
`permission {tool, summary, input}`,
`questions: [{question, header, options: [{label, description, preview?}], multi_select, detail?}]`,
`form: [{key, label, kind: text | choice | toggle, options?}]`.
A `permission` card's `title` is a plain question about the step (v0.3:
`Save changes to Q3-synthesis.md?`, `Run git status?`, else `Use <tool>?`;
the app shows `permission.tool` beside it as a tag), its `tool_use_id`
(v0.3) names the tool row the card belongs to, `scope_note?` (v0.3) is
one line saying what "Allow for this session" would cover (the app shows
it under the buttons; without it, something general), `summary` is the one-line
summary also shown on the tool row (a path, the first line of a command),
and `input` is the tool's full input. A `question` card maps the engine's
question tool field for field (`multiSelect` → `multi_select`) and its
`title` is the first question's `header`; its `tool_use_id` (v0.16) names
the question tool's row. An option's `preview?` (v0.16) is the option's
preview string as the engine sent it, Markdown (the app renders it as
Markdown, never HTML); a non-string preview is dropped. The engine does
not offer previews to an SDK agent unless asked, so most cards have none.
A question's `detail?` *(v0.38)* is more about the question, to show
beneath it: only the card `board.answer` puts in a conversation for a
run's question has one, and it is sent only to an app whose `hello` lists
`board.v2` (another app gets the same card without it, live and in a
`chat.history`). `form` is defined for a
deployment's gateway; the reference gateway never sends one.

While a card is open the chat's state is `waiting on you` (sent right
after the `card.ask`); once it resolves with the turn still running the
state returns to `working`. Nothing is ever allowed by default: the only
way to an `allow` is a person's `card.answer`, or a chat-scoped allow a
person gave earlier in that chat.

Held while no app is attached: the card stays open and the hold clock
runs only while nobody is attached (`card_hold_seconds`, default 600; an
attached app may take as long as it likes). When the hold runs out the
gateway sends `card.cancel` with `reason: nobody was there to answer` and
the engine sees a deny with that message (a question is refused the same
way). An app that attaches while a card is open gets it again through
`chat.open`.

### `card.answered` — `CardAnswered`
`chat`, `seq`, `id`. The gateway accepted a `card.answer` for the card
`id`: the card is closed. Stamped and kept in the ring right after the
answer (before the `chat.state working` that follows), so a replay that
carries a `card.ask` also carries what became of it and the app does not
pin an answered card again after a relaunch. The app that answered has
already unpinned the card; for it this frame confirms. v0.3: a permission
card's closing carries `tool_use_id`, `outcome` (`once`, `session`,
`declined`) and the deny `note`, so the outcome is drawn on the tool row
at once and the card leaves no record of its own. The reference gateway
reports scope `always` as `session` (it covers this session at least).

### `card.cancel` — `CardCancel`
`chat`, `seq`, `id`, `reason?`. The card is closed and its answer is no
longer wanted; the engine's request resolved as a deny carrying the
reason. Sent on `turn.stop` (`turn stopped`), `chat.stop` (`chat
stopped`, before the `turn.finished`), `chat.remove` (`chat removed`), a
gateway stop (`gateway stopping`), and a timed-out hold (`nobody was there
to answer`). A `card.answer` that arrives afterwards is `card.stale`.

### `artifact.created` — `ArtifactCreated`
`chat`, `seq`, `artifact {id, kind: file | url, location, media, title, source, open, space?}`.
`media` is one of `markdown`, `image`, `html`, `pdf`, `text`, `url`, `other`
(by file extension: `.md .markdown`, `.png .jpg .jpeg .gif .webp .svg`,
`.html .htm`, `.pdf`; a URL is `url`; anything else `other`).
`text` is plain text and code: `.txt .log .csv .tsv`, `.json .jsonl .yaml
.yml .toml .ini .cfg .conf .xml .plist`, `.py .js .mjs .cjs .jsx .ts .tsx
.swift .rb .go .rs .java .kt .c .h .cpp .hpp .m .cs .php .pl .lua .r`,
`.sh .bash .zsh .fish .css .scss .sql .diff .patch` (since 0.5; before it,
only `.txt`, and the rest were `other`). The app draws `text` monospaced,
and a `.csv` or `.tsv` that parses as a table as a table. There is no
separate media word for code or tables, so an older app still decodes
every artifact. `text` never auto-opens.
`source` says where the gateway found it: `tool` (a file-writing tool —
`Write`, `Edit`, `MultiEdit`, `NotebookEdit` — named the path), `text`
(the agent's text printed a `http://localhost` / `http://127.0.0.1`
address, or named a viewable file that exists when the turn ends; since
0.35.1 not an address a sign-in comes back to, such as
`http://localhost:8000/oauth2callback`), or
`producer` (the HTTP endpoint). `title` is the file name or the URL
unless a producer gave one. A file is reported wherever it lives — a
scratch directory outside the chat's folder is listed like any other (and,
since 0.11, never opens; see below).

Every artifact goes in the history. `open` is true on the artifact the
app should show now: the turn's artifacts are sent together just before
`turn.finished` (including a `stopped` finish), one per location, and
only the newest *viewable* one — `markdown`, `image`, `html`, `pdf`,
`url` — carries `open: true`; `text` and `other` are listed and never
auto-open, so scaffolding a project does not flap the viewer. Since 0.31
(gateway behaviour): a turn in which the agent marked the page the viewer
shows (`viewer_mark`) gives no artifact `open`, so the person stays on
the marked page; the turn's documents are still listed. A producer
artifact is sent at once with `open: true`. Artifacts are kept with the
chat in the index, so a later launch still lists them.

Since 0.10 (gateway behaviour; no new frame or field): a file the turn's
text only names, unchanged since the turn began (an earlier file the reply
mentions), is listed with `open: false` and never takes `open` from what
the turn made. The agent can also show a file during the turn: its
`show_in_viewer` tool, or a plain `open <path>` in its shell that the
gateway catches, sends the file at once as `artifact.created` with
`source: tool` and `open: true` — only a viewable file inside the chat's
folder or a configured root (v0.17: or, through `show_in_viewer` only, an
`http://` or `https://` address, sent as `kind: url`; one with no host
name, such as `https://` alone, is refused "Not shown: '<address>' is not
a web address."; since 0.35.1 a web sign-in's address (one with `redirect_uri`
and `response_type`), or a local one it comes back to, is refused too, and the
agent is told to give the person the link; a caught `open` of an address still runs as before). Such a file is not reported again at the end
of the turn. A relative path given to `show_in_viewer` is the chat
folder's; a relative path in a caught `open` is the shell's working
directory's (the Bash tool's directory persists between calls, so after
`cd build`, `open report.html` is `build/report.html`); a gateway that
cannot learn that directory catches only absolute paths. A file a
background subagent writes while no turn is running is reported when the
write finishes, as a turn would report that one file (`open: true` when
it is viewable). The app shows the newest artifact that opens (or that the
person picks) over the one it remembered from the last quit.

Since 0.11 (gateway behaviour; no new frame or field): a file the turn
wrote or named takes `open: true` only when it is inside the chat's folder
or a configured root, the rule `show_in_viewer` keeps. A file outside them
is listed with `open: false`, and the newest viewable file inside them
opens instead. URLs and producer artifacts are unchanged.

Since 0.12: `artifact.space?` (a string) is the id of the space the file
is, when it is a file in the spaces folder (see The viewer and spaces);
the app switches to that space. Absent otherwise.

### `files.list` — `FilesList`
`root`, `path` (normalised relative path, `""` for the root itself),
`entries: [{name, dir, size?}]`, `id` and `chat` echoing the request.
Entries: directories first, then files, each group in case-insensitive
name order; names starting with `.` are skipped; `size` is bytes for a
file and absent for a directory. A direct reply, not a history event: no
`seq`.

### `files.roots` — `FilesRoots`
v0.19: `roots: [{name, path, extra, missing}]`, `id` echoing the request: the
deployment's `hello.roots` first, then the added folders in the order sent.
An added folder is `extra: true`; its name is the folder's last path
component, with " 2", " 3" and so on after a clash with any other root
(or `chat`). A path that is not a directory is still listed, `missing:
true`, and `files.list` on it is `error files.not_found`. A direct reply,
not a history event: no `seq`.

### `status.set` — `StatusSet`
`chat?`, `seq?`, `text`. One line for the status strip, shown verbatim.
Without `chat` and `seq` it is gateway-wide and not part of any history:
the output lines of the deployment's `before_first_chat` and `on_stop`
commands arrive this way, as does the gateway's own "stopping" line.

### `session.renewed` — `SessionRenewed`
`id` (the `session.renew`'s), `ended: ChatSummary`, `next: ChatSummary`.
Not stamped. Sent after `chat.state` for both sessions and before the
`chat.list` that includes the new one.

### `context.usage` — `ContextUsage`
`chat`, `percent?` (0–100), `compact_percent?` (v0.35), `model?`, `model_name?` (v0.3: the
deployment's display name for the model from
`ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL_NAME` when the env names one,
e.g. `Claude Opus 5.5 (work)`; the app shows it instead of the id). After a turn ends, how full the
session's context window is. Not stamped (a reading, not history); the
last values are the chat's `context_percent` and `context_compact_percent`
in `chat.list`. Absent when the engine cannot say.

**v0.35 changes what `percent` means.** It is the share of the model's
whole context window. Before, it was the share of the room the engine
leaves before it summarizes, so it neared 100 before every summary; with
summarizing set to 400,000 tokens on a one-million-token model, what read
about 90 now reads about 35. `compact_percent` is where summarizing happens
on the same scale, from the engine; absent when automatic summarizing is
off or the point is not known. The whole window comes from the engine's
turn results; when they do not name the session's model, the window the
engine reports for itself is used (v0.35.4), which is the summarizing
setting where there is one. With neither, `percent` is absent and the frame
carries only the model (and goes only to an app with `idle.v1`, as an older
one requires the number).

v0.35.4: also sent after the gateway starts, with no turn, for a session
that has a transcript and no reading.

### `spend.summary` — `SpendSummary` *(v0.30.1, `spend.v1`)*
`reported`, `month?`, `total`, `today`, `models: [{name, tokens,
dollars}]`, `thresholds: [number]`, `note?`, `as_of?`. The month's spend as
a deployment's own source last handed it to the gateway. Sent after
`hello`'s `chat.list` and after each accepted `POST /v1/spend`, only to an
app whose `hello` lists `spend.v1`. Not stamped (a reading, not history).

Portico meters nothing. A deployment runs its own source (for example a
receiver for Claude Code's telemetry, which counts terminal use as well as
the app's) that meters, stores and prices, and posts the result. The
gateway checks the body's shape, keeps the last accepted one in memory, and
passes it on unchanged; it does no arithmetic on the numbers and writes
nothing to disk. `reported` false: no source has posted since this gateway
started; the other fields are at their defaults (`month`, `note` and
`as_of` absent, the numbers 0, the lists empty) and the app shows a
placeholder, not a figure. `reported` true: every other field is the
accepted body's.

#### `POST /v1/spend` *(v0.30.1)*
`Authorization: Bearer <token>`, the producer's token; the host and port
are in `ledger.json` (see [Transport](#transport)). The body is a JSON
object:

| Field | | |
|---|---|---|
| `month` | required | The month the figures cover, `YYYY-MM` (`2026-11`). The source decides where a month and a day begin. |
| `total` | required | The month's dollars. |
| `today` | required | Today's dollars. |
| `models` | optional, up to 50 | Rows `{name, tokens, dollars}`, in the order to show them: `name` is the row's label (1 to 100 characters), `tokens` a whole number up to 2^53, `dollars` that model's share. |
| `thresholds` | optional | None, one or two monthly dollar amounts, the lower first. The app's figure takes a warning colour past the first and a stronger one past the second. |
| `note` | optional, up to 200 characters | A short line saying what the prices are (`List prices, less ten percent`). |
| `as_of` | required | The instant the source worked this out: ISO 8601 with its offset (`2026-11-30T12:00:00Z`). Kept and sent on as UTC to the second. |

Every number is a JSON number, finite and not negative. `total` is not
checked against `models`. Any other field is refused.

Answers `200` with `{"enabled": <bool>, "summary": {...}}`: the app's Spend
switch (below) and the body as accepted. Refusals, each as `{"error":
"..."}`: `401` without the token; `400` when the body is not JSON or does
not fit the table, naming each field at fault. A refused body changes
nothing: the last accepted one stands and the app hears nothing. The call
works while no app is attached; an app that connects later is sent the
last accepted body. The summary is not kept across a gateway restart, so a
source posts after each change and at least once a minute while a gateway
is up.

#### `GET /v1/spend` *(v0.30.1)*
The same token. Answers `200` with `{"enabled": <bool>, "summary": {...} |
null}`: `enabled` is what an app last said in `spend.settings` (false until
one has), and `summary` is the last accepted body, `null` with none.

#### `spend.settings` — `SpendSettings` *(app → gateway, v0.30.1)*
`enabled: bool`. Whether the person's Spend switch (Settings › General ›
Spend, off by default) is on. Sent after `hello` and whenever it changes,
by an app that lists `spend.v1`; not chat-scoped; answered by nothing. The
gateway only keeps it for `GET /v1/spend`: `spend.summary` is sent whether
the switch is on or off, and the app decides what to show.

### `idle.state` — `IdleState` *(v0.35, `idle.v1`)*
`enabled`, `problem?`, `id?`. Whether long conversations are summarized
while idle. Sent after `hello`'s `chat.list`, in answer to each
`idle.settings` (with its `id`), and within a minute of the setting
changing outside the app. Not chat-scoped, not stamped. `problem` is one
line for the person: the switch could not be saved, and `enabled` is how
it still stands.

Claude Code summarizes an idle conversation only in its own terminal
sessions, so the gateway does it here, on the same conditions: the
conversation holds at least 200,000 tokens (Claude Code's
`CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS` changes that), its last turn ended 54
to 60 minutes ago, it was written to the one-hour prompt cache, automatic
summarizing is on, and nothing is running in it. It happens once per idle
spell and is not a turn: no `turn.*`, `user.text` or `chat.state`, and it
moves neither `last_reply` nor `work_since`. A message sent meanwhile is
queued (`queue.v1`) and goes when it ends. Done, it leaves `chat.compacted`
with `trigger: "idle"`; one that fails leaves nothing.

#### `idle.settings` — `IdleSettings` *(app → gateway, v0.35)*
`enabled: bool`, `id?`. The person's switch. It is Claude Code's own
setting, `idleCompaction`, so a terminal follows it: the gateway writes
that one key into the file the config key `claude_settings` names, or, with
none, into the person's `settings.json` under `$CLAUDE_CONFIG_DIR` or
`~/.claude`. The rest of the file is kept; a file that is not a JSON object
is not touched. It is read back as Claude Code resolves it (that file, then
the folder's `.claude/settings.local.json` and `settings.json`, then the
person's), on when none has it.

### `chat.compacted` — `ChatCompacted`
`chat`, `trigger: "auto" | "manual" | "idle"` (v0.35: `idle`), `seq`. The
engine is summarizing earlier conversation to make room; with `idle`, it
has been summarized while nobody was there (`idle.state`). Stamped and replayed with the history;
counted in the chat's `compactions`.

### `chat.notice` — `ChatNotice` *(v0.3)*
`chat`, `seq`, `text`, v0.19 `kind?: string` (`attachment.not_image`; absent
for a plain line). A quiet line from the gateway in the conversation,
e.g. `No command /foo here` for a slash command that neither the
deployment nor the engine knows (the message is not sent to the agent).
v0.7: also the session commands' lines (`session.log`, `session.renew`).
No clock in the text. Stamped and replayed with the history. A chat
replayed from the engine's transcript (one restored after a gateway
restart) gets the notices of the current gateway run put back in, after
the turn each followed and without `seq`; only notices from before the
restart are lost.

v0.28: `kind: "peer.message"` is a message from another conversation, see
[Messages between Main and its threads](#messages-between-main-and-its-threads-v028).

v0.26: `kind: "signin.continued"` (text "Continued after sign-in") marks
where a turn carried on after a sign-in wait (`signin.wait` `current`). The
gateway emits it at the continue, so it is in the ring, and `chat.history`
from the engine's transcript has one where the continue message was (the
message itself is never drawn), between the two replies. The app draws it
as its "Continued after sign-in" line, at most one per turn (it may already
have drawn one on `current`). An older app shows it as a plain line.

v0.31: `files?: [{title, location}]`, the files the line names, in the
order `text` names them. With `kind` `files.created` it is the line for
the documents a turn made: sent after the turn's `artifact.created`
frames and before `turn.finished`, once per turn, only when there is one
to name. A document here is a viewable file (`markdown`, `image`, `html`,
`pdf`) the agent's `Write` tool named before the file existed. It is
named whether or not it carries `open`, and whether or not it was shown
during the turn. Not named: a file made any other way (a script, the
shell), an edit or a rewrite of a file that was there, code and data
files, a file outside the folders a file may be shown from (a scratch or
temporary file), one gone again by the end of the turn, and a space's
file. `text` is `Created a.md, b.html`, so an app that does not
read `files` still shows the line; one that does makes each name open
its file in the viewer.

### `config.stale` — `ConfigStale` *(v0.3)*
No fields. `config.toml` is newer than when the gateway started (or it
appeared; v0.25: or it changed in any way, or was deleted), or (v0.24) the
`config.local.toml` beside it was created, changed or deleted;
the app says "restart the gateway to apply". Sent once when the gateway
notices; `hello.config_stale` carries the same fact on connect.

### `update.checked` — `UpdateChecked` *(v0.35.2)*
`id` (the `update.check`'s), `version?`. The check the person asked for
finished: the newer version, or no `version` when there is none, and then
an `update.available` sent before no longer holds.

### `update.available` — `UpdateAvailable` *(v0.3)*
`version`. The deployment's update check (config `update.check`) found a
newer version. The app offers the update; `portico-gateway update` runs
it (config `update.run`).

### `session.logged` — `SessionLogged` *(v0.4)*
`id` (the `session.log`'s), `chat: ChatSummary` — the session as it is
after its log step (`logged_at`, `unlogged`; `ended` absent). Note that
`chat` here is the summary, not a number. Not stamped. Followed by
`chat.list`.

### `services.status` — `ServicesStatus` *(v0.4)*
`services: [Service]`, each `{id, name, state: "up" | "down" | "stuck" |
"checking", detail?, since?, can_restart}`: `detail` one line for the
menu, `since` when the current state began (UTC, ISO 8601),
`can_restart` whether the service has a `restart` command (default
`false`). Down services first, then stuck ones, then the rest in config order. Sent right
after `hello` and `chat.list` on every connection (an empty list when the
deployment lists no services: the app draws its own Gateway row either
way), and broadcast whenever any service's state or detail changes. Not
chat-scoped: no `seq`.

`checking` is a service's state from gateway start until its first check
answers, and while a `service.restart` runs. `up` carries the service's
`up_detail`, or no detail. `down` carries `not responding since H:MM`
(local time, 24-hour) plus ` · <the check's last non-empty output line>`
when it printed one (cut to 80 characters), or ` · check timed out after
N s` when it printed nothing and was killed. An outage's `since` and
`H:MM` are when the service was first seen down: a restart that does not
bring it back keeps them.

v0.17: `stuck` is a service that is running but not working. A check that
exits 75 (`EX_TEMPFAIL`) is `stuck`; its `detail` is the check's first non-empty output
line (cut to 240 characters), or none when it printed nothing. A stuck
service is not an outage: no `not responding since`, and it neither starts
nor ends one. `stuck` goes only to an app whose `hello` lists
`services.stuck.v1` in its `capabilities`; any other app is sent that
service as `down`, detail kept, because its decoder refuses a state it
does not know. The app offers Restart on a row only when it is `down` or
`stuck` and `can_restart`.

v0.8: with a deployment status (see Services) the rows are the status's,
in its order (down first): `up` with the row's `detail`, or `down` with
`not responding since H:MM` plus ` · <detail>`; v0.17: or `stuck`, with
the row's `detail` as given. A status that cannot be
read is one `down` row, id `status`, name `Services status`, detail
`status command failed · <reason>` (`status plug-in failed · ...` for a
plug-in's). Rows appear with the first reading; there are no `checking`
rows before it. `can_restart` is true for a row whose id matches a
`[[services]]` entry with a `restart`.

### `chat.commands` — `ChatCommands` *(v0.11)*
`chat?`, `folder`, `commands: [{name, description, source?}]`. The
agent's slash commands and skills in `folder`, for the composer's slash
list: `name` without the `/` (`standup`, `acme:review`), `description`
one line (default empty), `source` where the engine says the command
comes from (`user`, `project`, a plug-in's name), when it says.

Sent with `chat` after that chat's engine starts, when the engine can
list its commands; an engine that cannot sends nothing, and a failure to
read them is logged, never fatal. The gateway keeps the last list per
folder (`commands.json` in the state directory, the newest 20 folders),
and on every connection sends, after `services.status`, the kept list for
the default folder and for each live session's folder, without `chat`, so
the welcome has one before any engine of this launch has started. Not
stamped (a reading, not history). An older app ignores it.

Reference gateway: the list is the SDK's `get_server_info()["commands"]`
(`{name, description, argumentHint}`). The description's trailing source
in parentheses ("... (user)") becomes `source`; the rest keeps its first
line and first sentence, at most 160 characters (cut with `…`); the app
truncates further to fit a row. Repeated names keep the first.
`argumentHint` is not sent (argument completion is not in v0.11).

### `files.results` — `FilesResults`
`id`, `root`, `query`, `hits: [{path, snippet?}]` with `path` relative to
the root. A direct reply: no `seq`.

### `error` — `Error`
`chat?`, `id?` (the request it answers), `code`, `message`. Codes so far:
`protocol.invalid`, `protocol.unknown_type`, `protocol.hello_required`,
`protocol.version` (the app's `hello` names another protocol version;
the socket is closed),
`protocol.unsupported` (a known type this gateway has no handler for),
`session.replaced`, `chat.unknown` (no chat with that number),
`chat.folder_invalid` (`chat.new` on a path that is not an existing
directory), `chat.folder_missing` (v0.22.1: the chat's folder no longer
exists, so its engine is not started; the message is for the person as it
is, "This conversation's folder no longer exists: <path>. Start a new
conversation in another folder."; it ends a turn as `engine.start_failed`
does, and an app that does not know the code shows it like any other
error), `chat.busy`, `chat.not_queued` (v0.11: `chat.unqueue` for a
message that has gone to the agent, or was never queued), `attachment.missing`, `engine.start_failed`
(the engine could not start in the folder), `engine.send_failed` (the
engine refused the message; the turn is finished with `outcome: error`),
`card.stale`, `card.invalid_answer`, `files.unknown_root`, `files.outside_root`,
`files.not_found`, `files.invalid_root` (v0.19: `files.roots.set` with a path that is not absolute, or a `~user` that does not exist), `files.search_failed` (Spotlight failed or timed out),
`session.ended` (`session.renew`, `session.log` or `message.send` on a
session that has ended), `session.not_logged` (v0.36.2: `session.renew` whose log step did not finish cleanly; the session stays open), `session.cannot_log` (v0.4: `session.log` and the
deployment has no log step), `service.unknown` (v0.4: `service.restart`
names no configured service), `service.no_restart` (v0.4: the service has
no `restart` command), `services.no_restart_all`, `services.busy`,
`services.restart_failed` (v0.8: `services.restart_all`; see there;
`services.busy` also answers a `service.restart` sent while a restart of
all services runs),
`session.live` (`chat.new` in single presentation while a session
is live; renew it instead),
`lifecycle.before_first_chat_failed` (the deployment's preflight failed or timed out; the message
carries its last line and no chat was created),
`space.not_configured`, `space.not_found`, `space.invalid`,
`space.no_refresh`, `space.refresh_failed`, `space.rename_failed`,
`space.remove_failed` (v0.12: see The viewer and spaces), `space.no_act`,
`space.act_failed`, `space.fixed` (v0.22: see The viewer and spaces),
`threads.off`, `thread.proposal_unknown`, `thread.proposal_resolved`,
`thread.limit`, `thread.not_open`, `thread.renew` (v0.16: `session.renew`
on a thread: "a thread closes rather than renews; close it with
thread.close"; see Threads),
`update.check_failed`, `update.not_configured` (v0.35.2: see `update.check`),
`gateway.error` (a handler failed; the message says which).

An `error` that answers a request carries the request's `id` and `chat`
and is not stamped: refusals are replies, not history.

A bad frame after `hello` (unknown type, unknown field, not JSON) is
answered with an `error` and the connection stays open; only the first
frame is fatal.

## Messages while the agent works *(v0.11)*

A person can type while the agent works, as in a terminal. When the
gateway's `hello` and the app's both list `queue.v1`, a `message.send`
that arrives while a turn or a log step runs is held instead of refused:

- The gateway answers `chat.queued` (the request's `id`, which names the
  message from now on; the gateway makes one up when the request had
  none) and sends `chat.queue` with the chat's list. Attachments are
  checked at once (`attachment.missing`), as for any send.
- At the main agent's next tool result (`tool.finished` without
  `agent_id`: a subagent's step does not count) the gateway writes the
  held messages, oldest first, into the running turn. Each becomes a
  `user.text` in **that turn**, stamped, right after a `chat.queue`
  without it; the engine reads it at its next step and answers within the
  same turn. A message that starts with a slash command is never written
  mid-turn: it, and everything queued behind it, waits for the turn's end.
- One still held when the turn ends (`done` or `error`) is sent
  as the next turn — `turn.started`, `user.text`, … as for a
  `message.send` — one message at a time, in order; the rest wait for
  that turn's next step or its end. During a log step they wait for the
  step to finish; held through a renewal, they go in the session that
  follows.
- `chat.unqueue {chat, id}` takes one back; answered with `chat.queue`,
  or `error code=chat.not_queued` when it has gone already. An edit is an
  unqueue and a new send (which queues at the end).
- `turn.stop` hands back everything held, at once: one `chat.queue`
  with no `items` and the messages, oldest first, as `returned`. The app
  puts them back in the composer (text and attachments), to send again
  or delete, as a terminal agent does on interrupt. A message queued
  after the stop, while the stopped turn winds down, is never written
  into that turn; when it ends (`turn.finished outcome=stopped`) it comes
  back the same way. Nothing held goes on its own after a stop. With no
  app attached at that moment the frame, and the messages, are dropped.
- `chat.stop` and `chat.remove` drop the queue (`chat.queue` with no
  items after a stop). The queue lives in the gateway's memory: stopping
  the gateway drops it.
- `chat.open` sends `chat.queue` after `chat.live` (an empty list too), so
  a reconnecting app shows exactly what is still waiting.

Without `queue.v1` on both sides nothing changes: a send during a turn is
`chat.busy`, and the gateway sends neither frame below.

### `chat.unqueue` — `ChatUnqueue` *(app → gateway)*
`chat`, `id` (as `chat.queued` named it).

### `chat.queued` — `ChatQueued`
`chat`, `id`. The answer to a `message.send` that was queued. Not stamped.

### `chat.queue` — `ChatQueue`
`chat`, `items: [{id, text, attachments}]`, oldest first: what the chat
holds for the agent, after every change. Not stamped and not in the ring:
each one replaces the list the app had. `returned?: [{id, text,
attachments}]`, oldest first: messages a `turn.stop` took out of the
queue, for the composer (absent otherwise).

## Models *(v0.15)*

The model in the status strip is a menu that switches the model the way
`/model` does in a terminal. When the gateway's `hello` and the app's both
list `models.v1`:

- **The list is the engine's own.** When an engine starts, the Claude Code
  CLI behind the Agent SDK answers its initialize request with `models`:
  the same list `/model` shows (on a hosted provider, built from the deployment's
  own settings). The gateway passes each entry's `value`, `displayName`,
  `description` and `resolvedModel` on as `{value, display_name,
  description, resolved_model?}`; no Portico config chooses them. The last
  list is kept in the gateway's `index.json`, so an app hears it before any
  engine of this launch starts.
- **Read at gateway start** (amended 11-02). When the gateway starts
  serving it asks the CLI for the list once, in the background: it
  connects with the same options an engine uses (in the deployment's
  `default_folder`, else the home folder), reads the server info and
  disconnects, sending no message, with the deployment's hooks off
  (`disableAllHooks`, so no `SessionStart`/`SessionEnd` hook fires for a
  session nobody opened; engines keep their hooks). A new list is kept and each live
  session hears `models`. A failure, or no answer within 30 s, is logged
  and the kept list stands; `hello` never waits for it.
- **The choice persists.** `model.set` switches the running engine at once
  (the SDK's `set_model`) and is kept in the index: every later engine
  starts on it, whether the session's engine restarts, a new session
  begins, or the gateway restarts. `"default"` or `null` goes back to the
  deployment's default. A choice made before the engine has started is
  the engine's starting model. A `chat.notice` records each switch:
  "Model: Sonnet", the choice's `display_name` ("Model: Default
  (recommended)" for the default).
- **Not while a reply runs.** `model.set` during a turn or a log step is
  refused with `error code=chat.busy` and the message "Change the model
  after this reply": switching mid-turn would leave it unclear which model
  answered. An idle summary (v0.35) is not a reply and does not refuse it. A `value` not in the kept list is `error code=model.unknown`,
  "That model isn't offered here." (With no list kept yet any value is
  taken and the next start checks it.) An ended session is
  `session.ended`.
- **A model the deployment no longer offers** (a stored choice missing from
  a newly read list) is dropped when the engine starts: the engine goes
  to the default, the choice is cleared, and a notice says "Model: Default
  (Opus is no longer offered here)", naming the model as the earlier list
  did (its `value` when that never had it).

Without `models.v1` on both sides the gateway sends no `models` frame, and
the strip stays plain text (`context.usage`'s `model_name`).

### `model.set` — `ModelSet` *(app → gateway)*
`chat`, `value: string | null` (a `models` choice's `value`; `"default"`
or `null`: the deployment's default), `id`. Answered with `models`
carrying the `id` and the new `current`, or with `error` as above.

### `models` — `Models`
`chat`, `current?: string` (the model this session runs on (see below);
absent: the default), `choices: [{value, display_name, description,
resolved_model?}]`, in the engine's order. `resolved_model` (11-02,
additive: an older app ignores it) is the model id the entry runs, so the
app can name the model Default resolves to. Sent after `hello` for each live session (when a list is
kept), after the start-up read, after each engine start, after a renewal for the session that
follows, and after a switch. Not stamped and not in the ring: each one
replaces what the app had. The choice is the gateway's, but `current` is
the model that session runs on: its running engine's, else the stored
choice it will start on. A switch never changes another session's running
engine, so with several sessions open their `current` can differ until
that engine restarts.

## MCP servers *(v0.18)*

Settings' MCP servers tab lists every server the agent could have and lets
the person manage them, with the same reach as Claude Code. When `hello`
lists `mcp.v1` the app may send the `mcp.*` requests below (an older app
never sends them). Each is answered with `mcp.servers` carrying the
request's `id`, or with `error` carrying the `id`.

- **Settings' folder** is the deployment's `default_folder`, else the home
  folder. Settings lists, turns off and adds local servers for it.
- **Where rows come from.** Four sources, as Claude Code reads them:
  `group: "user"` (top-level `mcpServers` in `~/.claude.json`, or
  `$CLAUDE_CONFIG_DIR/.claude.json`), `"local"` (that file's
  `projects["<folder>"].mcpServers`), `"shipped"` (the folder's
  `.mcp.json`), and `"core"` (the gateway's own `portico` server, plus the
  `.mcp.json` servers `[mcp] core` names). A claude.ai connector a live
  engine reports (scope `claudeai` or config type `claudeai-proxy`) that no
  source has is `"account"`. v0.36.3: a server a plugin provides, which a
  live engine reports as `plugin:<plugin>:<server>`, is `"plugin"`: its
  `title` is the server's own, else "<server> (<plugin>)" (the name said
  once when they are the same); it can be signed in and out and
  reconnected, and its tools' policies set, but not turned off or removed
  here ("A plugin's server is turned off with its plugin, in Plugins"; "…is
  removed with its plugin, in Plugins"). Only a live engine knows these
  servers, so with none there are no such rows, and one the engine reports
  with any status but connected, needs-auth, failed or pending (never set
  up) is left out. These rows go only to an app that lists
  `mcp.plugins.v1`; any other app is sent the list without them, because
  its decoder refuses a group it does not know. Rows come in
  that group order: core, user, local, shipped, account, plugin. Group titles and
  brand words are the app's; rows carry data only.
- **Status** comes from the most recently started live engine on Settings'
  folder (`live: true`). With none, every row but `portico` reads "Starts
  with your next chat" and has no tools (`tool_count` absent).
- **A change applies to new chats.** Turning off and on, adding, removing,
  and signing in and out are written at once and take effect at the next
  engine start; the gateway never restarts an engine for them. Only
  `mcp.reconnect` (and a finished sign-in) reconnects the server in the live
  engines on Settings' folder.
- **Turning off** writes `projects["<folder>"].disabledMcpServers` in
  `~/.claude.json` (the key Claude Code's own toggle writes), keeping every
  other key, their order and the file's mode. A file that doesn't parse is
  never rewritten: the change is refused. Built-in servers can't be turned
  off.
- **Add, remove, sign in, sign out** run the bundled Claude Code CLI
  (`claude mcp add|remove|login|logout`) in Settings' folder, in the
  background: other requests are answered meanwhile, and the reply comes
  when the command ends. A failure is `error code=mcp.failed` whose message
  is the command's last stderr line. Web addresses in any message or
  status line reach the app without their query strings.
  Only user and local servers can be removed.
- **Tool policy.** Each tool's `policy` is the person's choice, else
  `allow` for a tool annotated `readOnly` and `ask` for the rest. Choices
  are kept in `<state>/mcp_tools.json`, keyed on the tool's full name as
  Claude Code names it (`{"mcp__<server>__<tool>": "allow" | "ask"}`, the
  server name with every character outside `[A-Za-z0-9_-]` turned into `_`,
  as the CLI does), only where they differ from the default. A tool set to
  `allow` runs without a permission card when the agent calls it by that
  exact name. Removing a server forgets its tools' choices. Built-in
  servers' tools can't be changed.
- `/mcp` and `/plugin` are the app's: it opens Settings. An older app that
  sends them as `message.send` gets an empty turn with the `chat.notice`
  "Open Settings to manage MCP servers and plugins."; nothing reaches the
  agent.

### `mcp.list` — `McpList` *(app → gateway)*
`id`. The servers as they stand.

### `mcp.toggle` — `McpToggle` *(app → gateway)*
`name`, `enabled: bool`, `id`. Refused for a built-in server: "Built-in
servers can't be turned off".

### `mcp.reconnect` — `McpReconnect` *(app → gateway)*
`name`, `id`. Reconnects the server in every live engine on Settings'
folder. Answered with `error` `mcp.failed` and the request's `id` when it
did not reconnect (PORT-108): "Nothing to reconnect yet: it starts with your
next chat" with no live engine there; "Couldn't reconnect: <reason>" when
the most recently started engine's reconnect failed (a fresh `mcp.servers`
with no `id` goes first) or did not answer in 30 seconds (no list is sent:
the engine that gave no answer is not asked for its status).

### `mcp.remove` — `McpRemove` *(app → gateway)*
`name`, `id`. `claude mcp remove <name> --scope user|local`. Refused for
shipped, built-in and account servers. The app asks first.

### `mcp.add` — `McpAdd` *(app → gateway)*
`name` (letters, numbers, `-` and `_`; otherwise "Use letters, numbers, -
and _ only"), `transport: "http" | "stdio"`, `url?` (http), `command?`
(stdio: the whole command line, split shell-style), `where: "user" |
"local"`, `id`. A name any group already has is refused with "There's
already a server called <name>". After an http add, when a live engine
on Settings' folder reports the server `needs-auth` once reconnected, the
gateway starts its sign-in (the browser opens) and the row reads
`signing_in`.

### `mcp.sign_in` — `McpSignIn` *(app → gateway)*
`name`, `id`. Answered at once, the row reading `signing_in` ("Signing in…
finish in your browser"); `claude mcp login` runs in the background (up to
300 s), in a terminal of its own, which it needs to open the browser and wait
for it (0.35.1). When it ends the gateway reconnects the server in the live engines
on Settings' folder (on success) and sends a fresh `mcp.servers` with no
`id`; a failure also sends `error code=mcp.failed` with no `id`.

### `mcp.sign_out` — `McpSignOut` *(app → gateway)*
`name`, `id`. `claude mcp logout <name>`.

### `mcp.tool_policy` — `McpToolPolicy` *(app → gateway)*
`server`, `tool`, `policy: "allow" | "ask" | null` (`null`: back to the
default), `id`.

### `mcp.servers` — `McpServers`
`servers: [McpServerRow]`, `live: bool`; `id` when it answers a request.
Not stamped and not in the ring. `McpServerRow` is `{name, title (the
server's own `serverInfo.title`, else `name`), group (`"plugin"` since v0.36.3), transport: "stdio" |
"http" | "sse" | "sdk" | "other", status: "connected" | "needs_auth" |
"failed" | "pending" | "off" | "signing_in" | "unknown", detail,
tool_count?, tools: [{name, description, read_only, policy}], account?,
can_toggle, can_remove, can_sign_out}`. `detail` is the status line:

| status | `detail` |
|---|---|
| `connected` | "Connected · N tools" (`portico`: "Connected · the viewer, files and screen · N tools") |
| `needs_auth` | "Needs you to sign in" |
| `failed` | "Couldn't start: <error, cut to 120>" or "Couldn't start: it stopped as soon as it opened" |
| `pending` | "Connecting…" |
| `off` | "Off"; a shipped server: "Off for you · it stays off through updates" |
| `signing_in` | "Signing in… finish in your browser" |
| `unknown` | "Starts with your next chat" |

`account` is set only when the status carries one; it is never invented.
`can_sign_out` is true when it is set, or for a connected http/sse server.

### The sign-in card *(v0.37, `mcp.signin.v1`)*

When a server that is turned on needs a sign-in, the gateway says so in
the conversation. It sends `mcp.signin` only to an app whose `hello`
listed `mcp.signin.v1`, and lists the capability itself when it takes the
two requests below.

The reference gateway asks a chat's engine for its servers' status when
the engine starts (waiting a few seconds while servers are still
connecting), after each turn, and when a tool of a server
(`mcp__<server>__<tool>`) fails. A server has one card per session, where
Main and its threads are one session. Several servers found at a
session's first look share one card. A server turned off never has one.

#### `mcp.signin` — `McpSignin`
A stamped event of `chat` (it has a `seq` and is in `chat.history`).
`card` (the card's id); `servers: [{name, title, state}]`, at most three,
`state` one of `needs_auth`, `signing_in`, `signed_in`, `failed`; `more`
(how many further servers need a sign-in, not listed); `after_tool?`
(the `tool_use_id` of the call that failed for want of the sign-in: the
card belongs directly under that call); `dismissed` (default `false`).

It is sent again, whole, with the same `card` whenever a row changes: the
app replaces the card it holds and does not add a second. With
`dismissed: true` the app removes the card. Once every row is
`signed_in` the card changes no more.

The buttons on the card are existing requests: Sign in and Try again
send `mcp.sign_in`.

#### `mcp.sign_in_cancel` — `McpSignInCancel` *(app → gateway)*
`name`, `id`. Stops a sign-in that is waiting on the browser; the card's
row returns to `needs_auth`. Answered with `mcp.servers`. With no sign-in
in flight it changes nothing.

#### `mcp.signin_dismiss` — `McpSigninDismiss` *(app → gateway)*
`card`, `id`. The person closed the card. Answered by `mcp.signin` for
that card with `dismissed: true`. The server gets no further card in the
session, except once, under a tool call that fails for want of its
sign-in. An unknown `card` is ignored.

## Plugins *(v0.18)*

Settings' Plugins tab lists the plugins installed for the agent and what
the marketplaces offer, and manages them with the same reach as Claude
Code. When `hello` lists `plugins.v1` the app may send the `plugins.*`
requests below (an older app never sends them). `plugin` is the plugin's
id as Claude Code prints it (`name@marketplace`); `id` stays the request's
id. The list and every change are answered with `plugins.state` carrying
the request's `id`; `plugins.details` and `plugins.options` have their own
replies; a refusal or failure is `error` carrying the `id`
(`plugins.invalid`, `plugins.unknown`, `plugins.refused`, `plugins.failed`).

- **Every request runs the bundled Claude Code CLI** (`claude plugin …`)
  in Settings' folder (as for [MCP servers](#mcp-servers-v018)), in the
  background: other requests are answered meanwhile. A failure's message
  is the command's last stderr line, cut to 240 characters, web addresses
  without their query strings.
- **Installed** is `claude plugin list --json`, one row per id. An entry
  scoped `local` or `project` to another folder is left out; of several
  entries for one id, the one that governs Settings' folder is shown
  (local, then project, then user, then any other).
- **What the marketplaces offer** is `claude plugin list --json
  --available`, read once and kept 5 minutes (adding or updating a
  marketplace drops it). An installed row's `description`, `marketplace`
  and `update_to` come from its entry there, joined by id.
- **Changes** (turn on and off, install, uninstall, update, add or update a
  marketplace, configure) take effect at the next engine start; the
  gateway never restarts an engine for them. They are serialised with
  every other change to Claude Code's settings (the MCP servers' too): one
  runs at a time, and a request waits for the one before it.
- **A plugin that installs by running a command** (its `--json` result
  carries `shownCommand`) is refused: "This plugin runs a command to
  install. Install it in Claude Code, where you can read the command
  first." The gateway never accepts such a command for the person.
- **A sensitive option's value never reaches the app.**

### `plugins.list` — `PluginsList` *(app → gateway)*
`available: bool` (default false), `id`. With `available: true` the reply
carries `available` (Browse); otherwise it is absent.

### `plugins.set_enabled` — `PluginsSetEnabled` *(app → gateway)*
`plugin`, `enabled: bool`, `id`. `claude plugin enable|disable <id> --scope
<the row's scope>`. Refused for a plugin whose scope is not user, project
or local (one from the person's Claude account).

### `plugins.install` — `PluginsInstall` *(app → gateway)*
`plugin`, `id`. `claude plugin install <id> --json`.

### `plugins.uninstall` — `PluginsUninstall` *(app → gateway)*
`plugin`, `id`. `claude plugin uninstall <id> --scope <the row's scope>`.
The app asks first.

### `plugins.update` — `PluginsUpdate` *(app → gateway)*
`plugin`, `id`. `claude plugin update <id> --scope <the row's scope>
--json` (refused like an install when it would run a command).

### `plugins.marketplace_add` — `PluginsMarketplaceAdd` *(app → gateway)*
`source` (a GitHub `owner/repo`, a git address or a folder), `id`.
`claude plugin marketplace add <source>`.

### `plugins.marketplace_update` — `PluginsMarketplaceUpdate` *(app → gateway)*
`name`, `id`. `claude plugin marketplace update <name>` (Check for updates).

### `plugins.details` — `PluginsDetailsRequest` *(app → gateway)*
`plugin`, `id`. Answered with `plugins.details`.

### `plugins.options` — `PluginsOptionsRequest` *(app → gateway)*
`plugin`, `id`. `claude plugin configure <id> --json`; answered with
`plugins.options` (empty `options`: nothing to configure, so the app
offers no Configure…).

### `plugins.configure` — `PluginsConfigure` *(app → gateway)*
`plugin`, `values: {key: string}` (only the changed ones, each on one
line), `id`. Piped as JSON to `claude plugin configure <id>
--values-stdin`; options left out keep their values. Answered with a fresh
`plugins.options`.

### `plugins.state` — `PluginsState`
`installed: [PluginRow]` (sorted by name), `available: [AvailablePlugin]`
(only for `plugins.list` with `available: true`), `marketplaces:
[PluginMarketplace]`; `id`. Not stamped and not in the ring.

- `PluginRow` is `{id, name, version, scope, enabled, description,
  marketplace, update_to?}`. `update_to` is the marketplace's version when
  it differs from the installed `version` (the app's **Update to <v>**).
- `AvailablePlugin` is `{id, name, description, marketplace, version?,
  installed}`.
- `PluginMarketplace` is `{name, source_label?, plugin_count, checked}`.
  `source_label` is `github.com/<repo>` for a GitHub marketplace, else its
  address or folder, and absent for the official `claude-plugins-official`.
  `plugin_count` counts its plugins in the available list. `checked` is
  "today", "yesterday" or a date like "Oct 24": the newest change in its
  checkout, in the gateway's local time ("" when unknown).

### `plugins.details` — `PluginsDetails`
`plugin`, `text` (`claude plugin details <id>`: its skills, commands,
servers and projected token cost), `id`.

### `plugins.options` — `PluginsOptions`
`plugin`, `options: [PluginOption]`, `id`. `PluginOption` is `{key, title
(the option's title, else its key), description, sensitive, set, value?}`.
A sensitive option's `value` is always absent; `set` says whether it has
one.

## MCP Apps *(v0.18)*

An MCP server's tool can name a page (`_meta.ui.resourceUri`, a `ui://`
address; the MCP Apps extension, stable spec 2026-01-26). When the agent
calls such a tool, an app that declared `apps.v1` shows the page in a card
in place of the tool row, gives it the call's input and then its result,
and relays what the page asks for. Every other app keeps the plain tool row.

- **Capabilities.** The gateway lists `apps.v1` in `hello` when `[apps]
  enabled` (the default); it then starts every engine with
  `CLAUDE_CODE_MCP_APPS_HOST=1`, so the CLI tells MCP servers it can show
  their pages. The app lists `apps.v1` too; only then is it sent `app.*`
  frames, live or in a `chat.history`.
- **When apps are on.** For an engine whose CLI reports
  `mcp_call_result_not_for_model_v1`. The first page read that fails on an
  engine (after up to 10 s of retries while the server is still connecting)
  turns apps off for that engine, logged once: "MCP Apps are off for chat
  N: <error>". Its app tools stay plain tool rows.
- **Which tools.** After each engine start and each Reconnect, the gateway
  reads the engine's MCP status: per tool, its `_meta.ui.resourceUri` (or
  the deprecated `_meta["ui/resourceUri"]`), `_meta.ui.visibility`
  (default `["model", "app"]`) and `annotations.readOnly`. Servers Portico
  runs itself never have apps.
- **Order on the wire.** `tool.started` → `app.open` (once the page is read)
  → `tool.finished` → `app.result`, or `app.cancelled` when the call ended
  with no result. While a page is read the chat's later events wait, in
  order, so `app.open` is never after its `tool.finished`. An `app.open`
  that fails sends nothing more. `app.*` frames carry no `seq` and are not
  kept in the ring.
- **Saved cards.** The gateway keeps each card's record (the server, tool,
  page address, input, result, `csp`, `permissions`, `prefers_border`,
  server title; never the HTML) under `<state>/apps/<session>/<tool_use_id>.json`,
  readable only by the person. A result over 4 MiB of JSON keeps `content`
  and drops `structured_content`. `chat.history`, from the ring or a
  transcript, brings each card back right after its `tool.finished` as
  `app.open` with no `html` (the card is frozen; **Reload** shows it
  again), then `app.result` (or `app.cancelled`).
- **The page's sandbox is the app's** (spec §2.3.5): one web view per card
  with a non-persistent data store and nothing shared with Portico's other
  web views; its own origin, `mcpapp-<server>://app/index.html`; the CSP
  from `csp` sent as a response header, else the strict default (no
  network: `default-src 'none'; script-src 'self' 'unsafe-inline';
  style-src 'self' 'unsafe-inline'; img-src 'self' data:; media-src 'self'
  data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri
  'self'`); no navigation of its own (links go through `ui/open-link` to the
  viewer); camera and microphone refused. The host side of the page's
  JSON-RPC is the app's own code. The page's HTML is third-party content:
  it is never rendered anywhere else.

### `app.open` — `AppOpen`
`chat`, `tool_use_id` (the agent's call), `server` (the configured name),
`server_title` (its `serverInfo.title`, else the name), `tool` (the bare
tool name), `resource_uri`, `html?` (absent in a replay), `csp?`,
`permissions?`, `prefers_border?` (the resource's `_meta.ui` members, as
the server gave them), `input` (the call's input). `id` when it answers
`app.reload`.

### `app.result` — `AppResult`
`chat`, `tool_use_id`, `content` (the result's content blocks),
`structured_content?` (absent when the server sent none or it was over the
cap), `is_error`. `id` when it answers `app.reload`.

### `app.cancelled` — `AppCancelled`
`chat`, `tool_use_id`. The call ended (stopped, or an error) with no result.

### `app.call_tool` — `AppCallTool` *(app → gateway)*
`chat`, `tool_use_id` (the card), `tool`, `arguments`, `id`. The page's
`tools/call`. A bare `tool` means the card's own server
(`mcp__<server>__<tool>`). The gateway checks, in this order, and never
takes the page's word for any of it (the CLI's call skips its own
permission checks):

1. the card exists — else "Unknown app";
2. the tool is on the card's server — else "That tool is on another server";
3. its visibility includes `"app"` — else "That tool isn't offered to apps";
4. consent. A tool marked read-only runs without asking unless the person
   set it to "Asks first" in Settings; any other asks with the agent's own
   permission card (`card.ask kind=permission`, `permission.tool` the full
   tool name, title and `permission.summary` "The <server_title> app wants
   to run <tool>", `scope_note` "<the tool's description> · from the card
   above"), unless the person set it to "Runs without asking" or allowed
   it for this session. Allow for this session is the same allow as the
   agent's own calls to that tool. Deny (or a card cancelled) is "Denied".

Then the tool runs with its result kept from the model. Every call from a
page is logged.

### `app.call_result` — `AppCallResult`
`tool_use_id`, `ok`, `content`, `structured_content?`, `is_error`, `error?`;
the request's `id`. `ok: false` carries `error` (one of the refusals above,
or why the call failed).

### `app.message` — `AppMessage` *(app → gateway)*
`chat`, `tool_use_id`, `text`, `id`. The page's `ui/message`: sent exactly
as a typed `message.send` (queued during a turn for an app with
`queue.v1`), its `user.text` carrying `via: "<server_title>"`. Text whose
first non-space character is `/` is refused with `error
code=app.refused` "Apps can't run commands" (the CLI would run it as a
command); an unknown card is `error code=app.unknown` "Unknown app".

### `app.context` — `AppContext` *(app → gateway)*
`chat`, `tool_use_id`, `text`. The page's `ui/update-model-context`. The
latest per card is kept (cut to 16 000 characters). Before the person's
next message (one that is not a slash command), each kept block goes first
in what the engine receives, as `<app-context
server="<server>">\n<text>\n</app-context>\n\n`, and is cleared; the
`user.text` shows only the message. The first update from each card
between two messages adds the `chat.notice` "<server_title> updated the
context". Not answered.

### `app.reload` — `AppReload` *(app → gateway)*
`chat`, `tool_use_id`, `id`. Reads the page again (starting the chat's
engine first when none is running, as a send would) and answers `app.open`
with the `html`, then `app.result` from the record, both with the `id`. A
failure is `error code=app.reload_failed` "Couldn't reload: <reason>" with
the `id`.

## Threads *(v0.16)*

A thread is another conversation with the same agent, in the same folder,
opened from Main and kept beside it. Main's agent proposes one; the person
starts it. Threads are for single presentation only.

**Main** is the newest chat that has not ended and has no `thread`.
Everywhere the gateway looks up the live session it means Main: the
`chat.new` refusal (`session.live` names Main), `/v1/status`'s `session`,
the welcome's number preview (asked when no Main is live, even with a
thread open) and following `default_folder` (Main moves; a thread is
never ended or followed as the live session). This holds whatever the
capability says: a gateway turned to `max = 0` never makes a thread the
live session. An app finds Main the same way.

When the gateway's `hello` and the app's both list `threads.v1`:

- **The capability.** The gateway lists `threads.v1` in single presentation
  when `[threads] max` is above 0 (0 to 3, default 2; v0.38.1: 3, from 2;
  anything else fails to load naming `threads.max` and the range). With `max = 0` there is no tool and no
  thread UI. `hello.threads_max` carries the limit, so the app's card
  asks to close a thread at the right count. The limit is on how many
  threads are open, not on their slots: lowering it closes none, and no
  thread opens until fewer are open than the limit (the app and the
  gateway both count the open threads). A `thread.start` with `close`
  that would still leave as many open as the limit is refused
  (`thread.limit`) and closes nothing.
- **A thread is a chat** with `ChatSummary.thread` set. It takes the next
  session number as every chat does, has its own transcript and log, and
  survives a gateway restart in `index.json`. A closed thread's slot is
  used again; its number is not. Its engine starts in Main's folder, with
  the deployment's system prompt and model, Main's permission mode at the
  time it starts, and the line "This is Thread N, opened from the person's
  main conversation for the brief below. Work on it here; the person
  answers here." after the deployment's prompt. A thread never renews
  (`session.renew` on it is `thread.renew`); it closes. Its "Allow for
  this session" covers that thread only, and with threads on the card's
  scope note says "For this conversation: …", ending "until you start a
  new session" in Main and "until you close this thread" in a thread.
- **Proposals are stored** in the gateway's index until started,
  dismissed, or Main's session ends (then `dismissed`), and survive a
  restart; the newest 100 are kept. Removing a chat drops its proposals.
- **Main's New leaves threads open.** They don't depend on Main's
  session. Main's pending proposals become `dismissed` when its session
  ends (New, or `default_folder` moving it), each sent as `thread.proposal`.
- **When Main moves** (`default_folder` changed at gateway start), its
  open threads are closed as `thread.close` closes them, log steps
  included. **With `max = 0`** open threads are closed the same way. Both
  run from a task once the gateway is listening, so start-up is not held;
  a thread whose close cannot start stays open.
- An older app ignores `thread` and sees threads as chats, and is never
  sent `thread.proposal`. An older gateway has no `threads.v1`, so the app
  shows no thread UI.

### Messages between Main and its threads (v0.28)
Main and its threads message each other through the engine's own peer
messaging (its `ListAgents` and `SendMessage` tools), not through the
gateway. Nothing is added to the protocol but one `chat.notice` kind.

- **Names.** With threads on, every engine starts with a peer name
  (`--name`): `<folder>-<token>-main` for Main, `<folder>-<token>-thread-<slot>`
  for a thread. `<folder>` is the chat folder's name in lowercase letters,
  digits and dashes (24 at most); `<token>` is four hex digits of the
  gateway's launch, so an engine left by an earlier launch never shares a
  name with a live one.
- **The prompt line.** After its own line, each engine's prompt says: "Your
  peer name is <name>. The person's other conversations in this app: <the
  others with their names>. A thread can be reached only while it is open.
  Message one with SendMessage only when your task overlaps its work, you
  changed a file it is using, you found a pitfall it will hit, or the person
  asked you to hand something over. Never send progress reports, and never
  pass a message for the person through another conversation: the person
  reads each one themselves. The person may be asked before a message is
  sent."
- **Sending asks first only where the deployment says so.** By default
  (v0.32: `[threads] messages = "allow"`) a `SendMessage` is sent without a
  card. Under `messages = "ask"` every `SendMessage` goes through
  `permission.request`, in every permission mode (a hook says `ask`; the
  engine would send without asking). The gateway does not try to tell whom
  a `to` names, so a message to one of the engine's own subagents is asked
  about too.
  The tool row's summary is `<peer name>: <the message's summary>`.
- **Sending shows a line too** (v0.28.2). Once a send has been answered as
  sent, the sending chat gets `chat.notice` with `kind: "peer.message"`
  and text `Message to Thread 2: <text>` (or `Main`, or the name the
  message was sent to), right after the send's `tool.finished`: the
  message's text on one line, 600 characters at most. A send the person
  refused, or one the engine could not deliver, has no line. It is
  stamped, and `chat.history` has one in the same place.
- **Receiving.** The message begins a turn nobody sent in the receiving
  chat (`turn.started`, no `user.text`), even when no turn has run there.
  Right after it comes `chat.notice` with `kind: "peer.message"` and text
  `Message from Main: <text>` (or `Thread 2`, or the peer name of any other
  session): the text on one line, 600 characters at most. It is stamped, so
  it is in the ring; `chat.history` from the engine's transcript has one
  where the message was, and never draws the message as the person's. An
  app that does not know the kind draws a plain notice line.
- **A peer that is gone.** A closed thread's engine has left the engine's
  registry; the send's `tool.finished` carries the engine's words ("No agent
  named '<name>' is reachable.") as its summary.

### The `open_thread` tool (what Main's agent sees)
With threads on, Main's engine (never a thread's) gets an in-process tool,
`mcp__portico__open_thread`, allowed outright (no card in any mode), and
this line after the deployment's prompt: "When the person wants work done
separately, alongside this conversation, call open_thread with a brief of
one or two sentences and any files it should start with. It proposes a
thread; the person decides whether to start it, and you won't see what it
does." Its description: "Propose a thread: another conversation with the
person, alongside this one, for work they want done separately. Give a
brief of one or two sentences and the files it should start with. Returns
at once; the person starts it or not."

Input `{brief: string, files?: [string]}`; a relative path is Main's
folder's. It stores the proposal (with the call's `tool_use_id`), sends
`thread.proposal` (`pending`), and returns at once: "Proposed as Thread 1;
it opens if the person starts it." (the slot it would take now), or, with
as many threads open as the limit, "Proposed; two threads are open, so the person picks one
to close before it starts." (the words say how many are open: "a thread is open", "three threads are open") Refusals (`is_error`, nothing stored): "Not
proposed: give a brief of one or two sentences." and "Not proposed: <path>
isn't a file." The agent never hears whether the person started it.

### Closing a thread
`thread.close`, and `thread.start` with `close`, run the same routine, as
New ends a session without opening one:

1. A running turn is stopped (as `turn.stop`) and its end waited for.
2. A `chat.notice` "Close — logging, then closing this thread" (or "Close —
   closing this thread" with no log step).
3. The deployment's log step (`log_prompt`, or the plug-in's `on_renew`
   with `ending` true) runs in the thread as an ordinary turn. A log step
   that **cannot start** (its turn's engine cannot start or refuses the
   message, through a plug-in too) leaves the thread open: "The log step
   didn't finish; the session isn't logged" in the thread and the error
   answers the request. One that runs but doesn't finish `done` still
   closes, `logged: false`.
4. The engine is closed; anything still queued goes back to the app
   (`chat.queue` with `returned`); the thread gets `ended`, `chat.state
   stopped` (with the request's `id`), "Thread closed" in its
   conversation, then `chat.list`. Its slot is free again.

`thread.close` with `log: false` skips step 3: the thread ends `logged:
false` (no log step configured: `logged` absent). It is the app's "Close
without logging", the way out when a close fails because its log step
cannot start. A close that fails leaves the thread open, and a message
queued meanwhile goes as its next turn. While a close runs, sends to the
thread are `chat.busy` (or queued), and a close is refused with
`chat.busy` while a `session.log` runs in the thread (`thread.close`, and
`thread.start`'s `close`).

The plug-in rule in step 3 is the close's own: for `session.renew` and
`session.log`, a plug-in whose `send` is refused still ends the step with
its own verdict. v0.36.2: for `session.renew` a verdict of not logged keeps
the session open (`session.not_logged`); it no longer renews unlogged.

### `ChatSummary.thread`
`{label, slot, parent, brief, files, opened_at}`: `label` "Thread 1" to
"Thread 3"; `slot` 1 to 3, the key that switches to it (⌃1 to ⌃3); `parent`
the Main session it was opened from; `brief` what it is for; `files` the
paths it started with; `opened_at` when it started (UTC, ISO 8601).
Absent on Main and every chat that is not a thread.

### `thread.proposal` — `ThreadProposal`
`chat` (Main's), `proposal` (the proposal's id), `tool_use_id?` (the
`open_thread` tool row the card is drawn in place of), `brief`, `files`,
`state: pending | started | dismissed`, `thread?` (the chat it started,
once `started`). A state frame like `chat.queue`: not stamped and not in
the ring, sent on every change and after `chat.live` on every `chat.open`.
Only to an app with `threads.v1`.

### `thread.start` — `ThreadStart` *(app → gateway)*
`chat` (Main's), `proposal`, `close?` (an open thread to close first, at
the limit), `id`. Starting a thread never changes which chat is Main, and
does not ask the app to switch to it. Answered with `chat.state idle` for
the new thread (with the `id`), `chat.list`, then `thread.proposal`
(`started`, `thread` set). The thread takes the lowest free slot and the
next session number; its first message is the brief with the files
attached (the `Attached files:` block), sent as a `message.send` would be.
The request is answered once: a brief that cannot go after that (a file
removed since the proposal) is a `chat.notice` in the thread, "The brief
wasn't sent: <why>", and the thread stays open, empty. At the limit with
`close`, that thread is closed first (see Closing a thread); if the close
fails nothing starts and the proposal stays `pending`. If Main's session
ended meanwhile (New during the close), nothing starts and the answer is
`thread.proposal_resolved`. Below the limit `close` is ignored. Errors: `threads.off`
(threads are off: multiple presentation or `max = 0`),
`thread.proposal_unknown` (no such proposal in that chat),
`thread.proposal_resolved` (already started or dismissed, or a start of it
is in flight: a second Start makes no second thread), `thread.limit` ("two
threads are open; close one to start another", or "three threads are open; …",
or "a thread is open; close it to start another", by how many are open:
at the limit with no `close`), `thread.not_open` (`close` names no open thread).

*v0.28 (`threads.new.v1`, listed wherever `threads.v1` is):* without a
`proposal` the person opens the thread themselves. `chat` is still Main's
(`thread.not_main` otherwise). The thread starts empty: its `thread.brief`
is `""`, nothing is sent to it, no engine starts until the person's first
message, and its agent's system prompt says it starts fresh with nothing
from the main conversation. Answered with `chat.state idle` (with the
`id`) and `chat.list`; no `thread.proposal`. The limit and `close` work as
above. A thread's first message sets its `title` (the first line, then the
generated one) and a `chat.list` follows at once, so the app can lead the
row with the name.

### `thread.discard` — `ThreadDiscard` *(app → gateway, v0.28, `threads.new.v1`)*
`chat` (the thread), `id`. Takes away an open thread nothing was sent to:
it leaves the list and its slot, no log step runs and nothing is written
to History. Answered with `chat.list`. Errors: `thread.not_open`,
`thread.used` (something was sent to it, a turn is running, or v0.38 a
run's question was answered in it: it closes with `thread.close`).

### `thread.dismiss` — `ThreadDismiss` *(app → gateway)*
`chat` (Main's), `proposal`, `id`. "Not now": the proposal becomes
`dismissed`, so its record reads "Not started" after a restart too.
Answered with `thread.proposal` (`dismissed`, with the `id`). Errors:
`thread.proposal_unknown`, `thread.proposal_resolved`.

### `thread.close` — `ThreadClose` *(app → gateway)*
`chat` (the thread), `log: bool` (default `true`), `id`. Runs the
thread's log step (unless `log` is false), then ends it into History (see
Closing a thread). Answered with `chat.state stopped` (with
the `id`), then `chat.list`. Errors: `thread.not_open` (not a thread, ended,
or already closing), `chat.busy` (a `session.log` is running in it), and
the log step's own when it cannot start (`engine.start_failed`,
`engine.send_failed`).

## Diagnostics *(v0.37, `diagnostics.v1`)*

Settings turns the diagnostics record on and off, deletes it, and takes a
capture of the app's state. When `hello` lists `diagnostics.v1` the app
may send the requests below. Each is answered with `diagnostics.state`
carrying the request's `id`, or with `error` carrying the `id`
(`diagnostics.failed` when the folder could not be changed). The gateway
sends `diagnostics.state` only to an app whose `hello` declared
`diagnostics.v1`.

The switch is the file `<home>/diagnostics/on`, the one the command line
writes (`portico-gateway diagnostics on | off | clear | status`), so the
two always agree; the app reads that file itself to start and stop
writing. The app writes the record (the trace, the recordings, the
captures) and keeps the folder under `limit_bytes`. The gateway writes
nothing there but the switch and a README.

### `diagnostics.get` — `DiagnosticsGet` *(app → gateway)*
`id`. Read the switch and the record as they are on disk now.

### `diagnostics.set` — `DiagnosticsSet` *(app → gateway)*
`on: bool`, `id`. Turning it off keeps what was recorded.

### `diagnostics.delete` — `DiagnosticsDelete` *(app → gateway)*
`id`. Delete everything recorded. If recording is on it stays on, on a
new record.

### `diagnostics.capture` — `DiagnosticsCapture` *(app → gateway)*
`capture` (the name of a folder the app has just written directly inside
`<home>/diagnostics/captures/`; letters, digits, `.`, `_` and `-`), `id`.
Answered at once. The reference gateway then runs the deployment's
`[diagnostics] capture_command`, if it names one, with
`PORTICO_CAPTURE_DIR` set to that folder and thirty seconds to finish,
and pushes `diagnostics.state` (no `id`) when it has. Error:
`diagnostics.no_capture` when there is no such folder (a link is not
followed).

### `diagnostics.state` — `DiagnosticsState`
`on: bool`; `since?` (when recording was turned on); `bytes` (what is
kept, not counting the switch and the README); `first?`, `last?` (when
the oldest kept file was made and the newest last written);
`limit_bytes?` (the size the record is kept under); `last_capture?`
(when the newest capture was taken). Times are UTC instants, absent when
there is nothing to date. Not chat-scoped: no `seq`, not replayed.

## The Board *(v0.36, `board.v1`)*

Every piece of work a conversation hands off, across Main and its threads, as
one list the gateway keeps. The frames below go only to an app whose `hello`
lists `board.v1`, and only when the gateway's `hello.capabilities` lists it
(the config key `board.enabled`, on unless a deployment turns it off). None
is stamped or kept in a conversation's history: the Board is a reading of now.

**A task** is one of: the subagents and background commands a conversation
starts in one turn (named by the first one's brief); a workflow, with its
agents (named by the workflow). What those start later stays with them: a
command a subagent started is on its subagent's task, and a subagent that is
resumed is on the task it began in. A conversation that only talks has no
task. A subagent has no task of its own.

**Every state is observed by the gateway.** It comes from the frames the
gateway already sends (`agent.*`, `workflow.*`, `tool.started`, `card.*`) and
from an engine going away; nothing an agent or a deployment says sets one.
Names and the line of what is happening are labels and are shown as given.

- A task is `needs_you` while any agent on it has a card open: the card whose
  `tool_use_id` is a tool call that agent made. The card is answered in the
  conversation (`BoardTaskRow.chat`, `asks`). The conversation's own cards
  are not the Board's.
- Else it is `working` while any agent on it, or its workflow, has not ended.
- Else it is `finished`, with `outcome`: `failed` if any agent failed, else
  `stopped` if the person stopped any, else `ended` if any ended without the
  person, else `done`.

`stopped` is only ever the person: a `board.stop` for that agent or the one
that started it, a `turn.stop` for the turn that started it, or closing its
thread. Every other end that is not `done` or `failed` is `ended`: the
conversation's engine closed or went away, the gateway restarted, or the
engine stopped the work by itself.

*(v0.37)* An `ended` task, and each `ended` agent on it, may say why in
`ended_why`, where the gateway saw the reason: `restart` (the gateway was
being stopped, or had restarted with the work still open) or `engine`
(the conversation's engine went away by itself). It is absent for every
other end, and for an `ended` one whose reason was not seen (the engine
stopped the work by itself; the gateway closed the engine for another
reason; a list kept by an earlier version). On a task with both, `restart`
is named. An app words it; an app that does not know the field shows the
end as before.

Finished tasks stay until the person begins a new Main session
(`session.renew` on Main): then every finished task leaves at once
(`board.cleared`), whoever owned it, and Main's own running work, which ends
with its engine, leaves with them. Work running in a thread stays. (In
`multiple` presentation, where there is no Main, a session's renewal clears
that session's finished tasks, and *(v0.38)* the finished runs.) The list is kept in the state directory
(`board.json`), so it outlives the gateway: after a restart whatever was open
is `ended`, because the engines that ran it are gone.

### `board.snapshot` — `BoardSnapshot` *(gateway → app)*
`tasks: [BoardTaskRow]`, `view: "tasks" | "agents"` (the config key
`board.view`: the view a deployment opens first). Sent after `hello`. It
replaces what the app holds.

### `board.task` — `BoardTaskChanged` *(gateway → app)*
`task: BoardTaskRow`: one task as it stands now, whole, with its agents. A
task the app has not seen is new. Changes are sent together a moment after
the first of them, so a burst of steps is one frame per task.

`BoardTaskRow`: `id`, `chat`, `name`, `state`, `started`, `thread?` (the
owning thread's number; absent for Main; kept after the thread closes),
`owner_closed?` (the owning conversation has ended; its number may be in
use again),
`outcome?`, `ended?`, `line?`, `asks: [card id]`, `counts: {state: n}`
(agents by state; states with none are left out), `models: [string]`,
`agents: [BoardAgentRow]`.

`BoardAgentRow`: `id`, `kind: "agent" | "shell" | "monitor" | "workflow"`,
`description`, `state: "needs_you" | "working" | "done" | "failed" |
"stopped" | "ended"`, `started`, `ended?`, `agent_type?` (the engine's name
for a subagent's type), `step?` (while open), `model?` (only when the
agent's own messages named it), `parent?` (the agent on this task that
started it), `reason?` (why it failed, in a few words), `can_stop`.

There is no queued state: the engine holds no queue. There is no cost: the
engine reports tokens for a subagent, not dollars.

### `board.cleared` — `BoardCleared` *(gateway → app)*
`tasks: [task id]`: these left the Board.

### `board.stop` — `BoardStop` *(app → gateway)*
`task`, `agent?`, `id`. With `agent`, stops that one agent and what it
started; without, every agent on the task that has not ended (a workflow is
stopped whole; its agents have `can_stop` false and stop with it). The
answer is the `board.task` frames that follow as the engine reports each
end. Errors: `board.unknown` (no such task, or no such agent on it; also
when the Board is off), `board.not_running` (nothing there is still
running, or its conversation's engine is gone), `board.stop_failed` (the
engine refused one or more; the message says how many of how many, and
why. The others were stopped).

## Work outside a conversation *(v0.38, `board.v2`)*

A deployment may have work no conversation starts: jobs on a schedule, and
each **run** of one. It tells the gateway about them over HTTP, and the
Board shows them: the schedule as a list of what is waiting, each run as a
task. Portico starts none of this work and needs none of it: with nothing
reported, the Board is as it was in v0.36.

`portico-gateway board` is these routes as a command, for a scheduler
written in shell (`CONFIGURATION.md`, "Work outside a conversation";
`examples/board-sample/`). It finds the gateway as any producer does:
`ledger.json` in the state directory for the host and port, `token` for the
bearer token.

A `board.v1` app is sent no task without a `chat` and none of the frames in
this section. They go only to an app whose `hello` lists `board.v2`, when
the gateway's `hello.capabilities` lists it too (it does whenever it lists
`board.v1`). An app that lists `board.v2` and meets a gateway that does not
is never sent a `board.schedule`, and shows no schedule.

An app that lists `board.v1` and not `board.v2` is sent exactly what v0.37
sent it: no run in a `board.snapshot` or as a `board.task`, no run's id in
a `board.cleared` (and no `board.cleared` that would hold only runs), no
`board.schedule`, no `board.history`, and each `BoardTaskRow` without the
keys this section adds (`owner`, `job`, `when`, `detail`, `can_answer`,
`asked_in`, `can_stop`), the false ones included.

**A run is a task with no `chat`**, with one agent of kind `run`, so every
rule of the Board holds for it unchanged. **Its states are observed too.**
When a run is first reported the gateway reads, itself, the time the
process with that id started, and from then on it looks at that process:

- the run is `working` while that process is alive, whatever the run has
  reported;
- it is `needs_you` while a question it asked is open;
- it is `finished` when the gateway finds the process gone, with `outcome`:
  `stopped` if the person pressed Stop, else what the run reported before
  it went (`done`, or `failed` with its few words), else `failed` with the
  line `ended without saying why`.

The gateway looks every two seconds. A process that has exited is gone,
whether or not the process that started it has collected it yet. A look
that failed (`ps` could not be run, or timed out) says nothing: the run
stays as it was and is looked at again two seconds later.

A process id is used again after its process ends. A later process with
the same id started at another time, so it is not the run: the run's card
finishes, and Stop never signals the newcomer. Nothing a deployment sends
moves a card. A name, an owner, a line, a schedule's words and a reported
outcome are labels, shown as given.

A run is not ended by a gateway restart: the gateway looks at its process
again when it starts, before any app is sent the Board, and the run is
still `working` (or `needs_you`) if that process is alive, and `failed` if
it went meanwhile. That the person pressed Stop, and when, is kept with
the run: a run stopped just before a restart still ends as `stopped`.
Finished runs leave with the rest of Finished when the person begins a new
Main session (`board.cleared`), and are kept, the newest 500, for
`board.earlier` (in the state directory, `board-earlier.json`).

### What a deployment sends *(HTTP)*

Each call carries `Authorization: Bearer <token>`, the producer's token; the
host and port are in `ledger.json` (see [Transport](#transport)). Refusals
are `{"error": "..."}`: `401` without the token; `404` when the Board is off
(`board.enabled = false`); `400` when the body is not JSON or does not fit,
naming each field at fault. A refused body changes nothing. The calls work
while no app is attached.

An **id** (of a job, a run or a question) is the deployment's own: 1 to 100
characters from `A-Z a-z 0-9 . _ -`, the first a letter or a digit. A
**name** is 1 to 120 characters. Any field not listed is refused.

```sh
port=$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' ~/.portico/ledger.json)
auth="Authorization: Bearer $(cat ~/.portico/token)"
```

#### `PUT /v1/board/schedule`
The body is `{"jobs": [...]}`: every scheduled job the deployment wants
shown, up to 200, each id once. It replaces the list the gateway holds,
which is kept in the state directory (`schedule.json`) and so outlives the
gateway. The first one, an empty list included, is what makes the gateway
send `board.schedule` at all. Answers `200` with `{"jobs": <how many>}`.

| Field | | |
|---|---|---|
| `id` | required | The job's id. A run names it in `job`. |
| `name` | required | What the card is called. |
| `owner` | required | The name of the agent that runs it, as the person knows it. |
| `next_run` | one of the two | When it next runs: ISO 8601 with its offset (`2026-12-24T07:00:00-08:00`). Kept and sent on as UTC to the second. |
| `when` | one of the two | The schedule in the deployment's own words (`Weekdays 7:00 AM`), up to 120 characters. Shown as given. |

```sh
curl -s -X PUT "http://127.0.0.1:$port/v1/board/schedule" -H "$auth" \
  -H "Content-Type: application/json" \
  -d '{"jobs": [{"id": "inbox", "name": "Inbox triage", "owner": "Main",
                 "next_run": "2026-12-24T15:00:00Z", "when": "Weekdays 7:00 AM"}]}'
```

#### `GET /v1/board/schedule`
Answers `200` with `{"jobs": [...]}`: the list as last accepted.

```sh
curl -s "http://127.0.0.1:$port/v1/board/schedule" -H "$auth"
```

#### `POST /v1/board/run`
One report about one run. Answers `200` with `{"run": <id>, "state":
"working" | "needs_you", "stop_requested": <bool>}`: `stop_requested` is
true once the person has pressed Stop, for a run that wants to end tidily
before the signal's ten seconds are up.

| Field | | |
|---|---|---|
| `run` | required | The run's id. Two reports with one id are about one run. |
| `pid` | first report | The id of the process that is the run. It must be alive now and for the whole run: when it is gone, the run has ended. It is the process Stop ends, so never a shell somebody types into: a terminal's own shell is refused (below). |
| `name` | first report | What the card is called. |
| `owner` | first report | The name of the agent it runs as. |
| `job` | optional, first report | The id of the scheduled job this is a run of. That job is left out of the schedule until the run has finished. |
| `line` | optional | What it is doing now. The Board shows its first line, up to 120 characters. |
| `outcome` | optional | `done` or `failed`: how the run is about to end, said before it exits. It finishes nothing: the card moves when the process is gone. |
| `reason` | optional | With `failed`, why, in a few words. |
| `ask` | optional | A question for the person: `{id, title, detail?, options?}`. `title` is up to 120 characters, `detail` up to 2,000, `options` up to four answers to offer (the person may always type another). One question is open per run: a second replaces the first. |

The first report of a run must carry `pid`, `name` and `owner` (`400`
when it carries some of them and not all); `409` with `no process with
that id` when there is none running, and `400` when the id is the
gateway's own or a terminal's own shell (a process with a controlling
terminal that leads the terminal's session or is a login shell, its name
beginning with `-`; a shell started by hand inside a terminal is not
recognised). A report with none of the three for a run the gateway has
never heard of is `404` with `"code": "board.unknown_run"` beside the
`error`: its first report was sent while no gateway ran. That is not a
refusal of the job's work, and `portico-gateway board` treats it as it
treats no gateway (`line` and `end` exit 0, `ask` exits 6). When the
gateway could not look at the process (`ps` could not be run, or timed
out), the first report is `503` and nothing is recorded: send it again. A second report with
the same `run` while it is open changes its labels only (`name`, `owner`,
`line`): its process and its job stand. A question asked again with the
`id` of the one still open changes nothing. A report for a run that has
ended is `409` with `that run has ended` and changes nothing, until that
run has left the Board; after that the id names a new run. At most 200
runs are open at once (`400` past that).

The first report is sent by the script that does the work, in a file of
its own. There `$$` is the script itself; typed at a prompt it would be the
terminal's shell, which the gateway refuses when it can recognise it.

```sh
#!/bin/sh
port=$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' ~/.portico/ledger.json)
auth="Authorization: Bearer $(cat ~/.portico/token)"
curl -s -X POST "http://127.0.0.1:$port/v1/board/run" -H "$auth" \
  -H "Content-Type: application/json" \
  -d "{\"run\": \"inbox-$(date +%Y%m%d-%H%M)\", \"pid\": $$, \"name\": \"Inbox triage\",
       \"owner\": \"Main\", \"job\": \"inbox\", \"line\": \"Reading 40 messages\"}"
# ... the work ...
```

**Stop.** `board.stop` for a run's task (with or without `agent`, its one
agent) sends `SIGTERM`, and `SIGKILL` ten seconds later if the process is
still there. The signal goes to the run's whole process group when the run
leads it (the group's id is the run's process id) and the group is not the
gateway's own; otherwise to the one process, since the rest of that group
is not the run. So a run should be one process that lives for the whole
run, leads its own process group, and ends what it started when it is told
to terminate. The ten seconds are counted from when the person pressed
Stop, across a gateway restart. `board.not_running` when the run has
finished; `board.stop_failed` when the gateway may not signal that process
(the run is then not marked as stopped), and also when it could not look
at the process: then no signal is sent, this press is not kept, and the
person presses Stop again. A run found already gone is finished at once.

#### `POST /v1/board/run/answer`
The body is `{"run": <id>, "ask": <the question's id>}`. A run that asked
calls this until it has its answer. Answers `200` with `{"state":
"waiting" | "answered" | "gone", "answer": <text or null>,
"stop_requested": <bool>}`: `waiting` until the person answers; `answered`
with what they said, handed out until the run's next report; `gone` when
the question was replaced, the run has ended, or the gateway knows no such
run. The answer is the option the person chose or the words they typed.
It is held in memory: an answer the run had not collected when the
gateway restarted reads `gone`.

### `board.task` for a run — `BoardTaskRow` *(gateway → app)*
The row of a run has no `chat`, no `thread`, and never `owner_closed`. It
adds: `owner?` (the agent it runs as), `job?` (the scheduled job's id),
`when?` (that job's schedule in the deployment's words, when the job gave
them), `detail?` (the open question's longer text; the question itself is
`line`), `can_answer` (a question is open and is in no conversation yet),
`asked_in?` (the conversation the question is in, once the person chose
one), `can_stop` (`board.stop` for this task would be accepted). Its one
agent has `kind: "run"`. A run's question is never among `asks`: it is no
conversation's card until `board.answer` puts it in one. On a conversation's
task these fields are absent, and `can_answer` and `can_stop` are false.

### `board.schedule` — `BoardSchedule` *(gateway → app)*
`jobs: [BoardJobRow]`: the scheduled work waiting to run, whole. Sent only
once a deployment has reported a schedule to the gateway: a `PUT
/v1/board/schedule` in this launch, or a `schedule.json` kept from an
earlier one. From then on it is sent after `board.snapshot` and whenever
the list changes, and a reported schedule with nothing in it is sent as an
empty list. A gateway no deployment has reported a schedule to sends none,
and the app, which shows Scheduled only once a `board.schedule` has
arrived, shows the Board without it. It replaces what the app holds. A job
with a run that has not finished is left out until that run finishes.
Soonest first, then the jobs with no `next_run`, by name. A job whose
`next_run` has passed is still listed; the app says so.

`BoardJobRow`: `id`, `name`, `owner`, `next_run?` (a UTC instant), `when?`
(the deployment's words). At least one of the last two.

### `board.answer` — `BoardAnswer` *(app → gateway)*
`task`, `where: "thread" | "main"`, `id`. The person will answer a run's
question (a row with `can_answer`) in a new thread or in Main (in
`multiple` presentation, where there is no Main, the newest live
conversation). The gateway puts the question in that conversation as a
question card (`card.ask`, with no `tool_use_id`): one question, its
`header` and the card's `title` the run's name, its `question` the run's
`title`, its `detail?` the run's `detail`, its `options` the answers the
run offered (the person may always type another). The row then says
`asked_in`. For `thread`, the new thread's `chat.state idle` carries this
`id`, then `chat.list`, as for a thread the person opened; the thread is
empty but for the card, and stays open after it is answered. The person's
answer on the card goes back to the run and the row returns to `working`;
no model turn is spent and the conversation's agent is not involved. The
conversation keeps a record: a `chat.notice` whose text is the run's name,
` asked: `, the question, a line break, `You answered: ` and the answer as
it is handed to the run. From that answer on the thread is one something
was sent to: `thread.discard` is refused with `thread.used`, and it closes
with `thread.close`. The notice is of this gateway launch, as any notice
is. If
the card closes any other way before it is answered (the person dismissed
or skipped it, its thread closed, Main was renewed, nobody was attached
for the card's hold), the row says `can_answer` again and the run keeps
waiting. When the run ends or asks something else, the card is cancelled
(`card.cancel`). Errors:
`board.unknown` (no such task; also when the Board is off),
`board.no_question` (it has no question open, the question is already in a
conversation or on its way into one, or the task is a conversation's),
`thread.limit` (`thread` with no thread free; nothing is opened),
`threads.off` (`thread` where the deployment has no threads),
`board.no_conversation` (no conversation is live to answer in).

### `board.earlier` — `BoardEarlier` *(app → gateway)*
`cursor?`, `id`. Asks for one page (20) of the runs that have left the
Board, newest first: the newest with no `cursor`, or the page after the
`board.history` that gave this `cursor`. Answered by `board.history`.
Error: `board.unknown` when the Board is off.

### `board.history` — `BoardHistory` *(gateway → app)*
`runs: [BoardEarlierRow]`, `more: bool`, `cursor?`, `id`. One page, in
answer to `board.earlier`. `more`: there are older ones, and `cursor` is
then present: the app sends it back, as it came, in the next
`board.earlier`. The cursor is the gateway's own and an app reads nothing
from it; a time would not do, since runs that ended in the same second
would be skipped or sent twice at a page's edge.

`BoardEarlierRow`: `id`, `name`, `owner`, `outcome`, `reason?` (why it
failed, in a few words), `started`, `ended`. Only runs are kept here: a
conversation's finished work is in that conversation's history.

## Subagents and workflows *(v0.10)*

When the agent hands work to subagents, or runs a workflow, the gateway
reports them with the frames below. They go only to an app whose `hello`
declared `agents.v1` (an older app's decoder skips an unknown frame but
refuses a whole `chat.history` that holds one, so nothing is sent that it
did not ask for). Each is chat-scoped, stamped with `seq`, kept in the
ring and replayed by `chat.history` like every other turn event.

### `agent.started` — `AgentStarted`
`chat`, `seq`, `turn`, `id` (names the agent in the frames that follow),
`tool_use_id` (the call that started it: the main conversation's `Agent`
row; a workflow's agents share the workflow's call), `description` (the
agent's task in a few words), `kind` (the agent type the engine names,
e.g. `general-purpose`, `Explore`; `agent` when it names none;
`workflow` for one of a workflow's agents), `workflow_id?` and `phase?`
(a workflow's agent: the workflow's `id`, and an index from 0 into its
`phases`, absent when the workflow reports no phases), `background?`
(`true` when the agent runs on after its turn finishes: background
subagents and every workflow agent).

*v0.21.* `task?: shell | monitor` marks background work that is not an
agent: a command run in the background (Bash `run_in_background`, or one
moved there while it ran) or a Monitor. `kind` repeats it, `background`
is `true`, `description` is the engine's, and `tool_use_id` is the Bash
or Monitor call, whose row stays the conversation's own. It ends like a
background agent, with `agent.finished` (the summary is the engine's
notification, e.g. the exit code); it has no steps. Sent only to an app
whose `hello` names `tasks.v1`; the engine's housekeeping tasks
(`ambient`, `skip_transcript`) are never sent. `run?` (2, 3, …) is a
resumed agent's new run (SendMessage to one that had finished): the same
`id`, working again in `turn`, with its earlier steps kept. A frame the
engine sends for an earlier run is dropped.

### `agent.progress` — `AgentProgress`
`chat`, `seq`, `id`, `step?` (what it is doing now, one short line: the
tool and its target from the agent's latest call, e.g. `Read
transcripts/p11.md`, `Bash grep -rn quote`, `Glob **/*.py`; before its
first call the engine's own words, e.g. `Reading alpha.md`), `steps`
(its tool calls so far), `elapsed` (seconds since it started, one
decimal). Sent on each of its calls and on each of the engine's progress
reports. Each one says all the one before it did, so the ring keeps only
an agent's latest `agent.progress`: a replay from the ring (from the
beginning or `since` a `seq`) carries the latest progress of each agent
and none of the earlier ones, whose `seq` numbers are skipped. A replaced
progress is not a loss and never makes a replay `truncated`.

### `agent.finished` — `AgentFinished`
`chat`, `seq`, `id`, `outcome: done | failed | stopped`, `summary?` (the
first line of what it reported, at most 120 characters). Exactly one per
agent, or per run of a resumed one (v0.21). A foreground agent still open when its own turn's engine result
arrives is ended then (`stopped`, or what the engine last said); another
turn's result ends none of it. A background agent can finish during a
later turn, or between turns.

*When the engine goes away (v0.10).* Closing a chat's engine —
`chat.stop`, a stop whose grace ran out, `session.renew`, `chat.remove`,
`gateway.stop` — or the engine's process dying ends its background work
with it: the gateway sends `agent.finished outcome=stopped` for every
agent still open and `workflow.finished outcome=stopped` for every
workflow (one already known to have ended keeps its outcome), before the
turn's `turn.finished` when a turn was running. An app still treats a
foreground agent open at its turn's `turn.finished` as stopped, and, as
a backstop for a gateway that sent no such finish, treats every agent
and workflow still open in a chat as stopped once that chat's
`chat.state` is `stopped` or its session ended (`session.renewed`).

### `workflow.started` — `WorkflowStarted`
`chat`, `seq`, `turn`, `id`, `name` (the workflow's own name, else its
description), `phases: [string]` (the phase titles in order). Sent when
the workflow starts — usually with `phases: []`, because the engine
reports them with its first progress — and sent again with the same `id`
whenever the phase list becomes known or changes: the app replaces what
it had.

### `workflow.phase` — `WorkflowPhase`
`chat`, `seq`, `id` (the workflow's), `index` (into `phases`), `state:
pending | running | done | failed`. Sent when a phase's state changes: it
is `running` while any of its agents runs, then `done`, or `failed`
when one of its agents failed; `pending` until its first agent starts.

### `workflow.finished` — `WorkflowFinished`
`chat`, `seq`, `id`, `outcome: done | failed | stopped`, `summary?` (the
first line of the engine's report on it, at most 120 characters).
Any of its agents still open are ended first (`done` when the workflow
completed, else `stopped`), then their phases' `workflow.phase`. A
workflow runs in the background: its turn usually finishes first, and
these frames follow during later turns or between them.

### Where it comes from (reference gateway)

From the Agent SDK's task messages. A task whose type is a subagent
(`local_agent`; `subagent` and `remote_agent` are taken the same way) is
an agent; its own tool calls are the messages whose `parent_tool_use_id`
is its call. A task whose type is a workflow (`local_workflow`,
`workflow`) is a workflow: `workflow_name` names it, and its progress
reports' `workflow_progress` lists the phases (`workflow_phase {index,
title}`) and the agents (`workflow_agent {index, label, phaseIndex,
state, lastToolName, lastToolSummary, toolCalls, durationMs,
resultPreview}`); a workflow agent's `id` is `<workflow id>.<index>`, and
its steps are only what those reports say (it sends no tool rows). A
task ends with `task_notification`, or for background work possibly only
with a `task_updated` whose status is terminal (`completed`, `failed`,
`stopped`, `killed`); either ends it once. A background subagent ends on
whichever comes first; a foreground subagent's and a workflow's terminal
`task_updated` waits for the notification, which carries the summary (a
workflow waits at most 5 seconds, and no longer than the next message
that is not a task's). A subagent's own subagent (`spawn_depth` above 1)
is not reported as an agent: its start is the parent's `Agent` step, and
its own calls are left out. Shell and monitor tasks are not shown.

## The viewer and spaces *(v0.12)*

Both halves are additive. An older app is sent none of it; an older
gateway never sends it.

### The agent's view of the viewer

The reference gateway gives the agent seven tools beside `show_in_viewer`
(in-process, allowed outright, no permission card in any mode):
`viewer_look` (a PNG of the viewer as shown, what is open, an outline of
the page with a ref such as `e12` on each line, and the page errors since
the last look), `viewer_click(target)`, `viewer_type(target, text,
submit?)`, `viewer_scroll(direction | target)`, `viewer_back()`, and (v0.14)
`viewer_mark(marks, replace?)` and `viewer_clear_marks()`. A
`target` is a ref from the last look, or the visible text of a button or
link (v0.17: for `viewer_mark`, any text the person can see on the
page). Each carries out its action in the app over the connection and
returns what happened. The tool texts are the reference gateway's and the
app's; the protocol carries only the frames below.

The engine names them `mcp__portico__viewer_look` and so on (the reference
gateway's server is `portico`). Since v0.13 the app folds two or more of
these steps in a row into one conversation row ("Used the viewer · N
steps"). It is the one place the app reads a tool's name, and only
Portico's own: a gateway that names the server differently gets plain rows.

#### `viewer.settings` — `ViewerSettings` *(app → gateway)*
`can_see: bool`, `check_html: bool`. The person's two switches (Agent can
see the viewer; Agent checks HTML it creates). Sent after `hello` and
whenever either changes; not chat-scoped. The app that most recently sent
it is the one `viewer.act` goes to. Until one does, the gateway uses
`hello.viewer_defaults`.

#### `viewer.act` — `ViewerAct` *(gateway → app)*
`id`, `chat`, `action: look | click | type | scroll | back | mark |
clear_marks | show` (`show` v0.17), `args` (`{}` for `look`, `back` and `clear_marks`;
`{target}` for `click`; `{target, text, submit}` for `type`;
`{direction}` or `{target}` for `scroll`; v0.14: `{marks: [{target,
note?}], replace: bool, tool_use_id?}` for `mark`, 1 to 9 marks, `note`
at most 60 characters, `tool_use_id` the agent's tool call that made
them). `mark` and `clear_marks` go only to an app that declared
`viewer.marks.v1`; the app answers both with the ordinary
`viewer.result`. Sent
only to an app that declared `viewer.v1`, and only when the person has not
turned the agent's view off. The app shows the viewer for `chat` if it is
not open. In multiple presentation an act for a chat that is not on
screen is answered "The person is looking at another chat." (by the
app, in its `viewer.result`).

v0.17: `show`, `{artifact, location}` — the id and location of the
artifact the gateway has just sent as `artifact.created` with `open:
true` (for a show of several files, the last one, the one in front). Sent
only to an app that declared `viewer.show.v1`, whatever the person's
"agent can see" switch (it reports only that a page loaded, never what is
on it), and it draws no acting glow. The app answers `viewer.result`
`ok: true` once that page has loaded; at once when it will not put the
artifact in front (auto-open off for that kind, the gateway did not mark
it to open, or another chat is on screen); and, for a pane that is not a
web page, once it is in front. A page that failed to load answers `ok:
false` with "Not loaded: <why>", which the agent reads as it is. A show of
the file already in front loads it again when the pane is on a failure
page or on a site a link went to. The gateway waits 10 s: no answer, the
app's own timeout answer (or `ok: false` with no text), or the app
leaving (or the send failing) mid-show, and the agent reads "Shown; still
loading."; loaded, "Shown in the viewer.".
An app without `viewer.show.v1` (or no app) is sent nothing and the agent
reads "Shown in the viewer." at once, as before v0.17.

v0.17 (gateway behaviour): a conversation's viewer calls run one at a
time, in the order the gateway receives them — the seven tools,
`show_in_viewer` and a caught `open`. Each starts only when the one before
has finished (answered, timed out, or refused), so a show followed by two
clicks and a look acts on the page the show loaded. A caught `open` waits
in the same queue as the viewer tools and `show_in_viewer`. When the turn
a call was made in is stopped while the call waits, it does not act and
answers "Stopped." (a call already sent finishes as before). Calls in
different conversations do not wait for each other.

#### `viewer.result` — `ViewerResult` *(app → gateway)*
`id` (the act's), `ok: bool`, `text`, `image?: {data, media_type}`
(`data` is base64, `media_type` is `image/png`, or `image/jpeg` when the
PNG would pass 3.5 MB; the longer side at most 1,600 px), `error?`. A result for an unknown id, or from an app other
than the one asked, is ignored.

The gateway waits 10 s for the result. It answers the agent in a plain
sentence, never a hang, when:

- no app is connected, or the app lacks `viewer.v1`: "The viewer isn't
  available right now (Portico isn't open).";
- the person turned the view off: "The person has turned off the agent's
  view of the viewer in Settings.";
- the app lacks `viewer.marks.v1` and the act is `mark` or
  `clear_marks`: "This Portico can't show marks yet; it needs updating.";
- `viewer_mark` is given no marks or more than nine: "Mark 1 to 9 things
  at a time." (the gateway answers; nothing is sent);
- the app does not answer in time: "The viewer didn't answer in 10 s.";
- the app disconnects while an act is pending: the same sentence as no app.

What the app puts in `text` and `ok: false` for a page it cannot act on
(nothing open, a stale ref "Not found — look again" — or, when the
person clicked, pressed a key or scrolled on the page since the agent's
last look, "The person used the page since your last look; look again.",
or, for a ref from a page that has reloaded or been replaced since that
look, "The page reloaded since your last look; look again." — an image or PDF
pane "can be looked at, not used", a page whose host is not allowed) is
the app's. v0.17, for `mark` (a mark target is a ref, a listed name or any
visible text on the page, the innermost element that holds it): a target
that is none of these is refused one sentence per target, a repeated
sentence said once. A ref gets "The page reloaded since your last look;
look again." when the page has reloaded or been replaced, else "The person
used the page since your last look; look again.", else "No element e12 on
this page; look again."; text gets "No visible text matches '<text>'"
(no period when it is the whole answer). When every target is refused the
answer is `ok: false`; when some are marked it is `ok: true`, "Marked 1 ·
Save, 2 · Cancel." followed by the refusal sentences. The show answers
the agent reads, `viewer.show.v1`: "Shown in the viewer." (loaded, or the
app will not put the file in front), "Not loaded: <why>" (the page failed),
"Shown; still loading." (10 s without a loaded answer) and "Stopped."
(the person pressed Stop while the call waited). For outside sites the app checks the page's *current* host at
every click and type against `viewer_defaults.act_hosts` (a redirect or a
link to another site is checked again), and always allows `file://`,
`localhost`, `127.0.0.1` and `::1`. Look and scroll work on any page.

When Agent checks HTML it creates is on (and the view is not off), a
`PostToolUse` hook on `Write`, `Edit` and `MultiEdit` tells the agent,
after it writes an `.html` or `.htm` file inside the chat's folder or a
root, to show the file in the viewer and look at it before replying. The
hook reads the setting each time. This is gateway behaviour; no frame.

### Spaces

A space is one Markdown or HTML file the agent keeps current, in the
folder configured as `[spaces] folder`, or, when that is not set (v0.14),
`spaces` in the state directory (created at start if missing). Its id is the file name without
the extension. Its title, icon and order come from front matter (`---`
lines at the top) or, for any file, a leading `<!-- key: value -->`
block: `title`, `icon` (an SF Symbol name; default `doc.text`), `order`
(an integer, optional); v0.22: `notice`, `notice_target` and `removable`
(see below). A file with broken or missing front matter, or
that is not UTF-8, is listed by its file name with the defaults. Files
whose names start with `.` or `_` are not spaces. Subfolders of the
spaces folder are ignored: nothing inside them is listed or watched.
(v0.14: a deployment can keep a space's scripts in a same-named
subfolder.) Portico schedules nothing: the deployment (or the agent)
rewrites the files.

The gateway looks at the folder every 5 s (modification times) and also
after any of the actions below. It sends `spaces.list` only to an app that
declared `spaces.v1`. The agent is told in its system prompt where the
folder is and passed it as an extra directory, so it can write there.

#### `spaces.list` — `SpacesList` *(gateway → app)*
`spaces: [{id, title, icon, order?, location, media, updated, notice?,
notice_target?, removable?}]`.
`location` is the absolute path, `media` as for `artifact.created`
(`markdown` or `html`), `updated` the file's modification time (UTC, ISO
8601). The whole list every time. Sent after `services.status` on `hello`
and whenever a file is added, changed or removed.

v0.22 fields, all left out when the page does not set them (an older app
ignores them):
- `notice?: string`: from the page's `notice` key, the wording of the
  notification a change to the space raises. `notice: ""` is sent as `""`
  and means no notification for that update. Without the key the app
  words the notification itself.
- `notice_target?: string`: from `notice_target`, a fragment in the page
  (`meeting-1000`) a click on the notification scrolls to. A leading `#`
  is dropped; an empty value is left out.
- `removable?: false`: from `removable: false` (also `no`, any case) in the
  front matter or comment block. Sent only when `false`; absent means
  `true`. The gateway refuses `space.rename` and `space.remove` for such a
  space with `space.fixed`, before anything is touched (the file never goes
  to the Trash); the app hides Remove and Rename. A page whose block is
  malformed is listed with the defaults, so it is removable.

#### `space.act` *(app → gateway, v0.22)*
`space.act {id, action, item?}`. `id` is **the space's id**, as for
`space.refresh`, and is the `id` an `error` echoes. `action` and `item`
(optional) each match `[A-Za-z0-9._:-]{1,128}`; anything else is refused
with `error code=protocol.invalid` and nothing runs. The app sends it for a
link `space-action:<action>?item=<item>` in a space's page, and only when
the gateway lists `spaces.act`, and only for the person's own click: the
link must be in the page's main frame (not an iframe) while the viewer is
showing that space's own page, and a click made by the viewer agent
(`viewer.act`) never sends it (the agent can
ask the person to click). v0.24: "the person's own click" means one of:
a trusted click (`event.isTrusted`) that landed on that link (the element
at the click is the link or inside it), on a link that is not
`visibility: hidden` and not nearly transparent (opacity above 0.1); or a
Return on the link after the person's own Tab (or Option-Tab, Shift-Tab)
or click put the keyboard focus there since the page loaded. It must come
within the last second and is used once. In a rendered Markdown page an
action link counts only when it is text (no children but `strong`, `em`,
`b`, `i` or `code`, and at least one letter or digit; the Hangul fillers
and the blank Braille cell are blank), and the page drops the file's
styles, `class` attributes (marked's `language-…` on code stays), colour
attributes, `<font>`, `autofocus` and `tabindex`, and prefixes the file's
`id` and `name` with `user-content-` (fragments, and references within
the file such as label `for` and SVG `url(#…)`, still find them). A
script's `a.click()`, a dispatched event, a timer, a redirect to a
`space-action:` URL, or keyboard focus set by script or `autofocus` runs
nothing (the app logs and ignores it), in Markdown and HTML spaces alike.
A space that triggered actions from script must have the person click the
link instead. What it cannot do: the app checks that a real click or key
press by the person reached the link; it can't tell who wrote the link. A
space that shows untrusted text (email, web pages, other people's notes)
must not let links from that text through unchanged. In an HTML space,
script the deployment does not control can also steer a real click or key
press (by changing the link as the mouse goes down, or setting the
keyboard focus before the person's Tab); keep such script out of HTML
spaces. The gateway runs `[spaces] act` with
`/bin/sh -c` for up to 30 s, with `$PORTICO_SPACE`, `$PORTICO_ACTION` and
`$PORTICO_ITEM` (empty with no item) set in the environment, never in the
command string, and answers with a new `spaces.list` (the deployment
rewrites the page; no result goes back to the link) or an `error`. It runs
beside the app's other frames. Errors: `space.no_act` (no `[spaces] act`;
the app ignores such links), `space.not_found`, `space.act_failed` (the
message carries the command's last line), `protocol.invalid`. A fixed
space can still act.

#### `space.refresh`, `space.rename`, `space.remove` *(app → gateway)*
`space.refresh {id}`, `space.rename {id, title}`, `space.remove {id}`. On
these three, `id` is **the space's id**, not a request id, and it is the
`id` an `error` echoes. Each is answered by a new `spaces.list` (sent to
the attached app, if it declared `spaces.v1`) or by an `error`. Refresh
runs `[spaces] refresh`, rename writes the title into the file's front
matter, and remove moves the file to the Trash and then runs `[spaces]
remove`. The commands run with `/bin/sh -c`, a 30 s timeout, and
`$PORTICO_SPACE` set to the id; a failure answers `error` and is logged.
Refresh and remove run beside the app's other frames, not ahead of them.
Symbolic links in the folder are not spaces. A title that would go into
an HTML comment block cannot contain `--` (`space.invalid`).

Error codes: `space.not_configured` (no spaces folder; since v0.14 a gateway always has one), `space.not_found`,
`space.invalid` (rename with an empty title, or with `--` in a title kept
in a comment block), `space.no_refresh` (no refresh command),
`space.refresh_failed`, `space.rename_failed`,
`space.remove_failed` (its message says when the file is already in the
Trash); v0.22: `space.no_act` (no act command), `space.act_failed`, and
`space.fixed` (`space.rename` or `space.remove` of a space with
`removable: false`).

#### The space's file as an artifact
`artifact.created.artifact.space?` carries the space's id when the file is
one, so the app opens it as that space.

## Messages from the deployment *(v0.22)*

The deployment's routines are scripts, so it leaves a message in a folder:
no socket and no token, and a message survives the gateway restarting.
`bin/portico-gateway message "<text>" [--title T] [--notify] [--space ID]`
(with `--state` as elsewhere) writes one file into `<state dir>/messages/`
and prints its path. A deployment may write the file itself.

**The drop file** is a UTF-8 JSON object in `<state dir>/messages/`, named
`<anything>.json` (names starting with `.` are ignored, so write aside
and rename), at most 256 KB:

```json
{"text": "Today's standup is at **10:30**.", "title": "Standup moved", "notify": true,
 "space": "meeting-prep", "id": "20261105T100000000000Z-1a2b3c4d", "ts": "2026-11-05T10:00:00Z"}
```

`text` (Markdown, not blank) is required. `title`, `space` (a space's
id), `id` and `ts` are strings and `notify` is true or false, all
optional; `id` defaults to the file name without `.json`, a `-`, and the
file's modification time in whole milliseconds (`status-1762336800123`),
so a script that reuses one file name sends a new message each time; an
`id` in the file is kept as given. `ts` defaults to the time of sending.
Other keys are ignored. A file that is not valid in this way is moved to
`messages/failed/` with a log line; the rest still go. `failed/` keeps at
most 200 files (the oldest are deleted). A file changed less than 1 s ago
waits for a later look (it may still be being written in place), and a
symbolic link is never followed or sent.

#### `deployment.message` — `DeploymentMessage` *(gateway → app)*
`{id, text, title?, notify?, space?, ts}` as above (`notify` is sent only
when true). The gateway looks at the folder every 2 s and when an app
attaches (only after that connection has been sent its `hello`, so a
message is never an app's first frame), sends each file in order of its modification time, oldest first,
then deletes it. Only an app that listed `messages.deployment.v1` is
sent one. With no such app attached, files wait in the folder, at most 50
(beyond that the oldest are deleted, with a log line), and go out on the
next `hello`. The message is not chat history: it is not sent to the agent
and not kept in `chat.history`. The app docks it above the message box
until the person dismisses it (**Open** opens `space`); a dismissed message
is gone, and the same `id` sent again in that run of the app is not docked
again. With `notify` the app also posts a system notification, only for a
message it docked.

## Comments *(v0.23)*

Comments live in Markdown (`.md`) files, in [comment format v1](COMMENTS.md):
anchors around the commented text and a thread block after its paragraph,
all HTML comments. The app sends no new message kinds for them: a comment
the person makes, replies to or resolves is a file write through the
viewer's usual save path (and `files.edited` with `files.edited.v1`).

The agent reads comments as part of the file's text, and has three tools on
the same in-process server as the viewer tools, available whenever those are,
and allowed with no permission card:

| Tool | Input | Effect |
|---|---|---|
| `comments_list` | `path`, `include_resolved?` | Each thread: id, status, quote, anchored text (or "not found"), and its replies with author and time. Resolved threads only with `include_resolved`. |
| `comment_reply` | `path`, `id`, `text` | Adds a reply by the agent (the `brand.agent_name` the app received in `hello`), with the time now. A resolved thread stays resolved. |
| `comment_add` | `path`, `quote`, `text`, `occurrence?` | Anchors a new thread on the `occurrence`-th (default first) match of `quote`, within one paragraph and outside a code block (v0.28: inline code is quoted whole and anchored outside its backticks; part of one is refused), by the agent. |

Agents can't resolve threads; resolving is the person's. A path must be
inside the chat's folders (a relative path resolves against the chat's
folder). A path outside them, a file that isn't `.md`, an unknown id, or a
quote that can't be anchored returns a plain error and changes nothing.
Writes are atomic, keep the file's line endings and byte-order mark, and
touch only the thread's anchors and block. A write is reported like the
agent's `Write`/`Edit` of that file, so the app reloads it.

## Signing in again *(v0.25)*

On a deployment whose sign-in runs out (AWS SSO every few hours, or the
Claude subscription login when its renewal is refused), a turn fails with a
credential error. With `signin.v1` on both sides, the gateway pauses the
turn instead of leaving it failed: a card docks above the composer, and once
the person has signed in again the turn carries on by itself in the same
session.

**Capability.** The gateway always lists `signin.v1` in its `hello`; the
app lists it in its own. The gateway sends `signin.wait` only while a
connected app has declared it, and starts a wait only then; without it the
turn ends as before, with `turn.finished.reason` set. The app sends
`signin.open`, `signin.stop` and `signin.code` only to a gateway that
listed it.

**How the gateway knows.** At the end of a turn it reads the engine's error
detail (the result's errors and text, and an assistant message's `error`).
Each sign-in kind has patterns (`[signin.aws-sso] patterns`,
`[signin.claude] patterns`); the first kind with a match, `aws-sso` before
`claude`, names the sign-in. The `claude` kind's patterns are searched only
in the engine's own error message (never a failed result's text), and the
kind applies only to an engine that signs in with claude.ai: not when its
environment sets `CLAUDE_CODE_USE_BEDROCK` or `CLAUDE_CODE_USE_VERTEX`, or
an `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` (decided when the engine
starts, from their presence only). It then knows the sign-in is current again by
the kind's `check` command (exit 0; every 10 s), or for `aws-sso` with no
check, by the AWS SSO token cache (a token for the configured start URL,
written after the error, that hasn't expired; every 5 s). There is no time
limit.

**How the turn carries on.** Once current, the gateway sends `signin.wait`
with `state: current`, then starts the next turn in the same session with a
short continue message ("Your sign-in was renewed. Continue where you left
off; don't repeat steps that already finished."). It sends no `user.text`
for it, and never sends the person's message a second time (the engine's
transcript already holds it); a transcript replay draws no bubble for it.
The app notes "Continued after sign-in" in the conversation. A chat that
has ended or is busy by then (a log step, a turn the engine began itself)
gets `state: stopped` instead, and nothing carries on; Start a new session
and a log step end a running wait. Each chat gets
one wait, and one more if the continued turn fails on the sign-in again;
after that the turn ends with the reason. A `message.send` while waiting
stops the wait (`state: stopped`) and resets the count; so does a turn
that finishes `done`.

**Credentials.** The sign-in command's URL and one-time code are the only
credential-adjacent values the gateway ever sends, and only to show under
the card's Trouble signing in?. Nothing here is logged: not the command's
output, the URL, the code, or a pasted code.

### `signin.wait` — `SigninWait`
`chat`, `turn` (the turn that failed), `state: waiting | current | stopped`,
`kind: aws-sso | claude`, `title`, `body` (the card's words, from the
kind's config), `can_open: bool` (the kind has an `open` command, so the
card offers Open sign-in page), `started` (when the wait began, a
timestamp), `url?` and `code?` (the sign-in command's first `https://` URL
and first code-shaped token, such as `ABCD-EFGH`, once it printed them;
never logged), `wants_code: bool` (default `false`; the command reads a
code pasted from the browser on its standard input, so the card offers a
Paste code field: true for `claude`). Gateway → app, only to an app that
declared `signin.v1`. `waiting` docks the card (sent again with `url` and
`code` once the command prints them, and again to an app that attaches
while the wait runs); `current` means signed in: the card says so for a
moment and the turn carries on; `stopped` closes the card (Don't wait, a
new message, or the chat stopped or was removed). Not stamped and not kept
in the ring: an app that reconnects gets the running wait again, and drops
every card when its connection closes.

### `signin.open` — `SigninOpen`
`chat`. App → gateway, only to a gateway that declared `signin.v1`: the
card's Open sign-in page. The gateway runs the kind's `open` command (a
shell command, with the gateway's own environment) and reads its output
for the URL and code, which it sends in a further `signin.wait`. Ignored
when the chat isn't waiting or the kind has no `open`.

### `signin.stop` — `SigninStop`
`chat`. App → gateway, only to a gateway that declared `signin.v1`: Don't
wait (also the card's close button). The gateway stops waiting, ends any
running sign-in command and sends `signin.wait` with `state: stopped`; the
turn stays ended.

### `signin.code` — `SigninCode`
`chat`, `code`. App → gateway, only to a gateway that declared `signin.v1`:
a code the person pasted from the browser, written with a newline to the
running sign-in command's standard input. Never logged. Refused with an
`error`: `signin.not_waiting` (no wait runs in the chat), `signin.no_code`
(the wait's kind takes no pasted code: only `wants_code` kinds do),
`signin.invalid_code` (not one line of printable ASCII, or over 256
characters), `signin.not_running` (no sign-in command is running).

## Team knowledge *(v0.27)*

A deployment may keep files that a team shares: a person shares a file
once and its changes then go to the team by themselves; a person accepts
a shared file once and it then stays in step by itself. The app draws
this (a notice in the strip, a mark on a file's row, a Shared list, a
share dialog) and asks for the few things a person decides. It never
knows what the team source is, how a file is indexed, how a change is
detected or sent, where a second version is kept, or what counts as
personal: the deployment answers, through the gateway.

**Capability.** An app that draws this lists `team.v1` in its `hello`. A
gateway sends the kinds below only to such an app. A gateway whose
deployment has team knowledge says so in its own `hello`:
`team?: {label, folder, intervals}`. `label` is the deployment's name for
it ("Team knowledge"); the app writes no name of its own. `folder` is
where files from other people live (`_team`). `intervals` is the list of
check intervals, in minutes, the setting offers. Without `hello.team` the
app shows none of this.

**Identifiers.** `rev`, a share's `id`, a conflict's `id` and an
arrival's `id` are opaque strings the deployment makes. The app hands
them back and never reads them. A person is `{name, short}`: the display
name, and the one a short line uses. The app never shortens a name.

**Paths.** A `path` in these kinds is relative to the deployment's first
root (the first of `hello.roots`), or absolute when the file is
elsewhere. The app resolves it that way to open the file, and names a
file it asks to share the same way.

**Requests are done once.** `team.get`, `team.send_now`,
`team.sending.set`, `team.stop`, `team.resolve` and `team.share.send` are
each answered by a `team.result` with the request's `id`. The same `id` sent
again is answered with the first outcome and nothing is repeated; a
gateway keeps outcomes across a restart for at least a day. An app that
saw no result sends the same request again and learns what happened.
One exception: a `team.share.send` carries its draft's `id`, so a refused
one is not kept and the person's next Share on that draft is carried out;
only a Share that was done is answered again without repeating it.

**The reference gateway.** It asks the deployment through a `[team]`
table (one command per request: `check`, `get`, `send`, `sending`,
`stop`, `resolve`, `share_check`, `share`) or a plug-in's hooks of the
same names with `team_` in front, which take precedence. Each reads its
request as JSON and answers in JSON; `gateway/portico_gateway/team.py`
gives each shape, [CONFIGURATION.md](../CONFIGURATION.md) the keys, and
`examples/team-sample/` a stand-in team source that answers all eight.
The gateway itself keeps the timer, the chosen interval, which versions
the person has opened, and each request's outcome.

### `team.state` — `TeamState`
Everything the app draws, in one snapshot. Sent after `hello` and
whenever anything in it changes; each replaces the last. A reading, not
history: no `seq`.

- `reach`: `ok`, `unreachable` or `refused`, how the last check ended;
  `never` before the first. `reach_reason?`: one plain line when it is
  `unreachable` or `refused`.
- `last_ok_at?`: when a check last succeeded. `next_check_at`: when the
  next one runs. `interval_minutes`: the interval in force; this is the
  one place it is stated.
- `waiting: [{id, by, files, note?}]`: the shares the person has not
  accepted. `files` are names. Nothing in `waiting` is on the person's
  Mac in any form the agent can read, and a file the person stopped
  syncing is never offered here again.
- `getting?`: the ids of the shares a `team.get` is bringing in now.
- `latest?: {id, kind, at, summary, files, shares?, by?}`: the last
  arrival the agent can now use. `kind` is `new` (after a `team.get`;
  `shares` repeats the accepted entries with their notes) or `changed`
  (arrived by itself; `by` lists the people). `files` are paths.
  `summary` is the path of the one change summary, with a part for each
  share when there were several. Set only when the deployment says the
  files are in use, never when a download ends. Only the latest is kept:
  arrivals while no app is attached are joined into one.
- `files`: one row per file under an agreement on this Mac (below).

A check that fails sets `reach` and leaves `last_ok_at` alone; changes
waiting to go out stay waiting and go at the first check that succeeds.

The app shows one line in the conversation for each `latest.id` it has
not shown before, so a repeated snapshot adds none. While `reach` is not
`ok` it calls no file up to date.

**A file's row.** Each fact stands alone; none hides another.

| Field | Meaning |
|---|---|
| `path` | The file, as `files.list` names it. An `out` file is wherever the person keeps it; an `in` file is under `hello.team.folder` |
| `direction` | `out` (the person shared it) or `in` (it came from someone else) |
| `rev` | The version now at `path` |
| `shared_by`, `shared_at` | Who first shared it, and when |
| `changed_by?`, `changed_at?` | The last change that arrived from someone else |
| `unread` | A change arrived that the person has not opened |
| `pending?` | `{since}`: the file changed here and has not gone out; `since` is the earliest such change |
| `paused?` | `{since}`: sending is paused for this file |
| `sent_at?` | When this Mac's changes last went out |
| `conflict?` | `{id, mine: {path, at}}`: two versions. `path` holds the team's; `mine.path` is the person's saved version, readable as any file is |
| `summary?` | The change summary, when the one kept covers this file's last arrival |

The app shows one mark per row, the first of these that holds:
`conflict`, `paused`, `pending`, `unread`, otherwise in step.

Rules the gateway keeps: while a file has a `conflict`, nothing of it
goes out and its saved version is removed only by `team.resolve`; a
further change from the team replaces the version at `path` and gives
the conflict a new `id`. A pause holds outgoing changes only and
survives a conflict and its resolution. A file removed from the team
source loses its row at the next check: an `in` copy leaves the team
folder, an `out` file stays where it is as an ordinary file, and a saved
version is left where it is.

### `team.result` — `TeamResult`
`id`, `ok`, `reason?`, `failed?: [{path?, share?, reason}]`. `ok` is true
only when everything asked was done; otherwise `failed` names what was
not, and the rest was done. A `team.state` follows any change.

### `team.get` — `TeamGet` *(app → gateway)*
`id`, `shares`: get and accept these shares, by the ids the person was
shown. A share that arrives after the click waits for its own. A share
comes in whole or stays in `waiting`; when one of several fails, the
others are accepted and `team.result` names the one that was not.

### `team.check` — `TeamCheck` *(app → gateway)*
Check now.

### `team.interval.set` — `TeamIntervalSet` *(app → gateway)*
`minutes`: one of `hello.team.intervals`. Kept across restarts; answered
by the `team.state` that follows.

### `team.seen` — `TeamSeen` *(app → gateway)*
`path`, `rev`: the person opened this version. `unread` clears only if
`rev` is still the row's. No result.

### `team.send_now` — `TeamSendNow` *(app → gateway)*
`id`, `paths`: send these files' pending changes at once, not at the
next check. A paused file is refused with a reason.

### `team.sending.set` — `TeamSendingSet` *(app → gateway)*
`id`, `paths`, `paused`: pause or resume sending. A send already under
way finishes; the pause holds from the next one.

### `team.stop` — `TeamStop` *(app → gateway)*
`id`, `paths`: stop syncing these files on this Mac. An `in` file leaves
the team folder and what the agent retrieves; an `out` file stays in
place as an ordinary file. Nobody else's copy changes. Refused for a
file with a `conflict`: the person chooses a version first.

### `team.resolve` — `TeamResolve` *(app → gateway)*
`id`, `path`, `conflict`, `use`. `use` is `mine` (the person's version
becomes the team's, sent at once whether or not the file is paused) or
`team` (the saved version is discarded). Refused, with nothing
discarded, when `conflict` is no longer the row's id. To compare, the
app reads `path` and `mine.path`.

### `team.share.prepare` — `TeamSharePrepare` *(app → gateway)*
`id`, `paths`: the person chose to share these files. Nothing is sent to
the team. `id` names the draft from here on.

### `team.share.draft` — `TeamShareDraft`
`id`, `rev`, `paths`, `note?`, `checking`, `check_error?`,
`findings: [{id, path, text, location}]`, `chat?`. The deployment's
check for personal material. Sent again with a new `rev` whenever it
changes (`checking` going false, or a file changing under the draft);
each replaces the last. `check_error` is one plain line when the check
could not finish. With `chat` the gateway started the draft because the
person asked in that conversation, and `note` is the agent's.

### `team.share.send` — `TeamShareSend` *(app → gateway)*
`id`, `rev`, `note?`, `remove`, `unchecked?`: the person pressed Share.
Only now does anything reach the team source. Each finding id in
`remove` is taken out of the person's own file first, since that file is
the shared file. Sent while `checking` is true, the gateway finishes the
check first. Refused, with a new draft sent, when `rev` is not the
draft's latest or the check then finds something the person has not
seen. `unchecked: true` shares after a `check_error`, without the check.

### `team.share.cancel` — `TeamShareCancel` *(app → gateway)*
`id`: the draft was closed. Nothing is shared and no file was changed.

### `team.share.card` — `TeamShareCard` *(v0.28)*
`chat`, `share`, `tool_use_id?`, `paths`, `note?`,
`state: draft | shared | cancelled`, `at?`. A share the agent started in
a conversation because the person asked there. With team knowledge on,
every chat's agent has the tool `share_with_team` (`files`, `note?`): it
starts a draft (`team.share.draft` with `chat`, its `id` equal to
`share`), stores this record and returns at once; a call with no files,
a path that is not a file, a file outside the chat's folder, the roots and
the spaces folder (once `..` and links are resolved), or a draft the
deployment refuses is answered "Not offered: …" and leaves nothing. Nothing reaches the team source
until the person's `team.share.send` for `share`; then the record becomes
`shared` with `at` (and the note the person sent). `team.share.cancel`
makes it `cancelled`. `tool_use_id` is the tool row the app draws the
card in place of. A state frame like `thread.proposal`: not in the ring,
kept in the index, sent on every change and after `chat.live` on every
`chat.open`, so a shared card reads the same after a restart and after a
file stops syncing. A card still `draft` when the gateway starts becomes
`cancelled`: its draft went with the last run. Only to an app with
`team.v1`.

## Services *(v0.4)*

Configuration notes for the reference gateway (not protocol messages).
A deployment lists the services it depends on in `config.toml`:

```toml
services_interval_seconds = 30   # default 30, at least 5

[[services]]
id = "memory"                    # required, unique, [a-z0-9-]+
name = "Memory (recall server)"      # required: what the menu says
check = "curl -sf http://localhost:8888/health"   # required: /bin/sh -c, exit 0 = up, 75 = stuck, other = down
restart = "launchctl kickstart -k gui/$UID/com.example.memory"  # optional: the menu offers Restart
up_detail = "recall and capture" # optional: the detail shown while up
timeout_seconds = 10             # optional, default 10, at least 1: the check's time limit
```

The gateway runs every check at start, then every
`services_interval_seconds`, and after a `service.restart`; each check
(and each restart) runs in its own process group; a check is killed after
its service's `timeout_seconds` (default 10), a restart after
`command_timeout_seconds`. Checks of different services run side by side,
and each one's answer reaches the app (a `services.status`, when it changed
anything) as soon as it comes: one slow check never holds back the others.
One service never has two checks at once. A bad `[[services]]` entry (a
missing or blank key, an id with other characters, an id used twice, an
unknown key, a `timeout_seconds` under 1, an interval under 5) stops the gateway at start with the key
named; `bin/doctor` reports it on its `config` and `services` lines and
otherwise lists the configured ids without running any check. Portico
never knows what a service is: it draws what the deployment lists.

v0.8: a deployment that already has one command for all its services
names it instead (or as well):

```toml
[deployment]
restart = "my-tool restart-all"   # optional: Restart all services runs it; exit 0 = done
status = "my-tool status --json"  # optional: prints the services as JSON
```

`status` prints `{"services": [{"id": "memory", "name": "Memory", "up":
true, "detail": "recall and capture"}]}` (`detail` optional) on stdout;
v0.17: a row may carry `"state": "up" | "down" | "stuck"` instead of (or
as well as) `up`; `state` wins, and `up` may then be left out
(`{"id": "memory", "name": "Memory", "state": "stuck", "detail": "index
rebuilding"}`);
its stderr is kept apart (a warning there never breaks the JSON) and only
gives the reason when the command fails. When it is
set, the gateway runs it at start and every `services_interval_seconds`
instead of each `[[services]]` check; `[[services]]` entries then only give
rows their Restart, matched by id. Both commands run with `/bin/sh -c`, in
their own process group, killed after `command_timeout_seconds`. A
plug-in's `services_status()` and `restart_services()` hooks take
precedence over them.

## Command line *(v0.3)*

Besides `run` and `doctor`, the reference gateway's CLI
(`bin/portico-gateway <command>`; `--state` (and `--config` where the command reads the config) as for `run`)
offers what a deployment's own tools build on. These are behaviour notes
for the reference gateway, not protocol messages.

- `status [--json]` — whether a gateway runs on this state directory, and
  its live session. **This is the documented signal for "the app holds a
  session in this folder"** (a deployment's one-surface rule: terminal or app, never both); the lock and
  ledger files are internal and may change. `--json` prints one object:
  `{"version": 1, "running": bool, "pid", "port", "folder", "session",
  "state", "mode", "started_at", "config_stale"}`. Keys whose value is
  unknown are left out (no session yet: no `folder`, `session`, `state`,
  `mode`); `session` is the live session's number (the newest chat that
  has not ended and, v0.16, is not a thread: Main), `state` its state word, `mode` its permission mode,
  `started_at` when the gateway started (UTC, ISO 8601), `config_stale`
  whether the config file changed since. v0.16: `threads: [{label, title?,
  state}]`, the open threads by slot, only when there are any (the line for
  a person ends "; threads: Thread 1 (working), Thread 2 (idle)").
  `version` changes only if a key changes meaning. Exit 0 when a gateway runs, 3 when none does. Without
  `--json`, one line for a person.
- `message "<text>" [--title T] [--notify] [--space ID]` (v0.22) — leaves
  a message from the deployment as a drop file (see Messages from the
  deployment); it needs no running gateway. Exit 0 and the file's path on
  stdout, 2 for a blank text, 1 when the file could not be written.
- `stop` — stops the gateway running on this state directory through its
  own stop path (as `gateway.stop`: running turns reported as stopped,
  `on_stop`, index saved) and waits for it to exit. Exit 0 when one was
  stopped, 3 when none ran, 1 when it did not stop in time
  (`--timeout`, default `command_timeout_seconds` + 30).
- `update --check` — runs config `update.check` with `/bin/sh -c`: exit 0
  and the version on stdout when an update is available (the command's
  last non-blank line), 1 when none (the command exited 1, or exited 0
  with no output), 2 when no check is configured, 4 when the check failed
  (any other exit, a timeout, or a command that cannot start; the reason
  on stderr).
- `update` — stops a running gateway (as `stop`), then runs config
  `update.run` with `/bin/sh -c`, its output (stdout and stderr) streamed
  to stdout; exits with its exit code, 2 when no update command is
  configured. It does not start the gateway again: the app does. When it
  fails, the app's updater window shows above the log the output lines that
  start with `✗` (leading spaces allowed), each with a `fix:` line right
  after it: each line once, the first four (v0.35.3).
- `config-value <dotted.key>` — prints one config value (`brand.name`,
  `brand.app_icon`, `update.run`...) or nothing when it is unset or not a
  key; exit 0. A config file that does not load: its reason on stderr,
  exit 1. Lists and tables print as JSON.

- `sessions clear [--yes]` *(v0.12)* — forgets every ended session on a
  stopped gateway's state directory, keeping the live one; the engine's
  transcripts on disk stay and the numbers are never handed out again.
  Asks first unless `--yes`. Refuses with "Stop the gateway first." (exit
  1) while a gateway runs on the state directory, and in multiple
  presentation. It does what the `sessions.clear` message does.

The running gateway also checks for updates itself: `update.check` at
start, every 6 hours and (v0.35.2) on an `update.check`, in the background; a version found goes to the
attached app as `update.available`, and again to an app that attaches
later. It watches the config files every ~10 seconds and sends `config.stale`
once when `config.toml` is newer than at start (or appeared) or (v0.24) the
`config.local.toml` beside it was created, changed or deleted.

