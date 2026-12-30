# Portico

One native Mac front for a local coding agent. A SwiftUI app talks a small,
versioned protocol over a loopback WebSocket to a reference gateway written
in Python on the Claude Agent SDK. The gateway owns the agent session,
numbers chats, forwards every permission and question to the app as a card,
detects the files and URLs the agent produces, and replays history on
reattach. The app is a pure protocol client: a sidebar of chats and files, a
conversation pane with inline cards, a viewer, a status strip, and settings.
The protocol in `protocol/` is the authority a deployment builds against.

## Run it

Requirements: macOS 15, the Command Line Tools (`xcode-select --install`;
Xcode is not needed), `uv` (it brings Python 3.13), and a provider
credential for the agent.

```sh
git clone <this repo> ~/dev-projects/portico && cd ~/dev-projects/portico
bin/install                      # prerequisites, gateway (uv sync), app (release build) -> ~/Applications/Portico.app
bin/install --home ~/acme/portico   # the same, with Portico's folder (config, token, index, log) kept there
bin/doctor                       # one line per check; tells you if a credential is missing
open ~/Applications/Portico.app  # the app starts the gateway itself
```

**What `bin/install` does.** It checks the prerequisites first and stops in
plain words when one is missing (nothing is installed then). It builds the
app with the default macOS SDK; when that SDK does not compile it (a macOS
beta's newest SDK can fail on SwiftUI's `@State`), it retries with each other
installed `MacOSX*.sdk`, newest first, and says which one worked; compiler
output is shown only when every SDK fails. `PORTICO_SDKROOT=<path to an
.sdk>` builds with that SDK only. It then assembles `<brand.name>.app` in
`~/Applications` (`PORTICO_APP_DIR` to put it elsewhere): the release binary,
an icon made from `brand.app_icon` (Portico's own when unset), this
checkout's `bin/portico-gateway` recorded in `Info.plist` as
`PorticoGatewayBin`, signed locally (`codesign -s -`). An existing app of the
same name is replaced. Stock macOS tools only (`sips`, `iconutil`,
`codesign`, and `swift` from the Command Line Tools for the icon). The app
keeps using this checkout: move or delete the checkout and run `bin/install`
again from its new place.

**Portico's folder (v0.17).** `bin/install --home DIR` keeps config, token,
index and log in `DIR` (made, with any missing folder above it, mode 0700;
`~/` and a relative path are expanded, a trailing slash dropped; a `DIR`
that is a file stops the install before anything runs). It is written into
the app's `Info.plist` as `PorticoHome` and, once the install has succeeded,
into this checkout's git-ignored `.portico-home`, so `bin/update` and the
app's own Update keep it. Everything finds the folder in the same order:
the app's `PorticoHome`; `$PORTICO_HOME`; the folder `.portico-home` names
(read only from a real checkout); `~/.portico`. A plain `bin/install` writes
nothing into the app, and `$PORTICO_HOME` alone is used for the install but
not baked in. An app whose `PorticoHome` folder has been deleted says
"Portico's folder <path> is missing; reinstall" on the Gateway row instead
of making a new one. `bin/doctor` names the folder and which of these it
came from.

The config is read before the build. A config that does not load (a
`[brand]` without `agent_name`, a relative `app_icon`, a typo'd key) stops
the install with the gateway's reason; nothing is built or installed. A key
that is simply unset falls back to Portico's own.

**The app icon.** `brand.app_icon` is a 1024×1024 PNG. A full-bleed square
(the artwork reaching every edge, opaque corners) is put on macOS's app-icon
grid for you: an 824-pixel body with continuous rounded corners, centred with
a 100-pixel margin, and a soft drop shadow, so it sits in the Dock like every
other app. A PNG whose corners are already transparent is taken as already
shaped and used as given; draw it on the same grid. For the macOS 26 look,
compile an Icon Composer `.icon` to an asset catalog elsewhere (Xcode's
`actool` makes `Assets.car`; Portico does not need Xcode and does not compile
it) and set `brand.app_icon_assets` to that `Assets.car` and
`brand.app_icon_name` to the icon's name in it: `bin/install` copies the
catalog into the bundle and sets `CFBundleIconName`, and the `.icns` made
from `app_icon` stays as the fallback for older macOS. Set both or neither;
one without the other, or a catalog that is not there, is skipped with a
warning.

`bin/doctor` names the Command Line Tools version, the Swift and uv in use,
the macOS SDK the app was built with, and whether the installed
`claude-agent-sdk` is the version `gateway/uv.lock` pins.

For development, `bin/portico-gateway run` (prints `PORTICO_READY
port=<n>`) and `cd app && swift run` still work; the app finds a running
gateway, or starts one itself. In the app: **New Chat**,
pick a folder, type, cmd-return. The agent works in that folder with the
folder's own `.claude/` settings and hooks in force.

**Credential.** Auth and provider come from the environment only; nothing in
this repo names one. Export the variable the agent engine reads in your
shell, or put `KEY=value` lines in `~/.portico/env` (mode 0600), which the
gateway reads itself before `run` and `doctor`. Values are literal: the file
is never sourced by a shell, nothing is expanded (`$HOME` stays `$HOME`),
quotes are optional (`'...'` or `"..."`), a comment needs a blank before its
`#`, and a variable already set in the shell wins. `bin/doctor` says whether
a credential is present, and names (by line number, never by content) any
line of that file that is not `KEY=value`; such a file is not loaded until it
is fixed.

## Where things live

| What | Where |
|---|---|
| State: token, ledger, index, lock, gateway log, the agent's last command lists (`commands.json`) | `~/.portico/` (v0.17: `bin/install --home DIR` or `PORTICO_HOME` moves it; see Portico's folder) |
| Config | `~/.portico/config.toml`, the deployment's, and `~/.portico/config.local.toml`, the person's own overrides (both optional; see [CONFIGURATION.md](CONFIGURATION.md)) |
| Credential file | `~/.portico/env` (optional) |
| App settings (auto-open, quit behaviour, appearance, gateway address and token file overrides) | the app's Settings window, stored in `UserDefaults` |

Two optional files configure the gateway: `config.toml`, the deployment's, and
`config.local.toml` beside it (v0.24), the person's own overrides, which
nothing else writes. Tables merge key by key; any other value, arrays
included, replaces the deployment's. **[CONFIGURATION.md](CONFIGURATION.md)**
documents every key (meaning, type, default, example, when a change applies,
and whether it is usually the deployment's or a personal override), and
`config.example.toml` is a commented template with every key at its default.
A deployment that keeps its `config.toml` in a git repository adds
`config.local.toml` to that repository's `.gitignore`.

### Spend (v0.30.1)

With Settings › General › Spend turned on (it is off by default, and the
choice is each person's), the sidebar's footer shows this month's spend in
dollars, between the name and the gear; a click opens a breakdown by model
(tokens and dollars), with today, the total against the first threshold, a
line saying what the prices are, and when the figures were worked out.

Portico meters nothing itself. The figure is whatever the deployment's own
spend source last handed the gateway: a small program the deployment runs,
typically a receiver for Claude Code's own telemetry, which counts every
session on the machine, in the terminal as well as in the app, whether or
not Portico is open. The source keeps the record, prices it, sets the
thresholds, and posts the month so far:

```sh
port=$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' ~/.portico/ledger.json)
curl -s -X POST "http://127.0.0.1:$port/v1/spend" \
  -H "Authorization: Bearer $(cat ~/.portico/token)" \
  -H "Content-Type: application/json" \
  -d '{"month": "2026-11", "total": 350.20, "today": 18.40,
       "models": [{"name": "Opus 5.5", "tokens": 41200000, "dollars": 310.20}],
       "thresholds": [2200, 5000], "note": "List prices, less ten percent",
       "as_of": "2026-11-30T12:00:00Z"}'
```

The token and port are the producer endpoint's (below). The gateway checks
the body, keeps the last accepted one in memory and shows it; a body that
does not fit is refused with `400` and changes nothing. `GET /v1/spend` with
the same token answers whether the person has Spend turned on, and the last
accepted body. The figure turns amber past the first threshold and red past
the second. With Spend on and no source attached, the footer shows a dash.
The summary is not kept across a gateway restart, so a source posts after
each change and at least once a minute. `protocol/PROTOCOL.md` has the
fields; `examples/spend-sample/` has a script that posts a made-up month and
notes on building a real source.

v0.30.0 kept its own ledger (`spend.jsonl`) and prices (`[spend]` in the
config). Both are gone: that figure counted only what ran through the app.
An old `spend.jsonl` is left where it is, unread, and can be deleted; a
`[spend]` table still in a config is ignored, with one line in the gateway
log.

```toml
# config.toml (the deployment's)
setting_sources = ["project"]
log_prompt = "/session-close"

[brand]
name = "Acme"
agent_name = "Ace"

[[services]]
id = "memory"
name = "Memory"
check = "curl -sf http://localhost:8888/health"   # exit 0 = up, 75 = stuck, other = down
```

```toml
# config.local.toml (a person's own)
system_prompt = "custom"
system_prompt_file = "~/prompts/mine.md"

[voice]
read_aloud = true
```

`bin/portico-gateway config show` prints every key with its value in force
and where it came from (`[default]`, `[config.toml]` or
`[config.local.toml]`); `--changed` shows only what differs from the
defaults and `--json` gives the same rows to an agent. It reads the files,
so no gateway needs to be running.

A service is **stuck** when its check exits 75 (`EX_TEMPFAIL`): running but not
working. The row says "stuck" with the check's first line of output, and the
row offers Restart when the service has a `restart` (a status row can say
`"state": "stuck"` too). An app without `services.stuck.v1` is told "down".

A row's `detail` is shown while the row is up, so a count worth
spot-checking over time (a memory count, say) goes there. The status
command prints it in the row, and the app receives it as
`services.status` row `{"id": "memory", "name": "Memory", "state": "up",
"detail": "71,946 memories"}`:

```json
{"services": [{"id": "memory", "name": "Memory", "up": true, "detail": "71,946 memories"}]}
```

A title call goes through the Agent SDK to the same provider, with the
same credentials, as the agent: the gateway's environment plus the `env`
blocks of the settings files the agent reads (`setting_sources`: user,
then the session folder's project and local settings). The files
themselves are not loaded, so the call runs none of their hooks, servers
or instructions: one turn, no tools, from the state directory, given
twenty seconds. A provider set up in those files through another settings
key (an API key helper, a cloud credential refresh) reaches the agent but
not the title call; put what it needs in `env`, or set
`titles = "first_line"`. The deployment's own `claude_settings` file is
the exception: its `apiKeyHelper` reaches the title call too.
A session that already has an alias is not titled, and a generated title
is never replaced.

A status command that fails, times out or prints something else becomes
one row in the menu, "status command failed · <reason>".

The gateway reads `config.toml` and `config.local.toml` once, at start.
Change, create or delete either, and the app's status strip and Settings say
"Settings changed — restart the gateway to apply" (`bin/doctor` says the
gateway needs a restart): `bin/portico-gateway stop`, and the app starts a
fresh one.

## One session at a time

By default (`presentation = "single"`) the app shows one live session
instead of a list of chats. A session is a chat: numbered, in one folder, with its
history and artifacts. **Log and start new** (or `/new` in the composer)
sends `session.renew`: the gateway runs the deployment's log step in the
ending session as an ordinary turn (its cards come to the app as usual),
marks the session ended and logged, then opens the next number in the
same folder with the ended one as its parent. Ended sessions stay listed,
read-only.

When the log step does not finish cleanly (the turn fails or is stopped,
a hook blocks the log message, or a plug-in's `on_renew` returns false),
nothing ends: the session stays open, no session follows, and the app is
told `session.not_logged` (v0.36.2). The person can try again, or start
the next session without logging. A log step that cannot start at all
(the engine does not start) is refused with the start's own error when no
plug-in runs the step, and the session stays open. When a plug-in runs
the step, its own verdict decides: not logged gives `session.not_logged`.

A message a `UserPromptSubmit` hook blocks is a turn that ended with an
error, in any turn. The hook's `reason` is shown in the conversation as a
quiet line, so a deployment can say there why it stopped a message.

**Log session** (or `/log`) runs the same log step in the live session
without ending it (`session.log`). Each session's summary carries when it
was last logged and whether it has work since (`unlogged`), so New asks
"log first?" only when something would be lost.

Both are recorded in the conversation as quiet lines, at once and again
when they finish: "Log session — running the log step", then "Session
logged" (or "The log step didn't finish; the session isn't logged");
"New — logging, then ending this session" (or "New — ending this
session"), then "Session ended · continues in Session M", or "The log
step didn't finish; the session isn't logged and stays open" (v0.17: the next
session no longer opens with a "Continues Session N" line). A replay shows them.

The log step is `log_prompt`, sent to the agent as a message — so the
agent logs itself with the command or skill its folder already has. A
plug-in's `on_renew` replaces it. With neither, renewing just ends the
session and opens the next. In single mode `chat.new` is refused while a
session is live; nothing renews on its own, ever.

When the deployment's `default_folder` changes, the live session follows
it: at its next start the gateway ends the session working elsewhere
(without a log step) and starts the next one in the new folder, and the
conversation says why ("Started a new session in ~/… — the deployment's
folder changed"). The gateway records the `default_folder` it ran with,
so a session the person started in a folder of their own choosing keeps
it while `default_folder` stays the same.

Settings → General → **Clear earlier sessions…** (after a confirmation)
empties the list of ended sessions. Only Portico's list: the live session
stays, the agent's transcripts stay on disk, and the numbers are not used
again.

### Threads, docked cards and New space (v0.16)

Main's agent can propose a **thread**: another conversation with the same
agent in the same folder, started from a brief (and the files named with
it), for work that can run alongside. The proposal is a card in Main; the
person starts it or says Not now. At most `[threads] max` (0 to 3, default 2,
0 = off) are open besides Main. ⌃0 is Main, ⌃1 to ⌃3 the threads, and the
sidebar lists them with their state. A thread needing an answer shows a
calling card in Main. Closing a thread writes a summary through the log
step to History; a thread never renews. A thread takes the brief, not
Main's conversation. Since v0.28 Main and its threads can message each other
(one says a file is taken, or hands something over when asked): a send waits
for a yes on a card unless `[threads] messages = "allow"`, and the receiving
conversation shows "Message from Main: …" before its reply. Threads need `presentation = "single"` and an app that
announces `threads.v1` (see `protocol/PROTOCOL.md`, Threads). ⌃1 to ⌃3 can
be taken by macOS if the "Switch to Desktop N" shortcuts are on (Mission
Control).

Questions and permissions appear as a card docked above the composer, with
numbered options, a pager for several questions, "Something else", and Skip.
The keys while the card has the focus:

- **1–4** choose an option (on a permission card, only after you have moved
  the focus with an arrow or clicked a row);
- **↑/↓** move the focus;
- **Return** confirms the focused option (on a multi-select question: the
  next question, or submit on the last);
- **×** dismisses the card.

Digits type normally in the composer and in "Something else". Typing a reply
in the composer instead declines the question and sends the reply. A preview on an
option shows in a column beside the options when the agent sends one.
**New space...** in the space switcher opens a dialog (name and what you
want) instead of filling the composer.

### Session numbers

Portico files every chat under its own counter, and that number is never
handed out twice. The welcome names the number the next session will show
("Session 17"). A deployment that numbers its sessions itself sets
`[sessions] next_number` to a command whose stdout is that number (one
whole number above zero; stderr is ignored). The gateway runs it with
`/bin/sh -c` when a new session starts (the first one, and each New), and
once when it starts with no live session, for the welcome's title; so the
command should read the number, not reserve it. It is given two seconds.

From v0.37 the session shows the number the command printed, whatever
Portico's counter says: also a number below the counter, and one another
session already shows. The number is taken when the session starts and
does not change. A thread shows its Main session's number and the command
is not run for it. The agent (`PORTICO_CHAT`), a plug-in's `on_renew`
(`ctx.chat`) and `portico-gateway sessions list` all have that number. If the command fails, times out or prints anything
else, the session shows Portico's own number and one line in the log says
why. Two sessions that show the same number stay two sessions everywhere.

After every turn, and at start for a session that has no reading, the
gateway reports how full the agent's context is (`context.usage`); when the agent summarizes earlier conversation to make
room, the app is told (`chat.compacted`) and the record counts it.

**The context meter** (v0.35) shows the share of the model's whole context
window, with a mark where summarizing happens. A long conversation left
idle for about an hour is summarized, as Claude Code does in a terminal;
Settings › General has the switch, which is Claude Code's own
`idleCompaction` setting, written to the file `claude_settings` names or
else to the person's Claude settings.

**Model and text size** (v0.15). The model in the status strip is a menu
of the same list `/model` shows in a terminal; the choice applies at once
and carries to new sessions (not while a reply runs). Settings →
Appearance has Text size, which scales the conversation, sidebar, menus
and the viewer's Markdown together (⌘+ or ⌘= bigger, ⌘- smaller). The
sidebar's History lists earlier sessions, with one title filter.

**Slash commands** (v0.11). Typing `/` at the start of the composer opens
a list above it: Portico's own (`/log`, `/new`) first, then the agent's
commands and skills, each with a one-line description, filtered as you
type (names first, then descriptions). ↑/↓ move, Enter or Tab puts
`/name ` in the composer, Esc closes; Enter on `/log` or `/new` does what
typing it and Enter always did. The gateway reads the agent's list when
its engine starts (`chat.commands`) and keeps the last one per folder in
`commands.json`, so the welcome has it before the first engine runs.

## Plug-ins

A deployment changes what Portico *does* through plug-ins, never by
editing the checkout (`bin/update` refuses to update over local changes,
and `bin/doctor` warns about them). A plug-in is a Python module kept
**outside** the checkout, named in `config.toml`:

```toml
plugins = ["my_deployment_plugin"]
plugin_paths = ["~/portico-plugins"]    # the directory that holds my_deployment_plugin.py
```

The module names the plug-in API it speaks and defines any of the hooks;
Portico's default runs for every hook it leaves out.

```python
PORTICO_PLUGIN_API = 1

def on_hello(hello):                 # adjust the hello the app receives; every plug-in's runs, in order
    return hello

async def on_renew(ctx, chat):       # the log step; replaces log_prompt; return True when logged
    outcome = await ctx.send("/my-log-command")   # a turn in the ending session: "done", "stopped" or "error"
    return outcome == "done"

def search(root, query):             # files.search instead of Spotlight; sync or async
    return [{"path": "relative/to/root.md", "snippet": None}]

def services_status():               # v0.8: the services menu's rows instead of [deployment] status
    return {"services": [{"id": "memory", "name": "Memory", "up": True}]}   # sync or async; raise = failed

async def restart_services():        # v0.8: Restart all services instead of [deployment] restart
    ...                              # sync or async; return False or raise = failed

def team_check(request):             # v0.27: team knowledge, instead of [team] check; sync or async
    return {"reach": "ok", "waiting": [], "files": []}   # likewise team_get, team_send, team_sending,
                                     # team_stop, team_resolve, team_share_check, team_share
```

`ctx` carries `chat` (the number), `folder`, `log_prompt`, `send` and
`ending` (true for a renewal, false for Log session, which keeps the
session live);
`chat` is the session's `ChatSummary` (title, created, compactions, ...).
For `on_renew`, `search`, `services_status` and `restart_services` the
last plug-in listed that defines one wins; the last two take precedence
over `[deployment]`. The same holds for each `team_` hook over its
`[team]` command; `gateway/portico_gateway/team.py` gives what each one
is asked and answers, and `examples/team-sample/` answers all eight from
one folder.
A module that is missing, fails to import, or names another API number
stops the gateway at start with one line saying which; `bin/doctor` checks
each configured plug-in the same way. `examples/plugin/` holds a complete
example. The app takes no plug-ins: a new kind of screen is a request
upstream.

**Private capabilities stay out of this repo** (v0.25). Anything in the
app's code ships to everyone, switched off. A capability for one setup
belongs in a gateway plug-in, and Settings › Labs is where it shows: a
plug-in's `on_hello` adds its own items to `hello.labs`
(`LabItem(key, title, detail, tag, source, home=None)` from
`portico_gateway.messages`), and the gateway marks each one Local, from
`plugin:<module>`, whatever the plug-in set. Its row in Labs is
informational; the plug-in's own config turns the feature on.

## Permissions

Each session has a permission mode, shown on the composer and changeable
there at any time (`session.mode`): **Auto** (`auto`, the default) lets the
agent engine's classifier allow or block each step and asks only when it
escalates; **Edits allowed** (`acceptEdits`) allows file edits and asks for
the rest; **Ask each time** (`default`) asks for every step the folder's
own rules do not allow. A new session starts with `permission_mode`.

A request is one card with a plain question ("Save changes to
notes.md?"). Its outcome is drawn on the tool row: allowed once, allowed
for this session, auto, declined (with your note), blocked by auto mode.
"Allow for this session" lasts as long as the session, across gateway
restarts; the next session starts with none. A line under the buttons
says what it covers: given on a file edit in the session's folder, edits
to files in that folder; outside the folder, that one file; given on a
command, that command (or the prefix the engine suggests, never with a
second command, a substitution or a redirection appended).

## Subagents and workflows

When the agent hands work to subagents or runs a workflow (v0.10), the
gateway follows the engine's task reports and sends each agent's start,
current step ("Read transcripts/p11.md"), step count, time and outcome,
and a workflow's phases as they advance (`agent.*`, `workflow.*` in
`protocol/PROTOCOL.md`). A subagent's own tool calls come as tool rows
marked with its `agent_id`. All of it goes only to an app that lists
`agents.v1` in its `hello`; an older app sees the conversation as before,
with one `Agent` row per subagent. Shell and monitor tasks are not shown
as agents. Nothing to configure.

## Voice

Voice is all in the app and all on the Mac (macOS 26 or later): nothing
said or read goes to a server, and the gateway and protocol stay text.
Settings › Voice turns Talk on or off; Read aloud, while it is tried out, is in Settings › Labs.

**Read aloud is off by default and hidden** (v0.9): the voices macOS lets
apps use still sound dated, so the button and the Listen settings are kept
out of sight until a deployment or a person turns them on. v0.24: put
`read_aloud = true` under `[voice]` in `config.local.toml` (or the
deployment's `config.toml`) and restart the gateway; Settings shows the
switch, and the on/off choice stays the person's. v0.25: Read aloud's
switch, voice, speed and sample live in Settings › Labs, a tab shown only
while a feature being tried out is on, until Read aloud is released. The older
machine flag still works too:
`defaults write dev.portico.portico voice.readAloudAvailable -bool YES`
(and off with `-bool NO`), then relaunch.

**Talk.** The mic in the message box (the conversation's and the
welcome's) starts listening; your words land in the box as they are
recognised, after anything already typed. Press the mic again, or Esc, to
stop; the text stays for you to glance at and send. With "Send when I stop
talking" a stop by the mic sends it at once (Esc only stops). A
hold-to-talk key is off by default; Hold Right Option is offered. The
first press asks macOS for the microphone and speech recognition. The
transcription is the Speech framework's on-device `SpeechAnalyzer`
(`SpeechTranscriber`, or `DictationTranscriber` where the Mac does not
support it); the first time, macOS fetches its speech model for your
language. A build run with `swift run` has no Info.plist and cannot ask for
the microphone: voice input says it needs the installed app (`bin/install`).

**Read aloud.** Each reply has Read aloud beside Copy; while it reads it
is Stop reading, and Esc stops too. It uses the voice and speed chosen in
Settings › Labs (the system voices, and your Personal Voice once you
allow it there). Code is never read: a code block is "See the code below.",
a table "See the table below."; links are read as their text.

**ElevenLabs voices** (v0.26, Labs). With `[voice.elevenlabs] enabled = true`
(normally in `config.local.toml`, and with `[voice] read_aloud = true`),
Read aloud's block in Settings › Labs gains a Voice source: This Mac or
ElevenLabs. With ElevenLabs, paste an API key (it is kept in this Mac's
Keychain, never in a config file and never seen by the agent), set a voice
ID or choose one of the account's voices, and pick a model
(`eleven_v4_turbo` by default). Replies are sent to ElevenLabs to be spoken
and count against the ElevenLabs plan. If ElevenLabs can't speak a reply,
it is read with this Mac's voice and a note under the reply says why.

**Spoken parts.** When a reply holds `[TTS]…[/TTS]` parts, or the
shorthand `[TTS: …]`, Read aloud speaks only those, in order. The tags are never shown; the text inside
them reads as part of the reply. Portico only honours the tags: asking the
agent to write them is the deployment's, in its system prompt or the
folder's agent instructions. A suggested instruction:

> When a reply is longer than a few sentences, or holds code, tables or
> long lists, begin it with one to three plain sentences that say what
> you did or found, as you would say it aloud, wrapped in `[TTS]` and
> `[/TTS]`. Write those sentences for the ear: no Markdown, no code, no
> file paths or links. Short conversational replies need no tags.

## MCP servers, plugins and apps

**The person's own servers and plugins reach Portico (v0.18).** The MCP
servers a person has set up in Claude Code at user scope (all projects) or
local scope (this folder), and the plugins enabled there, are now passed to
Portico's agent, so it can use what they use in a terminal. The gateway
passes them in; `setting_sources` is unchanged. A server the folder's
`.mcp.json` ships still loads from that file, and a server turned off stays
off.

**Settings → MCP servers.** Lists the servers in groups: All your projects,
"<brand> only" (including "Ships with <brand>"), Built into <brand>,
From your Claude account, and From your plugins (v0.36.3: the servers the
installed plugins provide; they can be signed in, reconnected and signed
out here while a chat is open, and are turned off or removed with their
plugin. Since v0.36.5 they are listed before any chat runs too, read from
the enabled plugins' own files and worded "Starts with your next chat";
nothing is started to list them). Each row can be turned off, reconnected, signed in
or out, and removed (after a confirmation); Add server… takes a web address
or a program on the Mac. Each tool reads "Runs without asking" or "Asks
first", and the person can change it. A server change applies to new chats;
an open chat picks it up when it reconnects. A tool's setting applies at
once. The tab is `/mcp`.

**Settings → Plugins.** Installed plugins (turn on and off, update,
configure, uninstall after a confirmation), Browse, and marketplaces. A
plugin that installs by running a command is refused; install it in Claude
Code, where the command can be read first. The tab is `/plugin`.

Both tabs run the Claude Code CLI bundled with the Agent SDK against the
same files Claude Code uses, so a change shows in both.

**MCP Apps.** A tool that offers a page (an MCP App, stable spec
2026-01-26) is shown as a card in the conversation, in a sandbox of its own
per card with no access to Portico's other pages. The three newest cards
are live; older ones freeze to a picture with Reload. Open in viewer shows a
fresh copy beside the conversation. A call the page makes asks first, like
the agent's own, unless the tool only reads; a page can also send a message
or update what the agent knows. `[apps] enabled = false` keeps every tool a
plain tool row. Apps rely on private control requests of the Claude Code
CLI, behind one seam in the gateway, so the Agent SDK is pinned
(`claude-agent-sdk==0.2.174`).

**The pointer and tooltips.** In the viewer, the agent's pointer glides to
a click or a field before it acts. Portico's own tooltips are centred
under their control.

## The viewer's vision and spaces

**What the agent can do in the viewer (v0.12).** Beside `show_in_viewer`,
the agent has `viewer_look`, `viewer_click`, `viewer_type`, `viewer_scroll`
and `viewer_back`. Since v0.14 it also has `viewer_mark` (draw numbered,
noted boxes around parts of a web page; needs `viewer.marks.v1`) and
`viewer_clear_marks` (remove the shown page's). Since v0.26.5 marks belong to their page: a file's are kept in
`marks.json` in the app's home, so they are there in another chat, after a session renews and after a
restart (a `localhost` page's too, when its address has no query or sign-in; any other web address's are kept
until the app quits and never written to disk); the chip in the viewer's header shows only on a page with marks and counts that page's; its menu
hides or shows them, and Clear asks first and is final. A look returns a picture of what the viewer shows, an
outline of the page (a ref such as `e12` on each heading, link, button and
field) and any page errors since the last look; the other tools act on a
ref or on a link's or button's visible text. The person sees every action
as it happens and turns the whole thing off in Settings (**Agent can see
the viewer**). **Agent checks HTML it creates** (on by default, off with
the first) has the agent open an HTML page it wrote and look at it before
it replies; it uses more tokens. `[viewer] agent_can_see` and
`agent_checks_html` set the defaults.

**v0.17.** `show_in_viewer` takes a web address (`http://` or `https://`) as
well as a file, and waits until the page has loaded: the agent reads "Shown in
the viewer.", "Not loaded: <why>" or, after 10 s, "Shown; still loading."
(`viewer.show.v1`). A conversation's viewer calls run one at a time, in the
order sent; Stop drops the ones still waiting. `viewer_mark` finds any text
the person can see, not only controls.

**Outside sites.** The viewer keeps website sign-ins the way a browser does,
so a click on an outside site is the person's click. Local pages (`file://`
and `localhost`, `127.0.0.1`, `::1` on any port) are always usable. On every
other site the agent can look and scroll, not click or type, unless the
site is in `act_hosts`. An entry is a bare host name that matches that host
and its subdomains (`figma.com` covers `www.figma.com`); a scheme, path,
port, wildcard, leading or trailing dot, or a name with no dot at all
(`com`) is a configuration error at start. Matching ignores case. The app checks the page's current host at
every click and type, so a redirect or a link to another site is checked
again. Only the deployment sets the list: there is no control in the app.
It ships empty, and `bin/doctor` prints it ("Agent can click and type on:
figma.com, lovable.dev" or "Outside sites: look only").

**Spaces.** A space is a Markdown or HTML file the agent keeps current, in
`[spaces] folder`, or, when that is not set, `spaces` in the state
directory (`~/.portico/spaces`, created at start). The app always shows
the toolbar switcher, with "No spaces yet" until there is one, and opens
a space beside the conversation. On a gateway too old for spaces, New
space… is dimmed. A space's name, icon and order come from front
matter (`title`, `icon` as an SF Symbol name, `order`); an HTML file puts
the same keys in a leading `<!-- ... -->` block. A file with no title is
listed by its file name, and files starting with `.` or `_` are skipped.
Subfolders of the spaces folder are ignored: nothing inside them is
listed or watched. With `require_folder = true` (v0.21), a page is a space
only when a folder of the same name sits beside it (`brief.html` and
`brief/`), so other files in the spaces folder, such as a README with
instructions for the agent, stay there for the agent and are not listed.
Portico schedules nothing: the deployment rewrites the files (it can ask
the agent to). The gateway checks the folder every 5 seconds and tells the
agent where it is in the system prompt. `refresh` and `remove` run
commands you provide, so a space can be re-run on demand or its source
dropped when the person removes it. `act` (v0.22) runs for a link
`space-action:<action>?item=<item>` in a page, with the action and item
in `$PORTICO_ACTION` and `$PORTICO_ITEM`; the deployment rewrites the
page. Only the person's real click or key press on the link runs it
(v0.24): a page's script following or clicking the link runs nothing. The
app can't tell who wrote a link, so a space that shows untrusted text
(email, web pages, other people's notes) must not let links from that
text through unchanged; see PROTOCOL.md `space.act`. A page can word the notification its change raises (`notice`, and
`notice_target`, a fragment in the page; `notice: ""` for none) and can be
fixed (`removable: false`: no Remove, no Rename). `examples/spaces/meeting-prep.md` is a
starting file. Spaces need an app that lists `spaces.v1`, and the
viewer tools need `viewer.v1`; an older app is sent neither.

## Editing and zoom in the viewer (v0.20)

**Edit** (the pencil in the viewer header, or ⌘E) turns on editing for
Markdown, plain text, code and HTML source on this Mac. Markdown is edited
as the page: the marks show only on the line the cursor is on, and the file
keeps exactly what was written. Changes save on their own a moment after
typing stops, atomically, keeping line endings, permissions and extended
attributes. If the agent changes the file while there are unsaved edits, a
bar offers **Keep mine** or **Use the agent's**. A save that fails keeps the
text and a copy in `<home>/unsaved/`; reopening the file offers to restore
it. With a gateway that offers `files.edited.v1`, the agent hears which
files were edited with the person's next message.

Images and PDFs zoom with the control at the bottom right, a pinch, or
⌥⌘= / ⌥⌘− / ⌥⌘0; ⌘+ and ⌘− stay text size.

The editor is CodeMirror 6 with Portico's live preview, bundled into
`app/Sources/Portico/Resources/editor.js`, which is committed: building the
app needs no Node. To change the editor, edit `app/Editor/src`, then run
`app/Editor/build.sh` (Node and npm from Homebrew); it runs the editor's
tests and rewrites the bundle, whose first line carries a hash of its
sources. `tests/test_distribution.py` fails if the bundle is out of date.

## Command line

`bin/portico-gateway <command>`, each with `--state` (default
`$PORTICO_HOME` or `~/.portico`):

```sh
bin/portico-gateway status --json      # {"version": 1, "running": true, "pid", "port", "folder", "session",
                                       #  "state", "mode", "started_at", "config_stale"}; exit 0 running, 3 not
bin/portico-gateway stop               # stop the running gateway (its own stop path); exit 3 when none runs
bin/portico-gateway diagnostics on     # (v0.26.4, see Diagnostics) on | off | clear | status [--json]: Diagnostics for the deployment's maintainer agent to look at the conversation view's behaviour. Off unless turned on here. Recordings hold sizes, counts and ids, never text, and stay on this machine.
bin/portico-gateway update --check     # [update] check: exit 0 + version, 1 none, 2 not configured, 4 failed
bin/portico-gateway update             # stop the gateway, run [update] run with its output, exit with its code
bin/portico-gateway config-value brand.name   # one config value, or nothing
bin/portico-gateway config show        # (v0.24) every key, its value in force and [default], [config.toml] or
                                       # [config.local.toml]; --changed, --json; no gateway needed
bin/portico-gateway capture-prompt     # (v0.24) copy Claude Code's prompt to <state>/prompts/ (see The agent's
                                       # system prompt); --out PATH
bin/portico-gateway sessions           # (v0.24) every session, newest first, with its prompt; --json
bin/portico-gateway message "Standup moved" --title Heads-up --notify --space meeting-prep
                                       # (v0.22) leave a message for the open app: a file in <state>/messages/,
                                       # sent within 2 s or on the app's next connect (up to 50 wait)
bin/portico-gateway sessions clear     # (v0.12) forget every earlier session; asks first, --yes skips that;
                                       # refuses while a gateway runs ("Stop the gateway first.") and in
                                       # multiple presentation; the transcripts on disk stay
```

The export commands write the repo's generated files and take `--out`
instead of `--state`: `export-config-doc` (v0.24, `CONFIGURATION.md` and
`config.example.toml`), `export-schema` and `export-examples`.

`status --json` is the supported way for other tools to see that the app
holds a live session in a folder; the lock and ledger files in the state
directory are internal. Keys whose value is unknown are left out.

## Diagnostics

Diagnostics for the deployment's maintainer agent to look at the conversation view's behaviour. Off unless turned on here. Recordings hold sizes, counts and ids, never text, and stay on this machine.

From v0.37 the person turns it on and off in Settings → Gateway ("Record diagnostics"), where the record's size is shown and can be saved as one file or deleted; the commands below do the same and the two agree. Turning it off keeps what was recorded. The app keeps the folder under 200 MB by removing the oldest recordings first.

"Capture app state" (the same Settings section, and Help → Capture App State, ⌃⌥⌘D, which work when part of the window does not) saves one folder under `diagnostics/captures/<UTC time>/` and posts a notification with the time to tell whoever is helping. It works with recording off. `state.json` holds each window's class, size and flags, the classes of what holds the keyboard, and what the app is showing (the chat's number, the Board, the link to the gateway); `sample.txt` is a one-second sample of the app's process: its call stacks and the libraries it has loaded, with their paths; the home folder and the user's name in it read `~`. No window title, typed text or path of a file the person works on is written. A deployment adds its own part with `[diagnostics] capture_command` in the config: the gateway runs it with `PORTICO_CAPTURE_DIR` set to the capture's folder and thirty seconds to finish. "Save a copy…" makes one zip of the whole folder in Downloads, `portico-diagnostics-<date>.zip`. A trace past 40 MB is set aside as `trace.1.log`, replacing the one before.

While it is on, the app writes the scroll trace (`diagnostics/trace.log`) and, per chat, a recording (`diagnostics/recordings/<chat>-<stamp>.jsonl`). A recording holds the conversation's shape (each entry's kind and size metrics), the geometry (window, column, viewer, sidebar, text scale), the inputs (wheel, keys, jumps, scroll phases) and the gateway's events as sizes. It never holds message text, file names, paths, URLs, titles or image content.

Since v0.36.4 the trace also says where each press of the mouse landed and what held the keyboard, for a part of the window that stops answering: one line per press and release (`click down`, `click up`, `click right`) and per key press (`keydown`), with the window's class and flags (key, main, a sheet, a modal window, child windows), the position, the class names of the view hit and the views it sits in, the class of what holds the keyboard, the app's other windows over that point, and what the window was showing (the chat's number and state, the Board, a window page, the sidebar, the link to the gateway). Beside them are the conversation's own lines: `state chat=N <state>`, `turn chat=N started turn=T` and `turn chat=N finished turn=T outcome=<outcome>`. No character typed is written. A release has no line where AppKit follows the mouse itself (a press on one of its own controls, a window drag, a menu): a missing `click up` there is not a symptom. A view's class is named without what it is generic over. In the list of other windows, `!` after a window marks one that takes the mouse itself. Each line's time counts in milliseconds from the app's start; the line `clock start=<time>`, written each time the file is opened, says when that was in UTC to the millisecond (`2026-12-29T16:31:02.123Z`), and the gateway's log lines begin with the time in the same form, so the two can be set side by side.

Since v0.38 a press that lands on the window's root view (`hit=` is the window's content view: nothing in the window took the press) says more on its `click down` line, to tell apart the three things that do that. `enabled=true|false|unknown` is whether the shown conversation's transcript was enabled when it was last drawn (`unknown` when it has not been drawn). `under=` lists every view under the point, front to back, found by the views' frames and without asking any of them whether it takes the press, at most 12 and then `+N` for the rest: each as `Class(a=<alpha>,hid=<hidden>,f=<x>:<y>:<width>:<height>)`, the frame in the window's coordinates; a hidden view is named and not looked into; `none` when no view is there. `model=` holds, with commas between them, `focus:` (the chat in Focus), `kept:` (the chats that return to Focus when shown, joined by `+`), `boardFocus:` (the Board began the Focus), `spaceViewer:`, `drop:` (a drop highlight is up), `quickOpen:`, `callout:` (`none`, `history` or `files`), `app:` (an app fills the shown chat's viewer) and `renewing:` (the shown chat's session is being renewed). A press that lands on a view of its own, and every release, has none of the three. Beside them, always: `layout sidebar=… viewer=… focused=… fit=… screen=…` each time the sidebar, the viewer column, Focus, the viewer's fit (`reading`, `canvas`, `space`) or the window's screen changes, a changed part written `old>new`, the screen as `<width>x<height>@<scale>+<x>+<y>`; and `disappear chat=N` when a conversation leaves the window (`open chat=N` is when it comes). All of it is class names, numbers and flags: no text, title, path or address.

```sh
bin/portico-gateway diagnostics on       # create <home>/diagnostics/ (0700) with the switch file and a README;
                                         # the app notices within a few seconds, no relaunch
bin/portico-gateway diagnostics off      # stop recording; what was recorded is kept (v0.37: before, this deleted it)
bin/portico-gateway diagnostics clear    # delete the whole directory, recordings included; if recording was on it
                                         # stays on, on a new record; exit 1, naming what it could not delete
bin/portico-gateway diagnostics status   # on or off, and the files with their sizes; --json for programs;
                                         # exit 0 on, 3 off
```

`<home>` is the state directory (`$PORTICO_HOME`, else the folder the checkout's `.portico-home` names, else `~/.portico`). The replay writes its evaluation under the `diagnostics/` the recording sits in; for a recording copied elsewhere, under `$PORTICO_HOME`'s, else the checkout's `.portico-home`'s. It never makes `diagnostics/`; with no home to use it fails with one line: set `PORTICO_HOME` to the app's home.

First, on a new build, a baseline and the phase spike:

1. `bin/portico-gateway diagnostics on`
2. Open a short chat, scroll a little, quit.
3. Replay that recording (step 3 below). The baseline must be `verdict: green`.
4. `swift test --filter ScrollPhaseSpikeTests` from `app/`, and post its `PHASE-SPIKE` and `ENVELOPE-SPIKE` lines.

To replay a failure:

1. `bin/portico-gateway diagnostics on`
2. Work until it fails, or reproduce it.
3. From the app checkout, replay the recording:
   `PORTICO_REPLAY=<home>/diagnostics/recordings/<file>.jsonl swift test -c release --filter 'DiagnosticsReplayTests/testReplayRecordingFromEnvironment$'`
   Keep the trailing `$`: the filter is a regular expression, and without it the test that skips when `PORTICO_REPLAY` is unset runs too.
   It first prints the steps and about how long they take; run a long recording in the background. Every segment (each time the chat was opened) replays in order; `PORTICO_REPLAY_SEGMENT=<n>` replays segment `n` only.
4. Post the verdict line and the text of `<home>/diagnostics/evaluations/<file>.txt` (the test prints it too). The first line is the verdict: `red` (a violation reproduced), `green` (none did), or `inconclusive (<reasons>)` (no wheel moved the view though it had room: the harness, not the app, on this Mac; a scrolled-up place not restored, a key step did not move the view, the text scale was not applied, the envelope's phases did not fire, or more than a tenth of the steps' inputs were skipped).
   The test's pass or fail is not the verdict: an `inconclusive` run can still fail it (a harness whose wheels moved nothing lists its `wheelMoves`). Read the first line, not the exit code.
5. After pulling a fix, run step 3 again on the same recording.
6. `bin/portico-gateway diagnostics off`, then `bin/portico-gateway diagnostics clear` to delete the record

The evaluation holds counts and ids only: the verdict, the app and macOS versions, whether scroll phases fire and move, whether the envelope's phases fired around each gesture run, the text scale and whether it was applied, any half-written last line dropped (`truncated`), the segments and steps, the keys stepped and how many moved, the recorded event kinds the replay skipped, the entries by kind, a histogram of row heights, the violations (`alternation`, `wheelMoves`, `rowsInView`, `pastEnd`, `estimateDrift`) per segment and per rule, each with its `segment.step` (the first 20 listed), and the failing window's steps with each input's fields and each row's recorded metrics.

The replay starts each segment where the recording did (at the bottom, or scrolled up with the same row at the top) in a view of the recorded height, and draws at the recorded text scale. A line wheel is sent as that many lines of the view's line height. A trackpad gesture is fed at its recorded spacing, inside a zero-delta began/ended pair of phased wheels (the envelope) so the view treats it as the person scrolling.

Since v0.29 the transcript's rows are on a list that keeps each row's height, and the diagnostics read that list. The replay itself is unchanged. What changed for a reader of a trace, a recording or an evaluation:

- **Scroll phases.** A recording's `phase` events come from the scroll view's own live-scroll notices and the wheels over the transcript, and are the ones v0.28.2 recorded for the same wheels: `interacting` while the person scrolls (a trackpad gesture, the scroll bar's knob, a plain wheel while it scrolls), `decelerating` during a gesture's momentum, `idle` otherwise, with one `idle` at the open. v0.29 never writes `tracking` or `animating`. What that parity rests on: synthesized wheels only. `TranscriptPhaseParityTests` passed on a copy of v0.28.2 (39e62e6) with the test harness adapted to that version (1 test, 0 failures, 2026-11-25) and passes on this build; a real trackpad gesture has not been compared between the two.
- **The trace's `read` line** is written after each move or change, with `offset`, `content`, `visible`, `width`, `atBottom`, `scrolling`, `marked` and `memoryAtBottom`. `target`, `edge` and `viewID` (SwiftUI's scroll position) are gone. The `position` line is gone.
- **The trace's `row` lines** name the rows drawn in view: `in` when a row's view comes into view, `height` when it changes height while in view, `out` when it leaves. A row not in view is not listed. A row's height is measured once for its content, width and text scale, so a `height` line for a row whose content did not change, at an unchanged width, is a fault. (A row whose own view changed it is not one: a tool row opened. A picture loading is not a change: its thumbnail takes the picture's size from the file's header before it loads; only a file whose header cannot be read starts at the fixed placeholder and may change when it loads.)
- **A `settled` line** (`settled chat=… rows=… width=… ms=…`) is written when the rows not yet shown have all been measured after an open or at a new width, with how long that took. A conversation short enough to be measured as it opens writes none.
- **While rows are being measured** (until the `settled` line) the document's height and the view's offset in it change together though nothing on screen moves: rows above the view take their measured heights and the view is put back on its row. In a trace, `read` lines there show `offset` and `content` moving with no input.
- **The `wheelMoves` invariant** counts what a wheel moved against a row that is on screen in the reading before it and the reading after, when the document's height changed between the two (so rows measured above the view are not taken for the view moving). When the height did not change it compares the offsets, as before.
- **The `blank space under the conversation` log line** is still written when rows exist and none is drawn in view for over a second (the rows counted are those whose views are in the window). Its last field, `position at bottom edge`, now says whether the conversation is following its end; it was SwiftUI's scroll position. The app no longer moves the view when it sees a blank (v0.26.2 sent a view past the end back; v0.26.4 nudged it): the line is the record of whether a blank is still seen.

Two limits. Hosted key replays are not reliable, so a key step that did not move the view makes the verdict inconclusive. A replay runs at about three inputs per second, so a long recording takes minutes.

## Updating

Releases are tags `vX.Y.Z`; `CHANGELOG.md` says what changed, with a "For
plug-in authors" part when the plug-in API or its hooks move.

```sh
bin/update                  # newest release tag: check it out, bin/install (gateway + app), bin/doctor
bin/update --channel main   # follow main instead (fast-forward pull), then the same
```

`bin/update` refuses to run over local changes in the checkout and says
so; move the change into a plug-in, or ask upstream for it. Once the
checkout has moved it stops a gateway still running the old version
(`portico-gateway stop`) and says so; Portico starts the new one. If the
install then fails, it says to fix the error and run `bin/install`.
`bin/doctor` prints the tag or commit the checkout is on.

## The agent's system prompt

Three modes (`system_prompt`), each with an optional `system_prompt_append`
file added after it:

- **`"claude_code"`** (the default; `"default"` means the same): Claude Code's
  own system prompt, which updates with Claude Code: its tool habits, the date
  and the working folder, so the agent behaves as it does in a terminal.
- **`"custom"`** (v0.24): `system_prompt_file`'s text is the whole prompt, for
  a prompt tested over days of use. The file is read at each engine start and
  passed to the engine as a file, so a long prompt is fine; the append text
  and Portico's own lines (the viewer line, and the Main or thread line) come
  after it. A file missing at load is a config error; one that can't be read
  later, or is empty once its notes are left out, is logged, and that session starts with Claude Code's prompt instead
  (never an empty one) and the app's status line says so once.
- **`"none"`** (legacy): the SDK's empty prompt, or the append text alone, as
  every deployment had before v0.10. The gateway logs a note suggesting
  `"custom"`.

A prompt change starts with the next new or renewed session: a running
session keeps the prompt it recorded at its start until it compacts (a change
of the key itself needs a gateway restart, like any key). Put a personal
prompt in `config.local.toml`; delete the `system_prompt` line there to go
back to Claude Code's.

**A starting copy.** `bin/portico-gateway capture-prompt [--out PATH]` runs
one small engine request in a scratch folder with Claude Code's raw request
logging on (`OTEL_LOG_RAW_API_BODIES`), takes the system text from the logged
request, and writes it to `--out` (default
`<state>/prompts/claude-code-<version>.md`), then deletes the logs. The
file's first line records the Claude Code version, the model and the date;
lines naming this computer's folders (the auto-memory location, say) get a
`<!-- machine-specific: … -->` comment before them. Those comments are left
out when the file is used as the prompt, as is the engine's own
`x-anthropic-billing-header:` accounting line, which is never copied. When the
engine's version can't be read, the first line says "version unknown" and no
version is compared later. It costs one small model request
with the deployment's credential, never writes inside this checkout (the text
is Anthropic's), and never overwrites a file. If the engine doesn't log the
request, it says capture isn't possible and changes nothing.

**When Claude Code changes.** With `"custom"`, the gateway compares the
version in the file's first line with the engine's: when they differ,
`bin/doctor` and the gateway log say (once per engine version) "Claude Code's
own prompt may have changed since your custom prompt was copied (vX → vY);
run capture-prompt to compare." A file without that line isn't compared, and
doctor says so.

**What ran.** When a session's engine starts, the gateway records the mode,
the file (or `claude_code`) and the first 8 hex digits of a SHA-256 of the
final prompt text, after Portico's lines (for `claude_code`, of the text
Portico adds, since Claude Code's own is built inside the engine). It goes in
the session's record and the gateway log; `bin/portico-gateway sessions`
lists it, so "that week felt better" can be lined up with what actually ran.

Either way the folder's `CLAUDE.md`, skills and hooks still load through
`setting_sources`; they are not part of the system prompt. Session titles
keep their own prompt.

## The engine's environment

Started from the app, the gateway inherits launchd's bare PATH
(`/usr/bin:/bin:/usr/sbin:/sbin`), so `npx`, `node`, `uvx` and anything in
Homebrew or `~/.local/bin` would be missing for the agent and its MCP
servers. With `login_shell_path = true` (the default) the gateway asks the
person's login shell (`$SHELL -l -i -c`, 5 s at most) for its PATH and puts
it first, keeping the inherited entries it lacks. If the shell can't be read
it logs one line and keeps the inherited PATH. A `PATH=` line in the env
file goes first of all: the deployment's explicit choice wins. `doctor`
shows where the PATH came from and whether `node`, `npx` and `uvx` resolve.

Every engine started for a person's session has `PORTICO_ATTENDED=1` in its
environment (title generation never does). The Agent SDK marks its engines
as automated (`CLAUDE_CODE_ENTRYPOINT=sdk-py`); a deployment whose start-up
checks skip work when nobody is present can read `PORTICO_ATTENDED` to know
someone is. Portico sets no Claude Code variable of its own.

The same engines have `PORTICO_CHAT` set to the number the app shows for
their session; from v0.37 a thread has its Main session's number. A
deployment that keeps its own session logs can name a log by it
(`echo "$PORTICO_CHAT"` from the agent's shell), so the log's number and
the number the person sees are the same. It is absent outside the app.

## Showing the agent's work

The agent shows files in the viewer, not in another app. The gateway
gives it a `show_in_viewer(path)` tool (in-process, no permission card in
any mode) for a viewable file (HTML, markdown, images, PDF) inside the
session's folder or a configured root, and appends one line to its system
prompt saying so (always last, after the deployment's text). A plain
`open <path>` (or `open <path> <path>`) of such a file in its shell is
not run: the file goes to the viewer and the agent is told it was shown.
URLs, flags, anything chained or globbed, and files outside the folders
run as before. **Open externally** in the viewer's
header still hands the file to its default app.

## The producer endpoint

Anything on the machine can push an artifact into a chat's viewer. The
token is the per-launch one in `~/.portico/token`; the port is in
`~/.portico/ledger.json` (or the `PORTICO_READY` line).

```sh
port=$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' ~/.portico/ledger.json)
curl -s -X POST "http://127.0.0.1:$port/v1/artifact" \
  -H "Authorization: Bearer $(cat ~/.portico/token)" \
  -H "Content-Type: application/json" \
  -d '{"chat": 1, "location": "/tmp/report.md", "title": "Report"}'
```

Answers `201 {"artifact": {...}}` and the file opens in the viewer at once.
`location` is a file path (relative paths resolve against the chat's folder)
or a URL; `title` is optional. `GET /v1/health` on the same port needs no
token and answers `{"epoch": "...", "protocol": 1}`.

## Layout

```
protocol/   PROTOCOL.md (the contract), schema/portico.schema.json, examples/*.json
gateway/    Python package portico_gateway; tests against a fake engine
app/        SwiftPM package Portico; tests decode every protocol example
bin/        install, doctor, update, portico-gateway
            (install's helpers and the default icon: app/Packaging/)
examples/   plugin/: an example plug-in (copy it outside the checkout to use it);
            spend-sample/: a stand-in spend source;
            board-sample/: a stand-in scheduled job, for the Board
docs/       done-when.md: the release checklist and what each test covers
tests/      test_distribution.py: no deployment names in the repo
```

## Tests

```sh
cd gateway && uv run pytest -q                      # model-free, a few seconds
cd app && swift test                                # model-free
cd gateway && uv run pytest ../tests/test_distribution.py -q
cd gateway && PORTICO_LIVE=1 uv run pytest tests/test_live_smoke.py -v   # opt-in, needs a credential
cd gateway && PORTICO_LIVE=1 uv run pytest tests/test_live_*.py -v        # the smoke plus done-when checks 1-5 and 9 live; about five minutes
```

Other commands: `bin/update` (newest release tag, then install; see Updating);
`bin/portico-gateway export-schema` and `export-examples` regenerate
`protocol/` from the gateway's models.
