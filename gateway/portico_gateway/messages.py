"""The Portico protocol, version 1, as Pydantic models.

These models are the source of truth. The JSON Schema under ``protocol/schema``
and the examples under ``protocol/examples`` are exported from here, and the
app's Swift types are tested against every example.

Direction vocabulary: ``client`` is the app (app -> gateway), ``server`` is the
gateway (gateway -> app). ``hello`` and ``files.list`` exist in both directions
with different fields, so each direction has its own discriminated union.
"""

from __future__ import annotations

import json
from datetime import UTC, datetime
from typing import Annotated, Any, Literal, Union

from pydantic import BaseModel, BeforeValidator, ConfigDict, Field, PrivateAttr, TypeAdapter, ValidationError, field_validator, model_validator
from pydantic.json_schema import models_json_schema

PROTOCOL_VERSION = 1

ChatStateWord = Literal["idle", "working", "waiting on you", "stopped"]
Scope = Literal["once", "chat", "always"]
Media = Literal["markdown", "image", "html", "pdf", "text", "url", "other"]
Outcome = Literal["done", "stopped", "error"]
Presentation = Literal["single", "multiple"]
# How the engine decides on tool use: ``default`` asks each time, ``acceptEdits``
# allows file edits, ``auto`` lets the engine's classifier decide.
PermissionMode = Literal["default", "acceptEdits", "auto"]
# What happened to one tool use's permission, drawn on its tool row.
PermissionOutcome = Literal["once", "session", "auto", "declined", "blocked"]
# A deployment service's state (v0.4): ``checking`` until its first check answers.
# v0.17: ``stuck`` is up but not working (a check's exit 75, a status row's
# ``"state": "stuck"``); only an app with ``services.stuck.v1`` is sent it.
ServiceState = Literal["up", "down", "stuck", "checking"]
# How a subagent ended (v0.10).
AgentOutcome = Literal["done", "failed", "stopped"]
# Where one workflow phase stands (v0.10).
PhaseState = Literal["pending", "running", "done", "failed"]
# v0.21: background work that is not an agent.
TaskKind = Literal["shell", "monitor"]
# Where a thread proposal stands (v0.16): ``pending`` until the person starts
# or dismisses it, or Main's session ends (then ``dismissed``).
ProposalState = Literal["pending", "started", "dismissed"]

# v0.10: the client capability an app lists in its ``hello`` when it
# shows subagents and workflows. Only such an app is sent the ``agent.*`` and
# ``workflow.*`` frames and the tool rows of a subagent's own steps.
AGENTS_CAPABILITY = "agents.v1"
# v0.21: the app can show background commands and Monitors (``agent.started.task``) in its tray.
TASKS_CAPABILITY = "tasks.v1"
# v0.30: the capability, on both sides, for the month's spend (``spend.summary``; v0.30.1: ``spend.settings``).
SPEND_CAPABILITY = "spend.v1"
# v0.35: the capability, on both sides, for summarizing while idle (``idle.settings``, ``idle.state``).
IDLE_CAPABILITY = "idle.v1"
# v0.36: the app shows the Board (``board.snapshot``, ``board.task``, ``board.cleared``) and sends ``board.stop``.
BOARD_CAPABILITY = "board.v1"
# v0.38: the app also shows work no conversation owns: a deployment's runs (a ``board.task`` with no
# ``chat``) and its schedule (``board.schedule``), and sends ``board.answer`` and ``board.earlier``.
# An app that lists ``board.v1`` alone is sent no such task and none of those frames.
BOARD2_CAPABILITY = "board.v2"
# v0.36.3: the app knows the ``plugin`` group of ``mcp.servers``; any other app is sent the list without those rows.
MCP_PLUGINS_CAPABILITY = "mcp.plugins.v1"
# v0.37: Settings turns diagnostics on and off, deletes the record and adds to a capture.
DIAGNOSTICS_CAPABILITY = "diagnostics.v1"
# v0.37: the gateway emits ``mcp.signin`` (a card in the conversation when a server needs a
# sign-in) to an app that lists it, and takes ``mcp.signin_dismiss`` and ``mcp.sign_in_cancel``.
MCP_SIGNIN_CAPABILITY = "mcp.signin.v1"

# v0.22: the capability an app lists when it can dock a message from the
# deployment (``deployment.message``) above the message box. Only such an app
# is sent one; with none attached, the gateway keeps them for the next hello.
DEPLOYMENT_MESSAGE_CAPABILITY = "messages.deployment.v1"
# v0.27: the app can draw team knowledge; ``team.*`` goes only to such an app.
TEAM_CAPABILITY = "team.v1"
# v0.25: replayed history (``chat.history`` from the transcript) carries each
# entry's real time, and ``no_time`` where no entry matched; an older gateway
# stamps its replay with the time of the replay.
HISTORY_TIMES_CAPABILITY = "history.times.v1"
# v0.25: a turn that fails on an expired sign-in waits and carries on by itself.
# The gateway sends ``signin.wait`` only to an app that lists it too; the app
# sends ``signin.open`` / ``signin.stop`` / ``signin.code`` only to a gateway that does.
SIGNIN_CAPABILITY = "signin.v1"

# v0.23: the app shows and writes comments in Markdown files (comment format
# v1, protocol/COMMENTS.md). Declared for future use: the comment tools work
# without the app, since they write files.
COMMENTS_CAPABILITY = "comments.v1"

# v0.11 (item 74): the capability, on both sides, for messages typed while
# the agent works. A gateway that lists it queues a ``message.send`` that
# arrives during a turn (``chat.queued``) instead of refusing it, but only
# for an app that lists it too; only such an app is sent ``chat.queue``.
QUEUE_CAPABILITY = "queue.v1"

# v0.16: the capability, on both sides, for threads (more conversations with
# the same agent, opened from Main). A gateway lists it in single
# presentation with ``[threads] max`` above 0; only an app that lists it too
# is sent ``thread.proposal``.
THREADS_CAPABILITY = "threads.v1"
# The most threads a deployment may allow beside Main (``[threads] max``), and
# so the highest slot a thread holds. v0.38.1 (PORT-178): 3, from 2.
THREADS_MAX_CEILING = 3

# v0.28: the person opens a thread themselves (``thread.start`` with no
# ``proposal``) and an unused one is taken away again (``thread.discard``).
# A gateway lists it wherever it lists ``threads.v1``.
THREADS_NEW_CAPABILITY = "threads.new.v1"

# v0.28: ``chat.retitle`` writes a session's name again from its conversation
# ("Name it for me"). A gateway lists it when ``titles = "generated"``.
RETITLE_CAPABILITY = "chat.retitle.v1"

# v0.18 (ruling 20): the capability, on both sides, for MCP Apps. A gateway
# lists it when ``[apps] enabled``; only an app that lists it too is sent the
# ``app.*`` frames (any other app keeps the plain tool rows).
APPS_CAPABILITY = "apps.v1"

# v0.17: the capability an app lists when it can show a service as ``stuck``.
# Any other app is sent a stuck service as ``down`` (its decoder would refuse
# the whole ``services.status`` for a state it does not know).
SERVICES_STUCK_CAPABILITY = "services.stuck.v1"

# v0.19 (spec §8.3-8.4): a gateway lists it when an image attachment goes to
# the agent as an image, and ``user.text`` carries the typed ``text`` with the
# ``attachments`` apart. An older gateway's ``user.text`` has the attachment
# block inside ``text`` and no ``attachments``.
MESSAGES_ATTACHMENTS_CAPABILITY = "messages.attachments.v1"

# v0.19 (spec §4.2): a gateway lists it when it answers ``files.roots.set``
# with the folders a person added to the Files pane (``files.roots``).
FILES_EXTRA_CAPABILITY = "files.extra.v1"

# v0.20 (spec §2.7): a gateway lists it when it takes ``files.edited`` and tells
# the agent, ahead of the person's next message, which files they edited.
FILES_EDITED_CAPABILITY = "files.edited.v1"


class ProtocolError(Exception):
    """A frame the gateway cannot accept; ``code`` goes out as ``error.code``."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(f"{code}: {message}")
        self.code = code
        self.message = message


# --- building blocks ---------------------------------------------------------


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class Brand(Strict):
    name: str
    agent_name: str
    accent: str | None = None
    icon: str | None = None
    # v0.7: an image (absolute path) the toolbar shows in place of the mark
    # and the name, e.g. the deployment's lockup.
    header_image: str | None = None
    # v0.26.7: the image for the light appearance, when the one above only
    # reads on a dark window (a white lockup). Without it, header_image is
    # drawn in both.
    header_image_light: str | None = None
    # v0.20.1: the deployment's version, which the About panel shows, and the
    # panel's text under it ({app_version} and {built} are filled in by the app).
    version: str | None = None
    about: str | None = None


class Action(Strict):
    label: str
    text: str


class Root(Strict):
    name: str
    path: str
    # v0.19 (``files.extra.v1``): a folder the person added (not the deployment's),
    # and one that is not a directory (any more); ``files.list`` on it is ``files.not_found``.
    extra: bool = False
    missing: bool = False


class ThreadInfo(Strict):
    """What makes a chat a thread (v0.16): opened from Main (``parent``) for ``brief``.

    ``label`` is "Thread 1" to "Thread 3"; ``slot`` is its number, the key
    that switches to it (a closed thread's slot is used again); ``files``
    are the paths it started with; ``opened_at`` when it was started.
    ``brief`` is empty for a thread the person opened themselves (v0.28):
    nothing was sent to it, and it takes nothing from Main.
    """

    label: str
    slot: int = Field(ge=1, le=THREADS_MAX_CEILING)
    parent: int
    brief: str
    files: list[str] = []
    opened_at: str


class ChatSummary(Strict):
    chat: int
    folder: str
    alias: str | None = None
    state: ChatStateWord
    created: str
    # Session facts (v0.2). ``title`` is the first line of the first message
    # until something better is known; ``ended`` is set when the session was
    # renewed; ``logged`` says whether its log step finished cleanly (absent
    # when none ran); ``parent`` is the session this one followed.
    title: str | None = None
    ended: str | None = None
    logged: bool | None = None
    parent: int | None = None
    # v0.37: the number to show for this session, when it is not ``chat``: the deployment's
    # ``[sessions] next_number`` as printed when the session started, or for a thread its
    # parent's. Two chats may show one number; ``chat`` alone addresses a chat.
    session_number: int | None = None
    compactions: int = 0
    # v0.35: a share of the model's whole context window (before, of the room left
    # before the next summary); ``context_compact_percent`` is where summarizing
    # happens on the same scale, absent when it is off or not known.
    context_percent: float | None = None
    context_compact_percent: float | None = None
    mode: PermissionMode | None = None
    # v0.4: when the session was last logged (``session.log`` or a renewal's
    # log step that finished cleanly), and whether it has work since that
    # the deployment could log (computed by the gateway; false when the
    # deployment has no log step).
    logged_at: str | None = None
    unlogged: bool = False
    # v0.35: when the earliest work since the last log (or ever) happened, whether
    # or not the deployment can log; absent with no work since.
    work_since: str | None = None
    # v0.6: when a turn last finished in the session (any outcome), so the
    # app can say how long ago the agent last answered.
    last_reply: str | None = None
    # v0.16: set on a thread; absent on Main and every other chat. An app
    # without ``threads.v1`` ignores it and sees threads as chats.
    thread: ThreadInfo | None = None


class Service(Strict):
    """One of the deployment's services (v0.4), as its check last found it.

    ``since`` is when the current state began (ISO 8601 UTC); ``detail`` one
    line for the menu; ``can_restart`` whether the deployment gave it a
    ``restart`` command.
    """

    id: str
    name: str
    state: ServiceState
    detail: str | None = None
    since: str | None = None
    can_restart: bool = False
    # v0.26.6: the service's own web page, when the deployment gave one.
    view: str | None = None


class Permission(Strict):
    tool: str
    summary: str
    input: dict[str, Any]


class Option(Strict):
    label: str
    description: str
    # v0.16: the option's preview, as the engine's question tool sends it
    # (Markdown); absent when the option has none.
    preview: str | None = None


class Question(Strict):
    question: str
    header: str
    options: list[Option]
    multi_select: bool = False
    # v0.38: more about the question, shown beneath it. Only a run's question has one (the
    # card ``board.answer`` puts in a conversation); it reaches only an app with ``board.v2``.
    detail: str | None = None


class FormField(Strict):
    key: str
    label: str
    kind: Literal["text", "choice", "toggle"]
    options: list[str] | None = None


class Artifact(Strict):
    id: str
    kind: Literal["file", "url"]
    location: str
    media: Media
    title: str
    source: Literal["tool", "text", "producer"]
    open: bool
    # v0.12: the id of the space this file is (a file in the spaces folder); the app switches to it.
    space: str | None = None


class Entry(Strict):
    name: str
    dir: bool
    size: int | None = None


class Hit(Strict):
    """One search result: ``path`` is relative to the searched root."""

    path: str
    snippet: str | None = None


class QueuedMessage(Strict):
    """A message the person sent during a turn, held by the gateway until it goes (v0.11).

    ``id`` is the ``message.send`` request's ``id`` (one the gateway made
    up when the request had none); ``text`` and ``attachments`` are as sent.
    """

    id: str
    text: str
    attachments: list[str] = []


# --- envelope ----------------------------------------------------------------


class Envelope(Strict):
    """Every message: ``type``, optional ``chat``/``id``/``seq``, and ``ts``."""

    type: str
    chat: int | None = None
    id: str | None = None
    seq: int | None = None
    ts: str


# --- app -> gateway (client) -------------------------------------------------


class HelloClient(Envelope):
    type: Literal["hello"] = "hello"
    protocol: Literal[1] = PROTOCOL_VERSION
    app_version: str
    # v0.10: what this app can show beyond protocol 1's first version, e.g.
    # ``agents.v1``. Absent from an older app, which is sent nothing it
    # did not declare.
    capabilities: list[str] | None = None


class ChatNew(Envelope):
    type: Literal["chat.new"] = "chat.new"
    folder: str


class ChatOpen(Envelope):
    type: Literal["chat.open"] = "chat.open"
    chat: int
    since: int | None = None


class ChatStop(Envelope):
    type: Literal["chat.stop"] = "chat.stop"
    chat: int


class ChatAlias(Envelope):
    type: Literal["chat.alias"] = "chat.alias"
    chat: int
    alias: str | None = None


class ChatRetitle(Envelope):
    """v0.28 (``chat.retitle.v1``): write the session's name again from its conversation so far.

    The new name replaces the title and clears an alias the person typed;
    answered with ``chat.list``. ``titles.unavailable`` when no name can be
    written (titles are not generated here, nothing was said since this
    launch, or the call failed): the name stays as it was.
    """

    type: Literal["chat.retitle"] = "chat.retitle"
    chat: int


class ChatRemove(Envelope):
    type: Literal["chat.remove"] = "chat.remove"
    chat: int


class MessageSend(Envelope):
    type: Literal["message.send"] = "message.send"
    chat: int
    text: str
    attachments: list[str] = []


class ChatUnqueue(Envelope):
    """Take a queued message (``id``, as ``chat.queued`` named it) off the queue before it goes (v0.11).

    Answered with the ``chat.queue`` that follows, or ``error
    code=chat.not_queued`` when it has already gone to the agent (or was
    never queued). An edit is this, then a new ``message.send``.
    """

    type: Literal["chat.unqueue"] = "chat.unqueue"
    chat: int
    id: str


class SessionMode(Envelope):
    """Change the session's permission mode; answered with ``chat.state`` carrying ``mode``."""

    type: Literal["session.mode"] = "session.mode"
    chat: int
    mode: PermissionMode


class ModelSet(Envelope):
    """v0.15: switch the model for this session and the ones after it (``models.v1``).

    ``value`` is a ``ModelChoice.value`` from ``models``; ``"default"`` or
    ``null`` is the deployment's default. Answered by ``models`` carrying the
    request's ``id`` and the new ``current``, or by ``error``: ``chat.busy``
    while a reply runs, ``model.unknown`` for a value the list lacks.
    """

    type: Literal["model.set"] = "model.set"
    chat: int
    value: str | None = None


class ThreadStart(Envelope):
    """v0.16: start the thread a proposal on Main (``chat``) describes (``threads.v1``).

    ``close`` names an open thread to close first when two are open (the
    limit card's Close and start). Starting does not change which chat is Main.

    v0.28 (``threads.new.v1``): without a ``proposal`` the person opens the
    thread themselves. It starts empty: no brief, no first message, nothing
    of Main's conversation.
    """

    type: Literal["thread.start"] = "thread.start"
    chat: int
    proposal: str | None = None
    close: int | None = None


class ThreadDiscard(Envelope):
    """v0.28 (``threads.new.v1``): take away the open thread ``chat``, which nothing was sent to.

    It leaves the list and its slot, with no log step and no entry in
    History; answered with ``chat.list``. ``thread.used`` when something was
    sent to it: that thread closes with ``thread.close``.
    """

    type: Literal["thread.discard"] = "thread.discard"
    chat: int


class ThreadDismiss(Envelope):
    """v0.16: "Not now" on a proposal on Main (``chat``); its record reads "Not started"."""

    type: Literal["thread.dismiss"] = "thread.dismiss"
    chat: int
    proposal: str


class ThreadClose(Envelope):
    """v0.16: close the thread ``chat``: its log step, then it ends into History.

    ``log`` false skips the log step (the thread ends ``logged: false``): the
    app's "Close without logging" after a close whose log step cannot start.
    """

    type: Literal["thread.close"] = "thread.close"
    chat: int
    log: bool = True


# --- MCP servers in Settings (v0.18 §3.1, ``mcp.v1``) ---------------------------
#
# Requests from the app (an older app never sends them), each answered with
# ``mcp.servers`` carrying the request's ``id``, or ``error`` with the ``id``.


class DiagnosticsGet(Envelope):
    """v0.37: whether diagnostics is recording and how much is kept; answered with ``diagnostics.state``."""

    type: Literal["diagnostics.get"] = "diagnostics.get"


class DiagnosticsSet(Envelope):
    """v0.37: turn recording on or off. Off keeps what was recorded."""

    type: Literal["diagnostics.set"] = "diagnostics.set"
    on: bool


class DiagnosticsDelete(Envelope):
    """v0.37: delete everything recorded. Recording stays on if it was, on a new record."""

    type: Literal["diagnostics.delete"] = "diagnostics.delete"


class DiagnosticsCapture(Envelope):
    """v0.37: the app has written the capture called ``capture``; run the deployment's capture command for it."""

    type: Literal["diagnostics.capture"] = "diagnostics.capture"
    capture: str = Field(min_length=1, max_length=80, pattern=r"^[A-Za-z0-9][A-Za-z0-9._-]*$")


class McpList(Envelope):
    """v0.18: the servers as Settings shows them."""

    type: Literal["mcp.list"] = "mcp.list"


class McpToggle(Envelope):
    """v0.18: turn a server off (``enabled`` false) or on again, for Settings' folder; from the next engine start."""

    type: Literal["mcp.toggle"] = "mcp.toggle"
    name: str
    enabled: bool


class McpReconnect(Envelope):
    """v0.18: reconnect a server in every live engine on Settings' folder."""

    type: Literal["mcp.reconnect"] = "mcp.reconnect"
    name: str


class McpRemove(Envelope):
    """v0.18: remove a user or local server (``claude mcp remove``); the app asks first."""

    type: Literal["mcp.remove"] = "mcp.remove"
    name: str


class McpAdd(Envelope):
    """v0.18: add a server (``claude mcp add``): by a web address (``url``) or a program on this Mac (``command``).

    ``where`` is ``user`` (All your projects) or ``local`` (this agent only).
    """

    type: Literal["mcp.add"] = "mcp.add"
    name: str
    transport: Literal["http", "stdio"]
    url: str | None = None
    command: str | None = None
    where: Literal["user", "local"]


class McpSignIn(Envelope):
    """v0.18: sign in to a server (``claude mcp login``): answered at once, then a fresh ``mcp.servers`` (no id) when done."""

    type: Literal["mcp.sign_in"] = "mcp.sign_in"
    name: str


class McpSignInCancel(Envelope):
    """v0.37: stop a sign-in that is waiting on the browser. Answered with ``mcp.servers``."""

    type: Literal["mcp.sign_in_cancel"] = "mcp.sign_in_cancel"
    name: str


class McpSigninDismiss(Envelope):
    """v0.37: the person dismissed the sign-in card ``card``. Answered by the card's last ``mcp.signin``."""

    type: Literal["mcp.signin_dismiss"] = "mcp.signin_dismiss"
    card: str


class McpSignOut(Envelope):
    """v0.18: sign out of a server (``claude mcp logout``)."""

    type: Literal["mcp.sign_out"] = "mcp.sign_out"
    name: str


class McpToolPolicy(Envelope):
    """v0.18: whether one tool runs without asking (``allow``) or asks first (``ask``); ``null`` is back to the default."""

    type: Literal["mcp.tool_policy"] = "mcp.tool_policy"
    server: str
    tool: str
    policy: Literal["allow", "ask"] | None = None


# --- plugins in Settings (v0.18 §3, ``plugins.v1``) -----------------------------
#
# Requests from the app (an older app never sends them). ``plugin`` is the
# plugin's id as the CLI prints it (``name@marketplace``); ``id`` stays the
# request's id. The list and every change are answered with ``plugins.state``;
# details and options with their own frame; a refusal or failure with
# ``error`` carrying the id.


class PluginsList(Envelope):
    """v0.18: the installed plugins and the marketplaces; ``available`` true adds what the marketplaces offer."""

    type: Literal["plugins.list"] = "plugins.list"
    available: bool = False


class PluginsSetEnabled(Envelope):
    """v0.18: turn a plugin on or off (``claude plugin enable|disable <id> --scope <its scope>``)."""

    type: Literal["plugins.set_enabled"] = "plugins.set_enabled"
    plugin: str
    enabled: bool


class PluginsInstall(Envelope):
    """v0.18: install a plugin (``claude plugin install <id> --json``); one that installs by running a command is refused."""

    type: Literal["plugins.install"] = "plugins.install"
    plugin: str


class PluginsUninstall(Envelope):
    """v0.18: uninstall a plugin (``claude plugin uninstall <id> --scope <its scope>``); the app asks first."""

    type: Literal["plugins.uninstall"] = "plugins.uninstall"
    plugin: str


class PluginsUpdate(Envelope):
    """v0.18: update a plugin to its marketplace's version (``claude plugin update <id>``)."""

    type: Literal["plugins.update"] = "plugins.update"
    plugin: str


class PluginsMarketplaceAdd(Envelope):
    """v0.18: add a marketplace (``claude plugin marketplace add <source>``): owner/repo, a git address or a path."""

    type: Literal["plugins.marketplace_add"] = "plugins.marketplace_add"
    source: str


class PluginsMarketplaceUpdate(Envelope):
    """v0.18: check a marketplace for updates (``claude plugin marketplace update <name>``)."""

    type: Literal["plugins.marketplace_update"] = "plugins.marketplace_update"
    name: str


class PluginsDetailsRequest(Envelope):
    """v0.18: a plugin's inventory as text (``claude plugin details <id>``)."""

    type: Literal["plugins.details"] = "plugins.details"
    plugin: str


class PluginsOptionsRequest(Envelope):
    """v0.18: a plugin's options (``claude plugin configure <id> --json``)."""

    type: Literal["plugins.options"] = "plugins.options"
    plugin: str


class PluginsConfigure(Envelope):
    """v0.18: save option values (only the changed ones), piped to ``claude plugin configure <id> --values-stdin``."""

    type: Literal["plugins.configure"] = "plugins.configure"
    plugin: str
    values: dict[str, str]


# --- MCP Apps (v0.18 §2, ``apps.v1``) ------------------------------------------
#
# From the page of an app card, sent by the app on its behalf. ``tool_use_id``
# names the card (the agent's call that opened it). ``app.call_tool`` is
# answered with ``app.call_result`` carrying its ``id``; ``app.message`` and
# ``app.reload`` with an ``error`` carrying the ``id`` when refused.


class AppCallTool(Envelope):
    """v0.18: the page asks to run ``tool`` on its own server (a bare name means that server's)."""

    type: Literal["app.call_tool"] = "app.call_tool"
    chat: int
    tool_use_id: str
    tool: str
    arguments: dict[str, Any] = {}


class AppMessage(Envelope):
    """v0.18: the page's ``ui/message``: sent as the person's message, labelled ``via`` the app."""

    type: Literal["app.message"] = "app.message"
    chat: int
    tool_use_id: str
    text: str


class AppContext(Envelope):
    """v0.18: the page's ``ui/update-model-context``: kept (latest only) and put before the person's next message."""

    type: Literal["app.context"] = "app.context"
    chat: int
    tool_use_id: str
    text: str


class AppReload(Envelope):
    """v0.18: read the page again (starting the chat's engine if needed); answered ``app.open`` then ``app.result``."""

    type: Literal["app.reload"] = "app.reload"
    chat: int
    tool_use_id: str


class TurnStop(Envelope):
    type: Literal["turn.stop"] = "turn.stop"
    chat: int


class ViewerSettings(Envelope):
    """v0.12: the person's two viewer switches; sent after ``hello`` and when either changes. Not chat-scoped."""

    type: Literal["viewer.settings"] = "viewer.settings"
    can_see: bool
    check_html: bool


class SpendSettings(Envelope):
    """v0.30.1: whether the person's Spend switch is on; sent after ``hello`` and when it changes. Answered by nothing."""

    type: Literal["spend.settings"] = "spend.settings"
    enabled: bool


class BoardStop(Envelope):
    """v0.36 (``board.v1``): the person stops work on the Board.

    ``task`` is a task's ``id`` from ``board.task``. With ``agent`` (an
    agent's ``id`` on that task) only that agent is stopped, and whatever it
    started; without it, every agent on the task that has not ended. The
    answer is the ``board.task`` frames that follow as the engine reports
    each end. Errors: ``board.unknown`` (no such task, or no such agent on
    it), ``board.not_running`` (nothing there is still running),
    ``board.stop_failed`` (the engine refused; the message says why).
    """

    type: Literal["board.stop"] = "board.stop"
    task: str
    agent: str | None = None


class BoardAnswer(Envelope):
    """v0.38 (``board.v2``): the person will answer a run's question, in a new thread or in Main.

    ``task`` is a run's task whose row has ``can_answer``. The gateway puts
    the question in that conversation as a question card; the row then names
    it in ``asked_in``. Errors: ``board.unknown`` (no such task),
    ``board.no_question`` (it has no question, or its question is already in
    a conversation), ``thread.limit`` (``thread`` with no thread free; nothing
    is opened), ``threads.off`` (``thread`` where the deployment has no threads).
    """

    type: Literal["board.answer"] = "board.answer"
    task: str
    where: Literal["thread", "main"]


class BoardEarlier(Envelope):
    """v0.38 (``board.v2``): ask for one page of the runs that have left the Board, newest first.

    ``cursor`` is the one the last ``board.history`` gave, sent back as it
    came, for the page after that one; without it the page starts at the
    newest. Answered by ``board.history`` with this ``id``.
    """

    type: Literal["board.earlier"] = "board.earlier"
    cursor: str | None = Field(default=None, max_length=200)


class IdleSettings(Envelope):
    """v0.35: the person's switch for summarizing long conversations while idle. Answered by ``idle.state``."""

    type: Literal["idle.settings"] = "idle.settings"
    enabled: bool


class SpaceRefresh(Envelope):
    """v0.12: run the deployment's refresh for a space; ``id`` is the space's id. Answered by ``spaces.list`` or ``error``."""

    type: Literal["space.refresh"] = "space.refresh"
    id: str


class SpaceAct(Envelope):
    """v0.22: run the deployment's ``[spaces] act`` for a space; ``id`` is the space's id.

    ``action`` and ``item`` (optional) match ``[A-Za-z0-9._:-]{1,128}``. Answered by
    ``spaces.list`` once the command has finished, or by ``error`` (``space.act_failed``,
    ``space.no_act``, ``space.not_found``, ``protocol.invalid``).
    """

    type: Literal["space.act"] = "space.act"
    id: str
    action: str
    item: str | None = None


class SpaceRename(Envelope):
    """v0.12: set a space's title (written into its front matter); ``id`` is the space's id."""

    type: Literal["space.rename"] = "space.rename"
    id: str
    title: str


class SpaceRemove(Envelope):
    """v0.12: move a space's file to the Trash and run the deployment's remove; ``id`` is the space's id."""

    type: Literal["space.remove"] = "space.remove"
    id: str


class ViewerImage(Strict):
    data: str  # base64 PNG
    media_type: Literal["image/png", "image/jpeg"]


class ViewerResult(Envelope):
    """v0.12: the app's answer to a ``viewer.act``."""

    type: Literal["viewer.result"] = "viewer.result"
    id: str
    ok: bool
    text: str
    image: ViewerImage | None = None
    error: str | None = None


class CardAnswer(Envelope):
    type: Literal["card.answer"] = "card.answer"
    chat: int
    id: str
    answer: dict[str, Any]
    scope: Scope | None = None
    note: str | None = None


class FilesListRequest(Envelope):
    type: Literal["files.list"] = "files.list"
    root: str
    path: str = ""


class FilesRootsSet(Envelope):
    """v0.19 (``files.extra.v1``): the folders this connection adds to the Files pane; replaces the last list."""

    type: Literal["files.roots.set"] = "files.roots.set"
    paths: list[str] = []


class FilesEdited(Envelope):
    """v0.20 (``files.edited.v1``): the person saved ``path`` in the viewer's editor; no reply.

    The agent hears of it in a note ahead of the person's next message.
    """

    type: Literal["files.edited"] = "files.edited"
    chat: int
    path: str


class ArtifactOpened(Envelope):
    type: Literal["artifact.opened"] = "artifact.opened"
    chat: int
    artifact_id: str


class SessionRenew(Envelope):
    """End the session ``chat`` and start the next one in the same folder.

    With ``log`` the gateway first runs the deployment's log step in the
    ending session and waits for it. Answered with ``session.renewed``.
    """

    type: Literal["session.renew"] = "session.renew"
    chat: int
    log: bool = True


class SessionLog(Envelope):
    """Run the deployment's log step in the live session ``chat`` without ending it (v0.4).

    Answered with ``session.logged`` then ``chat.list``.
    """

    type: Literal["session.log"] = "session.log"
    chat: int


class ServiceRestart(Envelope):
    """Run a service's ``restart`` command, then check it again (v0.4).

    Answered by the ``services.status`` that follows. v0.8: refused with
    ``services.busy`` while a ``services.restart_all`` runs.
    """

    type: Literal["service.restart"] = "service.restart"
    service: str


class ServicesRestartAll(Envelope):
    """Restart all the deployment's services with its one restart command (v0.8).

    Only when ``hello.capabilities`` has ``services.restart_all``. No
    ``services.status`` goes out while it runs; the one read after the
    restart is the answer. A restart that fails also answers, after that
    status, with ``error code=services.restart_failed`` carrying the
    request's ``id``.
    """

    type: Literal["services.restart_all"] = "services.restart_all"


class UpdateCheck(Envelope):
    """Run the deployment's update check now (v0.35.2), not at its next six-hourly turn.

    Only when ``hello.capabilities`` has ``update.check``. Answered by
    ``update.checked`` with the request's ``id``, or ``error
    code=update.check_failed`` when the check failed.
    """

    type: Literal["update.check"] = "update.check"


class SessionsClear(Envelope):
    """Forget the ended sessions, keeping the live one (v0.11, single presentation only).

    Only when ``hello.capabilities`` has ``sessions.clear``. Only Portico's
    list is cleared: the engine's transcripts on disk stay, and the numbers
    are never handed out again. Answered with ``chat.list``; refused with
    ``sessions.not_single`` in multiple presentation.
    """

    type: Literal["sessions.clear"] = "sessions.clear"


class FilesSearch(Envelope):
    """Search names and text under a root; answered with ``files.results``."""

    type: Literal["files.search"] = "files.search"
    root: str
    query: str


class SigninOpen(Envelope):
    """v0.25 (``signin.v1``): the card's Open sign-in page: run the kind's ``open`` command."""

    type: Literal["signin.open"] = "signin.open"
    chat: int


class SigninStop(Envelope):
    """v0.25 (``signin.v1``): Don't wait: stop waiting; the turn stays ended."""

    type: Literal["signin.stop"] = "signin.stop"
    chat: int


class SigninCode(Envelope):
    """v0.25 (``signin.v1``): a code the person pasted from the browser, for the running sign-in command's input."""

    type: Literal["signin.code"] = "signin.code"
    chat: int
    code: str


class GatewayStop(Envelope):
    """Stop the gateway: interrupt every running turn, run ``on_stop``, exit.

    Distinct from quitting the app, which only detaches.
    """

    type: Literal["gateway.stop"] = "gateway.stop"


# --- gateway -> app (server) -------------------------------------------------


class ViewerDefaults(Strict):
    """v0.12: the deployment's viewer settings (config ``[viewer]``), sent in ``hello``."""

    agent_can_see: bool = True
    agent_checks_html: bool = True
    act_hosts: list[str] = []
    # v0.17: how a front-matter Properties block first opens, until the person folds or unfolds one.
    properties: Literal["folded", "open"] = "folded"


class Person(Strict):
    """v0.23: the person using the app, by real name (config ``[person] name``, or a plug-in)."""

    name: str


class Voice(Strict):
    """v0.24: the deployment's voice settings for the app (config ``[voice]``)."""

    # Settings shows the Read aloud switch when true; the person's on/off stays in the app.
    read_aloud: bool = False


# v0.25: the key of the Read aloud Labs item (the app draws its controls for it).
READ_ALOUD_LAB = "voice.read_aloud"
# v0.26 (PORT-23): ElevenLabs voices for Read aloud; listed after Read aloud and only with it.
ELEVENLABS_LAB = "voice.elevenlabs"


class LabItem(Strict):
    """v0.25: one row in the app's Settings › Labs (``hello.labs``).

    ``tag`` is ``preview`` for a feature built into the app and not yet
    released, ``local`` for one this machine's plug-in added. ``source``
    says where it was turned on: ``config.toml``, ``config.local.toml`` or
    ``plugin:<module>``. ``home`` is the Settings tab it moves to when
    released, when known (``voice``, ``general``...).
    """

    key: str
    title: str
    detail: str
    tag: Literal["preview", "local"]
    source: str
    home: str | None = None


class HelloServer(Envelope):
    type: Literal["hello"] = "hello"
    protocol: Literal[1] = PROTOCOL_VERSION
    gateway_version: str
    epoch: str
    brand: Brand
    actions: list[Action] = []
    roots: list[Root] = []
    commands: list[str] = []
    capabilities: list[str] = []
    # How the app presents chats: one live session at a time, or a list.
    presentation: Presentation = "single"
    # Whether renewing can log the ending session first.
    can_log: bool = False
    # The config file changed after the gateway started; restart to apply.
    config_stale: bool = False
    # The deployment has an update command (``portico-gateway update`` runs it).
    can_update: bool = False
    # Where a new session works when the person has not chosen a folder.
    default_folder: str | None = None
    # The mode a new session starts in (config ``permission_mode``), so the
    # start screen shows the mode the session will really run in (v0.3).
    permission_mode: PermissionMode | None = None
    # v0.11: the Files pane leaves out the session's own folder (the
    # ``chat`` root); it still resolves (config ``[files] hide_session_folder``).
    hide_session_folder: bool = False
    # v0.19: the deployment fixes "Works in" (config ``[sessions] lock_folder``).
    lock_folder: bool = False
    # v0.19: host suffix to site name for link chips (config ``[links] sites``).
    link_sites: dict[str, str] = {}
    # v0.12: the deployment's viewer defaults; the app uses them until the
    # person changes a switch. Absent from an older gateway.
    viewer_defaults: ViewerDefaults | None = None
    # v0.16: how many threads may be open beside Main (config ``[threads] max``),
    # sent with ``threads.v1``; absent otherwise. The app's limit card follows it.
    threads_max: int | None = None
    # v0.23: the person's real name, written as the author of their comments.
    # Absent: the app uses the computer's full user name.
    person: Person | None = None
    # v0.24: config ``[voice]``; absent from an older gateway.
    voice: Voice | None = None
    # v0.25: the Labs items (built-in Preview features the config turned on,
    # then plug-ins' Local items). Absent when there are none, and from an older gateway.
    labs: list[LabItem] | None = None
    # v0.27: the deployment has team knowledge. Absent when it has none, and from an older gateway.
    team: TeamHello | None = None


class ChatList(Envelope):
    type: Literal["chat.list"] = "chat.list"
    chats: list[ChatSummary] = []
    # v0.11: the number the next new session will have, so the welcome
    # names it ("Session 42") before it exists. Absent from an older gateway.
    next_chat: int | None = None
    # v0.37: the number the next new session will show, when the deployment gave one at
    # start; ``next_chat`` is then only the identity it will get.
    next_session: int | None = None


class ChatState(Envelope):
    type: Literal["chat.state"] = "chat.state"
    chat: int
    state: ChatStateWord
    mode: PermissionMode | None = None
    # v0.4: ``ChatSummary.unlogged`` as of this state. The gateway sets it on
    # every ``chat.state`` it sends, so the app learns of new unlogged work
    # when a turn finishes (``chat.state idle``) without waiting for a
    # ``chat.list``. Absent from a gateway before v0.4.
    unlogged: bool | None = None
    # v0.35: ``ChatSummary.work_since`` as of this state, beside ``unlogged``.
    work_since: str | None = None


class ChatLive(Envelope):
    type: Literal["chat.live"] = "chat.live"
    chat: int


class TurnStarted(Envelope):
    type: Literal["turn.started"] = "turn.started"
    chat: int
    turn: int


class UserText(Envelope):
    """What the person sent to start a turn (v0.19: as typed, with ``attachments`` apart).

    Live, right after ``turn.started`` (stamped, in the ring), and in a
    transcript replay (``chat.history``, unstamped): one rendering path
    for the person's words whichever way the conversation arrives.
    """

    type: Literal["user.text"] = "user.text"
    chat: int
    turn: int
    text: str
    # v0.18 (ruling 27): a message an MCP app sent (``app.message``) carries the
    # app's server title; the transcript shows "via <title>". Absent otherwise.
    via: str | None = None
    # v0.19 (spec §8.4, ``messages.attachments.v1``): the attached files' paths;
    # ``text`` is then what the person typed, without the "Attached files:" block.
    attachments: list[str] = []
    # v0.25 (``history.times.v1``): true on a replayed message no transcript
    # entry gave a time to (its ``ts`` is then the replay's); never on a live one.
    no_time: bool | None = None


class TextDelta(Envelope):
    type: Literal["text.delta"] = "text.delta"
    chat: int
    turn: int
    text: str
    # v0.25 (``history.times.v1``): as ``UserText.no_time``.
    no_time: bool | None = None


class ToolStarted(Envelope):
    type: Literal["tool.started"] = "tool.started"
    chat: int
    turn: int
    tool_use_id: str
    tool: str
    summary: str
    input: dict[str, Any] = {}
    # v0.10: set when a subagent made the call (``agent.started``'s ``id``);
    # sent only to an app that declared ``agents.v1``.
    agent_id: str | None = None


class ToolFinished(Envelope):
    type: Literal["tool.finished"] = "tool.finished"
    chat: int
    turn: int
    tool_use_id: str
    ok: bool
    summary: str = ""
    permission: PermissionOutcome | None = None
    note: str | None = None
    # v0.10: as on ``tool.started``.
    agent_id: str | None = None
    # v0.16: on an answered ``AskUserQuestion`` row, what the person chose
    # ({<question text>: <label> | [labels]}); absent on a decline.
    answers: dict[str, str | list[str]] | None = None
    # v0.18 (§2.6.1): the engine's ``tool_use_result`` for this call, live only.
    # Private: never on the wire, never in the schema; MCP Apps read it.
    _raw_result: dict[str, Any] | None = PrivateAttr(default=None)

    @property
    def raw_result(self) -> dict[str, Any] | None:
        return self._raw_result

    def with_raw_result(self, raw: dict[str, Any] | None) -> ToolFinished:
        """``self`` carrying ``raw`` (set in place; returned for chaining)."""
        self._raw_result = raw
        return self


class TurnFinished(Envelope):
    type: Literal["turn.finished"] = "turn.finished"
    chat: int
    turn: int
    outcome: Outcome
    # v0.25: why the turn ended, when the gateway knows a reason the app words
    # (``signin.expired``: the sign-in ran out). Absent otherwise, and from an older gateway.
    reason: str | None = None
    # The engine's error detail for the turn (``engine.error_detail``): the
    # gateway reads it to recognise a sign-in error. Never sent, never logged.
    _error_detail: list[str] = PrivateAttr(default_factory=list)
    # The part of it the engine's own error message carried (review M1).
    _assistant_detail: list[str] = PrivateAttr(default_factory=list)
    # v0.36.2: the words of the hook that blocked the turn's message, when one did
    # ("" when it gave none). The gateway says them in the conversation. Never sent.
    _blocked: str | None = PrivateAttr(default=None)

    @property
    def blocked(self) -> str | None:
        return self._blocked

    def with_blocked(self, words: str) -> TurnFinished:
        """``self`` as a turn whose message a hook blocked: an error, carrying the hook's words (set in place)."""
        self.outcome = "error"
        self._blocked = words
        return self

    @property
    def error_detail(self) -> list[str]:
        return list(self._error_detail)

    @property
    def assistant_detail(self) -> list[str]:
        return list(self._assistant_detail)

    def with_error_detail(self, detail: list[str], assistant: list[str] | None = None) -> TurnFinished:
        """``self`` carrying ``detail`` and its ``assistant`` part (set in place; returned for chaining)."""
        self._error_detail = list(detail)
        self._assistant_detail = list(assistant or [])
        return self


class SigninWait(Envelope):
    """v0.25 §4.5 (``signin.v1``): a turn ended on an expired sign-in and the gateway waits for it, or stopped waiting.

    ``state`` is ``waiting`` (the card shows), ``current`` (signed in again:
    the turn carries on) or ``stopped`` (Don't wait, a new message, or the
    chat stopped). ``title`` and ``body`` word the card; ``can_open`` says
    whether Open sign-in page has a command to run. ``url`` and ``code`` are
    the sign-in command's link and one-time code, once it printed them, for
    Trouble signing in?; ``wants_code`` says the command reads a code pasted
    from the browser (``signin.code``). Not kept in the ring.
    """

    type: Literal["signin.wait"] = "signin.wait"
    chat: int
    turn: int
    state: Literal["waiting", "current", "stopped"]
    kind: Literal["aws-sso", "claude"]
    title: str
    body: str
    can_open: bool
    started: str
    url: str | None = None
    code: str | None = None
    wants_code: bool = False


class CardAsk(Envelope):
    type: Literal["card.ask"] = "card.ask"
    chat: int
    id: str
    kind: Literal["permission", "question", "form"]
    title: str
    permission: Permission | None = None
    questions: list[Question] | None = None
    form: list[FormField] | None = None
    tool_use_id: str | None = None
    # A permission card: what "Allow for this session" would cover, in words
    # (v0.3). The app shows it under the buttons; absent, it says something general.
    scope_note: str | None = None


class CardAnswered(Envelope):
    """The card ``id`` was answered (``card.answer`` accepted); it is closed.

    Stamped and kept in the ring, so a replay that carries the ``card.ask``
    also carries its closing and the app does not pin the card again.
    """

    type: Literal["card.answered"] = "card.answered"
    chat: int
    id: str
    tool_use_id: str | None = None
    outcome: PermissionOutcome | None = None
    note: str | None = None


class CardCancel(Envelope):
    type: Literal["card.cancel"] = "card.cancel"
    chat: int
    id: str
    reason: str | None = None


class ArtifactCreated(Envelope):
    type: Literal["artifact.created"] = "artifact.created"
    chat: int
    artifact: Artifact


class FilesList(Envelope):
    type: Literal["files.list"] = "files.list"
    root: str
    path: str
    entries: list[Entry] = []


class FilesRoots(Envelope):
    """v0.19: the roots this connection has: the deployment's, then the person's added folders in order."""

    type: Literal["files.roots"] = "files.roots"
    roots: list[Root] = []


class StatusSet(Envelope):
    type: Literal["status.set"] = "status.set"
    text: str


class ContextUsage(Envelope):
    """How full the model's whole context window is, after each turn and (v0.35.4) when restored at start.

    v0.35: ``percent`` is of the whole window (absent when the window is not
    known); ``compact_percent`` is where summarizing happens on that scale
    (absent when it is off or not known).
    """

    type: Literal["context.usage"] = "context.usage"
    chat: int
    percent: float | None = None
    compact_percent: float | None = None
    model: str | None = None
    model_name: str | None = None


def _amount(value: Any) -> float:
    """A JSON number, as a float: never a boolean, a string, or a number too large to hold."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError("must be a number")
    try:
        return float(value)
    except OverflowError:
        raise ValueError("is too large") from None


def _instant(value: Any) -> str:
    """An ISO 8601 instant with its offset, kept as UTC to the second (``2026-11-30T12:00:00Z``)."""
    if not isinstance(value, str):
        raise ValueError("must be a string: an ISO 8601 instant with its offset")
    try:
        at = datetime.fromisoformat(value)
    except ValueError:
        raise ValueError("must be an ISO 8601 instant with its offset, such as 2026-11-30T12:00:00Z") from None
    if at.tzinfo is None:
        raise ValueError("must say its offset (Z, or +00:00)")
    try:
        return at.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    except (OverflowError, ValueError):
        raise ValueError("is out of range") from None


Dollars = Annotated[float, BeforeValidator(_amount), Field(ge=0, allow_inf_nan=False)]


class SpendModelRow(Strict):
    """v0.30.1: one model's share of the month, as the source worked it out."""

    name: str = Field(min_length=1, max_length=100)
    tokens: int = Field(strict=True, ge=0, le=2**53)
    dollars: Dollars


class SpendReport(Strict):
    """v0.30.1: the body of ``POST /v1/spend``: the month's spend, as a deployment's own source worked it out.

    The gateway checks the shape (every number finite and not negative) and
    does no arithmetic on it: ``total`` is not compared with ``models``.
    ``thresholds`` is none, one or two monthly dollar amounts, the lower
    first. ``note`` is a short line saying what the prices are. ``as_of`` is
    the instant the source worked this out.
    """

    month: str = Field(pattern=r"^\d{4}-(0[1-9]|1[0-2])$")
    total: Dollars
    today: Dollars
    models: list[SpendModelRow] = Field(default=[], max_length=50)
    thresholds: list[Dollars] = Field(default=[], max_length=2)
    note: str | None = Field(default=None, max_length=200)
    as_of: Annotated[str, BeforeValidator(_instant)]

    @field_validator("thresholds")
    @classmethod
    def _lower_first(cls, value: list[float]) -> list[float]:
        if value != sorted(value):
            raise ValueError("the lower threshold comes first")
        return value


class SpendSummary(Envelope):
    """v0.30.1 (``spend.v1``): the month's spend as the deployment's source last handed it over.

    Sent after ``hello`` and after each accepted ``POST /v1/spend``.
    ``reported`` false: no source has posted since this gateway started, and
    the other fields are at their defaults. Otherwise they are the accepted
    body's, unchanged. A reading, not history: no ``seq``.
    """

    type: Literal["spend.summary"] = "spend.summary"
    reported: bool
    month: str | None = None
    total: float = 0
    today: float = 0
    models: list[SpendModelRow] = []
    thresholds: list[float] = []
    note: str | None = None
    as_of: str | None = None


# ``run`` (v0.38): a deployment's run outside a conversation; sent only to an app with ``board.v2``.
BoardAgentKind = Literal["agent", "shell", "monitor", "workflow", "run"]
BoardAgentState = Literal["needs_you", "working", "done", "failed", "stopped", "ended"]
BoardTaskState = Literal["needs_you", "working", "finished"]
BoardOutcome = Literal["done", "failed", "stopped", "ended"]


class BoardAgentRow(Strict):
    """One agent or process on a task (v0.36).

    ``kind``: ``agent`` (a subagent), ``shell`` (a background command),
    ``monitor``, ``workflow`` (an agent of a workflow), or ``run`` (v0.38: a
    deployment's run, the one row on its task). ``state`` is
    observed: ``working``; ``needs_you`` while a card of its own is open;
    then one end: ``done``, ``failed`` (``reason`` says why, in a few words),
    ``stopped`` (the person stopped it, or closed its conversation) or
    ``ended`` (it ended without the person: its engine closed or crashed,
    the gateway restarted, or the engine stopped it by itself). ``started``
    and ``ended`` are ISO 8601 UTC. ``description`` and ``step`` are labels
    from the agent or the engine. ``model`` only when the engine named it;
    ``agent_type`` is the engine's name for a subagent's type. ``parent``
    is the ``id`` of the agent on this task that started it. ``can_stop``:
    ``board.stop`` with this ``agent`` would be accepted.
    """

    id: str
    kind: BoardAgentKind
    description: str
    state: BoardAgentState
    started: str
    ended: str | None = None
    agent_type: str | None = None
    step: str | None = None
    model: str | None = None
    parent: str | None = None
    reason: str | None = None
    can_stop: bool = False
    # v0.37: on an ``ended`` one, why, where the gateway saw it: ``restart`` (the gateway was
    # stopping or had restarted) or ``engine`` (its conversation's engine went away by itself).
    ended_why: Literal["restart", "engine"] | None = None


class BoardTaskRow(Strict):
    """One task on the Board (v0.36): a piece of work a conversation handed off.

    ``chat`` is the conversation that owns it (Main or a thread); ``thread``
    is that thread's number, absent for Main (it stays after the thread
    closes, when ``chat`` no longer says); ``owner_closed`` when that conversation has ended (its number may be in
    use again by a newer thread). ``state``: ``needs_you`` while any agent on
    it has a card open, else ``working`` while any has not ended, else
    ``finished`` with ``outcome`` (``failed`` if any agent failed, else
    ``stopped`` if the person stopped any, else ``ended``, else ``done``).
    ``line`` is one line of what is happening: what is asked, the latest
    step, or why it failed. ``asks`` are the open cards' ids, to be answered
    in the conversation. ``counts`` has the number of agents in each state
    (states with none are left out); ``models`` the models named.

    v0.38 (``board.v2``): a task with no ``chat`` is a **run**, work a
    deployment started outside any conversation. It has one agent, of kind
    ``run``; it is ``working`` while the gateway finds its process alive and
    ``finished`` when it does not, whatever the run reported. ``owner`` is
    the name of the agent it runs as, ``job`` the scheduled job it is a run
    of, and ``when`` that job's schedule in the deployment's words; all
    three are labels. While it asks, ``line`` is the question and ``detail``
    its longer text; ``can_answer`` says the question is in no conversation
    yet (``board.answer`` puts it in one) and ``asked_in`` names the
    conversation it is in once it is. A run's question is never among
    ``asks``. ``can_stop``: ``board.stop`` for this task would be accepted
    (a run only; a conversation's work is stopped by its agents' own
    ``can_stop``).
    """

    id: str
    chat: int | None = None
    name: str
    state: BoardTaskState
    started: str
    thread: int | None = None
    owner_closed: bool = False
    outcome: BoardOutcome | None = None
    ended: str | None = None
    # v0.37: with ``outcome`` ``ended``, why, as on an agent; absent when it was not seen.
    ended_why: Literal["restart", "engine"] | None = None
    line: str | None = None
    asks: list[str] = []
    counts: dict[str, int] = {}
    models: list[str] = []
    agents: list[BoardAgentRow] = []
    # v0.38, a run's (see above).
    owner: str | None = None
    job: str | None = None
    when: str | None = None
    detail: str | None = None
    can_answer: bool = False
    asked_in: int | None = None
    can_stop: bool = False


class BoardSnapshot(Envelope):
    """v0.36 (``board.v1``): every task on the Board, after ``hello`` and whenever the whole list is sent again.

    It replaces what the app holds. ``view`` is the view a deployment opens
    first (``tasks`` or ``agents``). Not stamped: a reading, not history.
    """

    type: Literal["board.snapshot"] = "board.snapshot"
    tasks: list[BoardTaskRow] = []
    view: Literal["tasks", "agents"] = "tasks"


class BoardTaskChanged(Envelope):
    """v0.36 (``board.v1``): one task as it stands now, whole; a task the app has not seen is new."""

    type: Literal["board.task"] = "board.task"
    task: BoardTaskRow


class BoardCleared(Envelope):
    """v0.36 (``board.v1``): these tasks left the Board (the person began a new Main session)."""

    type: Literal["board.cleared"] = "board.cleared"
    tasks: list[str] = []


class BoardJobRow(Strict):
    """v0.38: one piece of scheduled work, as the deployment described it.

    ``next_run`` is an ISO 8601 UTC instant, ``when`` the deployment's own
    words for the schedule ("Weekdays 7:00 AM"); a job has at least one of
    them. Every field is a label: the gateway runs nothing from this list.
    """

    id: str
    name: str
    owner: str
    next_run: str | None = None
    when: str | None = None


class BoardSchedule(Envelope):
    """v0.38 (``board.v2``): the scheduled work waiting to run, whole; it replaces what the app holds.

    Sent after ``board.snapshot`` and whenever the list changes. A job with a
    run on the Board now is left out until that run leaves. Soonest first,
    then the jobs with no ``next_run``, by name. Not stamped: a reading.
    """

    type: Literal["board.schedule"] = "board.schedule"
    jobs: list[BoardJobRow] = []


class BoardEarlierRow(Strict):
    """v0.38: one finished run that has left the Board. ``reason`` is why it failed, in a few words."""

    id: str
    name: str
    owner: str
    outcome: BoardOutcome
    reason: str | None = None
    started: str
    ended: str


class BoardHistory(Envelope):
    """v0.38 (``board.v2``): one page of earlier runs, newest first, in answer to ``board.earlier`` (with its ``id``).

    ``more``: there are older ones; ``cursor`` is then present, and
    ``board.earlier`` with it asks for the page after this one. The cursor
    is the gateway's own: an app sends it back and reads nothing from it
    (two runs may have ended in the same second, so a time would not say
    where a page ended).
    """

    type: Literal["board.history"] = "board.history"
    runs: list[BoardEarlierRow] = []
    more: bool = False
    cursor: str | None = None


# --- v0.38: what a deployment reports of its scheduled work and its runs (HTTP bodies) ---

# An id a deployment chooses for a job, a run or a question: 1 to 100 plain characters, the first a letter or a digit.
ReportId = Annotated[str, Field(pattern=r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")]
# A name shown on a card, as given.
ReportLabel = Annotated[str, Field(min_length=1, max_length=120)]
# A line of what is happening, or why a run failed: the Board shows its first line, shortened.
ReportLine = Annotated[str, Field(max_length=2000)]
# The most jobs one schedule holds.
SCHEDULE_LIMIT = 200


class JobReport(Strict):
    """v0.38: one scheduled job in the body of ``PUT /v1/board/schedule``.

    ``next_run`` is the instant it next runs (ISO 8601 with its offset, kept
    as UTC to the second); ``when`` is the schedule in the deployment's own
    words. At least one of the two.
    """

    id: ReportId
    name: ReportLabel
    owner: ReportLabel
    next_run: Annotated[str, BeforeValidator(_instant)] | None = None
    when: ReportLabel | None = None

    @model_validator(mode="after")
    def _a_time_or_words(self) -> JobReport:
        if self.next_run is None and self.when is None:
            raise ValueError("a job needs a time or words: next_run or when")
        return self


class ScheduleReport(Strict):
    """v0.38: the body of ``PUT /v1/board/schedule``: every scheduled job the deployment wants shown, each id once."""

    jobs: list[JobReport] = Field(max_length=SCHEDULE_LIMIT)

    @field_validator("jobs")
    @classmethod
    def _each_id_once(cls, value: list[JobReport]) -> list[JobReport]:
        if len({job.id for job in value}) != len(value):
            raise ValueError("each job id may appear once")
        return value


class RunAsk(Strict):
    """v0.38: a question a run asks the person. ``options`` are answers to offer; the person may always type another."""

    id: ReportId
    title: ReportLabel
    detail: str | None = Field(default=None, max_length=2000)
    options: list[ReportLabel] = Field(default=[], max_length=4)


class RunReport(Strict):
    """v0.38: the body of ``POST /v1/board/run``: what a deployment says of one run.

    The first report of a ``run`` carries ``pid`` (the process that is the
    run, alive for the whole of it), ``name`` and ``owner``, and may name its
    ``job``. Later ones carry what changed: ``line`` (what it is doing),
    ``outcome`` with ``reason`` (how it is about to end, said before it
    exits), ``ask`` (a question for the person). Every field is a label.
    None of them moves the card: the gateway reads the process's start time
    itself and decides every state by looking at that process.
    """

    run: ReportId
    name: ReportLabel | None = None
    owner: ReportLabel | None = None
    pid: int | None = Field(default=None, strict=True, ge=1, le=2**31 - 1)
    job: ReportId | None = None
    line: ReportLine | None = None
    outcome: Literal["done", "failed"] | None = None
    reason: ReportLine | None = None
    ask: RunAsk | None = None


class RunAnswerRequest(Strict):
    """v0.38: the body of ``POST /v1/board/run/answer``: a run asks whether its question ``ask`` has been answered."""

    run: ReportId
    ask: ReportId


class IdleState(Envelope):
    """v0.35 (``idle.v1``): whether long conversations are summarized while idle.

    Sent after ``hello``, after each ``idle.settings`` and when the setting
    changes outside the app. ``problem`` is one line for the person: the
    switch could not be saved, and ``enabled`` is how it still stands.
    """

    type: Literal["idle.state"] = "idle.state"
    enabled: bool
    problem: str | None = None


class ChatCompacted(Envelope):
    """The engine summarized earlier conversation: to make room (``auto``), because the person
    asked (``manual``), or, v0.35, while the conversation was idle (``idle``)."""

    type: Literal["chat.compacted"] = "chat.compacted"
    chat: int
    trigger: Literal["auto", "manual", "idle"]


class SessionRenewed(Envelope):
    """The session ``ended`` was closed and ``next`` is the live one now."""

    type: Literal["session.renewed"] = "session.renewed"
    ended: ChatSummary
    next: ChatSummary


class SessionLogged(Envelope):
    """The log step ``session.log`` asked for has run; ``chat`` is the session's summary now (v0.4)."""

    type: Literal["session.logged"] = "session.logged"
    chat: ChatSummary  # type: ignore[assignment]


class ServicesStatus(Envelope):
    """Every deployment service and its state, down ones first (v0.4)."""

    type: Literal["services.status"] = "services.status"
    services: list[Service] = []


class FilesResults(Envelope):
    type: Literal["files.results"] = "files.results"
    root: str
    query: str
    hits: list[Hit] = []


class NoticeFile(BaseModel):
    """A file a ``chat.notice`` names (v0.31): what to call it and where it is."""

    title: str
    location: str


class ChatNotice(Envelope):
    """A quiet line in the conversation from the gateway, e.g. an unknown command."""

    type: Literal["chat.notice"] = "chat.notice"
    chat: int
    text: str
    # v0.19: what the notice is about, when the app may treat it apart
    # (``attachment.not_image``); absent for a plain line.
    kind: str | None = None
    # v0.31: the files the line names, in the order ``text`` names them, so
    # the app can make each name a link that opens it in the viewer. With
    # ``kind`` ``files.created``: the documents the turn made. Absent on
    # every other notice; an older app shows ``text`` alone.
    files: list[NoticeFile] | None = None


class ChatQueued(Envelope):
    """The answer to a ``message.send`` that arrived during a turn or the log step (v0.11).

    The message is held, not refused: ``id`` is the request's (the queued
    message's id from now on). Only to an app that declared ``queue.v1``;
    an older app still gets ``error code=chat.busy``.
    """

    type: Literal["chat.queued"] = "chat.queued"
    chat: int
    id: str


class ChatQueue(Envelope):
    """The messages a chat holds for the agent, oldest first, after every change (v0.11).

    Sent when one is queued, unqueued, or goes to the agent, and after
    ``chat.live`` on every ``chat.open`` (an empty list too), so a
    reconnecting app sees what is still waiting. Not in the ring: the list
    as it stands replaces whatever the app had.

    ``returned`` (v0.11, Larry 10-30): messages taken out of the queue by
    ``turn.stop``, oldest first, for the app to put back in the composer
    (text and attachments) to send again or delete. Absent otherwise.
    """

    type: Literal["chat.queue"] = "chat.queue"
    chat: int
    items: list[QueuedMessage] = []
    returned: list[QueuedMessage] | None = None


class ThreadProposal(Envelope):
    """v0.16: a thread Main's agent proposed (``open_thread``), and where it stands.

    ``chat`` is Main's; ``proposal`` the proposal's id; ``tool_use_id`` the
    ``open_thread`` tool row the card is drawn in place of. ``thread`` is the
    chat it started, once ``state`` is ``started``. A state frame like
    ``chat.queue``: not in the ring, sent on every change and after
    ``chat.live`` on every ``chat.open``. Only to an app with ``threads.v1``.
    """

    type: Literal["thread.proposal"] = "thread.proposal"
    chat: int
    proposal: str
    tool_use_id: str | None = None
    brief: str
    files: list[str] = []
    state: ProposalState
    thread: int | None = None


class ConfigStale(Envelope):
    """The config file changed after the gateway started; restart the gateway to apply it."""

    type: Literal["config.stale"] = "config.stale"


class UpdateAvailable(Envelope):
    """The deployment's update check found a newer version."""

    type: Literal["update.available"] = "update.available"
    version: str


class UpdateChecked(Envelope):
    """An ``update.check`` finished (v0.35.2): the newer version, or no ``version`` when there is none."""

    type: Literal["update.checked"] = "update.checked"
    version: str | None = None


# --- team knowledge (v0.27, ``team.v1``) --------------------------------------
#
# The deployment makes every identifier here (``rev``, a share's ``id``, a
# conflict's ``id``, an arrival's ``id``); the app hands them back unread.


class TeamHello(Strict):
    """``hello.team``: the deployment has team knowledge. Absent, the app shows none of it."""

    label: str
    folder: str
    intervals: list[int]


class TeamPerson(Strict):
    """``name`` is the display name; ``short`` is what the strip uses. The app never shortens a name."""

    name: str
    short: str


class TeamShare(Strict):
    """One share: who, which files (names in ``waiting``, paths in ``latest``), and the note that came with it."""

    id: str
    by: TeamPerson
    files: list[str]
    note: str | None = None


class TeamLatest(Strict):
    """The last arrival the agent can now use. One line in the conversation per ``id``."""

    id: str
    kind: Literal["new", "changed"]
    at: str
    summary: str
    files: list[str]
    shares: list[TeamShare] | None = None
    by: list[TeamPerson] | None = None


class TeamSince(Strict):
    """``since``: for ``pending`` the earliest change not yet sent; for ``paused`` when the pause began."""

    since: str


class TeamMine(Strict):
    path: str
    at: str


class TeamConflict(Strict):
    """Two versions: the row's ``path`` holds the team's, ``mine.path`` the person's saved one."""

    id: str
    mine: TeamMine


class TeamFile(Strict):
    """One file under an agreement on this Mac. Each fact stands alone; the app derives the one mark."""

    path: str
    direction: Literal["in", "out"]
    rev: str
    shared_by: TeamPerson
    shared_at: str
    changed_by: TeamPerson | None = None
    changed_at: str | None = None
    unread: bool = False
    pending: TeamSince | None = None
    paused: TeamSince | None = None
    sent_at: str | None = None
    conflict: TeamConflict | None = None
    summary: str | None = None


class TeamState(Envelope):
    """Everything the app draws for team knowledge, in one snapshot (``team.v1``).

    Sent after ``hello`` and whenever anything in it changes; each replaces
    the last. A reading, not history: no ``seq``.
    """

    type: Literal["team.state"] = "team.state"
    reach: Literal["ok", "unreachable", "refused", "never"]
    reach_reason: str | None = None
    last_ok_at: str | None = None
    next_check_at: str
    interval_minutes: int
    waiting: list[TeamShare] = []
    getting: list[str] | None = None
    latest: TeamLatest | None = None
    files: list[TeamFile] = []


class TeamFailure(Strict):
    """What a request could not do: a file (``path``) or a share (``share``), and one plain line."""

    path: str | None = None
    share: str | None = None
    reason: str


class TeamResult(Envelope):
    """The outcome of a ``team.*`` request, by its ``id``. ``ok`` only when all of it was done.

    The same ``id`` sent again is answered with the first outcome and nothing is repeated.
    """

    type: Literal["team.result"] = "team.result"
    ok: bool
    reason: str | None = None
    failed: list[TeamFailure] | None = None


class TeamFinding(Strict):
    id: str
    path: str
    text: str
    location: str


class TeamShareDraft(Envelope):
    """The check for personal material on a share being prepared. Each replaces the last for its ``id``.

    With ``chat`` the gateway started it (the person asked in that
    conversation) and the app draws a card there instead of the dialog.
    """

    type: Literal["team.share.draft"] = "team.share.draft"
    rev: str
    paths: list[str]
    note: str | None = None
    checking: bool
    # The check could not finish: one plain line. The dialog then offers Share anyway.
    check_error: str | None = None
    findings: list[TeamFinding] = []


TeamShareCardState = Literal["draft", "shared", "cancelled"]


class TeamShareCard(Envelope):
    """v0.28: a share the agent started in a conversation because the person asked there, and where it stands.

    ``chat`` is that conversation; ``share`` the draft's id (the
    ``team.share.draft`` with the same ``id`` carries the check, and
    ``team.share.send`` / ``team.share.cancel`` answer by it);
    ``tool_use_id`` the ``share_with_team`` tool row the card is drawn in
    place of. ``state`` is ``draft`` until the person presses Share
    (``shared``, with ``at``) or Cancel (``cancelled``). A state frame like
    ``thread.proposal``: not in the ring, kept in the index, sent on every
    change and after ``chat.live`` on every ``chat.open``, so the card reads
    the same after a restart and after a file stops syncing. Only to an app
    with ``team.v1``.
    """

    type: Literal["team.share.card"] = "team.share.card"
    chat: int
    share: str
    tool_use_id: str | None = None
    paths: list[str]
    note: str | None = None
    state: TeamShareCardState
    at: str | None = None


class TeamGet(Envelope):
    """Get and accept these shares, by the ids the person was shown."""

    type: Literal["team.get"] = "team.get"
    shares: list[str]


class TeamCheck(Envelope):
    """Check now."""

    type: Literal["team.check"] = "team.check"


class TeamIntervalSet(Envelope):
    """Set how often the check runs: one of ``hello.team.intervals``. Kept across restarts."""

    type: Literal["team.interval.set"] = "team.interval.set"
    minutes: int


class TeamSeen(Envelope):
    """The person opened this version of the file. No result."""

    type: Literal["team.seen"] = "team.seen"
    path: str
    rev: str


class TeamSendNow(Envelope):
    """Send these files' pending changes at once."""

    type: Literal["team.send_now"] = "team.send_now"
    paths: list[str]


class TeamSendingSet(Envelope):
    """Pause or resume sending for these files."""

    type: Literal["team.sending.set"] = "team.sending.set"
    paths: list[str]
    paused: bool


class TeamStop(Envelope):
    """Stop syncing these files on this Mac."""

    type: Literal["team.stop"] = "team.stop"
    paths: list[str]


class TeamResolve(Envelope):
    """Choose between two versions: the person's (``mine``) or the team's (``team``)."""

    type: Literal["team.resolve"] = "team.resolve"
    path: str
    conflict: str
    use: Literal["mine", "team"]


class TeamSharePrepare(Envelope):
    """The person chose Share on these files. Nothing is sent to the team. ``id`` names the draft."""

    type: Literal["team.share.prepare"] = "team.share.prepare"
    paths: list[str]


class TeamShareSend(Envelope):
    """The person pressed Share on the draft ``id`` at ``rev``. Only now does anything reach the team."""

    type: Literal["team.share.send"] = "team.share.send"
    rev: str
    note: str | None = None
    remove: list[str] = []
    # Share anyway: the person saw ``check_error`` and chose to share without the check.
    unchecked: bool | None = None


class TeamShareCancel(Envelope):
    """The draft ``id`` was closed. Nothing is shared and no file was changed."""

    type: Literal["team.share.cancel"] = "team.share.cancel"


class AgentCommand(Strict):
    """One of the agent's slash commands or skills (v0.11 item 66), for the composer's list.

    ``name`` has no ``/`` (``standup``, ``acme:review``); ``description`` is
    one line (its first sentence); ``source`` is where the engine says it
    comes from (``user``, ``project``, a plug-in's name), when it says.
    """

    name: str
    description: str = ""
    source: str | None = None


class ChatCommands(Envelope):
    """The agent's commands and skills in ``folder``, for slash completion (v0.11 item 66).

    Sent with ``chat`` after that chat's engine starts; sent without it on
    connect, from the list the gateway kept for the folder, so the welcome
    has one before any engine runs. A reading, not history: no ``seq``.
    """

    type: Literal["chat.commands"] = "chat.commands"
    folder: str
    commands: list[AgentCommand] = []


class ModelChoice(Strict):
    """v0.15: one entry of the engine's model list, the CLI's ``/model`` list.

    ``value`` is what ``model.set`` sends back (``opus``, ``sonnet``,
    ``claude-fable-5-1[1m]``, ``default``); ``display_name`` and
    ``description`` are the engine's own words. ``resolved_model`` (11-02)
    is the model id the entry runs (the engine's ``resolvedModel``), so the
    app can name what Default resolves to; absent when the engine did not
    say, and an older app ignores it.
    """

    value: str
    display_name: str
    description: str = ""
    resolved_model: str | None = None


class Models(Envelope):
    """v0.15: the models the session can switch to and the one it runs on (``models.v1``).

    Sent after ``hello`` for each live session (from the list the gateway
    kept), after each engine start, and after a switch (with the
    ``model.set`` request's ``id``). ``current`` is the model this session
    runs on: its running engine's, else the stored choice it will start on;
    absent (``null``) is the deployment's default. A reading, not history:
    no ``seq``.
    """

    type: Literal["models"] = "models"
    chat: int
    current: str | None = None
    choices: list[ModelChoice] = []


# --- MCP servers in Settings (v0.18 §3.1) -------------------------------------------


class McpToolRow(Strict):
    """One tool of a server: ``policy`` is the effective one (the person's choice, else the default)."""

    name: str
    description: str = ""
    read_only: bool = False
    policy: Literal["allow", "ask"]


class McpServerRow(Strict):
    """One server as Settings shows it. ``detail`` is the status line; group titles and brand words are the app's."""

    name: str
    title: str
    group: Literal["user", "local", "shipped", "core", "account", "plugin"]
    transport: Literal["stdio", "http", "sse", "sdk", "other"]
    status: Literal["connected", "needs_auth", "failed", "pending", "off", "signing_in", "unknown"]
    detail: str
    tool_count: int | None = None
    tools: list[McpToolRow] = []
    account: str | None = None
    can_toggle: bool
    can_remove: bool
    can_sign_out: bool


class McpSigninServer(Strict):
    """One server on a sign-in card."""

    name: str
    title: str
    state: Literal["needs_auth", "signing_in", "signed_in", "failed"]


class McpSignin(Envelope):
    """v0.37 (``mcp.signin.v1``): a card in the conversation saying servers need a sign-in.

    A stamped event of ``chat``. Sent again, whole, with the same ``card``
    whenever a row changes; the app replaces the card it holds. ``more``:
    servers that need a sign-in beyond the rows. ``after_tool``: the tool
    call that failed for want of it; the card sits under that call.
    ``dismissed``: the person closed it; the app removes it.
    """

    type: Literal["mcp.signin"] = "mcp.signin"
    chat: int
    card: str
    servers: list[McpSigninServer]
    more: int = 0
    after_tool: str | None = None
    dismissed: bool = False


class DiagnosticsState(Envelope):
    """v0.37 (``diagnostics.v1``): the diagnostics switch and the record, as Settings shows them.

    The answer to every ``diagnostics.*`` request, and pushed (no ``id``) when a capture's
    command has finished. Times are UTC instants, absent when there is nothing to date.
    """

    type: Literal["diagnostics.state"] = "diagnostics.state"
    on: bool
    since: str | None = None
    bytes: int = 0
    first: str | None = None
    last: str | None = None
    limit_bytes: int | None = None
    last_capture: str | None = None


class McpServers(Envelope):
    """v0.18: the answer to every ``mcp.*`` request (with its ``id``), and after a sign-in finishes (no ``id``).

    ``live`` is whether status came from a running engine on Settings' folder;
    without one, rows carry no tools. A reading, not history: no ``seq``.
    """

    type: Literal["mcp.servers"] = "mcp.servers"
    servers: list[McpServerRow] = []
    live: bool = False


# --- plugins in Settings (v0.18 §3) -------------------------------------------------


class PluginRow(Strict):
    """One installed plugin. ``description`` and ``marketplace`` come from its marketplace entry, joined by id.

    ``update_to`` is the marketplace's version when it differs from the installed one.
    """

    id: str
    name: str
    version: str
    scope: str
    enabled: bool
    description: str = ""
    marketplace: str
    update_to: str | None = None


class AvailablePlugin(Strict):
    """One plugin a marketplace offers (Browse)."""

    id: str
    name: str
    description: str = ""
    marketplace: str
    version: str | None = None
    installed: bool = False


class PluginMarketplace(Strict):
    """One marketplace. ``source_label`` is its repo or path (``None`` for the official one); ``checked`` is
    "today", "yesterday" or a date like "Oct 24" (the newest change in its checkout), or "" when unknown."""

    name: str
    source_label: str | None = None
    plugin_count: int = 0
    checked: str = ""


class PluginOption(Strict):
    """One option of a plugin. A sensitive option's value is never sent: ``value`` is null and ``set`` says whether it has one."""

    key: str
    title: str
    description: str = ""
    sensitive: bool = False
    set: bool = False
    value: str | None = None


class PluginsState(Envelope):
    """v0.18: the answer to ``plugins.list`` and to every plugin change (with the request's ``id``).

    ``available`` is present only when the request was a ``plugins.list`` with
    ``available: true``. A reading, not history: no ``seq``.
    """

    type: Literal["plugins.state"] = "plugins.state"
    installed: list[PluginRow] = []
    available: list[AvailablePlugin] | None = None
    marketplaces: list[PluginMarketplace] = []


class PluginsDetails(Envelope):
    """v0.18: a plugin's ``claude plugin details`` text."""

    type: Literal["plugins.details"] = "plugins.details"
    plugin: str
    text: str


class PluginsOptions(Envelope):
    """v0.18: a plugin's options (empty: nothing to configure)."""

    type: Literal["plugins.options"] = "plugins.options"
    plugin: str
    options: list[PluginOption] = []


# --- MCP Apps (v0.18 §2) --------------------------------------------------------------
#
# Sent only to an app that declared ``apps.v1``. Live: ``tool.started`` →
# ``app.open`` → ``tool.finished`` → ``app.result`` (or ``app.cancelled``).
# Not stamped (no ``seq``) and not kept in the ring: ``chat.history`` brings
# each card back from its saved record, ``html`` null (frozen).


class AppOpen(Envelope):
    """v0.18: show the app card for the agent's call ``tool_use_id``.

    ``server`` is the configured name, ``server_title`` what to call it
    (``serverInfo.title``, else the name); ``tool`` is the bare tool name.
    ``html`` is the page (absent in a replay: the card comes back frozen).
    ``csp``, ``permissions`` and ``prefers_border`` are the resource's
    ``_meta.ui`` members, as the server gave them.
    """

    type: Literal["app.open"] = "app.open"
    chat: int
    tool_use_id: str
    server: str
    server_title: str
    tool: str
    resource_uri: str
    html: str | None = None
    csp: dict[str, Any] | None = None
    permissions: dict[str, Any] | None = None
    prefers_border: bool | None = None
    input: dict[str, Any] = {}


class AppResult(Envelope):
    """v0.18: the call's result for the page (``structured_content`` absent when it was over the cap)."""

    type: Literal["app.result"] = "app.result"
    chat: int
    tool_use_id: str
    content: list[dict[str, Any]] = []
    structured_content: dict[str, Any] | None = None
    is_error: bool = False


class AppCancelled(Envelope):
    """v0.18: the call ended with no result (stopped, or an error before one)."""

    type: Literal["app.cancelled"] = "app.cancelled"
    chat: int
    tool_use_id: str


class AppCallResult(Envelope):
    """v0.18: the answer to ``app.call_tool`` (its ``id``). ``ok`` false carries ``error``; the result is never the model's."""

    type: Literal["app.call_result"] = "app.call_result"
    tool_use_id: str
    ok: bool
    content: list[dict[str, Any]] = []
    structured_content: dict[str, Any] | None = None
    is_error: bool = False
    error: str | None = None


# The v0.18 frame types only an app that declared ``apps.v1`` is sent.
APP_FRAME_TYPES: frozenset[str] = frozenset({"app.open", "app.result", "app.cancelled", "app.call_result"})


class Error(Envelope):
    type: Literal["error"] = "error"
    code: str
    message: str


# --- subagents and workflows (v0.10) -------------------------------------------
#
# Sent only to an app whose ``hello`` declared ``agents.v1``; stamped and kept
# in the ring like every other turn event, so they replay.


class AgentStarted(Envelope):
    """A subagent started (v0.10).

    ``id`` names the agent in the frames that follow; ``tool_use_id`` is the
    call that started it (a workflow's agents share the workflow's call).
    ``kind`` is the agent type the engine names (e.g. ``general-purpose``),
    or ``workflow`` for one of a workflow's agents, which also carries
    ``workflow_id`` and ``phase`` (an index into ``workflow.started``'s
    ``phases``). ``background`` is set when the agent runs on after its
    turn finishes.

    v0.21: ``task`` marks background work that is not an agent, a
    command (``shell``) or a Monitor (``monitor``); ``kind`` repeats it.
    Sent only to an app that names ``tasks.v1``. ``run`` (2, 3, …) is a
    resumed agent's new run: the same ``id``, running again in ``turn``.
    """

    type: Literal["agent.started"] = "agent.started"
    chat: int
    turn: int
    id: str  # type: ignore[assignment]
    tool_use_id: str
    description: str
    kind: str
    workflow_id: str | None = None
    phase: int | None = None
    background: bool | None = None
    task: TaskKind | None = None
    run: int | None = None


class AgentProgress(Envelope):
    """What a subagent is doing now (v0.10): its current ``step``, its tool calls so far, seconds since it started."""

    type: Literal["agent.progress"] = "agent.progress"
    chat: int
    id: str  # type: ignore[assignment]
    step: str | None = None
    steps: int = 0
    elapsed: float = 0.0


class AgentFinished(Envelope):
    """A subagent ended (v0.10); ``summary`` is the first line of what it reported."""

    type: Literal["agent.finished"] = "agent.finished"
    chat: int
    id: str  # type: ignore[assignment]
    outcome: AgentOutcome
    summary: str | None = None


class WorkflowStarted(Envelope):
    """A workflow started (v0.10). Sent again with the same ``id`` when its phases become known or change."""

    type: Literal["workflow.started"] = "workflow.started"
    chat: int
    turn: int
    id: str  # type: ignore[assignment]
    name: str
    phases: list[str] = []


class WorkflowPhase(Envelope):
    """One workflow phase changed state (v0.10); ``index`` is into ``workflow.started``'s ``phases``."""

    type: Literal["workflow.phase"] = "workflow.phase"
    chat: int
    id: str  # type: ignore[assignment]
    index: int
    state: PhaseState


class WorkflowFinished(Envelope):
    """A workflow ended (v0.10)."""

    type: Literal["workflow.finished"] = "workflow.finished"
    chat: int
    id: str  # type: ignore[assignment]
    outcome: AgentOutcome
    summary: str | None = None


# The v0.10 frame types only an app that declared ``agents.v1`` is sent.
AGENT_FRAME_TYPES: frozenset[str] = frozenset(
    {"agent.started", "agent.progress", "agent.finished", "workflow.started", "workflow.phase", "workflow.finished"}
)


# Chat-scoped events the gateway stamps with ``seq`` and keeps in the ring;
# ``chat.history`` replays a list of these.
HistoryEvent = Annotated[
    Union[
        ChatState,
        TurnStarted,
        UserText,
        TextDelta,
        ToolStarted,
        ToolFinished,
        TurnFinished,
        CardAsk,
        CardAnswered,
        CardCancel,
        ArtifactCreated,
        StatusSet,
        ChatCompacted,
        ChatNotice,
        McpSignin,
        AgentStarted,
        AgentProgress,
        AgentFinished,
        WorkflowStarted,
        WorkflowPhase,
        WorkflowFinished,
        AppOpen,
        AppResult,
        AppCancelled,
        Error,
    ],
    Field(discriminator="type"),
]


class SpaceInfo(Strict):
    """One space in ``spaces.list``: ``updated`` is the file's modification time (UTC ISO 8601)."""

    id: str
    title: str
    icon: str
    order: int | None = None
    location: str
    media: Media
    updated: str
    # v0.22: the space's own wording for the notification its change raises
    # (``notice``; "" means none) and the fragment a click opens (``notice_target``);
    # left out when the page sets neither.
    notice: str | None = None
    notice_target: str | None = None
    # v0.22: ``false`` for a space that cannot be removed or renamed; left out (true) otherwise.
    removable: bool | None = None


class DeploymentMessage(Envelope):
    """v0.22: a message from the deployment for the open chat; ``id`` names it, ``ts`` is when it was written.

    Sent only to an app with ``messages.deployment.v1``. ``text`` is Markdown, ``title`` a short
    heading, ``notify`` asks for a system notification too, ``space`` is the id of a space the
    app may offer to open. Not part of the chat's history and never sent to the agent.
    """

    type: Literal["deployment.message"] = "deployment.message"
    id: str
    text: str
    title: str | None = None
    notify: bool | None = None
    space: str | None = None


class SpacesList(Envelope):
    """v0.12: the spaces as they are, after ``services.status`` on hello and whenever the folder changes."""

    type: Literal["spaces.list"] = "spaces.list"
    spaces: list[SpaceInfo] = []


class ViewerAct(Envelope):
    """v0.12: the agent acts in the viewer; the app answers with ``viewer.result`` carrying the same ``id``.

    v0.17: ``show`` (``{artifact, location}``), only to an app that declared
    ``viewer.show.v1``, is answered once the shown page has loaded.
    """

    type: Literal["viewer.act"] = "viewer.act"
    id: str
    chat: int
    action: Literal["look", "click", "type", "scroll", "back", "mark", "clear_marks", "show"]
    args: dict[str, Any] = {}


class ChatHistory(Envelope):
    type: Literal["chat.history"] = "chat.history"
    chat: int
    events: list[HistoryEvent] = []
    truncated: bool = False


# --- unions ------------------------------------------------------------------

CLIENT_TYPES: tuple[type[Envelope], ...] = (
    HelloClient,
    ChatNew,
    ChatOpen,
    ChatStop,
    ChatAlias,
    ChatRemove,
    MessageSend,
    TurnStop,
    CardAnswer,
    FilesListRequest,
    FilesRootsSet,
    FilesEdited,
    ArtifactOpened,
    GatewayStop,
    SessionRenew,
    FilesSearch,
    SessionMode,
    SessionLog,
    ServiceRestart,
    ServicesRestartAll,
    UpdateCheck,
    SessionsClear,
    ChatUnqueue,
    ViewerSettings,
    SpendSettings,
    IdleSettings,
    BoardStop,
    BoardAnswer,
    BoardEarlier,
    ViewerResult,
    SpaceRefresh,
    SpaceAct,
    SpaceRename,
    SpaceRemove,
    ModelSet,
    ThreadStart,
    ThreadDismiss,
    ThreadClose,
    ThreadDiscard,
    ChatRetitle,
    DiagnosticsGet,
    DiagnosticsSet,
    DiagnosticsDelete,
    DiagnosticsCapture,
    McpList,
    McpToggle,
    McpReconnect,
    McpRemove,
    McpAdd,
    McpSignIn,
    McpSignInCancel,
    McpSigninDismiss,
    McpSignOut,
    McpToolPolicy,
    PluginsList,
    PluginsSetEnabled,
    PluginsInstall,
    PluginsUninstall,
    PluginsUpdate,
    PluginsMarketplaceAdd,
    PluginsMarketplaceUpdate,
    PluginsDetailsRequest,
    PluginsOptionsRequest,
    PluginsConfigure,
    AppCallTool,
    AppMessage,
    AppContext,
    AppReload,
    SigninOpen,
    SigninStop,
    SigninCode,
    TeamGet,
    TeamCheck,
    TeamIntervalSet,
    TeamSeen,
    TeamSendNow,
    TeamSendingSet,
    TeamStop,
    TeamResolve,
    TeamSharePrepare,
    TeamShareSend,
    TeamShareCancel,
)

SERVER_TYPES: tuple[type[Envelope], ...] = (
    HelloServer,
    ChatList,
    ChatState,
    ChatHistory,
    ChatLive,
    TurnStarted,
    UserText,
    TextDelta,
    ToolStarted,
    ToolFinished,
    TurnFinished,
    CardAsk,
    CardAnswered,
    CardCancel,
    ArtifactCreated,
    FilesList,
    FilesRoots,
    StatusSet,
    ContextUsage,
    SpendSummary,
    IdleState,
    BoardSnapshot,
    BoardTaskChanged,
    BoardCleared,
    BoardSchedule,
    BoardHistory,
    ChatCompacted,
    SessionRenewed,
    FilesResults,
    ChatNotice,
    ConfigStale,
    UpdateAvailable,
    UpdateChecked,
    SessionLogged,
    ServicesStatus,
    AgentStarted,
    AgentProgress,
    AgentFinished,
    WorkflowStarted,
    WorkflowPhase,
    WorkflowFinished,
    ChatQueued,
    ChatQueue,
    ChatCommands,
    ViewerAct,
    SpacesList,
    DeploymentMessage,
    Models,
    ThreadProposal,
    TeamShareCard,
    DiagnosticsState,
    McpSignin,
    McpServers,
    PluginsState,
    PluginsDetails,
    PluginsOptions,
    AppOpen,
    AppResult,
    AppCancelled,
    AppCallResult,
    SigninWait,
    TeamState,
    TeamResult,
    TeamShareDraft,
    Error,
)

ClientMessage = Annotated[Union[CLIENT_TYPES], Field(discriminator="type")]  # type: ignore[valid-type]
ServerMessage = Annotated[Union[SERVER_TYPES], Field(discriminator="type")]  # type: ignore[valid-type]

_client_adapter: TypeAdapter[Any] = TypeAdapter(ClientMessage)
_server_adapter: TypeAdapter[Any] = TypeAdapter(ServerMessage)


_BOARD_TASK = BoardTaskRow(
    id="1:t:14",
    chat=1,
    name="Compare five pricing pages",
    state="needs_you",
    started="2026-12-23T10:00:00Z",
    line="Wants your OK to send",
    asks=["card-7"],
    counts={"needs_you": 1, "working": 1, "done": 1},
    models=["claude-haiku-5-5"],
    agents=[
        BoardAgentRow(
            id="a9b611506c4b343bd", kind="agent", description="Pricing page: Northwind", state="needs_you",
            started="2026-12-23T10:00:00Z", agent_type="general-purpose", step="Bash curl -s northwind.example",
            model="claude-haiku-5-5", can_stop=True,
        ),
        BoardAgentRow(
            id="b8dqkktjf", kind="shell", description="Fetch the page", state="working",
            started="2026-12-23T10:00:05Z", parent="a9b611506c4b343bd", can_stop=True,
        ),
        BoardAgentRow(
            id="a64684a1777482756", kind="agent", description="Pricing page: Contoso", state="done",
            started="2026-12-23T10:00:00Z", ended="2026-12-23T10:02:10Z", agent_type="general-purpose",
        ),
    ],
)


# v0.38: a run that is asking, its question in no conversation yet.
_BOARD_RUN = BoardTaskRow(
    id="run-inbox-2026-12-23",
    name="Inbox triage",
    state="needs_you",
    started="2026-12-23T15:00:00Z",
    line="Needs you to sign in to the survey tool",
    counts={"needs_you": 1},
    agents=[
        BoardAgentRow(
            id="run-inbox-2026-12-23", kind="run", description="Inbox triage", state="needs_you",
            started="2026-12-23T15:00:00Z", step="Reading 40 messages", can_stop=True,
        ),
    ],
    owner="Main",
    job="inbox",
    when="Weekdays 7:00 AM",
    detail="Open the survey tool and sign in, then say done.",
    can_answer=True,
    can_stop=True,
)


def _type_of(model: type[Envelope]) -> str:
    return model.model_fields["type"].default


CLIENT_TYPE_NAMES: frozenset[str] = frozenset(_type_of(m) for m in CLIENT_TYPES)
SERVER_TYPE_NAMES: frozenset[str] = frozenset(_type_of(m) for m in SERVER_TYPES)


def _parse(raw: str | bytes, adapter: TypeAdapter[Any], known: frozenset[str]) -> Any:
    try:
        obj = json.loads(raw)
    except RecursionError:
        # A frame nested deeper than the interpreter's stack is still just a
        # bad frame: the dispatch loop relies on every bad frame being a
        # ``ProtocolError``, never an escaping exception.
        raise ProtocolError("protocol.invalid", "not valid JSON: nested too deeply") from None
    except (ValueError, TypeError) as e:
        raise ProtocolError("protocol.invalid", f"not valid JSON: {e}") from e
    if not isinstance(obj, dict):
        raise ProtocolError("protocol.invalid", "a message must be a JSON object")
    type_name = obj.get("type")
    if not isinstance(type_name, str) or type_name not in known:
        raise ProtocolError("protocol.unknown_type", f"unknown message type: {type_name!r}")
    try:
        return adapter.validate_python(obj)
    except ValidationError as e:
        detail = "; ".join(
            f"{'.'.join(str(p) for p in err['loc']) or '<root>'}: {err['msg']}" for err in e.errors()
        )
        raise ProtocolError("protocol.invalid", f"invalid {type_name}: {detail}") from e


def parse_client(raw: str | bytes) -> ClientMessage:
    """Parse one app -> gateway frame; raises ``ProtocolError``."""
    return _parse(raw, _client_adapter, CLIENT_TYPE_NAMES)


def parse_server(raw: str | bytes) -> ServerMessage:
    """Parse one gateway -> app frame; raises ``ProtocolError``."""
    return _parse(raw, _server_adapter, SERVER_TYPE_NAMES)


def dump(msg: BaseModel) -> str:
    """One compact JSON object; ``None`` fields are left out of the wire form."""
    return msg.model_dump_json(exclude_none=True)


def to_json_obj(msg: BaseModel) -> dict[str, Any]:
    return json.loads(dump(msg))


# --- export -------------------------------------------------------------------


def export_schema() -> dict[str, Any]:
    """One JSON Schema with a ``$defs`` entry per message and the two unions."""
    _, schema = models_json_schema(
        [(m, "validation") for m in (*CLIENT_TYPES, *SERVER_TYPES)],
        title="Portico protocol",
        description="Messages between the Portico app (client) and a gateway (server).",
    )
    defs = schema.setdefault("$defs", {})
    defs["ClientMessage"] = {
        "description": "Any app -> gateway message, discriminated on type.",
        "oneOf": [{"$ref": f"#/$defs/{m.__name__}"} for m in CLIENT_TYPES],
    }
    defs["ServerMessage"] = {
        "description": "Any gateway -> app message, discriminated on type.",
        "oneOf": [{"$ref": f"#/$defs/{m.__name__}"} for m in SERVER_TYPES],
    }
    schema["$schema"] = "https://json-schema.org/draft/2020-12/schema"
    schema["protocol"] = PROTOCOL_VERSION
    return schema


_TS = "2026-10-27T12:00:00Z"
_FOLDER = "/Users/someone/projects/demo"


def example_messages() -> dict[str, BaseModel]:
    """One hand-filled example per message type, keyed ``<direction>.<type>``."""
    examples: list[BaseModel] = [
        # app -> gateway
        HelloClient(ts=_TS, app_version="0.23.0", capabilities=["agents.v1", "queue.v1", "viewer.v1", "spaces.v1", "viewer.marks.v1", "models.v1", "threads.v1", "viewer.show.v1", SERVICES_STUCK_CAPABILITY, "apps.v1", "messages.attachments.v1", "files.extra.v1", "files.edited.v1", TASKS_CAPABILITY, DEPLOYMENT_MESSAGE_CAPABILITY, COMMENTS_CAPABILITY, SIGNIN_CAPABILITY, TEAM_CAPABILITY, SPEND_CAPABILITY, IDLE_CAPABILITY, BOARD_CAPABILITY, BOARD2_CAPABILITY, MCP_PLUGINS_CAPABILITY, DIAGNOSTICS_CAPABILITY, MCP_SIGNIN_CAPABILITY]),
        ChatNew(ts=_TS, id="req-1", folder=_FOLDER),
        ChatOpen(ts=_TS, chat=1, since=41),
        ChatStop(ts=_TS, chat=1),
        ChatAlias(ts=_TS, chat=1, alias="report draft"),
        ChatRemove(ts=_TS, chat=2),
        MessageSend(
            ts=_TS,
            chat=1,
            id="req-2",
            text="Summarise the attached notes.",
            attachments=[f"{_FOLDER}/notes.md"],
        ),
        TurnStop(ts=_TS, chat=1),
        CardAnswer(
            ts=_TS,
            chat=1,
            id="card-7",
            answer={"decision": "allow"},
            scope="chat",
            note="fine for this chat",
        ),
        FilesListRequest(ts=_TS, chat=1, id="req-3", root="chat", path="src"),
        FilesRootsSet(ts=_TS, id="req-6", paths=["/Users/someone/papers"]),
        FilesEdited(ts=_TS, chat=1, path=f"{_FOLDER}/notes.md"),
        ArtifactOpened(ts=_TS, chat=1, artifact_id="art-3"),
        GatewayStop(ts=_TS),
        SessionRenew(ts=_TS, id="req-4", chat=14, log=True),
        FilesSearch(ts=_TS, id="req-5", root="projects", query="synthesis"),
        SessionMode(ts=_TS, chat=14, mode="auto"),
        ModelSet(ts=_TS, chat=14, id="req-11", value="sonnet"),
        # At the limit: start p-7c21 after closing thread 15 (which p-3f9a started).
        ThreadStart(ts=_TS, chat=14, id="req-12", proposal="p-7c21", close=15),
        ThreadDismiss(ts=_TS, chat=14, id="req-13", proposal="p-7c21"),
        ThreadClose(ts=_TS, chat=15, id="req-14"),
        ThreadDiscard(ts=_TS, chat=16, id="req-15"),
        ChatRetitle(ts=_TS, chat=15, id="req-16"),
        DiagnosticsGet(ts=_TS, id="req-60"),
        DiagnosticsSet(ts=_TS, id="req-61", on=True),
        DiagnosticsDelete(ts=_TS, id="req-62"),
        DiagnosticsCapture(ts=_TS, id="req-63", capture="2026-12-29T19-14-05Z"),
        McpList(ts=_TS, id="req-20"),
        McpToggle(ts=_TS, id="req-21", name="acme-crm", enabled=False),
        McpReconnect(ts=_TS, id="req-22", name="docs"),
        McpRemove(ts=_TS, id="req-23", name="acme-tracker"),
        McpAdd(ts=_TS, id="req-24", name="acme-tracker", transport="http", url="https://mcp.acme.example/", where="user"),
        McpSignIn(ts=_TS, id="req-25", name="acme-calendar"),
        McpSignInCancel(ts=_TS, id="req-64", name="acme-calendar"),
        McpSigninDismiss(ts=_TS, id="req-65", card="signin-1"),
        McpSignOut(ts=_TS, id="req-26", name="acme-tracker"),
        McpToolPolicy(ts=_TS, id="req-27", server="acme-tracker", tool="update_task", policy="allow"),
        PluginsList(ts=_TS, id="req-30", available=True),
        PluginsSetEnabled(ts=_TS, id="req-31", plugin="design-review@acme", enabled=False),
        PluginsInstall(ts=_TS, id="req-32", plugin="meeting-notes@claude-plugins-official"),
        PluginsUninstall(ts=_TS, id="req-33", plugin="release-helper@acme"),
        PluginsUpdate(ts=_TS, id="req-34", plugin="design-review@acme"),
        PluginsMarketplaceAdd(ts=_TS, id="req-35", source="acme/plugins"),
        PluginsMarketplaceUpdate(ts=_TS, id="req-36", name="acme"),
        PluginsDetailsRequest(ts=_TS, id="req-37", plugin="design-review@acme"),
        PluginsOptionsRequest(ts=_TS, id="req-38", plugin="design-review@acme"),
        PluginsConfigure(ts=_TS, id="req-39", plugin="design-review@acme", values={"region": "eu"}),
        AppCallTool(
            ts=_TS, id="req-40", chat=1, tool_use_id="toolu_01", tool="update_task",
            arguments={"task": "Launch email", "status": "done"},
        ),
        AppMessage(ts=_TS, id="req-41", chat=1, tool_use_id="toolu_01", text="Mark Launch email done"),
        AppContext(ts=_TS, chat=1, tool_use_id="toolu_01", text="Project: Acme launch. 3 of 4 tasks done."),
        AppReload(ts=_TS, id="req-42", chat=1, tool_use_id="toolu_01"),
        SigninOpen(ts=_TS, chat=1),
        SigninStop(ts=_TS, chat=1),
        SigninCode(ts=_TS, chat=1, code="pasted-from-the-browser"),
        TeamGet(ts=_TS, id="req-50", shares=["share-7"]),
        TeamCheck(ts=_TS),
        TeamIntervalSet(ts=_TS, minutes=30),
        TeamSeen(ts=_TS, path="_team/release-calendar.md", rev="r-41"),
        TeamSendNow(ts=_TS, id="req-51", paths=["research/round-2/Research plan.md"]),
        TeamSendingSet(ts=_TS, id="req-52", paths=["research/round-2/Research plan.md"], paused=True),
        TeamStop(ts=_TS, id="req-53", paths=["_team/review-template.md"]),
        TeamResolve(ts=_TS, id="req-54", path="specs/export-workaround.md", conflict="c-3", use="mine"),
        TeamSharePrepare(ts=_TS, id="draft-9", paths=["research/round-2/Research plan.md", "research/round-2/interview-guide.md"]),
        TeamShareSend(ts=_TS, id="draft-9", rev="d-2", note="Round 2 plan and guide.", remove=["f-1"]),
        TeamShareCancel(ts=_TS, id="draft-9"),
        SessionLog(ts=_TS, id="req-6", chat=14),
        ServiceRestart(ts=_TS, id="req-7", service="memory"),
        ServicesRestartAll(ts=_TS, id="req-8"),
        UpdateCheck(ts=_TS, id="req-11"),
        SessionsClear(ts=_TS, id="req-9"),
        ChatUnqueue(ts=_TS, chat=1, id="req-10"),
        ViewerSettings(ts=_TS, can_see=True, check_html=True),
        SpendSettings(ts=_TS, enabled=True),
        IdleSettings(ts=_TS, id="req-idle", enabled=False),
        BoardStop(ts=_TS, id="req-stop", task="1:t:14", agent="a9b611506c4b343bd"),
        BoardAnswer(ts=_TS, id="req-answer", task="run-inbox-2026-12-23", where="thread"),
        BoardEarlier(ts=_TS, id="req-earlier", cursor="2026-12-22T15:04:10Z run-digest-2026-12-22"),
        SpaceRefresh(ts=_TS, id="meeting-prep"),
        SpaceAct(ts=_TS, id="meeting-prep", action="mark-done", item="task-3"),
        SpaceRename(ts=_TS, id="meeting-prep", title="Prep for Priya"),
        SpaceRemove(ts=_TS, id="brief"),
        ViewerResult(
            ts=_TS,
            id="act-1",
            ok=True,
            text="trail-detail.html. 12 elements.",
            image=ViewerImage(data="iVBORw0KGgo=", media_type="image/png"),
        ),
        # gateway -> app
        HelloServer(
            ts=_TS,
            gateway_version="0.1.0",
            epoch="7f1c4a2e-3b5d-4c6e-9a8b-0d1e2f3a4b5c",
            brand=Brand(name="Portico", agent_name="Agent", accent="#3B6EF5", icon=None),
            actions=[Action(label="Review", text="/review")],
            roots=[Root(name="projects", path="/Users/someone/projects")],
            commands=["log"],
            capabilities=[
                "cards.form", "files", "producer", "sessions", "files.search", "context", "spaces.v1", "spaces.refresh", "spaces.act",
                "threads.v1",
            ],
            presentation="single",
            can_log=True,
            config_stale=False,
            can_update=True,
            default_folder="/Users/someone/projects",
            permission_mode="auto",
            hide_session_folder=False,
            lock_folder=False,
            link_sites={"acme.example": "Acme"},
            viewer_defaults=ViewerDefaults(agent_can_see=True, agent_checks_html=True, act_hosts=["figma.com"]),
            threads_max=2,
            person=Person(name="Sam Rivera"),
            voice=Voice(read_aloud=True),
            labs=[
                LabItem(
                    key="voice.read_aloud", title="Read aloud",
                    detail="A Play button on each reply; replies are read as they arrive while it's on.",
                    tag="preview", source="config.local.toml", home="voice",
                ),
                LabItem(
                    key="voice.elevenlabs", title="ElevenLabs voices",
                    detail="Read aloud can use an ElevenLabs voice. The app calls ElevenLabs itself, with a key kept in this Mac's Keychain.",
                    tag="preview", source="config.local.toml", home="voice",
                ),
                LabItem(
                    key="digest.daily", title="Daily digest", detail="A summary of yesterday's sessions each morning.",
                    tag="local", source="plugin:digest",
                ),
            ],
        ),
        ChatList(
            ts=_TS,
            chats=[
                ChatSummary(
                    chat=1, folder=_FOLDER, alias="report draft", state="idle", created=_TS,
                    logged_at="2026-10-27T11:40:00Z", unlogged=True, last_reply="2026-10-27T11:52:00Z",
                ),
                ChatSummary(chat=2, folder=f"{_FOLDER}-two", alias=None, state="working", created=_TS),
                ChatSummary(
                    chat=3, folder=_FOLDER, state="idle", created=_TS, title="Acme pricing page", parent=1,
                    thread=ThreadInfo(
                        label="Thread 1", slot=1, parent=1, brief="Review the Acme pricing page on its own.",
                        files=[f"{_FOLDER}/pricing.html"], opened_at=_TS,
                    ),
                ),
            ],
            next_chat=4,
        ),
        ChatState(ts=_TS, chat=1, seq=42, state="waiting on you", mode="default", unlogged=True),
        ChatHistory(
            ts=_TS,
            chat=1,
            events=[
                TurnStarted(ts=_TS, chat=1, seq=1, turn=1),
                TextDelta(ts=_TS, chat=1, seq=2, turn=1, text="Hello."),
                TurnFinished(ts=_TS, chat=1, seq=3, turn=1, outcome="done"),
                # v0.25: a transcript replay's events are unstamped; one no entry matched has ``no_time``.
                TurnStarted(ts=_TS, chat=1, turn=2),
                UserText(ts=_TS, chat=1, turn=2, text="And the notes?", no_time=True),
                TextDelta(ts=_TS, chat=1, turn=2, text="Here they are.", no_time=True),
                TurnFinished(ts=_TS, chat=1, turn=2, outcome="done"),
            ],
            truncated=False,
        ),
        ChatLive(ts=_TS, chat=1, seq=42),
        UserText(ts=_TS, chat=1, turn=1, text="Compare these", attachments=[f"{_FOLDER}/before.png", f"{_FOLDER}/after.png"]),
        TurnStarted(ts=_TS, chat=1, seq=43, turn=2),
        TextDelta(ts=_TS, chat=1, seq=44, turn=2, text="Looking at the notes now."),
        ToolStarted(
            ts=_TS,
            chat=1,
            seq=45,
            turn=2,
            tool_use_id="toolu_01",
            tool="Read",
            summary=f"{_FOLDER}/notes.md",
            input={"file_path": f"{_FOLDER}/notes.md"},
        ),
        ToolFinished(
            ts=_TS, chat=1, seq=46, turn=2, tool_use_id="toolu_01", ok=True, summary="read 120 lines", permission="auto"
        ),
        TurnFinished(ts=_TS, chat=1, seq=47, turn=2, outcome="error", reason="signin.expired"),
        CardAsk(
            ts=_TS,
            chat=1,
            id="card-7",
            seq=48,
            kind="permission",
            title="Save changes to summary.md?",
            permission=Permission(
                tool="Write",
                summary=f"{_FOLDER}/summary.md",
                input={"file_path": f"{_FOLDER}/summary.md", "content": "# Summary\n"},
            ),
            questions=None,
            form=None,
            tool_use_id="toolu_02",
            scope_note="For this session: edits to files in demo, until you start a new session.",
        ),
        CardAnswered(ts=_TS, chat=1, id="card-7", seq=49, tool_use_id="toolu_02", outcome="declined", note="not yet"),
        CardCancel(ts=_TS, chat=1, id="card-7", seq=49, reason="turn stopped"),
        ArtifactCreated(
            ts=_TS,
            chat=1,
            seq=50,
            artifact=Artifact(
                id="art-3",
                kind="file",
                location=f"{_FOLDER}/summary.md",
                media="markdown",
                title="summary.md",
                source="tool",
                open=True,
            ),
        ),
        FilesList(
            ts=_TS,
            chat=1,
            id="req-3",
            root="chat",
            path="src",
            entries=[Entry(name="lib", dir=True, size=None), Entry(name="main.py", dir=False, size=1204)],
        ),
        FilesRoots(
            ts=_TS,
            id="req-6",
            roots=[
                Root(name="projects", path="/Users/someone/projects"),
                Root(name="papers", path="/Users/someone/papers", extra=True),
                Root(name="old", path="/Users/someone/old", extra=True, missing=True),
            ],
        ),
        StatusSet(ts=_TS, chat=1, seq=51, text="Preparing the workspace..."),
        ContextUsage(
            ts=_TS, chat=1, percent=35.2, compact_percent=36.7, model="claude-opus-5-5",
            model_name="Claude Opus 5.5 (work)",
        ),
        SpendSummary(
            ts=_TS,
            reported=True,
            month="2026-10",
            total=350.2,
            today=18.4,
            models=[
                SpendModelRow(name="Opus 5.5", tokens=41_200_000, dollars=310.2),
                SpendModelRow(name="Sonnet 5.5", tokens=12_000_000, dollars=40.0),
            ],
            thresholds=[2200, 5000],
            note="List prices, less ten percent",
            as_of="2026-10-27T11:59:30Z",
        ),
        IdleState(ts=_TS, id="req-idle", enabled=False),
        BoardSnapshot(ts=_TS, tasks=[_BOARD_TASK], view="tasks"),
        BoardTaskChanged(ts=_TS, task=_BOARD_TASK),
        BoardCleared(ts=_TS, tasks=["1:t:9", "2:w:wf-3"]),
        BoardSchedule(
            ts=_TS,
            jobs=[
                BoardJobRow(id="inbox", name="Inbox triage", owner="Main", next_run="2026-12-24T15:00:00Z", when="Weekdays 7:00 AM"),
                BoardJobRow(id="metrics", name="Weekly metrics", owner="Metrics agent", next_run="2026-12-28T16:00:00Z"),
                BoardJobRow(id="tidy", name="Tidy the downloads folder", owner="Main", when="When the disk is nearly full"),
            ],
        ),
        BoardHistory(
            ts=_TS,
            id="req-earlier",
            runs=[
                BoardEarlierRow(
                    id="run-inbox-2026-12-22", name="Inbox triage", owner="Main", outcome="done",
                    started="2026-12-22T15:00:00Z", ended="2026-12-22T15:03:40Z",
                ),
                BoardEarlierRow(
                    id="run-metrics-2026-12-21", name="Weekly metrics", owner="Metrics agent", outcome="failed",
                    reason="the source site was down", started="2026-12-21T16:00:00Z", ended="2026-12-21T16:00:12Z",
                ),
            ],
            more=True,
            cursor="2026-12-21T16:00:12Z run-metrics-2026-12-21",
        ),
        ChatCompacted(ts=_TS, chat=1, seq=52, trigger="auto"),
        SessionRenewed(
            ts=_TS,
            id="req-4",
            ended=ChatSummary(
                chat=13, folder=_FOLDER, state="stopped", created=_TS, title="Interview codebook",
                ended=_TS, logged=True, parent=12, compactions=1, context_percent=71.0,
            ),
            next=ChatSummary(chat=14, folder=_FOLDER, state="idle", created=_TS, parent=13),
        ),
        FilesResults(
            ts=_TS,
            id="req-5",
            root="projects",
            query="synthesis",
            hits=[Hit(path="demo/Q3-synthesis.md", snippet="Across twelve customer interviews…")],
        ),
        ChatNotice(ts=_TS, chat=1, seq=53, text="No command /foo here"),
        ConfigStale(ts=_TS),
        UpdateAvailable(ts=_TS, version="0.3.1"),
        UpdateChecked(ts=_TS, id="req-11", version="0.3.1"),
        SessionLogged(
            ts=_TS,
            id="req-6",
            chat=ChatSummary(
                chat=14, folder=_FOLDER, state="idle", created=_TS, title="Interview codebook",
                parent=13, logged_at=_TS, unlogged=False,
            ),
        ),
        ServicesStatus(
            ts=_TS,
            services=[
                Service(
                    id="memory",
                    name="Memory (recall server)",
                    state="down",
                    detail="not responding since 11:52 · curl: (7) Failed to connect to localhost port 8888",
                    since="2026-10-27T11:52:00Z",
                    can_restart=True,
                ),
                Service(
                    id="search",
                    name="Search index",
                    state="up",
                    detail="indexing the vault",
                    since="2026-10-27T09:00:00Z",
                    can_restart=False,
                ),
            ],
        ),
        AgentStarted(
            ts=_TS,
            chat=1,
            seq=54,
            turn=3,
            id="a4f1c2e9b7d3",
            tool_use_id="toolu_07",
            description="Check quotes in the transcripts",
            kind="general-purpose",
        ),
        AgentProgress(ts=_TS, chat=1, seq=55, id="a4f1c2e9b7d3", step="Read transcripts/p11.md", steps=4, elapsed=12.5),
        AgentFinished(ts=_TS, chat=1, seq=56, id="a4f1c2e9b7d3", outcome="done", summary="6 quotes confirmed"),
        WorkflowStarted(ts=_TS, chat=1, seq=57, turn=3, id="w9k2m4", name="audit-quotes", phases=["find", "verify", "report"]),
        WorkflowPhase(ts=_TS, chat=1, seq=58, id="w9k2m4", index=1, state="running"),
        WorkflowFinished(ts=_TS, chat=1, seq=59, id="w9k2m4", outcome="done", summary="Workflow audit-quotes completed"),
        ChatQueued(ts=_TS, chat=1, id="req-9"),
        ChatQueue(
            ts=_TS,
            chat=1,
            items=[QueuedMessage(id="req-9", text="Also check that uvx resolves — the search server needs it too.")],
        ),
        ChatCommands(
            ts=_TS,
            chat=1,
            folder=_FOLDER,
            commands=[
                AgentCommand(name="standup", description="Draft a standup from today's log.", source="user"),
                AgentCommand(name="acme:review", description="Review a change before it ships", source="acme-tools"),
            ],
        ),
        ViewerAct(ts=_TS, id="act-1", chat=1, action="click", args={"target": "e12"}),
        SpacesList(
            ts=_TS,
            spaces=[
                SpaceInfo(
                    id="meeting-prep",
                    title="Meeting prep",
                    icon="calendar-clock",
                    order=2,
                    location="/Users/sam/Spaces/meeting-prep.md",
                    media="markdown",
                    updated="2026-10-31T14:05:11.250000Z",
                    notice="Prep for your 10:00 meeting is ready",
                    notice_target="meeting-1000",
                ),
                SpaceInfo(
                    id="brief",
                    title="brief",
                    icon="doc.text",
                    location="/Users/sam/Spaces/brief.html",
                    media="html",
                    updated="2026-10-31T07:30:00.000000Z",
                    removable=False,
                ),
            ],
        ),
        DeploymentMessage(
            ts=_TS,
            id="msg-20261105-1",
            title="Standup moved",
            text="Today's standup is at **10:30**.",
            notify=True,
            space="meeting-prep",
        ),
        Models(
            ts=_TS,
            chat=14,
            id="req-11",
            current="sonnet",
            choices=[
                ModelChoice(
                    value="default",
                    display_name="Default (recommended)",
                    description="Opus for complex work",
                    resolved_model="claude-opus-5",
                ),
                ModelChoice(
                    value="opus", display_name="Opus", description="Opus for the hardest work", resolved_model="claude-opus-5"
                ),
                ModelChoice(value="sonnet", display_name="Sonnet", description="Efficient for routine tasks"),
                ModelChoice(value="haiku", display_name="Haiku", description="Fastest for quick answers"),
            ],
        ),
        ThreadProposal(
            ts=_TS,
            chat=14,
            proposal="p-3f9a",
            tool_use_id="toolu_09",
            brief="Review the Acme pricing page on its own.",
            files=[f"{_FOLDER}/pricing.html"],
            state="started",
            thread=15,
        ),
        McpSignin(
            ts=_TS,
            chat=1,
            seq=54,
            card="signin-1",
            servers=[
                McpSigninServer(name="acme-calendar", title="Acme Calendar", state="needs_auth"),
                McpSigninServer(name="acme-crm", title="Acme CRM", state="signed_in"),
                McpSigninServer(name="acme-drive", title="Acme Drive", state="signing_in"),
            ],
            more=2,
        ),
        DiagnosticsState(
            ts=_TS,
            id="req-60",
            on=True,
            since="2026-12-12T16:02:00Z",
            bytes=53_000_000,
            first="2026-12-12T16:02:00Z",
            last="2026-12-29T19:14:00Z",
            limit_bytes=200_000_000,
            last_capture="2026-12-29T19:14:05Z",
        ),
        McpServers(
            ts=_TS,
            id="req-20",
            live=True,
            servers=[
                McpServerRow(
                    name="portico", title="portico", group="core", transport="sdk", status="connected",
                    detail="Connected · the viewer, files and screen · 9 tools", tool_count=9,
                    can_toggle=False, can_remove=False, can_sign_out=False,
                ),
                McpServerRow(
                    name="acme-tracker", title="Acme Tracker", group="user", transport="http", status="connected",
                    detail="Connected · 2 tools", tool_count=2,
                    tools=[
                        McpToolRow(name="list_tasks", description="Lists tasks, with filters", read_only=True, policy="allow"),
                        McpToolRow(name="update_task", description="Changes a task's status or owner", policy="ask"),
                    ],
                    can_toggle=True, can_remove=True, can_sign_out=True,
                ),
                McpServerRow(
                    name="acme-calendar", title="acme-calendar", group="user", transport="http", status="needs_auth",
                    detail="Needs you to sign in", can_toggle=True, can_remove=True, can_sign_out=False,
                ),
                McpServerRow(
                    name="design-files", title="design-files", group="shipped", transport="stdio", status="off",
                    detail="Off for you · it stays off through updates", can_toggle=True, can_remove=False, can_sign_out=False,
                ),
                McpServerRow(
                    name="plugin:acme:chat", title="chat (acme)", group="plugin", transport="http", status="needs_auth",
                    detail="Needs you to sign in", can_toggle=False, can_remove=False, can_sign_out=False,
                ),
            ],
        ),
        PluginsState(
            ts=_TS,
            id="req-30",
            installed=[
                PluginRow(
                    id="design-review@acme", name="design-review", version="1.4.0", scope="local", enabled=True,
                    description="Critiques a screen against your design system", marketplace="acme", update_to="1.5.0",
                ),
                PluginRow(
                    id="meeting-notes@claude-plugins-official", name="meeting-notes", version="2.1.0", scope="user", enabled=True,
                    description="Turns a recording into notes and follow-ups", marketplace="claude-plugins-official",
                ),
            ],
            available=[
                AvailablePlugin(
                    id="design-review@acme", name="design-review", description="Critiques a screen against your design system",
                    marketplace="acme", version="1.5.0", installed=True,
                ),
                AvailablePlugin(id="budget-watch@claude-plugins-official", name="budget-watch", marketplace="claude-plugins-official"),
            ],
            marketplaces=[
                PluginMarketplace(name="claude-plugins-official", plugin_count=42, checked="today"),
                PluginMarketplace(name="acme", source_label="github.com/acme/plugins", plugin_count=6, checked="Oct 24"),
            ],
        ),
        PluginsDetails(
            ts=_TS, id="req-37", plugin="design-review@acme",
            text="design-review@acme 1.4.0\nSkills (2): critique, compare-to-system\nCommands (1): /review-screen\n",
        ),
        PluginsOptions(
            ts=_TS,
            id="req-38",
            plugin="design-review@acme",
            options=[
                PluginOption(key="region", title="Region", description="Where your reviews are kept", set=True, value="us"),
                PluginOption(key="api_key", title="API key", description="Your Acme key", sensitive=True, set=True),
            ],
        ),
        AppOpen(
            ts=_TS,
            chat=1,
            tool_use_id="toolu_01",
            server="acme-tracker",
            server_title="Acme Tracker",
            tool="show_project",
            resource_uri="ui://tracker/project.html",
            html="<!doctype html><title>Acme launch</title><main id=\"tasks\"></main>",
            csp={"connectDomains": ["https://api.acme.example"]},
            prefers_border=True,
            input={"project": "Acme launch"},
        ),
        AppResult(
            ts=_TS,
            chat=1,
            tool_use_id="toolu_01",
            content=[{"type": "text", "text": "Acme launch: 3 of 4 tasks done."}],
            structured_content={"project": "Acme launch", "tasks": [{"title": "Launch email", "owner": "Sam", "status": "todo"}]},
        ),
        AppCancelled(ts=_TS, chat=1, tool_use_id="toolu_02"),
        AppCallResult(
            ts=_TS,
            id="req-40",
            tool_use_id="toolu_01",
            ok=True,
            content=[{"type": "text", "text": "Launch email is done."}],
            structured_content={"task": "Launch email", "status": "done"},
        ),
        SigninWait(
            ts=_TS, chat=1, turn=4, state="waiting", kind="aws-sso", title="Sign in again to continue",
            body="Your sign-in to AWS has run out. Sign in in your browser; this conversation carries on by itself when you're done.",
            can_open=True, started=_TS, url="https://device.sso.us-east-1.amazonaws.com/", code="QKXW-RTBN",
        ),
        TeamState(
            ts=_TS,
            reach="ok",
            last_ok_at=_TS,
            next_check_at=_TS,
            interval_minutes=15,
            waiting=[
                TeamShare(
                    id="share-7",
                    by=TeamPerson(name="Priya Raman", short="Priya"),
                    files=["Research plan.md", "interview-guide.md"],
                    note="Round 2 plan and guide. The final index is waiting on your corpus list.",
                )
            ],
            latest=TeamLatest(
                id="a-12",
                kind="changed",
                at=_TS,
                summary="_team/_summary.md",
                files=["specs/export-workaround.md"],
                by=[TeamPerson(name="Priya Raman", short="Priya")],
            ),
            files=[
                TeamFile(
                    path="specs/export-workaround.md",
                    direction="out",
                    rev="r-12",
                    shared_by=TeamPerson(name="Larry Example", short="Larry"),
                    shared_at=_TS,
                    changed_by=TeamPerson(name="Priya Raman", short="Priya"),
                    changed_at=_TS,
                    unread=True,
                    summary="_team/_summary.md",
                ),
                TeamFile(
                    path="research/round-2/Research plan.md",
                    direction="out",
                    rev="r-3",
                    shared_by=TeamPerson(name="Larry Example", short="Larry"),
                    shared_at=_TS,
                    pending=TeamSince(since=_TS),
                    sent_at=_TS,
                ),
                TeamFile(
                    path="_team/release-calendar.md",
                    direction="in",
                    rev="r-41",
                    shared_by=TeamPerson(name="Sam Castellanos", short="Sam"),
                    shared_at=_TS,
                    paused=TeamSince(since=_TS),
                    conflict=TeamConflict(id="c-3", mine=TeamMine(path="_team/.mine/release-calendar.md", at=_TS)),
                ),
            ],
        ),
        TeamResult(ts=_TS, id="req-50", ok=False, failed=[TeamFailure(share="share-8", reason="The file could not be downloaded.")]),
        TeamShareCard(
            ts=_TS,
            chat=14,
            share="s-41c07be2",
            tool_use_id="toolu_01Share",
            paths=["research/round-2/Research plan.md", "research/round-2/interview-guide.md"],
            note="Round 2 plan and guide. The final index is waiting on your corpus list.",
            state="shared",
            at=_TS,
        ),
        TeamShareDraft(
            ts=_TS,
            id="draft-9",
            rev="d-2",
            paths=["research/round-2/Research plan.md", "research/round-2/interview-guide.md"],
            checking=False,
            findings=[
                TeamFinding(
                    id="f-1",
                    path="research/round-2/Research plan.md",
                    text="Names a colleague and how they handled the last round.",
                    location="paragraph 3",
                )
            ],
        ),
        Error(ts=_TS, chat=1, id="req-2", code="chat.busy", message="a turn is already running in chat 1"),
    ]
    out: dict[str, BaseModel] = {}
    for msg in examples:
        direction = "client" if type(msg) in CLIENT_TYPES else "server"
        key = f"{direction}.{msg.type}"
        if key in out:
            raise RuntimeError(f"duplicate example for {key}")
        out[key] = msg
    return out


def example_variants() -> dict[str, BaseModel]:
    """Another shape of a type that already has its example, keyed ``<direction>.<type>.<variant>``."""
    return {
        # v0.38 (PORT-150): a run outside a conversation, as an app with ``board.v2`` is sent it.
        "server.board.task.run": BoardTaskChanged(ts=_TS, task=_BOARD_RUN),
        # v0.26 (review L5, L8): the note where a turn carried on after a sign-in.
        "server.chat.notice.signin-continued": ChatNotice(
            ts=_TS, chat=1, seq=54, text="Continued after sign-in", kind="signin.continued"
        ),
        # v0.31 (PORT-98): the documents a turn made, each a link in the app.
        "server.chat.notice.files-created": ChatNotice(
            ts=_TS,
            chat=1,
            seq=55,
            text="Created critique.md, summary.html",
            kind="files.created",
            files=[
                NoticeFile(title="critique.md", location="/Users/sam/work/critique.md"),
                NoticeFile(title="summary.html", location="/Users/sam/work/summary.html"),
            ],
        ),
    }


def canonical_json(obj: Any) -> str:
    """Deterministic text (sorted keys, 2-space indent, trailing newline)."""
    return json.dumps(obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
