"""The gateway's front door: one WebSocket for the app, plain HTTP on the same port.

- The app connects to ``ws://127.0.0.1:<port>/v1?token=<token>``. A connect
  without the per-launch token is refused with HTTP 401 before the upgrade.
- The first frame must be ``hello``; the gateway answers ``hello`` then
  ``chat.list``. Anything else first gets ``error code=protocol.hello_required``
  and the socket is closed.
- One app at a time: a second connect replaces the first, which is told
  ``error code=session.replaced`` and closed.
- Plain HTTP on the same port serves ``GET /v1/health`` (no token) and, from
  Task 9, the artifact producer ``POST /v1/artifact``. The ``websockets``
  package only parses handshake requests (it refuses any request body), so
  a connection that is not an upgrade is answered by this module's own
  small HTTP/1.1 reader before ``websockets`` ever sees it.
- ``serve`` prints ``PORTICO_READY port=<n>`` on stdout once listening and
  writes the ledger; the app's supervisor reads that line when it launches
  the gateway itself and the ledger when it discovers a running one.

Message handlers register by type name (``register``). Task 6 wired the
handshake and the dispatch table; Task 7 added the chat and turn handlers
(``chat.new``, ``chat.open``, ``chat.stop``, ``chat.alias``, ``chat.remove``,
``message.send``, ``turn.stop``) and the per-chat engine callbacks that
stamp every engine event with the chat's ``seq`` and broadcast it.

A turn, as the gateway runs it: ``message.send`` emits ``turn.started``,
``user.text`` (the text as the engine receives it) and ``chat.state
working``, then hands the text to the engine; the engine's
events stream through ``engine_event``; its ``turn.finished`` ends the turn
and the chat goes back to ``idle``. ``turn.stop`` interrupts the engine and
the finish that follows is reported as ``outcome=stopped`` (synthesised,
and the wedged engine closed, if it never sends one within a grace
period). ``chat.stop`` closes the engine outright; a later send starts a
fresh engine resuming the same session.

Cards (Task 8): a permission or question from the engine goes through the
``CardBroker`` (``cards.py``). The chat is ``waiting on you`` while a card
is open and back to ``working`` once it resolves with the turn still
running; ``card.answer`` resolves it (``card.answered`` goes in the ring so
a replay closes the card too), ``turn.stop`` / ``chat.stop`` /
``chat.remove`` / gateway stop cancel it (``card.cancel`` with the reason),
and a card held while no app is attached is denied after the hold with
``nobody was there to answer``. ``chat.open`` re-sends the chat's open
cards after ``chat.live``. Nothing is ever allowed by default.

Artifacts (Task 9): every turn has a ``TurnCollector`` (``artifacts.py``)
fed from the engine's ``tool.started`` and ``text.delta`` events. When the
turn ends — the engine's own finish, or the one the gateway synthesises on
``turn.stop`` / ``chat.stop`` — the collector settles, each artifact is
sent as ``artifact.created`` (stamped, in the ring, in the index) just
before ``turn.finished``, with ``open`` on the newest viewable one only.
``POST /v1/artifact`` (``Authorization: Bearer <token>``, body ``{chat,
location, title?}``) is the producer seam: its artifact is reported at
once with ``open=true``. ``artifact.opened`` from the app is telemetry
and is acknowledged with nothing.

History (Task 10): ``chat.open`` replays from the ring when the ring can
serve ``since`` (or the chat was created this launch and nothing has
fallen off); otherwise — first open after a gateway restart, or ``since``
older than the ring — the engine's transcript is read (``read_history``)
and translated (``history_events``) into ``chat.history``, the chat's
stored artifacts follow as ``artifact.created open=false``, then
``chat.live``. A missing transcript is an empty history, not an error.

Files (Task 12): ``files.list {root, path}`` answers with the entries of
one directory — directories first, names in case-insensitive order,
hidden entries skipped. ``root`` is a name from ``hello.roots`` or
``chat`` (the chat's own folder, with ``chat`` set); ``path`` is relative
to it. A path that leaves the root once ``..`` and symlinks are resolved
is ``error code=files.outside_root``; a root name the gateway does not
offer is ``files.unknown_root``; a path that is not an existing directory
is ``files.not_found``. The reply is a direct answer (``id``), not a
history event: it carries no ``seq``.

Lifecycle (Task 11): the deployment's ``before_first_chat`` command runs
once per gateway launch, before the first engine starts (``chat.new``, or
``message.send`` on a chat restored from the index); its
lines go to the app as chat-less ``status.set`` frames, and a non-zero
exit or a timeout answers the request with
``error code=lifecycle.before_first_chat_failed`` (carrying the command's
last line) and creates no chat, so the next ``chat.new`` tries again.
``gateway.stop`` from the app, or SIGTERM/SIGINT to the process, takes
``stop``: every running turn is interrupted and reported
(``turn.finished outcome=stopped``, ``chat.state idle``), every engine is
closed, ``on_stop`` runs with its lines as ``status.set``, the index is
persisted, and ``stopping`` is set for the main loop to ``shutdown`` and
exit 0. Quitting the app only detaches; stopping is this explicit path.

Sessions (v0.2): a session is a chat. ``session.renew`` is checked in its
handler and run as a task (its log step is a whole turn, and the frames
that answer that turn's cards must still be read): the log step —
a plug-in's ``on_renew``, else ``log_prompt`` sent as a message — runs as
an ordinary turn, then the chat is ended and the next one created in the
same folder with ``parent`` set; ``chat.state`` for both, then
``session.renewed``, then ``chat.list``. A log step that does not finish
cleanly ends nothing (v0.36.2): the chat stays live and the renewal is
refused with ``session.not_logged``. In ``single`` presentation
``chat.new`` is refused while a session is live. After every turn the
engine's context reading goes out as ``context.usage`` (from its own task:
a failure is logged and skipped); its ``PreCompact`` hook becomes a stamped
``chat.compacted``. ``files.search`` answers from Spotlight under a root
(``search.py``) or from a plug-in's ``search``.

Logging and services (v0.4): ``session.log`` runs the same log step in the
live session without ending it (as a task, like a renewal; sends are
``chat.busy`` meanwhile) and answers ``session.logged`` then ``chat.list``.
Every finished turn marks the session as having unlogged work; a log step
that finishes cleanly (by ``session.log`` or a renewal) sets ``logged_at``
and clears it, and ``ChatSummary.unlogged`` is that mark when the
deployment can log. The ``ServiceMonitor`` (``services.py``) runs the
deployment's ``[[services]]`` checks; every connection gets
``services.status`` right after ``hello`` and ``chat.list``, and every
change is broadcast. ``service.restart`` runs a service's restart command
and checks it again.

Titles and the deployment's services (v0.8): when a session's first turn
(a ``message.send``, never a log step or an unknown command's empty turn)
finishes ``done``, a background task asks the ``titler`` (``titles.py``)
for a title; it replaces the first-line title, is persisted, and goes out
in ``chat.list``. It never replaces an alias or a title set any other way,
and a failure leaves the first line. ``titles = "first_line"`` or no
``titler`` makes no call. The services come from a plug-in's
``services_status``, else ``[deployment] status``, else the
``[[services]]`` checks; ``services.restart_all`` runs a plug-in's
``restart_services``, else ``[deployment] restart``, and is answered by
the ``services.status`` that follows (plus ``error
code=services.restart_failed`` when it failed).

Messages while the agent works (v0.11, item 74): a ``message.send`` during
a turn or the log step, from an app that declared ``queue.v1``, is held
(``chat.queued``, then ``chat.queue`` with the list) instead of refused
``chat.busy``. At the main agent's next tool result the gateway writes the
held messages into the turn (``Engine.inject``) and each becomes a
``user.text`` there; one still held when the turn ends is sent as the next
turn, one at a time, in order (after the log step, when one runs; in the
following session, after a renewal). A message that starts with a slash
command is never written mid-turn: it waits for the turn's end, as do the
ones behind it. ``chat.unqueue`` takes one back. ``turn.stop`` hands every
held message back (``chat.queue`` with ``returned``, for the app's
composer), and the stopped turn's end does the same for any queued while it
wound down: nothing held goes on its own after a stop (Larry, 10-30).
``chat.stop`` and ``chat.remove`` drop the queue. ``chat.open`` sends ``chat.queue`` after
``chat.live``.
"""

from __future__ import annotations

import asyncio
import contextlib
import http
import json
import logging
import os
import re
import secrets
import signal
import time
import unicodedata
import uuid
from collections.abc import Awaitable, Callable, Coroutine, Mapping, Sequence
from dataclasses import asdict, dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlsplit

from pydantic import ValidationError
from websockets.asyncio.server import Server, ServerConnection, serve
from websockets.exceptions import ConnectionClosed
from websockets.http11 import Request, Response
from websockets.server import ServerProtocol

from .agents import AgentTracker
from .apps import AppHost, build_ui_map
from .artifacts import (
    TurnCollector,
    artifact_for_location,
    from_tool,
    is_sign_in,
    is_sign_in_return,
    is_url,
    is_viewable,
    media_for,
)
from .cards import CardBroker, question_card
from .chats import Chat, ChatRegistry, UnknownChat, title_from
from .cc_version import PROMPT_CHANGED, CachedVersion
from .config import MODELS_CAPABILITY, SPACES_CAPABILITY, Config, ConfigError, ConfigLayers, hello_for, read_config_layers, local_config_path, with_default_spaces
from .engine import (
    READ_ONLY_TOOLS,
    STILL_LOADING_TEXT,
    ContextReading,
    Engine,
    PermissionDecision,
    QuestionDeclined,
    Shown,
    SessionPrompt,
    append_prompt_line,
    final_system_prompt,
    prompt_fingerprint,
    prompt_header_version,
    session_prompt,
    friendly_model_name,
    CONTINUE_TEXT,
    SIGNIN_CONTINUED_NOTICE,
    SIGNIN_CONTINUED_TEXT,
    history_events,
    read_history,
    context_reading,
    transcript_times,
    transcript_tokens,
)
from . import diagnostics as diagnostics_mod
from . import idle as idle_mod
from . import signin as signin_mod
from .signin import SIGNIN_EXPIRED, SigninCommand, SigninWaitState, kinds_for, match_kind, poll_interval
from .images import ATTACHMENT_HEADER, NOT_IMAGE_NOTICE_KIND, image_blocks
from .lifecycle import CommandFailed, run_lifecycle_command
from .lifecycle import run_command as run_shell_command
from .mcp_inventory import CliRunner, SubprocessCli, plugin_paths_for_engine, servers_for_engine
from .mcp_settings import McpSettings, ToolPolicy, normalise_server, strip_url_queries
from .mcp_signin import SigninCards
from .plugin_settings import PluginSettings
from .messages import (
    SIGNIN_CAPABILITY,
    SigninCode,
    SigninOpen,
    SigninStop,
    SigninWait,
    AGENT_FRAME_TYPES,
    AGENTS_CAPABILITY,
    AgentStarted,
    APP_FRAME_TYPES,
    APPS_CAPABILITY,
    DEPLOYMENT_MESSAGE_CAPABILITY,
    DeploymentMessage,
    AppCallTool,
    AppContext,
    AppMessage,
    AppReload,
    PROTOCOL_VERSION,
    QUEUE_CAPABILITY,
    TASKS_CAPABILITY,
    MESSAGES_ATTACHMENTS_CAPABILITY,
    SERVICES_STUCK_CAPABILITY,
    SPEND_CAPABILITY,
    IDLE_CAPABILITY,
    BOARD_CAPABILITY,
    BOARD2_CAPABILITY,
    MCP_PLUGINS_CAPABILITY,
    BoardAnswer,
    BoardCleared,
    BoardEarlier,
    BoardEarlierRow,
    BoardHistory,
    BoardJobRow,
    BoardSchedule,
    BoardSnapshot,
    BoardStop,
    BoardTaskChanged,
    BoardTaskRow,
    RunAnswerRequest,
    RunAsk,
    RunReport,
    ScheduleReport,
    THREADS_CAPABILITY,
    AgentCommand,
    Artifact,
    ArtifactCreated,
    ArtifactOpened,
    CardAnswer,
    CardAnswered,
    CardAsk,
    ChatAlias,
    ChatRetitle,
    ChatCommands,
    ChatCompacted,
    ChatHistory,
    ChatList,
    ChatLive,
    ChatNotice,
    NoticeFile,
    ChatNew,
    ChatOpen,
    ChatQueue,
    ChatQueued,
    ChatRemove,
    ChatState,
    ChatStateWord,
    ConfigStale,
    ChatStop,
    ChatUnqueue,
    ClientMessage,
    ContextUsage,
    Entry,
    Envelope,
    Error,
    FilesList,
    FilesListRequest,
    FilesRoots,
    FilesEdited,
    FilesRootsSet,
    FilesResults,
    FilesSearch,
    GatewayStop,
    HelloClient,
    MessageSend,
    ModelChoice,
    Models,
    McpAdd,
    DIAGNOSTICS_CAPABILITY,
    DiagnosticsCapture,
    DiagnosticsDelete,
    DiagnosticsGet,
    DiagnosticsSet,
    DiagnosticsState,
    McpList,
    McpServers,
    McpReconnect,
    McpRemove,
    MCP_SIGNIN_CAPABILITY,
    McpSignIn,
    McpSignin,
    McpSignInCancel,
    McpSigninDismiss,
    McpSignOut,
    McpToggle,
    McpToolPolicy,
    PluginsConfigure,
    PluginsDetailsRequest,
    PluginsInstall,
    PluginsList,
    PluginsMarketplaceAdd,
    PluginsMarketplaceUpdate,
    PluginsOptionsRequest,
    PluginsSetEnabled,
    PluginsUninstall,
    PluginsUpdate,
    ModelSet,
    Outcome,
    ProtocolError,
    QueuedMessage,
    Root,
    ServerMessage,
    Service,
    ServiceRestart,
    ServicesRestartAll,
    SessionsClear,
    ViewerAct,
    ViewerResult,
    ViewerSettings,
    ServicesStatus,
    SpendReport,
    SpendSettings,
    IdleSettings,
    IdleState,
    SpendSummary,
    TEAM_CAPABILITY,
    TeamCheck,
    TeamGet,
    TeamIntervalSet,
    TeamResolve,
    TeamResult,
    TeamSeen,
    TeamSendingSet,
    TeamSendNow,
    TeamShareCancel,
    TeamShareCard,
    TeamShareDraft,
    TeamSharePrepare,
    TeamShareSend,
    TeamState,
    TeamStop,
    SpaceAct,
    SpaceInfo,
    SpaceRefresh,
    SpaceRemove,
    SpaceRename,
    SpacesList,
    SessionLog,
    SessionLogged,
    SessionMode,
    SessionRenew,
    SessionRenewed,
    StatusSet,
    TextDelta,
    ThreadClose,
    ThreadDiscard,
    ThreadDismiss,
    ThreadInfo,
    ThreadProposal,
    ThreadStart,
    ToolFinished,
    ToolStarted,
    TurnFinished,
    TurnStarted,
    TurnStop,
    UpdateAvailable,
    UpdateCheck,
    UpdateChecked,
    UserText,
    dump,
    parse_client,
)
from .plugins import Plugins, RenewContext
from .search import Runner, clean_hits, run_command, search_files
from .services import ServiceMonitor, command_restart, command_status, hook_restart, hook_status
from .session_numbers import NEXT_NUMBER_TIMEOUT, shown_number
from .board import (
    Board, BoardFeed, CloseCause, BoardTask, Earlier, RunEnded, RunUnknown, Schedule, ScheduledJob, is_run_id,
    row as board_row, stop_targets,
)
from .runs import LookFailed, ProcessRef, TerminalShell, alive as process_alive, identify_run, signal_run
from .state import PromptRecord, ProposalRecord, QuestionOutcome, ShareCardRecord, StateDir
from .threads import (
    CLOSE_LOGGING,
    CLOSE_PLAIN,
    CLOSED,
    EMPTY_BRIEF,
    limit_message,
    MAIN_PROMPT,
    peer_label,
    peer_name,
    peers_prompt,
    BRIEF_NOT_SENT,
    RENEW_MESSAGE,
    SHARE_OFFERED,
    SHARE_REFUSAL_PREFIX,
    NO_NAME_MESSAGE,
    USED_MESSAGE,
    not_a_file,
    proposed_text,
    thread_label,
    thread_prompt,
    use_key,
)
from . import deployment_messages as dmsg
from . import spaces as spaces_mod
from .spaces import Space, SpaceError, SpacesWatcher
from .viewer import MARKS_CAPABILITY, SHOW_CAPABILITY, STOPPED, VIEWER_CAPABILITY, ViewerBridge
from .titles import REPLY_CHARS, TITLE_TIMEOUT, Titler, generate_title, settings_env
from .team import INTERVALS as TEAM_INTERVALS
from .team import TeamMonitor, TeamSource
from .update import UPDATE_CHECK_SECONDS, CheckResult, run_check

log = logging.getLogger(__name__)

# v0.24 §3: said once when a custom prompt file can't be read at a session's start.
PROMPT_FALLBACK_TEXT = "The custom system prompt could not be read or is empty; this session uses Claude Code's prompt."
NONE_PROMPT_NOTE = (
    'system_prompt = "none" is kept for older configs; "custom" with system_prompt_file is the way to set the whole prompt'
)

HOST = "127.0.0.1"
# The largest frame the gateway takes from the app (a viewer screenshot is the big one).
MAX_INBOUND_BYTES = 16 * 2**20
PROTOCOL_PATH = "/v1"
READY_PREFIX = "PORTICO_READY"

# Plain-HTTP limits: a producer call is a small JSON object, a health probe
# has no body at all. Anything larger is not ours.
HTTP_HEAD_LIMIT = 64 * 1024
HTTP_BODY_LIMIT = 4 * 1024 * 1024
HTTP_BODY_TIMEOUT = 10.0

# WebSocket close codes (RFC 6455 §7.4.1).
CLOSE_GOING_AWAY = 1001
# v0.36: the Board's changes are sent together, this long after the first of them.
BOARD_DELAY_SECONDS = 0.2
# v0.38: how often the gateway looks at the process of each run a deployment reported, and how
# long after Stop's SIGTERM a run that is still there is sent SIGKILL.
RUN_WATCH_SECONDS = 2.0
RUN_KILL_AFTER_SECONDS = 10.0
# The most runs open at once; a first report past it is refused.
RUN_LIMIT = 200
# How many earlier runs one ``board.history`` carries.
EARLIER_PAGE = 20
# What a ``BoardTaskRow`` gained with ``board.v2``. An app that lists only ``board.v1`` is sent
# its rows without these keys: exactly what v0.37 sent it.
BOARD2_ROW_FIELDS = frozenset({"owner", "job", "when", "detail", "can_answer", "asked_in", "can_stop"})
CLOSE_PROTOCOL_ERROR = 1002
CLOSE_POLICY = 1008

# How often the gateway looks at the config file's modification time.
CONFIG_CHECK_SECONDS = 10.0

# After ``turn.stop`` the engine is given this long to send its own
# ``turn.finished``; then the gateway ends the turn itself, and closes the
# engine, so the app is never left on a turn that cannot finish.
STOP_GRACE_SECONDS = 15.0

# A message that starts with a slash command: ``/word`` (``plugin:word``
# too) followed by a blank or the end. ``/Users/...`` is a path, not one.
SLASH_COMMAND = re.compile(r"^/([A-Za-z0-9][\w:.-]*)(?:\s|$)")

# Portico's own commands, which the app acts on (``/new`` renews the
# session, ``/log`` logs it without ending it: v0.4).
# v0.18 (ruling 15): ``/mcp`` and ``/plugin`` open Settings in the app; an
# older app that sends them hears ``SETTINGS_NOTICE`` and nothing reaches the agent.
SETTINGS_COMMANDS: frozenset[str] = frozenset({"mcp", "plugin"})
SETTINGS_NOTICE = "Open Settings to manage MCP servers and plugins."
# v0.18 (ruling 10): why an MCP tool ran with no card.
POLICY_ALLOW_NOTE = "Set to run without asking in Settings"
# R-c33: why a read-only MCP tool ran with no card, by its default.
READ_ONLY_ALLOW_NOTE = "Only reads; runs without asking"
# R-c33: how long a permission waits on the engine's MCP status to learn a tool is read-only.
READ_ONLY_LOOKUP_TIMEOUT = 5.0
PORTICO_COMMANDS: frozenset[str] = frozenset({"new", "log", *SETTINGS_COMMANDS})

# v0.31 (PORT-98): the ``chat.notice`` that names the documents a turn made.
CREATED_NOTICE_KIND = "files.created"
CREATED_NOTICE_PREFIX = "Created "
# The ``chat.notice`` a log step that did not finish cleanly leaves (v0.7).
LOG_STEP_UNFINISHED = "The log step didn't finish; the session isn't logged"
# v0.36.2: Log and start new whose log step did not finish cleanly ends nothing.
RENEW_NOT_LOGGED = "The log step didn't finish; the session isn't logged and stays open"
# What a hook's words are cut to in the conversation.
BLOCKED_WORDS_MAX = 600


def slash_command(text: str) -> str | None:
    """The command a message starts with (without ``/``), or ``None``.

    A word that reads as a path is not a command: one with a ``.`` in it
    (``/file.md summarize``), or one that names something on disk at the
    root (``/tmp please summarize``, ``/etc``). The message goes through.
    """
    m = SLASH_COMMAND.match(text.lstrip())
    if not m:
        return None
    word = m.group(1)
    if "." in word or os.path.lexists("/" + word):
        return None
    return word


def _resolved(folder: Path | str) -> Path:
    """``folder`` resolved, or as given when it cannot be."""
    try:
        return Path(folder).expanduser().resolve()
    except OSError:
        return Path(folder)


def home_relative(path: Path) -> str:
    """``path`` with the home folder written ``~`` (v0.11), as a person reads it."""
    try:
        return "~/" + str(Path(path).relative_to(Path.home()))
    except ValueError:
        return str(path)


def _now() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _frame_type(raw: str | bytes) -> str | None:
    """The ``type`` of a frame without parsing it fully; ``None`` when it has none."""
    try:
        obj = json.loads(raw)
    except (ValueError, TypeError):
        return None
    if not isinstance(obj, dict):
        return None
    kind = obj.get("type")
    return kind if isinstance(kind, str) else None


# --- turns: helpers ----------------------------------------------------------


EDITED_MAX = 20  # per chat; the oldest is dropped
EDITED_PATH_MAX = 1024


def not_plain_path_char(c: str) -> bool:
    """A character an edited path may not hold: a parenthesis, or any control, line or paragraph
    separator (Unicode Cc, Zl, Zp: C0, DEL, C1 with NEL, U+2028, U+2029). ``images._EDITED_NOTE``
    is the same rule."""
    return c in "()" or unicodedata.category(c) in ("Cc", "Zl", "Zp")


def edited_note(paths: list[str], folder: Path) -> str:
    """The note ahead of the person's next message (v0.20 §2.7); empty for no paths.

    Exactly ``(Edited in the viewer since your last message: a.md, b.md)`` and a blank line.
    A path inside ``folder`` is shown relative to it, any other absolute.
    """
    if not paths:
        return ""
    names: list[str] = []
    for raw in paths:
        try:
            names.append(str(Path(raw).relative_to(folder)))
        except ValueError:
            names.append(raw)
    return f"(Edited in the viewer since your last message: {', '.join(names)})\n\n"


def with_attachments(text: str, attachments: list[str]) -> str:
    """``text`` with the attachment block appended; unchanged when there are none."""
    if not attachments:
        return text
    return text + "\n\n" + ATTACHMENT_HEADER + "\n" + "\n".join(f"- {path}" for path in attachments)


def check_attachments(paths: list[str]) -> list[str]:
    """Every attachment must be an absolute path to an existing file; otherwise ``attachment.missing``."""
    checked: list[str] = []
    for raw in paths:
        path = Path(raw)
        if not path.is_absolute():
            raise ProtocolError("attachment.missing", f"attachment path is not absolute: {raw}")
        if path.is_dir():
            raise ProtocolError("attachment.missing", f"attachment is a directory, not a file: {raw}")
        if not path.is_file():
            raise ProtocolError("attachment.missing", f"attachment does not exist: {raw}")
        checked.append(str(path))
    return checked


# --- files: helpers -----------------------------------------------------------

# The chat's own folder is always offered under this root name, next to the
# deployment's ``roots`` from config.
CHAT_ROOT = "chat"


def list_directory(root: Path, rel: str) -> tuple[str, list[Entry]]:
    """List ``rel`` under ``root``: dirs first, names case-insensitive, hidden skipped.

    Returns the normalised relative path (``""`` for the root itself) and
    the entries. ``rel`` must stay inside ``root`` once ``..`` and symlinks
    are resolved, or ``files.outside_root`` is raised; a path that is not an
    existing directory is ``files.not_found``. The root itself may be a
    symlink (a config root often is); only a path that leaves it is refused.
    """
    base = Path(root).resolve()
    requested = Path(rel)
    if requested.is_absolute():
        raise ProtocolError("files.outside_root", f"path must be relative to the root: {rel}")
    target = (base / requested).resolve()
    try:
        relative = target.relative_to(base)
    except ValueError:
        raise ProtocolError("files.outside_root", f"path leaves the root: {rel}") from None
    if not target.is_dir():
        raise ProtocolError("files.not_found", f"not a directory under the root: {rel}")
    dirs: list[Entry] = []
    files: list[Entry] = []
    with os.scandir(target) as it:
        for item in it:
            if item.name.startswith("."):
                continue
            try:
                is_dir = item.is_dir()
            except OSError:
                is_dir = False
            if is_dir:
                dirs.append(Entry(name=item.name, dir=True))
                continue
            try:
                size: int | None = item.stat().st_size
            except OSError:
                size = None
            files.append(Entry(name=item.name, dir=False, size=size))
    return relative.as_posix() if relative.parts else "", sorted(dirs, key=_entry_key) + sorted(files, key=_entry_key)


def _entry_key(entry: Entry) -> tuple[str, str]:
    """Case-insensitive order; the exact name breaks ties so the order is stable."""
    return (entry.name.casefold(), entry.name)


# --- what an app is sent (v0.10) ------------------------------------------------

_CAPABILITIES_ATTR = "portico_capabilities"


def _set_capabilities(conn: ServerConnection, capabilities: list[str]) -> None:
    setattr(conn, _CAPABILITIES_ATTR, frozenset(capabilities))


# v0.35.1: what the agent hears when it asks the viewer for a sign-in page, or for where one comes back to.
SIGN_IN_NOT_SHOWN = (
    "Not shown: a sign-in can't be finished in the viewer. "
    "Give the person the sign-in link in your reply, to open in their browser."
)


def _has_host(url: str) -> bool:
    """An ``http(s)`` address with a host name and no spaces (v0.17: ``https://`` alone is not one)."""
    if any(c.isspace() for c in url):
        return False
    try:
        return bool(urlsplit(url).hostname)
    except ValueError:
        return False


_EXTRA_ROOTS_ATTR = "portico_extra_roots"


def _extra_roots(conn: ServerConnection) -> list[Root]:
    """The folders this connection added to the Files pane (``files.roots.set``); gone with the connection."""
    return getattr(conn, _EXTRA_ROOTS_ATTR, [])


_HELLO_SENT_ATTR = "portico_hello_sent"


def _mark_hello_sent(conn: ServerConnection) -> None:
    """v0.22: this connection has been sent its ``hello``; other frames may follow it now."""
    setattr(conn, _HELLO_SENT_ATTR, True)


def _hello_sent(conn: ServerConnection) -> bool:
    return bool(getattr(conn, _HELLO_SENT_ATTR, False))


def _capabilities(conn: ServerConnection) -> frozenset[str]:
    return getattr(conn, _CAPABILITIES_ATTR, frozenset())


def _answer_text(answer: CardAnswer) -> str | None:
    """What the person answered on a one-question card, as text; none when it was cancelled, declined or left empty."""
    body = answer.answer
    if body.get("cancelled") is True or "declined" in body:
        return None
    answers = body.get("answers")
    if not isinstance(answers, dict) or not answers:
        return None
    value = next(iter(answers.values()))
    text = ", ".join(str(part) for part in value) if isinstance(value, list) else str(value)
    return text.strip() or None


def run_answer_notice(card: CardAsk, said: str) -> str:
    """The line a conversation keeps once a run's question was answered in it: who asked what, and the answer."""
    asked = card.questions[0] if card.questions else None
    name = (asked.header if asked is not None else None) or card.title or "Scheduled work"
    return f"{name} asked: {asked.question if asked is not None else ''}\nYou answered: {said}"


async def _never() -> bool:
    """A run with no process on record is never alive."""
    return False


def _look(ref: ProcessRef) -> bool | None:
    """Whether ``ref``'s process is alive; none when the look failed, which says nothing of it."""
    try:
        return process_alive(ref)
    except LookFailed as e:
        log.warning("board: %s; looking again at the next turn", e)
        return None


def _is_agent_frame(msg: Any) -> bool:
    """A v0.10 subagent or workflow frame, or a tool row from inside a subagent."""
    if getattr(msg, "type", None) in AGENT_FRAME_TYPES:
        return True
    return isinstance(msg, (ToolStarted, ToolFinished)) and msg.agent_id is not None


def _is_task_start(msg: Any) -> bool:
    """A v0.21 ``agent.started`` for a background command or Monitor."""
    return isinstance(msg, AgentStarted) and msg.task is not None


def _with_attachment_block(msg: UserText) -> UserText:
    """``msg`` as a gateway before v0.19 sent it: the "Attached files:" block in ``text``, no ``attachments``."""
    return msg.model_copy(update={"text": with_attachments(msg.text, msg.attachments), "attachments": []})


def _without_details(card: CardAsk) -> CardAsk:
    """``card`` with no question's ``detail`` (v0.38): how an app without ``board.v2`` is sent it."""
    if not card.questions or not any(q.detail for q in card.questions):
        return card
    return card.model_copy(update={"questions": [q.model_copy(update={"detail": None}) for q in card.questions]})


def wire(msg: Any, capabilities: frozenset[str]) -> str:
    """``msg`` (already through ``for_app``) as the text sent to an app with ``capabilities``.

    A Board row for an app without ``board.v2`` leaves out the keys that
    capability added (``BOARD2_ROW_FIELDS``), false ones included: such an
    app gets exactly the keys v0.37 sent.
    """
    if BOARD2_CAPABILITY not in capabilities:
        if isinstance(msg, BoardTaskChanged):
            return msg.model_dump_json(exclude_none=True, exclude={"task": set(BOARD2_ROW_FIELDS)})
        if isinstance(msg, BoardSnapshot):
            return msg.model_dump_json(exclude_none=True, exclude={"tasks": {"__all__": set(BOARD2_ROW_FIELDS)}})
    return dump(msg)


def for_app(msg: Any, capabilities: frozenset[str]) -> Any:
    """``msg`` as an app with ``capabilities`` may be sent it; ``None`` when it may not.

    An app that did not declare ``agents.v1`` is sent no ``agent.*`` or
    ``workflow.*`` frame and no tool row from inside a subagent, live or in
    a ``chat.history`` (an older app's decoder refuses a whole history
    holding a type it does not know). The ring keeps everything; ``seq``
    gaps are harmless, the app only skips what it has already seen.
    ``chat.queue`` and ``chat.queued`` go only to an app with ``queue.v1``.
    ``models`` goes only to an app with ``models.v1`` (v0.15).
    ``spend.summary`` goes only to an app with ``spend.v1`` (v0.30).
    ``board.schedule`` and ``board.history`` go only to an app with ``board.v2`` (v0.38); an app
    without it is sent no run (a task with no ``chat``), in a snapshot, as a ``board.task`` or
    among a ``board.cleared``'s ids, and no question's ``detail``. ``wire`` then leaves the keys
    ``board.v2`` added out of the rows it is sent.
    ``idle.state`` goes only to an app with ``idle.v1`` (v0.35).
    ``thread.proposal`` goes only to an app with ``threads.v1`` (v0.16).
    ``deployment.message`` goes only to an app with ``messages.deployment.v1`` (v0.22).
    ``app.*`` goes only to an app with ``apps.v1`` (v0.18), live or in a ``chat.history``.
    A ``stuck`` service reaches an app without ``services.stuck.v1`` as ``down`` (v0.17).
    ``mcp.servers`` reaches an app without ``mcp.plugins.v1`` with no ``plugin`` rows (v0.36.3).
    ``user.text`` reaches an app without ``messages.attachments.v1`` with its attachment
    block in ``text`` and no ``attachments`` (v0.19), live or in a ``chat.history``.
    """
    if isinstance(msg, SpendSummary) and SPEND_CAPABILITY not in capabilities:
        return None  # v0.30: an app that did not declare spend.v1 cannot decode spend.summary
    if isinstance(msg, (BoardSnapshot, BoardTaskChanged, BoardCleared)) and BOARD_CAPABILITY not in capabilities:
        return None  # v0.36: an app that did not declare board.v1 cannot decode the board's frames
    if BOARD2_CAPABILITY not in capabilities:
        # v0.38: an app from before runs is sent what v0.37 sent it, and nothing more.
        if isinstance(msg, (BoardSchedule, BoardHistory)):
            return None
        if isinstance(msg, BoardTaskChanged) and msg.task.chat is None:
            return None
        if isinstance(msg, BoardSnapshot) and any(t.chat is None for t in msg.tasks):
            msg = msg.model_copy(update={"tasks": [t for t in msg.tasks if t.chat is not None]})
        if isinstance(msg, BoardCleared) and any(is_run_id(i) for i in msg.tasks):
            kept = [i for i in msg.tasks if not is_run_id(i)]
            if not kept:
                return None  # only runs left: it never heard of them
            msg = msg.model_copy(update={"tasks": kept})
        if isinstance(msg, CardAsk):
            msg = _without_details(msg)
        elif isinstance(msg, ChatHistory) and any(isinstance(e, CardAsk) and e.questions and any(q.detail for q in e.questions) for e in msg.events):
            msg = msg.model_copy(update={"events": [_without_details(e) if isinstance(e, CardAsk) else e for e in msg.events]})
    if isinstance(msg, DiagnosticsState) and DIAGNOSTICS_CAPABILITY not in capabilities:
        return None  # v0.37: an app that did not declare diagnostics.v1 cannot decode diagnostics.state
    if isinstance(msg, IdleState) and IDLE_CAPABILITY not in capabilities:
        return None  # v0.35: an app that did not declare idle.v1 cannot decode idle.state
    if isinstance(msg, ContextUsage) and msg.percent is None and IDLE_CAPABILITY not in capabilities:
        return None  # v0.35: an app from before it requires the percent
    if isinstance(msg, ServicesStatus) and SERVICES_STUCK_CAPABILITY not in capabilities:
        if any(s.state == "stuck" for s in msg.services):
            msg = msg.model_copy(
                update={"services": [s.model_copy(update={"state": "down"}) if s.state == "stuck" else s for s in msg.services]}
            )
    if isinstance(msg, McpServers) and MCP_PLUGINS_CAPABILITY not in capabilities:
        if any(r.group == "plugin" for r in msg.servers):
            # v0.36.3: an older app's decoder refuses a group it does not know, and with it the whole list.
            msg = msg.model_copy(update={"servers": [r for r in msg.servers if r.group != "plugin"]})
    if isinstance(msg, (TeamState, TeamResult, TeamShareDraft, TeamShareCard)) and TEAM_CAPABILITY not in capabilities:
        return None
    if isinstance(msg, SpacesList) and SPACES_CAPABILITY not in capabilities:
        return None  # v0.12: an app that did not declare spaces.v1 cannot decode spaces.list
    if isinstance(msg, DeploymentMessage) and DEPLOYMENT_MESSAGE_CAPABILITY not in capabilities:
        return None  # v0.22: an app that cannot dock a message from the deployment is sent none
    if MCP_SIGNIN_CAPABILITY not in capabilities:
        # v0.37: an app that did not list mcp.signin.v1 cannot decode the card, live or in a history.
        if isinstance(msg, McpSignin):
            return None
        if isinstance(msg, ChatHistory) and any(isinstance(e, McpSignin) for e in msg.events):
            msg = msg.model_copy(update={"events": [e for e in msg.events if not isinstance(e, McpSignin)]})
    if isinstance(msg, SigninWait) and SIGNIN_CAPABILITY not in capabilities:
        return None  # v0.25: an app without signin.v1 shows no sign-in card
    if isinstance(msg, Models) and MODELS_CAPABILITY not in capabilities:
        return None  # v0.15: an app that did not declare models.v1 cannot decode models
    if isinstance(msg, (ChatQueue, ChatQueued)) and QUEUE_CAPABILITY not in capabilities:
        return None  # v0.11: an app that cannot show a queue never had one
    if isinstance(msg, ThreadProposal) and THREADS_CAPABILITY not in capabilities:
        return None  # v0.16: an app without threads.v1 shows no thread UI
    if APPS_CAPABILITY not in capabilities:
        # v0.18 (ruling 20): an app without apps.v1 keeps the plain tool rows.
        if getattr(msg, "type", None) in APP_FRAME_TYPES:
            return None
        if isinstance(msg, ChatHistory) and any(e.type in APP_FRAME_TYPES for e in msg.events):
            msg = msg.model_copy(update={"events": [e for e in msg.events if e.type not in APP_FRAME_TYPES]})
    if MESSAGES_ATTACHMENTS_CAPABILITY not in capabilities:
        # v0.19 (fix round 1, ruling C): an older app gets today's user.text, the block inside ``text``.
        if isinstance(msg, UserText) and msg.attachments:
            msg = _with_attachment_block(msg)
        elif isinstance(msg, ChatHistory) and any(isinstance(e, UserText) and e.attachments for e in msg.events):
            msg = msg.model_copy(
                update={"events": [_with_attachment_block(e) if isinstance(e, UserText) and e.attachments else e for e in msg.events]}
            )
    if TASKS_CAPABILITY not in capabilities:
        # v0.21: an app without tasks.v1 never hears of a background command or Monitor; the frames
        # that follow name an id it never saw, which it ignores.
        if _is_task_start(msg):
            return None
        if isinstance(msg, ChatHistory) and any(_is_task_start(e) for e in msg.events):
            msg = msg.model_copy(update={"events": [e for e in msg.events if not _is_task_start(e)]})
    if AGENTS_CAPABILITY in capabilities:
        return msg
    if _is_agent_frame(msg):
        return None
    if isinstance(msg, ChatHistory) and any(_is_agent_frame(e) for e in msg.events):
        return msg.model_copy(update={"events": [e for e in msg.events if not _is_agent_frame(e)]})
    return msg


@dataclass
class TurnRun:
    """One turn in flight on a chat."""

    turn: int
    collector: TurnCollector
    stop_requested: bool = False
    # Whether the text went to the engine: a turn ended before that (its
    # engine could not start, or a stop came first) is neither work the log
    # has not seen nor a reply.
    sent: bool = False
    finished: asyncio.Event = field(default_factory=asyncio.Event)
    # How the turn ended, once it has; a turn ended by closing its engine
    # (``chat.stop``, gateway stop) leaves it unset and counts as stopped.
    outcome: Outcome | None = None
    # v0.8: on a session's first turn, what the title is generated from (the
    # person's first message) and the first-line title it would replace;
    # ``reply`` collects the start of the agent's answer.
    title_message: str | None = None
    first_line_title: str | None = None
    reply: str = ""
    # v0.28: what the person sent for this turn, whichever turn it is: with
    # ``reply``, what "Name it for me" (``chat.retitle``) writes a name from.
    message: str | None = None
    # v0.26 (review L2): when the turn began, as epoch seconds (``_begin_turn``): a
    # sign-in wait after it fails counts a token written from then on.
    started_epoch: float | None = None
    # v0.35: the gateway summarizing an idle conversation, not a turn anyone sees: no
    # ``turn.*`` or ``chat.state`` frame, no work for the log, no reply. ``compacted``
    # is whether the engine began the summary.
    idle: bool = False
    compacted: bool = False


class ChatCallbacks:
    """The ``EngineCallbacks`` the server hands each chat's engine."""

    def __init__(self, server: GatewayServer, chat: Chat) -> None:
        self.server = server
        self.chat = chat
        # v0.28 (PORT-38): this chat's peer name while threads are on (``_start_engine`` sets it),
        # and whether a message to another session asks first (``[threads] messages``).
        self.peer_name: str | None = None
        self.peer_send: str = server.config.threads.messages

    def peer_label(self, name: str) -> str:
        """A peer name as the person reads it: "Main", "Thread 2", or the name of another session."""
        return peer_label(name, self.chat.folder.name)

    async def on_event(self, event: ServerMessage) -> None:
        await self.server.engine_event(self.chat, event)

    async def on_permission(
        self, tool: str, input: dict[str, Any], suggestions: list[dict[str, Any]], tool_use_id: str
    ) -> PermissionDecision:
        return await self.server.ask_permission(self.chat, tool, input, suggestions, tool_use_id)

    async def on_question(self, questions: list[dict[str, Any]], tool_use_id: str = "") -> dict[str, str | list[str]]:
        return await self.server.ask_question(self.chat, questions, tool_use_id)

    async def on_compacted(self, trigger: str) -> None:
        await self.server.compacted(self.chat, trigger)

    async def on_show(self, paths: list[str]) -> str | Shown | None:
        return await self.server.show_files(self.chat, paths)

    # v0.28: ``share_with_team``. The tool's handler is not told its ``tool_use_id``; the
    # ``PreToolUse`` hook hears it first with the call's input, as for ``open_thread``.
    SHARE_USES_KEPT = 20

    @property
    def shares_with_team(self) -> bool:
        """Whether this chat's agent gets ``share_with_team``: the deployment has team knowledge."""
        return self.server.team.active

    def note_share_use(self, tool_use_id: str, tool_input: dict[str, Any]) -> None:
        uses: list[tuple[tuple[str, tuple[str, ...]], str]] = getattr(self, "_share_uses", [])
        key = use_key(tool_input.get("note"), tool_input.get("files"))
        self._share_uses = [*uses, (key, tool_use_id)][-self.SHARE_USES_KEPT :]

    async def on_share_with_team(self, files: list[str], note: str) -> str:
        uses: list[tuple[tuple[str, tuple[str, ...]], str]] = getattr(self, "_share_uses", [])
        key = use_key(note, files)
        use = None
        for i, (noted, id) in enumerate(uses):
            if noted == key:
                use = id
                del uses[i]
                break
        return await self.server.propose_share(self.chat, files, note, use)

    @property
    def viewer_bridge(self) -> ViewerBridge:
        """v0.12: where the viewer tools send their acts."""
        return self.server.viewer

    @property
    def viewer_chat(self) -> int:
        return self.chat.number

    @property
    def comment_folders(self) -> list[Path]:
        """v0.23: where the comment tools may read and write: the chat's folder first, then the roots and spaces."""
        return self.server._shown_folders(self.chat)

    @property
    def agent_name(self) -> str:
        """v0.23: the comment tools' author, the agent name in the hello the app receives (after plug-ins)."""
        s = self.server
        return hello_for(s.config, s.epoch, s.version, s.plugins, layers=s.config_layers).brand.agent_name

    @property
    def viewer_roots(self) -> list[Path]:
        """The deployment's roots (and the spaces folder), where a file may be shown from beside the chat's folder."""
        roots = [Path(root.path) for root in self.server.config.roots]
        if self.spaces_folder is not None:
            roots.append(self.spaces_folder)
        return roots

    @property
    def spaces_folder(self) -> Path | None:
        """v0.12: the spaces folder, one of the agent's own places (an extra directory for the engine)."""
        folder = self.server.config.spaces.folder
        return Path(folder) if folder else None


class MainChatCallbacks(ChatCallbacks):
    """Main's ``EngineCallbacks`` while threads are on (v0.16): the engine also gets ``open_thread``.

    The tool's handler is not told its ``tool_use_id``; a ``PreToolUse``
    hook hears it first with the call's input (``note_thread_use``), and the
    handler takes the oldest id noted for the same input (``use_key``). A
    call refused before it reaches the owner (an empty brief) leaves its id
    behind under its own input, never taken by another call; the newest
    ``THREAD_USES_KEPT`` are kept.
    """

    THREAD_USES_KEPT = 20

    def __init__(self, server: GatewayServer, chat: Chat) -> None:
        super().__init__(server, chat)
        self._thread_uses: list[tuple[tuple[str, tuple[str, ...]], str]] = []

    def note_thread_use(self, tool_use_id: str, tool_input: dict[str, Any]) -> None:
        key = use_key(tool_input.get("brief"), tool_input.get("files"))
        self._thread_uses = [*self._thread_uses, (key, tool_use_id)][-self.THREAD_USES_KEPT :]

    async def on_open_thread(self, brief: str, files: list[str]) -> str:
        key = use_key(brief, files)
        use = None
        for i, (noted, id) in enumerate(self._thread_uses):
            if noted == key:
                use = id
                del self._thread_uses[i]
                break
        return await self.server.propose_thread(self.chat, brief, files, use)


# --- plain HTTP on the WebSocket port ----------------------------------------


@dataclass
class HttpRequest:
    """One plain HTTP request as the gateway's routes see it."""

    method: str
    path: str
    query: dict[str, str] = field(default_factory=dict)
    headers: dict[str, str] = field(default_factory=dict)  # names lowercased
    body: bytes = b""

    def bearer(self) -> str | None:
        """The token from ``Authorization: Bearer <token>``, or ``None``."""
        value = self.headers.get("authorization", "")
        scheme, _, token = value.partition(" ")
        if scheme.lower() != "bearer" or not token.strip():
            return None
        return token.strip()

    def json(self) -> Any:
        """The body as JSON; raises ``HttpError(400)`` when it is not."""
        try:
            return json.loads(self.body.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as e:
            raise HttpError(http.HTTPStatus.BAD_REQUEST, f"body is not valid JSON: {e}") from e


@dataclass
class HttpResponse:
    """What a route returns. A ``dict``/``list`` body is sent as JSON."""

    status: int
    body: Any = None
    content_type: str = "application/json"

    @classmethod
    def json(cls, status: int, obj: Any) -> HttpResponse:
        return cls(status=int(status), body=obj)

    def serialize(self) -> bytes:
        body = self.body
        if isinstance(body, (dict, list)):
            payload = json.dumps(body).encode("utf-8")
        elif isinstance(body, str):
            payload = body.encode("utf-8")
        elif body is None:
            payload = b""
        else:
            payload = bytes(body)
        reason = http.HTTPStatus(self.status).phrase
        head = (
            f"HTTP/1.1 {self.status} {reason}\r\n"
            f"Content-Type: {self.content_type}\r\n"
            f"Content-Length: {len(payload)}\r\n"
            "Connection: close\r\n"
            "Server: portico-gateway\r\n"
            "\r\n"
        )
        return head.encode("ascii") + payload


class HttpError(Exception):
    """A route's refusal; becomes ``{"error": message}`` with the status, and ``"code"`` when one is given."""

    def __init__(self, status: int, message: str, *, code: str | None = None) -> None:
        super().__init__(message)
        self.status = int(status)
        self.message = message
        self.code = code


HttpHandler = Callable[[HttpRequest], Awaitable[HttpResponse]]


def _is_upgrade(head: bytes) -> bool:
    lowered = head.lower()
    return b"\r\nupgrade:" in lowered and b"websocket" in lowered


def _parse_head(head: bytes) -> tuple[str, str, dict[str, str], dict[str, str]]:
    """Request line and headers → (method, path, query, headers)."""
    try:
        text = head.decode("ascii")
    except UnicodeDecodeError as e:
        raise HttpError(http.HTTPStatus.BAD_REQUEST, "request head is not ASCII") from e
    lines = text.split("\r\n")
    parts = lines[0].split(" ")
    if len(parts) != 3 or not parts[2].startswith("HTTP/1."):
        raise HttpError(http.HTTPStatus.BAD_REQUEST, f"bad request line: {lines[0]!r}")
    method, target = parts[0].upper(), parts[1]
    headers: dict[str, str] = {}
    for line in lines[1:]:
        if not line:
            continue
        name, sep, value = line.partition(":")
        if not sep:
            raise HttpError(http.HTTPStatus.BAD_REQUEST, f"bad header line: {line!r}")
        headers[name.strip().lower()] = value.strip()
    split = urlsplit(target)
    query = {k: v[0] for k, v in parse_qs(split.query, keep_blank_values=True).items()}
    return method, split.path, query, headers


class _Connection(ServerConnection):
    """A ``ServerConnection`` that answers plain HTTP itself.

    Bytes are sniffed until the end of the request head. An upgrade request
    is handed to ``websockets`` untouched; anything else is read in full
    here, given to the gateway's HTTP handler, answered, and closed. The
    handshake task ``websockets`` started for the connection then sees the
    connection go away before any request and exits on its own.
    """

    def __init__(self, protocol: ServerProtocol, server: Server, *, http_handler: HttpHandler, **kwargs: Any) -> None:
        super().__init__(protocol, server, **kwargs)
        self._http_handler = http_handler
        self._mode: str | None = None  # None while sniffing, then "ws" or "http"
        self._buf = bytearray()
        self._head_end = 0
        self._more = asyncio.Event()
        self._gone = False
        self._http_task: asyncio.Task[None] | None = None

    # --- asyncio.Protocol -----------------------------------------------------

    def data_received(self, data: bytes) -> None:
        if self._mode == "ws":
            super().data_received(data)
            return
        self._buf.extend(data)
        if self._mode is None:
            end = self._buf.find(b"\r\n\r\n")
            if end < 0:
                if len(self._buf) > HTTP_HEAD_LIMIT:
                    self.transport.abort()
                return
            head = bytes(self._buf[:end])
            if _is_upgrade(head):
                self._mode = "ws"
                pending = bytes(self._buf)
                self._buf = bytearray()
                super().data_received(pending)
                return
            self._mode = "http"
            self._head_end = end + 4
            self._http_task = self.loop.create_task(self._serve_http(head))
        self._more.set()

    def eof_received(self) -> bool | None:
        if self._mode == "ws":
            return super().eof_received()
        # The client half-closed after sending its request; keep our side
        # open so the response can still go out.
        self._gone = True
        self._more.set()
        return True

    def connection_lost(self, exc: Exception | None) -> None:
        self._gone = True
        self._more.set()
        super().connection_lost(exc)

    # --- plain HTTP -----------------------------------------------------------

    async def _serve_http(self, head: bytes) -> None:
        try:
            request = await self._read_request(head)
            response = await self._http_handler(request)
        except HttpError as e:
            response = HttpResponse.json(e.status, {"error": e.message} | ({"code": e.code} if e.code else {}))
        except TimeoutError:
            response = HttpResponse.json(http.HTTPStatus.REQUEST_TIMEOUT, {"error": "request body did not arrive"})
        except Exception:
            log.exception("http handler failed")
            response = HttpResponse.json(http.HTTPStatus.INTERNAL_SERVER_ERROR, {"error": "internal error"})
        if self.transport.is_closing():
            return
        self.transport.write(response.serialize())
        self.transport.close()

    async def _read_request(self, head: bytes) -> HttpRequest:
        method, path, query, headers = _parse_head(head)
        raw_length = headers.get("content-length", "0")
        try:
            length = int(raw_length)
        except ValueError as e:
            raise HttpError(http.HTTPStatus.BAD_REQUEST, f"bad Content-Length: {raw_length!r}") from e
        if length > HTTP_BODY_LIMIT:
            raise HttpError(http.HTTPStatus.REQUEST_ENTITY_TOO_LARGE, f"body larger than {HTTP_BODY_LIMIT} bytes")
        if "transfer-encoding" in headers:
            raise HttpError(http.HTTPStatus.BAD_REQUEST, "chunked requests are not supported; send Content-Length")
        async with asyncio.timeout(HTTP_BODY_TIMEOUT):
            while len(self._buf) - self._head_end < length:
                if self._gone:
                    raise HttpError(http.HTTPStatus.BAD_REQUEST, "request body ended early")
                self._more.clear()
                await self._more.wait()
        body = bytes(self._buf[self._head_end : self._head_end + length])
        return HttpRequest(method=method, path=path, query=query, headers=headers, body=body)


# --- the gateway server ------------------------------------------------------

Handler = Callable[[Any, ServerConnection], Awaitable[None]]


# v0.15 (amended 11-02): the gateway-start model probe's bound; the CLI usually answers in a few seconds.
MODEL_PROBE_TIMEOUT = 30.0


def folder_missing_message(folder: Path | str) -> str:
    """v0.22.1: ``chat.folder_missing``'s message, which the app shows as it is."""
    return f"This conversation's folder no longer exists: {folder}. Start a new conversation in another folder."


# Review L8: the longest code ``signin.code`` takes.
SIGNIN_CODE_MAX = 256


class GatewayServer:
    """The WebSocket server, the HTTP routes, and the attached app."""

    def __init__(
        self,
        config: Config,
        state: StateDir,
        registry: ChatRegistry,
        engine_factory: Callable[[], Engine],
        version: str,
        plugins: Plugins | None = None,
        config_path: Path | None = None,
        titler: Titler | None = None,
        cli: CliRunner | None = None,
    ) -> None:
        # v0.14: no [spaces] folder means <state dir>/spaces (created here), treated like a configured one.
        config = with_default_spaces(config, state.path)
        self.config = config
        # v0.18: runs the bundled ``claude`` CLI for the person's plugins and MCP servers
        # (``mcp_inventory``); tests pass a fake.
        self.cli: CliRunner = cli if cli is not None else SubprocessCli()
        # The file the config came from and its modification time at start:
        # a newer file means the running gateway is not using it (v0.3).
        self.config_path = Path(config_path) if config_path is not None else None
        # v0.24: and the ``config.local.toml`` beside it (created, changed or deleted is stale).
        self.config_mtimes = self._config_mtimes()
        self._config_stale_sent = False
        # v0.25: the two config files as read at start, so a Labs item names the file that turned it on.
        self.config_layers: ConfigLayers | None = None
        if self.config_path is not None:
            try:
                self.config_layers = read_config_layers(self.config_path)
            except ConfigError:
                self.config_layers = None
        # v0.24: the status line has said the custom prompt could not be read.
        self._prompt_fallback_said = False
        # v0.24: the engine's version (asked once; tests set their own) and the versions already warned about.
        self.claude_code_version: Callable[[], str | None] = CachedVersion()
        self._prompt_versions_warned: set[str] = set()
        if config.system_prompt == "none":
            log.info(NONE_PROMPT_NOTE)
        self.started_at = _now()
        # The version the deployment's update check last found, if any.
        self.update_version: str | None = None
        # One check at a time: the six-hourly one and the person's (v0.35.2) never run over each other.
        self._update_lock = asyncio.Lock()
        self.plugins = plugins if plugins is not None else Plugins.none()
        self.state = state
        self.registry = registry
        # A new session starts in the deployment's mode.
        self.registry.default_mode = config.permission_mode
        # An engine factory may also offer ``probe_models(folder, setting_sources)``
        # (``SDKEngine`` does, v0.15 amended 11-02): the model list read at start.
        self.engine_factory = engine_factory
        self.version = version
        self.epoch = str(uuid.uuid4())
        # v0.28 (PORT-38): this launch's part of its engines' peer names.
        self.peer_token = self.epoch[:4]
        self.token: str | None = None
        self.port = 0
        self._server: Server | None = None
        self._app: ServerConnection | None = None
        self._handlers: dict[str, Handler] = {}
        self._runs: dict[int, TurnRun] = {}
        self._tasks: set[asyncio.Task[None]] = set()
        # Chats with a ``session.renew`` in flight: no second renew, no send.
        self._renewing: set[int] = set()
        # Chats with a ``session.log`` in flight (v0.4): the same rule.
        self._logging: set[int] = set()
        # v0.16: threads being closed (no send meanwhile), proposals being
        # started (a second ``thread.start`` is ``thread.proposal_resolved``),
        # and the lock that makes one thread start at a time (slots).
        self._closing: set[int] = set()
        self._starting: set[str] = set()
        self._thread_lock = asyncio.Lock()
        # v0.16: the threads closed at start (``default_folder`` moved Main,
        # or threads are off), as a task that runs once the gateway listens.
        self._close_at_start: list[Chat] = []
        self.startup_closes: asyncio.Task[None] | None = None
        # v0.10: file writes that started with no turn in flight (a
        # background agent's), by chat and tool use, reported when they finish.
        self._loose_writes: dict[tuple[int, str], tuple[str, dict[str, Any]]] = {}
        # v0.11: per chat, the messages sent during a turn and not yet given
        # to the agent, oldest first. In memory only: a gateway stop drops them.
        self._queues: dict[int, list[QueuedMessage]] = {}
        # v0.18: which held messages an MCP app sent, by (chat, queued id): their ``via``.
        self._queued_via: dict[tuple[int, str], str] = {}
        # v0.20 (``files.edited.v1``): per chat, the files the person saved in the
        # viewer since their last message (ordered, unique); noted to the engine, then cleared.
        self._edited: dict[int, list[str]] = {}
        # v0.11 (item 66): the agent's commands, last list per folder (newest
        # last), kept in ``commands.json`` so an app hears one before any
        # engine of this launch has started.
        self.command_lists: dict[str, list[AgentCommand]] = state.load_commands()
        # Whether a summary can be ``unlogged`` depends on the deployment having a log step.
        self.registry.can_log = self.has_log_step()
        # Asks a small model for a session's title (v0.8; ``titles.sdk_titler``
        # from the command line); ``None`` keeps first-line titles.
        self.titler = titler
        self.title_timeout = TITLE_TIMEOUT
        # v0.30.1: the last body a deployment's source posted (``POST /v1/spend``), in memory only,
        # and whether the app last said its Spend switch is on (``spend.settings``).
        self.spend_report: SpendReport | None = None
        self.spend_enabled = False
        # v0.35: the idle switch as the app was last told it stands.
        self._idle_told: bool | None = None
        # v0.36: the Board. Fed only by the events this gateway sends (``emit``); kept in the state
        # directory, and whatever a gateway before this one left open has ended with its engines.
        # v0.38: a deployment's runs are on it too. Finished runs that left it are kept as
        # "earlier", and the scheduled work the deployment last sent is kept beside them. With
        # the Board off none of the three has a file, and nothing is written.
        self.earlier = Earlier(state.path / "board-earlier.json" if config.board.enabled else None)
        self.schedule = Schedule(state.path / "schedule.json" if config.board.enabled else None)
        self.board = Board(state.path / "board.json" if config.board.enabled else None, earlier=self.earlier)
        if config.board.enabled:
            self.board.load(now=_now())
            self.earlier.load()
            self.schedule.load()
        # How often each run's process is looked at, how long after Stop it is killed, and how
        # many runs may be open: fields, so a test can shorten them.
        self.run_watch = RUN_WATCH_SECONDS
        self.run_kill_after = RUN_KILL_AFTER_SECONDS
        self.run_limit = RUN_LIMIT
        # run -> when Stop was pressed in this launch, on the monotonic clock. The board keeps
        # the time of day (to the second, across a restart); this one counts the wait exactly.
        self._run_stops: dict[str, float] = {}
        # The waiting jobs as last sent to the app, so only a change is sent.
        self._schedule_sent: list[BoardJobRow] | None = None
        # A run's question in a conversation: run -> (the conversation, the card's id) while that
        # card is open, the runs whose question is being put in one now, and run -> (the
        # question's id, what the person answered), handed to the run until its next report.
        # None of it outlives the gateway: the card does not either, and the board puts the
        # question back in no conversation when it loads.
        self._run_cards: dict[str, tuple[int, str]] = {}
        self._run_placing: set[str] = set()
        self._run_answers: dict[str, tuple[str, str]] = {}
        self.board.thread_of = self._board_thread
        self.board_feed = BoardFeed(self.board)
        # Changes go out together, this long after the first of them.
        self.board_delay = BOARD_DELAY_SECONDS
        self._board_flush: asyncio.Task[None] | None = None
        # v0.11: the deployment's ``[sessions] next_number`` command's bound,
        # and the number it gave for the welcome when the gateway started
        # with no live session (``None``: Portico's own counter).
        self.next_number_timeout = NEXT_NUMBER_TIMEOUT
        # v0.37: how long the deployment's ``[diagnostics] capture_command`` may take.
        self.capture_command_timeout = 30.0
        # v0.15 (amended 11-02): how long the gateway-start model probe may take.
        self.model_probe_timeout = MODEL_PROBE_TIMEOUT
        self._probe_task: asyncio.Task[None] | None = None
        self._restore_task: asyncio.Task[None] | None = None
        self._next_number_preview: int | None = None
        # The deployment's services (v0.4); started with ``serve``. v0.8: a
        # plug-in's hooks, else ``[deployment]``, give one status and one
        # restart for all of them.
        timeout = float(config.command_timeout_seconds)
        status, status_label = None, "status command"
        if self.plugins.services_status is not None:
            status, status_label = hook_status(self.plugins.services_status), "status plug-in"
        elif config.deployment.status:
            status = command_status(config.deployment.status, timeout)
        restart_all = None
        if self.plugins.restart_services is not None:
            restart_all = hook_restart(self.plugins.restart_services)
        elif config.deployment.restart:
            restart_all = command_restart(config.deployment.restart, timeout)
        self.services = ServiceMonitor(
            config.services,
            interval=float(config.services_interval_seconds),
            timeout=timeout,
            publish=self._publish_services,
            status=status,
            restart_all=restart_all,
            status_label=status_label,
        )
        # v0.27: team knowledge. A plug-in's ``team_`` hooks, else the ``[team]`` commands; started with ``serve``.
        self.team = TeamMonitor(
            TeamSource(config.team.commands(), self.plugins.team, timeout),
            state.path,
            publish=self._publish_team,
            publish_draft=self.broadcast,
            label=config.team.label,
            folder=config.team.folder,
        )
        # Lifecycle: ``before_first_chat`` runs once per launch; ``stop`` runs once.
        self._preflight_done = False
        self._preflight_lock = asyncio.Lock()
        # The preflight command while it runs: ``stop`` and ``shutdown`` cancel it.
        self._preflight_task: asyncio.Task[None] | None = None
        self._stop_lock = asyncio.Lock()
        # One engine start per chat at a time: a send that arrives while a
        # stopped turn's engine is still starting waits for it and uses it.
        self._engine_locks: dict[int, asyncio.Lock] = {}
        self._stopped = False
        # Set once ``stop`` has run; the main loop waits on it, then calls ``shutdown``.
        self.stopping = asyncio.Event()
        self.cards = CardBroker(hold_seconds=config.card_hold_seconds)
        self.cards.threads_on = self.threads_on()
        # Reads a session's transcript (``engine.read_history``); replaceable for tests.
        self.history_reader: Callable[[str | None, Path], list[dict[str, Any]]] = read_history
        # v0.25: the transcript's entry times by uuid (``engine.transcript_times``); replaceable for tests.
        self.history_times_reader: Callable[[str | None, Path], dict[str, str]] = transcript_times
        # v0.25 §4: whether a kind's sign-in is current again (``signin.is_current``), how
        # often to ask, and the AWS SSO token cache it reads; replaceable for tests.
        self.signin_is_current: Callable[[signin_mod.SigninKind, float, Path], Awaitable[bool]] = signin_mod.is_current
        self.signin_interval: Callable[[signin_mod.SigninKind], float] = poll_interval
        self.sso_folder = Path.home() / ".aws" / "sso" / "cache"
        # Review M1: the environment the engines start with (they inherit the gateway's); tests set their own.
        self.engine_environ: Mapping[str, str] = os.environ
        # Runs Spotlight for ``files.search`` (``search.run_command``); replaceable for tests.
        self.search_runner: Runner = run_command
        self.http_routes: dict[tuple[str, str], HttpHandler] = {
            ("GET", "/v1/health"): self._health,
            ("POST", "/v1/artifact"): self._producer,
            ("GET", "/v1/status"): self._status,
            ("POST", "/v1/spend"): self._spend_post,
            ("GET", "/v1/spend"): self._spend_get,
            ("PUT", "/v1/board/schedule"): self._board_schedule_put,
            ("GET", "/v1/board/schedule"): self._board_schedule_get,
            ("POST", "/v1/board/run"): self._board_run_post,
            ("POST", "/v1/board/run/answer"): self._board_run_answer_post,
        }
        # v0.12: the agent's viewer tools. Until an app sends ``viewer.settings`` the
        # deployment's defaults apply; acts go only to apps that declared ``viewer.v1``.
        self.viewer = ViewerBridge(
            self._send_viewer_act,
            capable=lambda conn: VIEWER_CAPABILITY in _capabilities(conn),
            defaults=(config.viewer.agent_can_see, config.viewer.agent_checks_html),
            marks_capable=lambda conn: MARKS_CAPABILITY in _capabilities(conn),
            show_capable=lambda conn: SHOW_CAPABILITY in _capabilities(conn),
            turn_live=self._turn_live,
        )
        # v0.12: spaces. The watcher tells every attached app when the folder's list changes.
        self.spaces_watcher: SpacesWatcher | None = (
            SpacesWatcher(Path(config.spaces.folder), self._spaces_changed, require_folder=config.spaces.require_folder)
            if config.spaces.folder
            else None
        )
        # v0.22: messages from the deployment, a drop folder polled while the gateway runs.
        self._messages_lock = asyncio.Lock()
        self.register("space.refresh", self.on_space_refresh)
        self.register("space.act", self.on_space_act)
        self.register("space.rename", self.on_space_rename)
        self.register("space.remove", self.on_space_remove)
        self.register("viewer.settings", self.on_viewer_settings)
        self.register("spend.settings", self.on_spend_settings)
        self.register("idle.settings", self.on_idle_settings)
        self.register("board.stop", self.on_board_stop)
        self.register("board.earlier", self.on_board_earlier)
        self.register("board.answer", self.on_board_answer)
        self.register("viewer.result", self.on_viewer_result)
        self.register("artifact.opened", self.on_artifact_opened)
        self.register("card.answer", self.on_card_answer)
        self.register("chat.new", self.on_chat_new)
        self.register("chat.open", self.on_chat_open)
        self.register("chat.stop", self.on_chat_stop)
        self.register("chat.alias", self.on_chat_alias)
        self.register("chat.remove", self.on_chat_remove)
        self.register("message.send", self.on_message_send)
        self.register("chat.unqueue", self.on_chat_unqueue)
        self.register("turn.stop", self.on_turn_stop)
        self.register("signin.open", self.on_signin_open)
        self.register("signin.stop", self.on_signin_stop)
        self.register("signin.code", self.on_signin_code)
        self.register("gateway.stop", self.on_gateway_stop)
        self.register("files.list", self.on_files_list)
        self.register("files.roots.set", self.on_files_roots_set)
        self.register("files.edited", self.on_files_edited)
        self.register("files.search", self.on_files_search)
        self.register("session.renew", self.on_session_renew)
        self.register("session.mode", self.on_session_mode)
        self.register("model.set", self.on_model_set)
        self.register("session.log", self.on_session_log)
        self.register("service.restart", self.on_service_restart)
        self.register("services.restart_all", self.on_services_restart_all)
        self.register("update.check", self.on_update_check)
        self.register("sessions.clear", self.on_sessions_clear)
        for type_name, handler in (
            ("team.check", self.on_team_check),
            ("team.interval.set", self.on_team_interval_set),
            ("team.seen", self.on_team_seen),
            ("team.get", self.on_team_request),
            ("team.send_now", self.on_team_request),
            ("team.sending.set", self.on_team_request),
            ("team.stop", self.on_team_request),
            ("team.resolve", self.on_team_request),
            ("team.share.prepare", self.on_team_share_prepare),
            ("team.share.send", self.on_team_request),
            ("team.share.cancel", self.on_team_share_cancel),
        ):
            self.register(type_name, handler)
        self.register("thread.start", self.on_thread_start)
        self.register("thread.dismiss", self.on_thread_dismiss)
        self.register("thread.close", self.on_thread_close)
        self.register("thread.discard", self.on_thread_discard)
        self.register("chat.retitle", self.on_chat_retitle)
        # v0.18 §3.1: MCP servers in Settings (``mcp.v1``). ``tool_policy`` is the person's
        # per-tool choice (ruling 10), read by ``ask_permission`` and by MCP Apps' calls.
        self.tool_policy = ToolPolicy.load(state)
        self._engine_seq = 0
        self._engine_started: dict[int, int] = {}
        # R-c9: one lock for every writer of Claude Code's config (the MCP toggle's
        # write of ``~/.claude.json``, the ``mcp`` and ``plugin`` CLI runs that change
        # things), so two changes never interleave. Reads don't take it.
        self.claude_config_lock = asyncio.Lock()
        # v0.18 §2: MCP Apps (``apps.v1``): the UI map, pages, records, calls from a page.
        self.apps = AppHost(self, state.path, config.apps.enabled)
        self.mcp_settings = McpSettings(
            folder=self._probe_folder,
            core=lambda: list(self.config.mcp.core),
            cli=self.cli,
            engines=self._live_engines,
            policy=self.tool_policy,
            push=self.broadcast,
            spawn=self._spawn,
            config_lock=self.claude_config_lock,
            reconnected=self.apps.engine_reconnected,
            sign_in_changed=self._sign_in_changed,
        )
        # v0.37: the cards saying a server needs a sign-in (``mcp.signin.v1``).
        self.signin_cards = SigninCards(_now, prefix=f"signin-{secrets.token_hex(3)}")
        # How long, and how often, a session's first look waits for servers still connecting.
        self.signin_settle = 2.0
        self.signin_settle_tries = 5
        # v0.18 §3: plugins in Settings (``plugins.v1``).
        self.plugin_settings = PluginSettings(folder=self._probe_folder, cli=self.cli, lock=self.claude_config_lock)
        for type_name, handler in (
            ("diagnostics.get", self.on_diagnostics_get),
            ("diagnostics.set", self.on_diagnostics_set),
            ("diagnostics.delete", self.on_diagnostics_delete),
            ("diagnostics.capture", self.on_diagnostics_capture),
            ("mcp.list", self.on_mcp_list),
            ("mcp.toggle", self.on_mcp_toggle),
            ("mcp.reconnect", self.on_mcp_reconnect),
            ("mcp.remove", self.on_mcp_remove),
            ("mcp.add", self.on_mcp_add),
            ("mcp.sign_in", self.on_mcp_sign_in),
            ("mcp.sign_in_cancel", self.on_mcp_sign_in_cancel),
            ("mcp.signin_dismiss", self.on_mcp_signin_dismiss),
            ("mcp.sign_out", self.on_mcp_sign_out),
            ("mcp.tool_policy", self.on_mcp_tool_policy),
            ("plugins.list", self.on_plugins_list),
            ("plugins.set_enabled", self.on_plugins_set_enabled),
            ("plugins.install", self.on_plugins_install),
            ("plugins.uninstall", self.on_plugins_uninstall),
            ("plugins.update", self.on_plugins_update),
            ("plugins.marketplace_add", self.on_plugins_marketplace_add),
            ("plugins.marketplace_update", self.on_plugins_marketplace_update),
            ("plugins.details", self.on_plugins_details),
            ("plugins.options", self.on_plugins_options),
            ("plugins.configure", self.on_plugins_configure),
            ("app.call_tool", self.on_app_call_tool),
            ("app.message", self.on_app_message),
            ("app.context", self.on_app_context),
            ("app.reload", self.on_app_reload),
        ):
            self.register(type_name, handler)

    @property
    def attached(self) -> bool:
        return self._app is not None

    def threads_on(self) -> bool:
        """v0.16: whether Main may have threads (single presentation, ``[threads] max`` above 0)."""
        return self.config.presentation == "single" and self.config.threads.max > 0

    def register(self, type_name: str, handler: Handler) -> None:
        """Handle app frames of ``type_name`` (``message.send`` …) with ``handler(msg, conn)``."""
        self._handlers[type_name] = handler

    def route(self, method: str, path: str, handler: HttpHandler) -> None:
        """Serve plain ``method path`` on the gateway's port with ``handler``."""
        self.http_routes[(method.upper(), path)] = handler

    # --- lifecycle ------------------------------------------------------------

    async def serve(self, port: int = 0) -> int:
        """Bind loopback, write token and ledger, print the ready line; returns the port."""
        if self._server is not None:
            raise RuntimeError("already serving")
        if self.config.board.enabled:
            # v0.38: a run that went while no gateway was looking is finished before any app is
            # sent the Board.
            await self._check_runs()
        self.token = self.state.write_token()
        self._server = await serve(
            self._handle_app,
            HOST,
            port,
            process_request=self._process_request,
            create_connection=self._make_connection,
            # A ``viewer.result`` carries a base64 screenshot up to 1,600 px
            # wide, over the 1 MiB default; the app allows 64 MiB inbound.
            max_size=MAX_INBOUND_BYTES,
        )
        self.port = self._server.sockets[0].getsockname()[1]
        # v0.24 (sweep #14): prompt files left by chats removed while no gateway ran.
        self.registry.prune_running_prompts()
        await self._follow_default_folder()
        await self._preview_next_number()
        self.state.write_ledger(HOST, self.port, os.getpid(), self.epoch)
        if self.config.threads.max == 0:
            # v0.16 (ruling 9): threads turned off close what is still open.
            self._close_at_start += [t for t in self.registry.open_threads() if t not in self._close_at_start]
        if self._close_at_start:
            closing, self._close_at_start = self._close_at_start, []
            self.startup_closes = self._spawn(self._close_threads_at_start(closing), name="portico-thread-closes")
        if self.config_path is not None:
            self._spawn(self._watch_config(), name="portico-config-watch")
        if self.config.update.check:
            self._spawn(self._watch_updates(), name="portico-update-check")
        if self.services.active:
            self._spawn(self.services.run(), name="portico-services")
        # v0.28: a share card still a draft belongs to a draft the last run held: it is cancelled.
        self.registry.cancel_draft_share_cards()
        if self.team.active:
            self._spawn(self.team.run(), name="portico-team")
        if self.spaces_watcher is not None:
            self.spaces_watcher.spaces = await asyncio.to_thread(self.spaces_watcher.scan)
            self._spawn(self.spaces_watcher.run(), name="portico-spaces")
        dmsg.messages_dir(self.state.path).mkdir(mode=0o700, exist_ok=True)
        self._spawn(self._watch_messages(), name="portico-deployment-messages")
        self._spawn(self._watch_idle(), name="portico-idle")
        if self.config.board.enabled:
            self._spawn(self._watch_runs(), name="portico-run-watch")
        if callable(getattr(self.engine_factory, "probe_models", None)):
            self._probe_task = self._spawn(self._probe_models(), name="portico-model-probe")
        if callable(getattr(self.engine_factory, "probe_context", None)):
            self._restore_task = self._spawn(self._restore_context(), name="portico-context-restore")
        print(f"{READY_PREFIX} port={self.port}", flush=True)
        log.info("listening on %s:%d epoch=%s", HOST, self.port, self.epoch)
        return self.port

    async def shutdown(self) -> None:
        """Stop listening, close the app and every engine, clear the ledger, persist the index."""
        server, self._server = self._server, None
        app, self._app = self._app, None
        if server is not None:
            server.close(close_connections=False)
        self.cards.set_attached(False)
        if app is not None:
            await app.close(CLOSE_GOING_AWAY, "gateway stopping")
        self._cancel_preflight()
        self.team.close()
        for task in list(self._tasks):
            task.cancel()
        probes = [t for t in (self._probe_task, self._restore_task) if t is not None]
        self._probe_task = self._restore_task = None
        # Their clients disconnect as they are cancelled: let that finish first.
        await asyncio.gather(*probes, return_exceptions=True)
        for chat in self.registry.chats():
            await self._end_signin(chat, tell=False)
            await self.cards.cancel_all(chat, "gateway stopping", self.emit)
            await self._close_engine(chat, board_why="restart")  # v0.37: the Board says why this work ended
        if server is not None:
            # ``Server.close`` already ran once above and is idempotent, so it
            # cannot be asked to close connections now: a connection that was
            # accepted but never completed ``hello`` (not ``self._app``) is
            # closed here by hand, or ``wait_closed`` would wait on it forever.
            stragglers = [
                asyncio.create_task(conn.close(CLOSE_GOING_AWAY, "gateway stopping")) for conn in server.connections
            ]
            if stragglers:
                await asyncio.wait(stragglers)
            await server.wait_closed()
        self.state.clear_ledger()
        self.registry.persist()

    def request_stop(self, reason: str) -> None:
        """From a signal handler: run ``stop`` on the loop; the main loop sees ``stopping`` afterwards."""
        log.info("stop requested: %s", reason)
        self._spawn(self.stop(reason), name="portico-stop")

    async def stop(self, reason: str) -> None:
        """Interrupt every running turn, close every engine, run ``on_stop``, persist, set ``stopping``.

        Idempotent: a second call waits for the first and returns. The
        server keeps listening until ``shutdown``, so the app receives
        the interruptions and the on-stop lines before it is told goodbye.
        """
        async with self._stop_lock:
            if self._stopped:
                return
            self._stopped = True
            try:
                # A preflight still running is killed, not waited for: the
                # chat.new (or send) waiting on it is refused at once.
                self._cancel_preflight()
                await self.interrupt_all("gateway stopping")
                if self.config.on_stop:
                    await self._run_on_stop()
                self.registry.persist()
            finally:
                self.stopping.set()

    async def interrupt_all(self, reason: str) -> int:
        """Stop every running turn (``turn.finished outcome=stopped``, ``chat.state idle``) and close every engine."""
        running = [
            chat for chat in self.registry.chats()
            if chat.number in self._runs and not self._runs[chat.number].idle
        ]
        if running:
            await self.broadcast(
                StatusSet(ts=_now(), text=f"Stopping: interrupting {len(running)} running turn{'s' if len(running) != 1 else ''}")
            )
        for chat in self.registry.chats():
            run = self._runs.get(chat.number)
            await self._end_signin(chat)
            await self.cards.cancel_all(chat, reason, self.emit)
            await self._close_engine(chat, board_why="restart")  # v0.37: the gateway is being stopped
            if run is not None and not run.idle:
                if run.sent:
                    chat.note_turn_done()
                await self._report_artifacts(chat, run)
                await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="stopped"))
                await self.set_state(chat, "idle")
        return len(running)

    async def _run_on_stop(self) -> None:
        """The deployment's ``on_stop`` command; a failure is reported on the strip and never blocks the stop."""
        assert self.config.on_stop
        try:
            await run_lifecycle_command(
                "on-stop", self.config.on_stop, self._status_line, float(self.config.command_timeout_seconds)
            )
        except CommandFailed as e:
            log.warning("on_stop: %s", e)
            await self._status_line(f"On-stop command problem: {e}")

    async def _status_line(self, text: str) -> None:
        """One chat-less ``status.set`` for the strip (lifecycle commands, stop progress)."""
        await self.broadcast(StatusSet(ts=_now(), text=text))

    # --- the config file and the gateway's status ----------------------------------

    @staticmethod
    def _mtime(path: Path) -> float | None:
        try:
            return path.stat().st_mtime
        except OSError:
            return None

    def _config_mtimes(self) -> tuple[float | None, float | None]:
        if self.config_path is None:
            return (None, None)
        return (self._mtime(self.config_path), self._mtime(local_config_path(self.config_path)))

    def _stale_file(self) -> Path | None:
        """The config file that changed since start, if any (v0.24: either one)."""
        if self.config_path is None:
            return None
        base_then, local_then = self.config_mtimes
        base_now, local_now = self._config_mtimes()
        # Sweep #7: created, changed, replaced by an older file or deleted, as the README says.
        if base_now != base_then:
            return self.config_path
        if local_now != local_then:
            return local_config_path(self.config_path)
        return None

    def config_stale(self) -> bool:
        """Whether either config file was created, changed or deleted since start (v0.25: ``config.toml`` too)."""
        return self._stale_file() is not None

    async def check_config(self) -> None:
        """Send ``config.stale`` once, the first time a config file is seen changed."""
        changed = self._stale_file()
        if self._config_stale_sent or changed is None:
            return
        self._config_stale_sent = True
        log.info("%s changed after the gateway started; restart the gateway to apply it", changed)
        await self.broadcast(ConfigStale(ts=_now()))

    async def _watch_config(self) -> None:
        while not self._config_stale_sent:
            await asyncio.sleep(CONFIG_CHECK_SECONDS)
            await self.check_config()

    async def check_update(self) -> CheckResult:
        """Run the deployment's update check once; a newly found version goes to the app as ``update.available``."""
        command = self.config.update.check
        if not command:
            return CheckResult()
        async with self._update_lock:
            result = await run_check(command, float(self.config.command_timeout_seconds))
            if result.error is not None:
                log.warning("%s", result.error)
            version = result.version
            if version is not None and version != self.update_version:
                self.update_version = version
                log.info("update available: %s", version)
                await self.broadcast(UpdateAvailable(ts=_now(), version=version))
            return result

    async def _watch_updates(self) -> None:
        """At start, then every ``UPDATE_CHECK_SECONDS``; in the background, never in anyone's way."""
        while True:
            try:
                await self.check_update()
            except Exception:
                log.exception("update check failed")
            await asyncio.sleep(UPDATE_CHECK_SECONDS)

    def status(self) -> dict[str, Any]:
        """What ``GET /v1/status`` answers (``portico-gateway status --json``): the live session, if any.

        The live session is Main: the newest chat that has not ended and is
        not a thread (in ``multiple`` presentation, the newest open chat).
        ``threads`` (v0.16) lists the open threads by slot (label, title,
        state), only when there are any.
        """
        out: dict[str, Any] = {
            "version": 1,
            "running": True,
            "pid": os.getpid(),
            "port": self.port,
            "started_at": self.started_at,
            "config_stale": self.config_stale(),
        }
        main = self.registry.main()
        if main is not None:
            out.update(
                {"folder": str(main.folder), "session": main.number, "state": main.state, "mode": main.mode}
            )
        threads = [
            {k: v for k, v in {"label": t.thread.label, "title": t.title, "state": t.state}.items() if v is not None}
            for t in self.registry.open_threads()
            if t.thread is not None
        ]
        if threads:
            out["threads"] = threads
        return {k: v for k, v in out.items() if v is not None}

    async def _status(self, request: HttpRequest) -> HttpResponse:
        self.require_token(request)
        return HttpResponse.json(http.HTTPStatus.OK, self.status())

    async def on_gateway_stop(self, msg: GatewayStop, conn: ServerConnection) -> None:
        await self.stop("the app asked")

    async def _preflight(self) -> None:
        """``before_first_chat``, once per launch; raises ``ProtocolError`` (no chat) when it fails.

        The command runs as its own task so ``stop`` can cancel it (which
        kills the process group) while the handler waits; that handler then
        answers ``lifecycle.before_first_chat_failed`` like any other failure.
        """
        command = self.config.before_first_chat
        if not command:
            return
        async with self._preflight_lock:
            if self._preflight_done:
                return
            if self._stopped:
                raise ProtocolError("lifecycle.before_first_chat_failed", "cannot open a chat: the gateway is stopping")
            task = asyncio.create_task(
                run_lifecycle_command(
                    "before-first-chat", command, self._status_line, float(self.config.command_timeout_seconds)
                ),
                name="portico-preflight",
            )
            self._preflight_task = task
            try:
                await task
            except CommandFailed as e:
                raise ProtocolError("lifecycle.before_first_chat_failed", f"cannot open a chat: {e}") from e
            except asyncio.CancelledError:
                current = asyncio.current_task()
                if current is not None and current.cancelling():
                    raise  # this handler itself is being cancelled (shutdown)
                raise ProtocolError(
                    "lifecycle.before_first_chat_failed", "cannot open a chat: the gateway is stopping"
                ) from None
            finally:
                if self._preflight_task is task:
                    self._preflight_task = None
            self._preflight_done = True

    def _cancel_preflight(self) -> None:
        task = self._preflight_task
        if task is not None and not task.done():
            task.cancel()

    def _spawn(self, coro: Coroutine[Any, Any, None], name: str) -> asyncio.Task[None]:
        """Run ``coro`` in the background; the task is cancelled at ``shutdown``."""
        task = asyncio.create_task(coro, name=name)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return task

    # --- connections ----------------------------------------------------------

    def _make_connection(self, protocol: ServerProtocol, server: Server, **kwargs: Any) -> _Connection:
        return _Connection(protocol, server, http_handler=self._handle_http, **kwargs)

    def _process_request(self, connection: ServerConnection, request: Request) -> Response | None:
        """Before the upgrade: the path must be ``/v1`` and ``?token=`` must match."""
        parts = urlsplit(request.path)
        if parts.path != PROTOCOL_PATH:
            return connection.respond(http.HTTPStatus.NOT_FOUND, "not found\n")
        presented = parse_qs(parts.query).get("token", [""])[0]
        if not presented or self.token is None or not secrets.compare_digest(presented, self.token):
            return connection.respond(http.HTTPStatus.UNAUTHORIZED, "unauthorized: the gateway token is required\n")
        return None

    async def _handle_app(self, conn: ServerConnection) -> None:
        try:
            raw = await conn.recv()
        except ConnectionClosed:
            return
        try:
            self._check_protocol_version(raw)
            first = parse_client(raw)
        except ProtocolError as e:
            await self._send(conn, Error(ts=_now(), code=e.code, message=e.message))
            await conn.close(CLOSE_PROTOCOL_ERROR, "hello required")
            return
        if not isinstance(first, HelloClient):
            await self._send(
                conn,
                Error(ts=_now(), code="protocol.hello_required", message="the first frame must be hello"),
            )
            await conn.close(CLOSE_PROTOCOL_ERROR, "hello required")
            return

        # v0.10: what the app declared it can show; frames it did not declare are never sent to it.
        _set_capabilities(conn, first.capabilities or [])
        await self._attach(conn)
        stale = self.config_stale()
        if stale:
            self._config_stale_sent = True  # ``hello`` says it; no separate ``config.stale`` needed
        await self._send(conn, hello_for(self.config, self.epoch, self.version, self.plugins, config_stale=stale, layers=self.config_layers))
        await self._send(conn, self.chat_list())
        if SPEND_CAPABILITY in _capabilities(conn):
            # v0.30.1: the last summary a source handed over, or that none has.
            await self._send(conn, self.spend_summary())
        if IDLE_CAPABILITY in _capabilities(conn):
            # v0.35: the idle switch, as the settings files have it now.
            self._idle_told = self._idle_enabled()
            await self._send(conn, IdleState(ts=_now(), enabled=self._idle_told))
        if self.config.board.enabled and BOARD_CAPABILITY in _capabilities(conn):
            # v0.36: the whole Board as it stands.
            await self._send(conn, self.board_snapshot())
            # v0.38: and the scheduled work that is waiting (to an app with board.v2), once a
            # deployment has reported a schedule: one that never does has none to show.
            if self.schedule.reported:
                await self._send(conn, self.board_schedule())
        # v0.4: every connection hears the services as they stand (an empty
        # list when the deployment lists none: the app has its own Gateway row).
        await self._send(conn, ServicesStatus(ts=_now(), services=self.services.snapshot()))
        if self.spaces_watcher is not None:
            await self._send(conn, self._spaces_frame(self.spaces_watcher.spaces))
        if self.team.active and TEAM_CAPABILITY in _capabilities(conn):
            # v0.27: team knowledge as it stands; an arrival that waited for an app is announced now.
            snapshot = self.team.snapshot()
            await self._send(conn, snapshot)
            self.team.note_delivered(snapshot, True)
        # v0.22: from here the poll may send this connection messages; before, one
        # could have gone out ahead of ``hello`` and been refused by the app.
        _mark_hello_sent(conn)
        await self._deliver_messages()  # v0.22: what waited for an app, oldest first
        if self.update_version is not None:
            # Found before this app attached: it hears it now.
            await self._send(conn, UpdateAvailable(ts=_now(), version=self.update_version))
        # v0.11 (item 66): the agent's commands as last seen, for the composer.
        for commands in self._commands_on_connect():
            await self._send(conn, commands)
        # v0.15: the model list as last read, for each live session's menu before its engine starts.
        if self.registry.models:
            for chat in self.registry.chats():
                if chat.ended is None:
                    await self._send(conn, self._models_frame(chat))
        # v0.25: a sign-in wait still running (the app dropped its card when the connection closed).
        for chat in self.registry.chats():
            if chat.signin is not None:
                await self._send(conn, self._signin_frame(chat, chat.signin, "waiting"))
        # Frames are handled one at a time, in order, by a worker; this loop
        # only reads. So a ``gateway.stop`` is acted on at once even while
        # the worker is inside a slow handler (a hung ``before_first_chat``).
        frames: asyncio.Queue[str | bytes | None] = asyncio.Queue()
        self._spawn(self._handle_frames(conn, frames), name="portico-app-frames")
        try:
            async for raw in conn:
                if _frame_type(raw) == "gateway.stop":
                    await self._handle_frame(conn, raw)
                else:
                    frames.put_nowait(raw)
        except ConnectionClosed:
            pass
        finally:
            frames.put_nowait(None)
            self.viewer.drop(conn)  # a pending act answers "not available" now, not after 10 s
            if self._app is conn:
                self._app = None
                self.cards.set_attached(False)

    async def _handle_frames(self, conn: ServerConnection, frames: asyncio.Queue[str | bytes | None]) -> None:
        """The app's frames in order, one handler at a time; ``None`` ends it."""
        while True:
            raw = await frames.get()
            if raw is None:
                return
            await self._handle_frame(conn, raw)

    @staticmethod
    def _check_protocol_version(raw: str | bytes) -> None:
        """A ``hello`` from an app speaking another protocol version is refused in plain words.

        Checked before the strict parse, whose refusal would only say the
        field is not ``1``; a mismatch is reported, never silently tolerated.
        """
        try:
            obj = json.loads(raw)
        except (ValueError, TypeError):
            return  # parse_client reports it
        if not isinstance(obj, dict) or obj.get("type") != "hello":
            return
        version = obj.get("protocol")
        if isinstance(version, int) and not isinstance(version, bool) and version != PROTOCOL_VERSION:
            raise ProtocolError(
                "protocol.version",
                f"the app speaks protocol {version}; this gateway speaks protocol {PROTOCOL_VERSION}",
            )

    async def _attach(self, conn: ServerConnection) -> None:
        previous, self._app = self._app, conn
        self.cards.set_attached(True)
        if previous is not None and previous is not conn:
            await self._send(
                previous,
                Error(ts=_now(), code="session.replaced", message="another app attached to this gateway"),
            )
            await previous.close(CLOSE_POLICY, "replaced by a newer connection")

    async def _handle_frame(self, conn: ServerConnection, raw: str | bytes) -> None:
        try:
            msg = parse_client(raw)
        except ProtocolError as e:
            await self._send(conn, Error(ts=_now(), code=e.code, message=e.message))
            return
        if isinstance(msg, HelloClient):
            await self._send(conn, Error(ts=_now(), code="protocol.invalid", message="hello was already received"))
            return
        await self.dispatch(msg, conn)

    # --- dispatch -------------------------------------------------------------

    async def dispatch(self, msg: ClientMessage, conn: ServerConnection) -> None:
        """Route one parsed app frame to its handler; every failure becomes an ``error`` frame."""
        envelope: Envelope = msg  # type: ignore[assignment]
        handler = self._handlers.get(envelope.type)
        if handler is None:
            await self._send(
                conn,
                self.error(
                    "protocol.unsupported",
                    f"{envelope.type} is not handled by this gateway yet",
                    chat=envelope.chat,
                    id=envelope.id,
                ),
            )
            return
        try:
            await handler(msg, conn)
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, chat=envelope.chat, id=envelope.id))
        except UnknownChat as e:
            await self._send(conn, self.error("chat.unknown", str(e), chat=envelope.chat, id=envelope.id))
        except Exception as e:
            log.exception("handler for %s failed", envelope.type)
            await self._send(
                conn,
                self.error("gateway.error", f"{envelope.type} failed: {e}", chat=envelope.chat, id=envelope.id),
            )

    @staticmethod
    def error(code: str, message: str, *, chat: int | None = None, id: str | None = None) -> Error:
        return Error(ts=_now(), chat=chat, id=id, code=code, message=message)

    # --- chat-scoped events ---------------------------------------------------

    async def emit(self, chat: Chat, msg: ServerMessage) -> ServerMessage:
        """Stamp ``msg`` with the chat's next ``seq``, keep it in the ring, send it to the app."""
        stamped = chat.stamp(msg)
        await self.broadcast(stamped)
        self._board_observe(chat, stamped)
        return stamped

    # --- the Board (v0.36) -------------------------------------------------------

    def _board_observe(self, chat: Chat, event: ServerMessage) -> None:
        """Tell the Board what ``event`` shows. Every state on the Board comes through here and nowhere else."""
        if not self.config.board.enabled:
            return
        tracker = getattr(chat.engine, "agents", None)
        try:
            self.board_feed.observe(chat.number, event, tracker if isinstance(tracker, AgentTracker) else None)
        except Exception:
            log.exception("board: chat %d: %s was not taken in", chat.number, getattr(event, "type", "?"))
        self._board_changed()

    def _board_thread(self, number: int) -> int | None:
        try:
            thread = self.registry.get(number).thread
        except ProtocolError:
            return None
        return thread.slot if thread is not None else None

    def _board_changed(self) -> None:
        """Send the Board's changes soon, together (a burst of steps is one frame per task)."""
        if self.board.has_changes() and (self._board_flush is None or self._board_flush.done()):
            self._board_flush = self._spawn(self._board_send_soon(), name="portico-board")

    async def _board_send_soon(self) -> None:
        # A change made while a frame is being sent finds this task still running and starts no
        # other, so this one goes round again until nothing is left.
        while self.board.has_changes():
            await asyncio.sleep(self.board_delay)
            await self.board_send()

    async def board_send(self) -> None:
        """Send what changed on the Board since the last send."""
        gone = self.board.take_gone()
        if gone:
            await self.broadcast(BoardCleared(ts=_now(), tasks=gone))
        for task in self.board.take_dirty():
            await self.broadcast(BoardTaskChanged(ts=_now(), task=self._board_row(task)))
        if self.config.board.enabled:
            await self._schedule_changed()  # v0.38: a run that began or ended changes which jobs are waiting

    def _board_row(self, task: BoardTask) -> BoardTaskRow:
        if task.chat is None:
            # v0.38: a run. No conversation owns it; its job's schedule is said in the deployment's words.
            job = next((j for j in self.schedule.jobs() if j.id == task.job), None) if task.job else None
            return board_row(task, schedule_words=job.when if job is not None else None)
        try:
            chat: Chat | None = self.registry.get(task.chat)
        except ProtocolError:
            chat = None
        return board_row(
            task,
            owner_closed=chat is None or chat.ended is not None,
            engine_alive=chat is not None and chat.engine is not None,
        )

    def board_snapshot(self) -> BoardSnapshot:
        return BoardSnapshot(ts=_now(), tasks=[self._board_row(t) for t in self.board.tasks()], view=self.config.board.view)

    async def on_board_stop(self, msg: BoardStop, conn: ServerConnection) -> None:
        """Stop one agent on a task, or every agent on it. The ends arrive as the engine reports them."""
        task = self.board.task(msg.task) if self.config.board.enabled else None
        if task is None or (msg.agent is not None and msg.agent not in task.agents):
            raise ProtocolError("board.unknown", "that work is no longer on the Board")
        if task.chat is None:
            await self._stop_run(task)  # v0.38: a run is a process, stopped by a signal
            return
        targets = stop_targets(task, msg.agent)
        try:
            engine = self.registry.get(task.chat).engine
        except ProtocolError:
            engine = None
        if not targets or engine is None:
            raise ProtocolError("board.not_running", "nothing there is still running")
        marked = self.board.stop_requested(task.chat, targets)
        failed: dict[str, str] = {}
        for target in targets:
            try:
                await engine.stop_task(target)
            except Exception as e:
                log.warning("board: chat %d: stopping %s failed: %s", task.chat, target, e)
                failed[target] = str(e) or type(e).__name__
        if failed:
            # What was not stopped was not stopped by the person, whatever ends it later.
            # An earlier stop of the same agent, still on its way, stays the person's.
            self.board.stop_withdrawn(task.chat, [t for t in failed if t in marked])
            why = next(iter(failed.values()))
            if len(targets) == 1:
                raise ProtocolError("board.stop_failed", f"it could not be stopped: {why}")
            raise ProtocolError("board.stop_failed", f"{len(failed)} of {len(targets)} could not be stopped: {why}")

    # --- runs and the schedule: what a deployment reports (v0.38) ----------------------

    def _board_http(self, request: HttpRequest) -> None:
        """What every Board route asks first: the token, then that the Board is on (404 when it is off)."""
        self.require_token(request)
        if not self.config.board.enabled:
            raise HttpError(http.HTTPStatus.NOT_FOUND, "the Board is off in this deployment (board.enabled)")

    @staticmethod
    def _http_body(model: type[Any], request: HttpRequest) -> Any:
        """The request's JSON as ``model``; 400 naming each field at fault when it does not fit."""
        try:
            return model.model_validate(request.json())
        except ValidationError as e:
            problems = "; ".join(f"{'.'.join(str(p) for p in err['loc']) or 'body'}: {err['msg']}" for err in e.errors())
            raise HttpError(http.HTTPStatus.BAD_REQUEST, problems) from None

    def board_schedule(self) -> BoardSchedule:
        """The scheduled work that is waiting: every job the deployment sent, less those with a run that has not finished."""
        running = {task.job for task in self.board.open_runs() if task.job}
        return BoardSchedule(ts=_now(), jobs=[BoardJobRow(**asdict(job)) for job in self.schedule.waiting(running)])

    async def _schedule_changed(self) -> None:
        """Send the waiting jobs when they are not what was last sent. Nothing before a schedule was reported."""
        if not self.schedule.reported:
            return
        frame = self.board_schedule()
        if frame.jobs != self._schedule_sent:
            self._schedule_sent = frame.jobs
            await self.broadcast(frame)

    async def _board_schedule_put(self, request: HttpRequest) -> HttpResponse:
        """``PUT /v1/board/schedule``: the deployment's scheduled work, whole; it replaces the list kept."""
        self._board_http(request)
        report = self._http_body(ScheduleReport, request)
        jobs = [ScheduledJob(id=j.id, name=j.name, owner=j.owner, next_run=j.next_run, when=j.when) for j in report.jobs]
        self.schedule.replace(jobs)
        await self._schedule_changed()
        return HttpResponse.json(http.HTTPStatus.OK, {"jobs": len(jobs)})

    async def _board_schedule_get(self, request: HttpRequest) -> HttpResponse:
        """``GET /v1/board/schedule``: the list as last accepted, in the order it was sent."""
        self._board_http(request)
        jobs = [{key: value for key, value in asdict(job).items() if value is not None} for job in self.schedule.jobs()]
        return HttpResponse.json(http.HTTPStatus.OK, {"jobs": jobs})

    async def _board_run_post(self, request: HttpRequest) -> HttpResponse:
        """``POST /v1/board/run``: one report about one run. Labels only: the run's process decides every state.

        The first report of a run names its process, which the gateway
        identifies itself (the id and the start time it reads for it). Later
        ones change the name, the owner and the line, say how the run is
        about to end, or ask the person something. None of it moves the card.
        """
        self._board_http(request)
        report: RunReport = self._http_body(RunReport, request)
        run = report.run
        ended = HttpError(http.HTTPStatus.CONFLICT, "that run has ended")
        task = self.board.run_task(run)
        if task is not None and task.state == "finished":
            raise ended
        # The run has gone on: an answer it was being handed is not kept past its next report.
        self._run_answers.pop(run, None)
        try:
            if task is None:
                if report.pid is None and report.name is None and report.owner is None:
                    # Not a first report: its start was sent while no gateway ran. Not the job's failure.
                    raise HttpError(
                        http.HTTPStatus.NOT_FOUND, "this gateway was never told that run's start", code="board.unknown_run"
                    )
                if report.pid is None or report.name is None or report.owner is None:
                    raise HttpError(http.HTTPStatus.BAD_REQUEST, "pid, name and owner are required in a run's first report")
                if report.pid == os.getpid():
                    # Stop would signal the gateway itself.
                    raise HttpError(http.HTTPStatus.BAD_REQUEST, "pid: that is the gateway's own process")
                if len(self.board.open_runs()) >= self.run_limit:
                    raise HttpError(
                        http.HTTPStatus.BAD_REQUEST, f"{self.run_limit} runs are open already; no more are taken until one ends"
                    )
                try:
                    ref = await asyncio.to_thread(identify_run, report.pid)
                except TerminalShell:
                    # `--pid $$` typed at a prompt: Stop would end the person's terminal.
                    raise HttpError(
                        http.HTTPStatus.BAD_REQUEST,
                        "pid: that process is a terminal's own shell; give the process that does the work, from inside a script",
                    ) from None
                except LookFailed:
                    # Nothing is known of the process: the run is not recorded, alive or dead.
                    raise HttpError(
                        http.HTTPStatus.SERVICE_UNAVAILABLE,
                        "the gateway could not look at that process just now; report the run again",
                    ) from None
                if ref is None:
                    raise HttpError(http.HTTPStatus.CONFLICT, "no process with that id")
                # Reported twice at once: the first to get here made the run, and this one's are labels.
                task = self.board.run_started(
                    run, name=report.name, owner=report.owner, process=ref, job=report.job, line=report.line, ts=_now()
                )
            else:
                if report.name is not None or report.owner is not None:
                    self.board.run_started(
                        run, name=report.name or task.name, owner=report.owner or task.owner or "",
                        process=ProcessRef(*task.process) if task.process else ProcessRef(0, ""), job=task.job,
                        line=report.line, ts=_now(),
                    )
                elif report.line is not None:
                    self.board.run_line(run, report.line)
            if report.outcome is not None:
                self.board.run_reported(run, report.outcome, report.reason)
            if report.ask is not None:
                await self._run_asked(run, report.ask)
        except (RunEnded, RunUnknown):
            raise ended from None
        self._board_changed()
        return HttpResponse.json(
            http.HTTPStatus.OK,
            {"run": run, "state": task.state, "stop_requested": self.board.run_stop_requested_at(run) is not None},
        )

    async def _run_asked(self, run: str, ask: RunAsk) -> None:
        """The run asks the person something; a question it already has open, asked again, changes nothing."""
        open_now = self.board.run_question(run)
        if open_now is not None and open_now[0] == ask.id:
            return
        # A second question replaces the first: the first one's card, if it is in a conversation, goes.
        await self._withdraw_run_card(run, "the run asked something else")
        self.board.run_asked(run, ask.id, ask.title, ask.detail, ts=_now(), options=list(ask.options))

    async def _board_run_answer_post(self, request: HttpRequest) -> HttpResponse:
        """``POST /v1/board/run/answer``: a run that asked calls this until it has its answer.

        ``waiting`` while the question is open; ``answered`` with what the
        person said, until the run's next report; ``gone`` when the question
        was replaced, the run has ended, or there is no such run.
        """
        self._board_http(request)
        asked: RunAnswerRequest = self._http_body(RunAnswerRequest, request)
        kept = self._run_answers.get(asked.run)
        open_now = self.board.run_question(asked.run)
        if kept is not None and kept[0] == asked.ask:
            state, answer = "answered", kept[1]
        elif open_now is not None and open_now[0] == asked.ask:
            state, answer = "waiting", None
        else:
            state, answer = "gone", None
        return HttpResponse.json(
            http.HTTPStatus.OK,
            {"state": state, "answer": answer, "stop_requested": self.board.run_stop_requested_at(asked.run) is not None},
        )

    async def on_board_answer(self, msg: BoardAnswer, conn: ServerConnection) -> None:
        """The person will answer a run's question in a new thread or in Main: put it there as a question card.

        Checked here, done from a task (opening a thread waits its turn), so
        the handler returns at once. The answers are the frames that follow:
        for a thread, its ``chat.state idle`` with the request's ``id`` and
        ``chat.list``; then ``card.ask`` in that conversation and the run's
        ``board.task`` naming it in ``asked_in``.
        """
        task = self.board.task(msg.task) if self.config.board.enabled else None
        if task is None:
            raise ProtocolError("board.unknown", "that work is no longer on the Board")
        question = self.board.run_question(task.run) if task.run is not None else None
        if task.run is None or question is None or task.asked_in is not None or task.run in self._run_placing:
            raise ProtocolError("board.no_question", "it has no question waiting to be put in a conversation")
        if msg.where == "thread":
            if not self.threads_on():
                raise ProtocolError("threads.off", "this deployment has threads off")
            if self.registry.free_slot(self.config.threads.max) is None:
                # An app does not offer a thread at the limit; this is the guard. Nothing is opened.
                raise ProtocolError("thread.limit", limit_message(len(self.registry.open_threads())))
        main = self.registry.main()
        if main is None:
            raise ProtocolError("board.no_conversation", "there is no conversation to answer it in yet: start a session first")
        self._run_placing.add(task.run)
        self._spawn(self._answer_task(task.run, question[0], msg, main, conn), name=f"portico-run-answer-{task.run}")

    async def _answer_task(self, run: str, ask: str, msg: BoardAnswer, main: Chat, conn: ServerConnection) -> None:
        """Open the thread when one was asked for, put the question's card in the conversation, wait for its answer."""
        try:
            chat = main
            if msg.where == "thread":
                async with self._thread_lock:
                    slot = self.registry.free_slot(self.config.threads.max)
                    if slot is None:
                        raise ProtocolError("thread.limit", limit_message(len(self.registry.open_threads())))
                    if main.ended is not None:
                        raise ProtocolError("board.no_conversation", "Main's session ended meanwhile; say again where to answer it")
                    chat = await self._create_thread(main, None, slot, msg.id, conn)
            elif main.ended is not None:
                raise ProtocolError("board.no_conversation", "Main's session ended meanwhile; say again where to answer it")
            task = self.board.run_task(run)
            question = self.board.run_question(run)
            if task is None or question is None or question[0] != ask or task.asked_in is not None:
                # The run asked something else, or went, while a place was being made for this one.
                raise ProtocolError("board.no_question", "that question is no longer waiting")
            card = question_card(chat.number, [{
                "question": question[1], "header": task.name, "detail": task.detail,
                "options": [{"label": option, "description": ""} for option in task.options],
            }])
            self._run_cards[run] = (chat.number, card.id)
            self.board.run_placed(run, chat.number)
            self._board_changed()
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, id=msg.id))
            return
        except Exception as e:
            log.exception("board: putting run %s's question in a conversation failed", run)
            await self._send(conn, self.error("gateway.error", f"board.answer failed: {e}", id=msg.id))
            return
        finally:
            self._run_placing.discard(run)
        await self._run_card(run, ask, chat, card)

    async def _run_card(self, run: str, ask: str, chat: Chat, card: CardAsk) -> None:
        """Ask ``card`` in ``chat`` and take what comes of it to the run.

        The card is the gateway's own: no engine asked it and no model turn
        is spent. Answered, the words are kept for the run and its task goes
        back to working. Closed any other way (the person dismissed it, its
        thread closed, Main was renewed, nobody was there), the question goes
        back to no conversation and the Board offers Answer again. A card
        withdrawn because the run ended or asked something else has nothing
        left to put back.
        """
        mine = (chat.number, card.id)

        async def send(to: Chat, frame: ServerMessage) -> ServerMessage:
            stamped = await self._emit_card(to, frame)
            if isinstance(frame, CardAsk) and self._run_cards.get(run) != mine:
                # Withdrawn while the card was on its way out, before the broker had it to cancel:
                # cancel it as soon as it does.
                self._spawn(self._cancel_card(to, card.id, "the run no longer asks this"), name="portico-run-card-cancel")
            return stamped

        try:
            answer = await self.cards.ask(chat, card, send)
        finally:
            withdrawn = self._run_cards.get(run) != mine
            if not withdrawn:
                del self._run_cards[run]
        if chat.ended is None and chat.state == "waiting on you" and not self.cards.open_cards(chat):
            # Nobody else puts the conversation back: no turn of its own was waiting on this card.
            turn = self._runs.get(chat.number)
            await self.set_state(chat, "working" if turn is not None and not turn.idle else "idle")
        said = _answer_text(answer)
        if said is not None and chat.ended is None and card.questions:
            # The conversation keeps what was asked and what the person said: the card itself
            # leaves no row (no tool asked it), and the answer goes to the run, not to the agent.
            await self.emit(chat, ChatNotice(ts=_now(), chat=chat.number, text=run_answer_notice(card, said)))
        question = self.board.run_question(run)
        if withdrawn or question is None or question[0] != ask:
            return
        if said is None:
            self.board.run_placed(run, None)
        else:
            self._run_answers[run] = (ask, said)
            self.board.run_answered(run, ask)
        self._board_changed()

    async def _cancel_card(self, chat: Chat, card_id: str, reason: str) -> None:
        await self.cards.cancel(chat, card_id, reason, self.emit)

    async def _withdraw_run_card(self, run: str, reason: str) -> None:
        """Take away the card of ``run``'s question, if it is in a conversation (``card.cancel`` there)."""
        placed = self._run_cards.pop(run, None)
        if placed is None:
            return
        try:
            chat = self.registry.get(placed[0])
        except ProtocolError:
            return
        await self.cards.cancel(chat, placed[1], reason, self.emit)

    async def _watch_runs(self) -> None:
        """Look at every open run's process, again and again: a run ends when the gateway sees its process gone."""
        while True:
            await asyncio.sleep(self.run_watch)
            try:
                await self._check_runs()
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("board: looking at the runs' processes failed; trying again")

    async def _check_runs(self) -> None:
        """One look: a run whose process is gone has ended; one asked to stop long enough ago is killed.

        A run whose look failed is left exactly as it was, for the next look.
        """
        watched = [(task.run, ProcessRef(*task.process) if task.process else None) for task in self.board.open_runs()]
        if not watched:
            return
        living = await asyncio.gather(
            *(asyncio.to_thread(_look, ref) if ref is not None else _never() for _, ref in watched)
        )
        for (run, ref), alive in zip(watched, living):
            if run is None or alive is None:
                continue
            if not alive or ref is None:
                await self._run_gone(run)
            elif self._stop_overdue(run):
                log.info("board: run %s is still there %.0fs after Stop; killing it", run, self.run_kill_after)
                try:
                    await asyncio.to_thread(signal_run, ref, signal.SIGKILL)
                except LookFailed:
                    pass  # nothing was sent; the next look tries again
        self._board_changed()

    def _stop_overdue(self, run: str) -> bool:
        """Whether the person asked to stop ``run`` at least ``run_kill_after`` ago."""
        pressed = self._run_stops.get(run)
        if pressed is not None:
            return time.monotonic() - pressed >= self.run_kill_after
        asked = self.board.run_stop_requested_at(run)  # asked of an earlier launch of the gateway
        if asked is None:
            return False
        try:
            then = datetime.strptime(asked, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)
        except ValueError:
            return True
        return (datetime.now(UTC) - then).total_seconds() >= self.run_kill_after

    async def _run_gone(self, run: str) -> None:
        """The gateway saw ``run``'s process gone: the run has ended, and what was kept for it is dropped."""
        self.board.run_gone(run, ts=_now())
        self._run_stops.pop(run, None)
        self._run_answers.pop(run, None)
        await self._withdraw_run_card(run, "the run ended")

    async def _stop_run(self, task: BoardTask) -> None:
        """Stop a run (``board.stop``): SIGTERM now, SIGKILL from the watch if it is still there later.

        The person's asking is recorded first, so the end that follows is
        theirs. The signal goes to the run's process group when the run leads
        it, else to the one process; a later process that took the id is
        never signalled, and a run already gone is finished at once. When
        the look at the process fails, nothing is signalled and this asking
        is not kept: ``board.stop_failed``, and the person presses Stop again.
        """
        if task.run is None or task.state == "finished":
            raise ProtocolError("board.not_running", "nothing there is still running")
        run = task.run
        first = self.board.run_stop_requested_at(run) is None
        try:
            self.board.run_stop_requested(run, ts=_now())
        except (RunEnded, RunUnknown):
            raise ProtocolError("board.not_running", "nothing there is still running") from None
        self._run_stops.setdefault(run, time.monotonic())
        ref = ProcessRef(*task.process) if task.process else None
        try:
            if ref is not None and await asyncio.to_thread(signal_run, ref, signal.SIGTERM):
                return
            still = ref is not None and await asyncio.to_thread(process_alive, ref)
        except LookFailed:
            # Nothing is known of the process and nothing was sent: the run is as it was before this press.
            if first:
                self.board.run_stop_withdrawn(run)
                self._run_stops.pop(run, None)
            raise ProtocolError(
                "board.stop_failed", "it could not be stopped: the gateway could not look at its process just now; press Stop again"
            ) from None
        if still:
            # Still there and not ours to signal: whatever ends it later was not the person.
            self.board.run_stop_withdrawn(run)
            self._run_stops.pop(run, None)
            raise ProtocolError("board.stop_failed", "it could not be stopped: the gateway may not signal that process")
        await self._run_gone(run)
        self._board_changed()

    async def on_board_earlier(self, msg: BoardEarlier, conn: ServerConnection) -> None:
        """One page of the runs that have left the Board, newest first (``board.history`` with the ``id``)."""
        if not self.config.board.enabled:
            raise ProtocolError("board.unknown", "this deployment has the Board off")
        rows = self.earlier.page(msg.cursor, EARLIER_PAGE + 1)
        more = len(rows) > EARLIER_PAGE
        rows = rows[:EARLIER_PAGE]
        await self._send(
            conn,
            BoardHistory(
                ts=_now(), id=msg.id, more=more, cursor=Earlier.cursor(rows[-1]) if more else None,
                runs=[
                    BoardEarlierRow(
                        id=r["id"], name=r["name"], owner=r.get("owner") or "", outcome=r["outcome"],
                        reason=r.get("reason"), started=r["started"], ended=r["ended"],
                    )
                    for r in rows
                ],
            ),
        )

    async def set_state(self, chat: Chat, word: ChatStateWord) -> ChatState:
        """Set the chat's state word, record it in the index, and emit ``chat.state``."""
        event = chat.set_state(word)
        self.registry.persist()
        await self.broadcast(event)
        return event

    async def send_chat_list(self) -> None:
        await self.broadcast(self.chat_list())

    def chat_list(self) -> ChatList:
        """The chats, and (v0.11) the number the next new session will have."""
        return ChatList(
            ts=_now(), chats=self.registry.summaries(),
            next_chat=self.registry.next_number, next_session=self._next_number_preview,
        )

    # --- session numbers (v0.11, item 55) ---------------------------------------

    async def _new_session_number(self) -> int | None:
        """The number a session starting now shows (v0.37): the deployment's ``[sessions] next_number``, else none (its own).

        Asking uses up the number the welcome was shown at start: the next one is not known until asked again.
        """
        self._next_number_preview = None
        return await shown_number(self.config.sessions.next_number, self.next_number_timeout)

    # --- the live session follows default_folder (v0.11, item 54) ---------------

    async def _follow_default_folder(self) -> None:
        """At start, single presentation: a changed ``default_folder`` gets a new live session there.

        The live session working anywhere else is ended (no log step: no
        engine runs yet, and nothing starts one unasked) and the next one
        starts in the new folder, both saying why in their conversations.
        The folder is recorded each start, so a folder the person chose for
        a session is kept while ``default_folder`` stays the same; an index
        from before v0.11 recorded none, and counts as changed.
        """
        if self.config.presentation != "single" or not self.config.default_folder:
            return
        try:
            folder = Path(self.config.default_folder).expanduser().resolve()
        except OSError:
            return
        if not folder.is_dir():
            return
        recorded = self.registry.recorded_default_folder
        changed = recorded is None or Path(recorded) != folder
        live = self.registry.main()
        if changed and live is not None and _resolved(live.folder) != folder:
            following = self.registry.create(
                folder, parent=live.number, session_number=await self._new_session_number()
            )
            live.ended = _now()
            live.logged = None
            await self.set_state(live, "stopped")
            # v0.16: Main's session ended: its pending proposals read "Not started"; its threads
            # close with their log steps once the gateway listens (spec §2.6).
            await self._dismiss_pending(live)
            self._close_at_start += self.registry.open_threads()
            await self.notice(
                live, f"Session ended · the deployment's folder changed · continues in Session {following.shown}"
            )
            await self.set_state(following, "idle")
            await self.notice(
                following, f"Started a new session in {home_relative(folder)} — the deployment's folder changed"
            )
            log.info(
                "default_folder is now %s: session %d (in %s) ended; session %d follows there",
                folder, live.number, live.folder, following.number,
            )
        self.registry.record_default_folder(str(folder))

    async def on_sessions_clear(self, msg: SessionsClear, conn: ServerConnection) -> None:
        """Forget every ended session (v0.11, item 54); the live one stays, and the transcripts on disk."""
        if self.config.presentation != "single":
            raise ProtocolError("sessions.not_single", "only a deployment with one live session at a time clears earlier ones")
        for chat in self.registry.ended_chats():
            await self.cards.cancel_all(chat, "session cleared", self.emit)
            await self._close_engine(chat)
            self.registry.remove(chat.number)
            self._engine_locks.pop(chat.number, None)
        log.info("earlier sessions cleared from the list")
        await self.send_chat_list()

    async def _preview_next_number(self) -> None:
        """At start, with a ``next_number`` command and no live session in single presentation: ask it once for the welcome."""
        if not self.config.sessions.next_number or self.config.presentation != "single":
            return
        if self.registry.main() is not None:
            return
        self._next_number_preview = await shown_number(self.config.sessions.next_number, self.next_number_timeout)

    # --- engines --------------------------------------------------------------

    async def _start_engine(self, chat: Chat) -> Engine:
        """A fresh engine for ``chat`` in its folder, resuming its session when it has one.

        v0.16: a thread's engine gets ``THREAD_PROMPT`` with its number; with
        threads on, any other chat's (Main's) gets ``MAIN_PROMPT`` and
        ``MainChatCallbacks``, so ``open_thread``. A thread is never Main.

        The real engine often names its session only with the first turn's
        messages (``start`` then returns ``""``); ``_sync_session`` picks
        the id up from the engine as its events arrive.

        The deployment's ``before_first_chat`` runs first (once per launch):
        a chat restored from the index gets its engine from ``message.send``,
        not ``chat.new``, and the preflight guards that path too.
        """
        await self._preflight()
        # Review M1: whether this engine signs in with claude.ai, decided once, from
        # the environment it gets (presence of the provider switches and keys only).
        chat.claude_login = signin_mod.claude_login(self.engine_environ)
        engine = self.engine_factory()
        engine.chat = chat.number
        engine.chat_shown = chat.shown
        engine.permission_mode = chat.mode or self.config.permission_mode
        chosen = session_prompt(
            self.config.system_prompt,
            self.config.system_prompt_append,
            self.config.system_prompt_file,
            self.state.running_prompt_path(chat.number),
        )
        await self._note_prompt_fallback(chosen)
        resuming = chat.session_id is not None
        prompt = chosen.prompt
        callbacks = ChatCallbacks(self, chat)
        if chat.thread is not None:
            prompt = append_prompt_line(prompt, thread_prompt(chat.thread.slot, chat.thread.brief))
        elif self.threads_on():
            prompt = append_prompt_line(prompt, MAIN_PROMPT)
            callbacks = MainChatCallbacks(self, chat)
        if self.threads_on():
            # v0.28 (PORT-38): Main and its threads know each other's peer names and when to message.
            slot = chat.thread.slot if chat.thread is not None else None
            callbacks.peer_name = peer_name(chat.folder.name, self.peer_token, slot)
            held = [t.thread.slot for t in self.registry.open_threads() if t.thread is not None]
            prompt = append_prompt_line(
                prompt, peers_prompt(chat.folder.name, self.peer_token, slot, self.config.threads.max, held)
            )
        engine.system_prompt = prompt
        # v0.15: every engine starts on the stored model.set choice (``None``: the deployment's default).
        engine.model = self.registry.model
        # v0.18 (ruling 20): an MCP Apps host only when ``[apps] enabled``.
        engine.apps_host = self.config.apps.enabled
        # v0.30.2: the deployment's Claude settings file, looked at when the engine starts.
        engine.claude_settings = self.config.claude_settings
        sources = list(self.config.setting_sources)
        extra_servers, plugin_paths = await self._person_mcp(chat, sources)
        session = await engine.start(
            chat.folder, chat.session_id, sources, callbacks, extra_servers=extra_servers, plugin_paths=plugin_paths
        )
        chat.engine = engine
        await self._record_prompt(chat, chosen, final_system_prompt(prompt, callbacks), resuming)
        self.apps.engine_started(chat, engine)
        self._engine_seq += 1
        self._engine_started[chat.number] = self._engine_seq
        if session:
            chat.session_id = session
        self.registry.persist()
        await self._report_commands(chat, engine)
        await self._report_models(chat, engine)
        # v0.37: its own task, so a slow server never holds a start.
        self._spawn(self._signin_look(chat, engine, settle=True), name=f"portico-signin-{chat.number}")
        return engine

    async def _record_prompt(self, chat: Chat, chosen: SessionPrompt, final: Any, resuming: bool) -> None:
        """v0.24 §3 (ruling 5): a new session, or one with no record yet, records the prompt it started with.

        A resumed engine keeps the earlier record: the engine keeps the prompt
        it recorded at the session's start until it compacts. A custom start
        also compares the file's captured version with the engine's, logged
        once per engine version.
        """
        if not resuming or chat.prompt is None:
            chat.prompt = PromptRecord(mode=chosen.mode, source=chosen.source, sha=prompt_fingerprint(final), at=_now())
            log.info("chat %d: system prompt %s %s %s", chat.number, chat.prompt.mode, chat.prompt.source, chat.prompt.sha)
        if chosen.mode != "custom":
            return
        recorded = prompt_header_version(chosen.source)
        if recorded is None:
            return
        try:
            current = await asyncio.to_thread(self.claude_code_version)
        except Exception:
            current = None
        if current is None or current == recorded or current in self._prompt_versions_warned:
            return
        self._prompt_versions_warned.add(current)
        log.warning(PROMPT_CHANGED.format(old=recorded, new=current))

    async def _note_prompt_fallback(self, chosen: SessionPrompt) -> None:
        """v0.24 ruling 13: an unreadable custom prompt is said on the status line once, until it reads again."""
        if not chosen.fell_back:
            if self.config.system_prompt == "custom":
                self._prompt_fallback_said = False
            return
        if self._prompt_fallback_said:
            return
        self._prompt_fallback_said = True
        await self.broadcast(StatusSet(ts=_now(), text=PROMPT_FALLBACK_TEXT))

    async def _person_mcp(self, chat: Chat, sources: list[str]) -> tuple[dict[str, dict], list[str]]:
        """v0.18 §3.2: the person's MCP servers and plugins for ``chat``'s engine (rulings 2 and 3).

        Never breaks a start: a failure is logged and the engine starts without them.
        Only server names are ever logged, never their configs.
        """
        try:
            servers = servers_for_engine(chat.folder, sources, list(self.config.mcp.core))
        except Exception as e:
            log.warning("chat %d: could not read the person's MCP servers: %s", chat.number, type(e).__name__)
            servers = {}
        try:
            paths = await plugin_paths_for_engine(self.cli, chat.folder, sources)
        except Exception as e:
            log.warning("chat %d: could not read the person's plugins: %s", chat.number, type(e).__name__)
            paths = []
        if servers or paths:
            log.info("chat %d: bringing in servers %s and %d plugins", chat.number, sorted(servers), len(paths))
        return servers, paths

    async def _report_commands(self, chat: Chat, engine: Engine) -> None:
        """After an engine starts: its commands as ``chat.commands``, kept for the folder (v0.11 item 66).

        Never breaks a start: an engine that cannot say (``None``) sends
        nothing, and one that fails is logged at WARNING and skipped.
        """
        try:
            commands = engine.command_list()
        except Exception as e:
            log.warning("chat %d: could not read the commands: %s", chat.number, e)
            return
        if commands is None:
            return
        folder = str(chat.folder)
        if self.command_lists.get(folder) != commands:
            self.command_lists.pop(folder, None)
            self.command_lists[folder] = commands
            try:
                self.state.save_commands(self.command_lists)
            except OSError as e:
                log.warning("could not keep the commands for %s: %s", folder, e)
        await self.broadcast(ChatCommands(ts=_now(), chat=chat.number, folder=folder, commands=commands))

    # --- models (v0.15) -------------------------------------------------------------

    def _models_frame(self, chat: Chat, id: str | None = None) -> Models:
        """``current`` is the model this chat runs on: its live engine's, else the stored choice it would start on.

        A switch in one chat does not switch another chat's running engine,
        so in multiple presentation the two can differ until that engine restarts.
        """
        current = chat.engine.model if chat.engine is not None else self.registry.model
        return Models(ts=_now(), chat=chat.number, id=id, current=current, choices=self.registry.models)

    @staticmethod
    def _display_name(choices: list[ModelChoice], value: str | None) -> str:
        """``value``'s display name in ``choices``; ``None`` is the ``default`` entry's (or "Default"); else the raw value."""
        wanted = "default" if value is None else value
        for choice in choices:
            if choice.value == wanted:
                return choice.display_name
        return "Default" if value is None else value

    def _probe_folder(self) -> Path:
        """Where the model probe runs: the deployment's ``default_folder``, else the home folder."""
        if self.config.default_folder:
            folder = Path(self.config.default_folder).expanduser()
            try:
                folder = folder.resolve()
            except OSError:
                pass
            if folder.is_dir():
                return folder
        return Path.home()

    async def _probe_models(self) -> None:
        """At start: the CLI's ``/model`` list before any engine (v0.15, amended 11-02).

        The engine factory's ``probe_models`` connects, reads the server info
        and disconnects; no message is sent. A new list is kept in the index
        and each live session hears ``models``. A failure or a probe slower
        than ``model_probe_timeout`` is logged at WARNING and the list kept
        from the last run stands. Runs in the background, so ``hello`` never
        waits for it. A stored choice the list lacks is still checked at
        engine start (``_report_models``), not here.
        """
        probe = getattr(self.engine_factory, "probe_models", None)
        if not callable(probe):
            return
        folder = self._probe_folder()
        # v0.30.2: named only when set, so a factory written before the key gets the call it knows.
        settings = self.config.claude_settings
        more = {} if settings is None else {"claude_settings": settings}
        try:
            choices = await asyncio.wait_for(
                probe(folder, list(self.config.setting_sources), **more), self.model_probe_timeout
            )
        except asyncio.CancelledError:
            raise
        except TimeoutError:
            log.warning("could not read the model list at start: no answer within %.0fs; keeping the last list", self.model_probe_timeout)
            return
        except Exception as e:
            log.warning("could not read the model list at start: %s; keeping the last list", e)
            return
        if not choices:
            log.warning("could not read the model list at start: the engine named none; keeping the last list")
            return
        if choices != self.registry.models:
            self.registry.record_models(choices)
        log.info("model list read at start: %d choices", len(choices))
        for chat in self.registry.chats():
            if chat.ended is None:
                await self.broadcast(self._models_frame(chat))

    async def _report_models(self, chat: Chat, engine: Engine) -> None:
        """After an engine starts: its model list as ``models``, kept in the index.

        A stored choice the new list lacks is dropped: the engine goes to the
        default, the choice is cleared, and a notice says so, naming the
        model from the list kept before (its value when that never had it).
        Never breaks a start: an engine that cannot say (``None``) sends
        nothing, and one that fails is logged at WARNING and skipped.
        """
        try:
            choices = engine.models()
        except Exception as e:
            log.warning("chat %d: could not read the models: %s", chat.number, e)
            return
        if choices is None:
            return
        kept = self.registry.models
        if choices != kept:
            self.registry.record_models(choices)
        stored = self.registry.model
        # Validated after the start because the CLI accepts an unknown --model at connect (verified 2026-11-01).
        if stored is not None and all(c.value != stored for c in choices):
            name = self._display_name(kept, stored)
            try:
                await engine.set_model(None)
            except Exception as e:
                log.warning("chat %d: could not switch to the default model: %s", chat.number, e)
            self.registry.record_model(None)
            log.info("chat %d: model %s is no longer offered; back to the default", chat.number, stored)
            await self.notice(chat, f"Model: Default ({name} is no longer offered here)")
        await self.broadcast(self._models_frame(chat))

    async def on_model_set(self, msg: ModelSet, conn: ServerConnection) -> None:
        """Switch the model: the running engine at once, every later engine from the index (v0.15).

        ``"default"`` or ``null`` is the deployment's default. Refused while
        a reply runs (which model answered would be unclear) and for a value
        the kept list lacks; with no list yet, any value is kept and the
        next start checks it. Answered with ``models`` carrying the request's
        ``id``; a notice in the conversation records the switch.
        """
        chat = self.registry.get(msg.chat)
        if chat.ended is not None:
            raise ProtocolError("session.ended", f"session {chat.shown} has ended")
        if self._busy(chat) and not self._only_idle(chat):
            raise ProtocolError("chat.busy", "Change the model after this reply")
        value = None if msg.value in (None, "default") else msg.value
        choices = self.registry.models
        if value is not None and choices and all(c.value != value for c in choices):
            raise ProtocolError("model.unknown", "That model isn't offered here.")
        if chat.engine is not None:
            await chat.engine.set_model(value)
        self.registry.record_model(value)
        log.info("chat %d: model %s", chat.number, value or "default")
        await self.notice(chat, f"Model: {self._display_name(choices, value)}")
        await self._send(conn, self._models_frame(chat, id=msg.id))

    def _commands_on_connect(self) -> list[ChatCommands]:
        """The kept lists an app hears on connect (v0.11 item 66): the default folder's and each live session's."""
        # (as the app names the folder, the key the list is kept under)
        folders: list[tuple[str, str]] = []
        default = hello_for(self.config, self.epoch, self.version, self.plugins, layers=self.config_layers).default_folder
        if default:
            try:
                key = str(Path(default).expanduser().resolve())
            except OSError:
                key = str(Path(default).expanduser())
            folders.append((default, key))  # chats keep resolved folders; a symlinked default still finds its list
        for chat in self.registry.chats():
            if chat.ended is None and all(str(chat.folder) != key for _, key in folders):
                folders.append((str(chat.folder), str(chat.folder)))
        return [
            ChatCommands(ts=_now(), folder=folder, commands=self.command_lists[key])
            for folder, key in folders
            if key in self.command_lists
        ]

    def _sync_session(self, chat: Chat) -> None:
        """Copy a session id the engine learned after ``start`` into the chat and the index."""
        engine = chat.engine
        if engine is None:
            return
        session = engine.session_id
        if session and session != chat.session_id:
            chat.session_id = session
            self.registry.persist()

    async def _close_engine(self, chat: Chat, board_cause: CloseCause = "ended", board_why: str | None = None) -> None:
        """Interrupt and close the chat's engine; any turn in flight is forgotten (the caller reports it).

        v0.36: on the Board the work that ends with it is ``board_cause``:
        ``stopped`` only where the person closed the conversation.

        The engine's background work goes with it (v0.10): every agent and
        workflow still open is reported finished ``stopped`` (the tracker's
        ``close_all``), so nothing is left working on the app's screen.
        """
        engine, chat.engine = chat.engine, None
        # v0.18: a page being read, and the events held behind it, go with the engine.
        await self.apps.engine_closed(chat)
        run = self._runs.pop(chat.number, None)
        if run is not None:
            run.stop_requested = True
            run.finished.set()
        for key in [k for k in self._loose_writes if k[0] == chat.number]:
            del self._loose_writes[key]
        if engine is None:
            self.board_feed.closed(chat.number)
            return
        self.board.closing(chat.number, board_cause, board_why)
        try:
            if run is not None:
                await engine.interrupt()
            await engine.close()
        except Exception:
            log.exception("closing engine for chat %d failed", chat.number)
        tracker = getattr(engine, "agents", None)
        if isinstance(tracker, AgentTracker):
            for event in tracker.close_all(chat.number, _now()):
                await self.emit(chat, event)
        self.board_feed.closed(chat.number)
        self._board_changed()

    async def _unsent_turn(self, chat: Chat, event: TurnStarted) -> None:
        """The engine began a turn nobody sent (v0.10): run it as a turn of its own.

        The engine answers on its own when background work it started
        finishes. The turn gets the chat's next number (the engine is told,
        so its events carry it), ``turn.started`` with no ``user.text``,
        ``chat.state working``, and a run, so its artifacts are collected
        and its ``turn.finished`` ends it like any turn. A send meanwhile is
        ``chat.busy``, as during any turn. A send already echoed and on its
        way to the engine has the turn: what the engine says joins it.
        """
        engine = chat.engine
        if engine is None or chat.ended is not None:
            log.debug("chat %d: engine began a turn with no engine on record; dropped", chat.number)
            return
        run = self._runs.get(chat.number)
        if run is not None:
            engine.turn = run.turn
            return
        chat.turn += 1
        engine.turn = chat.turn
        run = TurnRun(turn=chat.turn, collector=TurnCollector(chat), sent=True)
        self._runs[chat.number] = run
        log.info("chat %d: the engine began turn %d on its own", chat.number, run.turn)
        await self.emit(chat, TurnStarted(ts=event.ts, chat=chat.number, turn=run.turn))
        await self.set_state(chat, "working")

    async def engine_event(self, chat: Chat, event: ServerMessage) -> None:
        """An event from the chat's engine: stamp and send it; ``turn.finished`` ends the turn.

        The engine's own ``turn.started`` is a turn nobody sent (``_unsent_turn``).
        v0.18 (ruling 23): while an MCP app's page is being read, the chat's
        later events wait behind it, in order (``AppHost``), so ``app.open``
        goes out before the call's ``tool.finished``; the engine's pump never waits.
        """
        self._sync_session(chat)
        if self.apps.holding(chat.number):
            self.apps.hold(chat.number, event)
            return
        await self.engine_event_now(chat, event)

    async def engine_event_now(self, chat: Chat, event: ServerMessage) -> None:
        """``engine_event`` with nothing held before it (``AppHost`` releases its held events here)."""
        self._sync_session(chat)
        if isinstance(event, TurnStarted):
            await self._unsent_turn(chat, event)
            return
        run = self._runs.get(chat.number)
        turn = getattr(event, "turn", None)
        if run is not None and turn is not None and turn != run.turn and not _is_agent_frame(event):
            # (A subagent's or workflow's frames keep the turn that started
            # them; background ones arrive during later turns and are kept.)
            # The gateway ended an earlier turn itself (the stop grace ran out)
            # and the engine is only now finishing it: that must not touch
            # the turn that is running now.
            log.warning("chat %d: engine event for turn %s during turn %d; dropped", chat.number, turn, run.turn)
            return
        if not isinstance(event, TurnFinished):
            failed_tool: str | None = None
            if isinstance(event, ToolStarted):
                chat.started_tools[event.tool_use_id] = (event.tool, chat.mode)
            elif isinstance(event, ToolFinished):
                started = chat.started_tools.get(event.tool_use_id)
                if not event.ok and started is not None and started[0].startswith("mcp__"):
                    failed_tool = started[0]
                event = self._with_permission(chat, event)
            if run is not None:
                if isinstance(event, ToolStarted):
                    run.collector.note_tool(event.tool, event.input)
                elif isinstance(event, TextDelta):
                    run.collector.note_text(event.text)
                    if (run.title_message is not None or run.message is not None) and len(run.reply) < REPLY_CHARS:
                        run.reply = (run.reply + event.text)[:REPLY_CHARS]
            elif isinstance(event, ToolStarted) and from_tool(event.tool, event.input) is not None:
                # No turn to collect it: reported when the write is done.
                self._loose_writes[(chat.number, event.tool_use_id)] = (event.tool, dict(event.input))
            await self.emit(chat, event)
            if isinstance(event, ToolStarted):
                self.apps.tool_started(chat, event)
            if isinstance(event, ToolFinished):
                if failed_tool is not None and chat.engine is not None:
                    # v0.37: a server's tool failed; if the server needs a sign-in, the card goes under the call.
                    self._spawn(
                        self._signin_look(chat, chat.engine, after_tool=event.tool_use_id, tool=failed_tool),
                        name=f"portico-signin-{chat.number}",
                    )
                await self.apps.tool_finished(chat, event)
                write = self._loose_writes.pop((chat.number, event.tool_use_id), None)
                if write is not None and event.ok:
                    await self._report_write(chat, *write)
                if run is not None and event.agent_id is None:
                    # The main agent's step ended: what the person queued goes now.
                    await self._deliver_queued(chat, run)
            return
        if run is None:
            # The turn was already ended by the gateway (chat.stop, or the stop grace ran out).
            log.debug("chat %d: engine finish for turn %d after the turn ended; dropped", chat.number, event.turn)
            return
        if run.stop_requested:
            event = event.model_copy(update={"outcome": "stopped"})
        run.outcome = event.outcome
        if run.idle:
            await self._finish_idle(chat, run)
            return
        # v0.25 §4.3: a failure on an expired sign-in says so, and may wait for it.
        kind = self._signin_kind(chat, event)
        if kind is not None:
            event = event.model_copy(update={"reason": SIGNIN_EXPIRED})
        await self._report_artifacts(chat, run)
        if event.blocked:
            # v0.36.2: a hook blocked the message; its words are why the turn failed.
            await self.notice(chat, event.blocked[:BLOCKED_WORDS_MAX])
        await self.emit(chat, event)
        await self._finish_run(chat, run)
        if run.outcome == "done":
            chat.signin_waits = 0
        elif kind is not None:
            await self._maybe_wait(chat, run, kind)
        # Its own task: the engine is asked from inside its own event stream.
        if chat.engine is not None:
            self._spawn(self._report_context(chat, chat.engine), name=f"portico-context-{chat.number}")
            # v0.37: a server that came to need a sign-in during the turn gets its card.
            self._spawn(self._signin_look(chat, chat.engine), name=f"portico-signin-{chat.number}")
        if run.outcome == "done" and run.message is not None:
            # v0.28: the newest finished exchange, and the first one of this launch.
            first = chat.name_basis[0] if chat.name_basis else run.message
            chat.name_basis = (first, run.message, run.reply)
        if run.outcome == "done" and run.title_message is not None and self.wants_title(chat):
            # Its own task too: a title never holds up or fails a turn.
            self._spawn(self._title_task(chat, run), name=f"portico-title-{chat.number}")

    # --- v0.25: waiting for a sign-in -----------------------------------------------

    def _signin_kind(self, chat: Chat, event: TurnFinished) -> signin_mod.SigninKind | None:
        """The sign-in kind a failed turn's error detail names (§4.3), or None.

        Review M1: the ``claude`` kind only when the chat's engine signs in with
        claude.ai, and its patterns only over the engine's own error message.
        """
        if event.outcome != "error" or not (event.error_detail or event.assistant_detail):
            return None
        login = chat.claude_login if chat.claude_login is not None else signin_mod.claude_login(self.engine_environ)
        return match_kind(event.error_detail, kinds_for(self.config, claude=login), assistant=event.assistant_detail)

    def _app_signs_in(self) -> bool:
        """A connected app declared ``signin.v1`` (ruling 17)."""
        return self._app is not None and SIGNIN_CAPABILITY in _capabilities(self._app)

    async def _maybe_wait(self, chat: Chat, run: TurnRun, kind: signin_mod.SigninKind) -> None:
        """Start waiting for ``kind``'s sign-in after ``run`` failed on it: one wait at a time, two in a row at most (ruling 18)."""
        if not self._app_signs_in() or chat.signin is not None or chat.signin_waits >= 2:
            return
        if chat.ended is not None or self._busy(chat) or self._queues.get(chat.number):
            return  # what the person queued goes instead; the turn stays ended
        chat.signin_waits += 1
        # Review L2: since the failed turn began, so a sign-in made while it was failing counts.
        since = run.started_epoch if run.started_epoch is not None else time.time()
        state = SigninWaitState(kind=kind, turn=run.turn, started=_now(), since=since)
        chat.signin = state
        log.info("chat %d: turn %d ended on an expired %s sign-in; waiting", chat.number, run.turn, kind.name)
        await self.broadcast(self._signin_frame(chat, state, "waiting"))
        state.task = self._spawn(self._signin_waiter(chat, state), name=f"portico-signin-{chat.number}")

    def _signin_frame(self, chat: Chat, state: SigninWaitState, word: str) -> SigninWait:
        kind = state.kind
        return SigninWait(
            ts=_now(), chat=chat.number, turn=state.turn, state=word,  # type: ignore[arg-type]
            kind=kind.name, title=kind.title, body=kind.body, can_open=bool(kind.open), started=state.started,
            url=state.url, code=state.code, wants_code=kind.wants_code,
        )

    async def _signin_waiter(self, chat: Chat, state: SigninWaitState) -> None:
        """Ask every interval, with no time limit, whether the sign-in is current; then carry the turn on."""
        while chat.signin is state:
            await asyncio.sleep(self.signin_interval(state.kind))
            if chat.signin is not state:
                return
            try:
                current = await self.signin_is_current(state.kind, state.since, self.sso_folder)
            except Exception as e:
                log.warning("chat %d: could not check the sign-in: %s", chat.number, type(e).__name__)
                current = False
            if current and chat.signin is state:
                await self._signin_current(chat, state)
                return

    async def _signin_current(self, chat: Chat, state: SigninWaitState) -> None:
        """Signed in again: say so, end the command, and carry the turn on with the continue message.

        Controller ruling (2026-11-08): always the continue, in the same
        session; the person's message is never sent again (the transcript
        already holds it, and a re-send showed it twice in a replay).
        """
        chat.signin = None
        if state.command is not None:
            await state.command.close()
        # Review M3: decided before anything is said. A chat that ended, or is busy (a log
        # step, a turn the engine began itself), hears ``stopped``; never "Continuing" with nothing after.
        if chat.ended is not None or self._busy(chat) or chat not in self.registry.chats():
            await self.broadcast(self._signin_frame(chat, state, "stopped"))
            return
        await self.broadcast(self._signin_frame(chat, state, "current"))
        # Review L5: the note goes in the ring too, so a reconnect replays it.
        await self.emit(chat, ChatNotice(ts=_now(), chat=chat.number, text=SIGNIN_CONTINUED_TEXT, kind=SIGNIN_CONTINUED_NOTICE))
        log.info("chat %d: signed in again; carrying turn %d on", chat.number, state.turn)
        run = await self._echo_turn(chat, CONTINUE_TEXT, echo_user=False)
        try:
            await self._begin_turn(chat, run, CONTINUE_TEXT)
        except ProtocolError as e:
            log.warning("chat %d: could not carry the turn on after sign-in: %s", chat.number, e.code)

    async def _end_signin(self, chat: Chat, tell: bool = True) -> None:
        """Stop ``chat``'s wait, if one runs: its waiter and command end, nothing resumes; ``tell`` sends ``stopped``."""
        state = chat.signin
        if state is None:
            return
        chat.signin = None
        task = state.task
        if task is not None and task is not asyncio.current_task():
            task.cancel()
        if state.command is not None:
            await state.command.close()
        if tell:
            await self.broadcast(self._signin_frame(chat, state, "stopped"))

    async def on_signin_open(self, msg: SigninOpen, conn: ServerConnection) -> None:
        """Open sign-in page: run the kind's ``open`` command; its link and code go out as they appear."""
        chat = self.registry.get(msg.chat)
        state = chat.signin
        if state is None or not state.kind.open:
            return
        if state.command is not None:
            await state.command.close()
        command = SigninCommand()
        state.command = command

        async def on_link(url: str | None, code: str | None) -> None:
            if chat.signin is not state:
                return
            state.url, state.code = url, code
            await self.broadcast(self._signin_frame(chat, state, "waiting"))

        try:
            await command.start(state.kind.open, on_link)
        except OSError as e:
            log.warning("chat %d: the sign-in command could not start: %s", chat.number, type(e).__name__)
            return
        # Review L9: the wait ended while the command was starting (its close found no
        # process yet): nothing else will ever close it, so close it now.
        if chat.signin is not state or state.command is not command:
            await command.close()

    async def on_signin_stop(self, msg: SigninStop, conn: ServerConnection) -> None:
        """Don't wait: the wait stops, the turn stays ended."""
        await self._end_signin(self.registry.get(msg.chat))

    async def on_signin_code(self, msg: SigninCode, conn: ServerConnection) -> None:
        """A code pasted from the browser, for the running sign-in command (never logged).

        Review L8: only while a wait of a kind that reads a code runs, and only
        one line of printable ASCII, at most ``SIGNIN_CODE_MAX`` characters.
        """
        state = self.registry.get(msg.chat).signin
        if state is None:
            raise ProtocolError("signin.not_waiting", "no sign-in wait is running in this chat")
        if not state.kind.wants_code:
            raise ProtocolError("signin.no_code", "this sign-in takes no pasted code")
        code = msg.code.strip()
        if not code or len(code) > SIGNIN_CODE_MAX or not all(" " <= c <= "~" for c in code):
            raise ProtocolError(
                "signin.invalid_code", f"a code is one line of printable ASCII, at most {SIGNIN_CODE_MAX} characters"
            )
        if state.command is None or not await state.command.write_code(code):
            raise ProtocolError("signin.not_running", "the sign-in command isn't running; choose Open sign-in page")

    def _with_permission(self, chat: Chat, event: ToolFinished) -> ToolFinished:
        """``event`` with what became of its permission (v0.3), recorded on the chat.

        The mode that counts is the session's mode when the tool started.
        In order: auto mode's classifier blocked it (seen in the result) —
        only when the tool started in ``auto`` mode and no person's answer
        or allow was recorded for it; a card's answer, a session allow or a
        cancel decided it; else, a tool started in ``auto`` mode that is not
        read-only ran without a card, so auto mode allowed it. Nothing for a
        read, or a step no one decided.
        """
        tool, mode = chat.started_tools.pop(event.tool_use_id, (None, chat.mode))
        event = self._with_answers(chat, event)
        decided = chat.permissions.get(event.tool_use_id)
        if decided is not None and decided.outcome in ("auto", "blocked"):
            decided = None  # not a person's answer
        if event.permission == "blocked" and mode == "auto" and decided is None:
            chat.note_permission(event.tool_use_id, "blocked")
        elif decided is not None:
            event = event.model_copy(update={"permission": decided.outcome, "note": decided.note})
        elif mode == "auto" and tool is not None and tool not in READ_ONLY_TOOLS:
            chat.note_permission(event.tool_use_id, "auto")
            event = event.model_copy(update={"permission": "auto"})
        else:
            return event.model_copy(update={"permission": None}) if event.permission is not None else event
        self.registry.persist()
        return event

    @staticmethod
    def _with_answers(chat: Chat, event: ToolFinished) -> ToolFinished:
        """``event`` with its question's recorded answers (v0.16); unchanged for any other row or a decline."""
        outcome = chat.answers.get(event.tool_use_id)
        if outcome is None or outcome.answers is None:
            return event
        return event.model_copy(update={"answers": outcome.answers})

    async def _finish_run(self, chat: Chat, run: TurnRun) -> None:
        if self._runs.get(chat.number) is run:
            del self._runs[chat.number]
        if run.sent:
            chat.note_turn_done()
            chat.idle_since = time.time()
        self._sync_session(chat)
        await self.set_state(chat, "idle")
        run.finished.set()
        if run.stop_requested:
            # Queued while the stopped turn wound down: back to the composer, not sent (v0.11).
            await self._return_queued(chat)
        elif self._queues.get(chat.number):
            # Its own task: a log step waiting on ``finished`` runs first.
            self._spawn(self._send_queued(chat), name=f"portico-queued-{chat.number}")

    # --- spend (v0.30.1) ------------------------------------------------------------

    def spend_summary(self) -> SpendSummary:
        """What the deployment's source last handed over, or that none has reported."""
        if self.spend_report is None:
            return SpendSummary(ts=_now(), reported=False)
        return SpendSummary(ts=_now(), reported=True, **self.spend_report.model_dump())

    def _spend_state(self) -> HttpResponse:
        """The answer of both spend calls: the app's switch and the last accepted body (``null`` with none)."""
        report = self.spend_report.model_dump(mode="json") if self.spend_report is not None else None
        return HttpResponse.json(http.HTTPStatus.OK, {"enabled": self.spend_enabled, "summary": report})

    async def _spend_post(self, request: HttpRequest) -> HttpResponse:
        """``POST /v1/spend``: a deployment's source hands over the month's spend; every app with ``spend.v1`` hears it."""
        self.require_token(request)
        try:
            report = SpendReport.model_validate(request.json())
        except ValidationError as e:
            problems = "; ".join(f"{'.'.join(str(p) for p in err['loc']) or 'body'}: {err['msg']}" for err in e.errors())
            raise HttpError(http.HTTPStatus.BAD_REQUEST, problems) from None
        self.spend_report = report
        await self.broadcast(self.spend_summary())
        return self._spend_state()

    async def _spend_get(self, request: HttpRequest) -> HttpResponse:
        """``GET /v1/spend``: whether the app's Spend switch is on, and the last accepted body."""
        self.require_token(request)
        return self._spend_state()

    async def on_spend_settings(self, msg: SpendSettings, conn: ServerConnection) -> None:
        """The app's Spend switch, for ``GET /v1/spend``; nothing to answer."""
        self.spend_enabled = msg.enabled

    # --- v0.35: summarizing while idle (``idle.py``) ----------------------------------

    def _idle_enabled(self, folder: Path | None = None) -> bool:
        """The switch as the settings files have it now; ``folder`` adds that conversation's project files."""
        return idle_mod.is_on(idle_mod.setting_files(self.config.claude_settings, os.environ, folder))

    async def on_idle_settings(self, msg: IdleSettings, conn: ServerConnection) -> None:
        """Write the switch where the terminal reads it; ``idle.state`` says how it stands, and why not if it was not saved."""
        problem: str | None = None
        try:
            idle_mod.write_switch(idle_mod.switch_file(self.config.claude_settings, os.environ), msg.enabled)
        except idle_mod.NotSaved as e:
            log.warning("the idle switch was not saved: %s", e)
            problem = f"Not saved: {e}."
        self._idle_told = self._idle_enabled()
        await self._send(conn, IdleState(ts=_now(), id=msg.id, enabled=self._idle_told, problem=problem))

    async def _watch_idle(self) -> None:
        """Every minute: summarize what is due, and tell the app of a switch changed outside it."""
        while True:
            await asyncio.sleep(idle_mod.CHECK_SECONDS)
            try:
                await self.idle_check(time.time())
            except Exception:
                log.exception("the idle check failed; trying again in a minute")

    async def idle_check(self, now: float) -> None:
        """One look at every conversation, at ``now`` (epoch seconds)."""
        enabled = self._idle_enabled()
        if self._idle_told is not None and enabled != self._idle_told:
            self._idle_told = enabled
            await self.broadcast(IdleState(ts=_now(), enabled=enabled))
        for chat in self.registry.chats():
            if self._idle_due(chat, now):
                await self._summarize_idle(chat)

    def _idle_due(self, chat: Chat, now: float) -> bool:
        """Claude Code's own conditions, and nothing going on in the chat."""
        engine = chat.engine
        if engine is None or chat.ended is not None or not idle_mod.is_due(now, chat.idle_since):
            return False
        if chat.state != "idle" or self._busy(chat) or self._queues.get(chat.number) or chat.signin is not None:
            return False
        tracker = getattr(engine, "agents", None)
        if isinstance(tracker, AgentTracker) and tracker.any_open():
            return False  # background work would answer into the summary
        if not engine.one_hour_cache or not chat.auto_compact:
            return False  # the cache went long ago, or automatic summarizing is off
        environ = {**os.environ, **settings_env([], None, self.config.claude_settings)}
        if (chat.context_tokens or 0) < idle_mod.min_tokens(environ):
            return False
        return self._idle_enabled(chat.folder)

    async def _summarize_idle(self, chat: Chat) -> None:
        """Ask the engine to summarize, once for this idle spell; a message sent meanwhile is queued."""
        engine = chat.engine
        assert engine is not None
        chat.idle_since = None
        chat.turn += 1
        run = TurnRun(turn=chat.turn, collector=TurnCollector(chat), sent=True, idle=True)
        self._runs[chat.number] = run
        engine.turn = run.turn - 1
        log.info("chat %d: idle; summarizing before the prompt cache expires", chat.number)
        try:
            await engine.send("/compact")
        except Exception:
            log.exception("chat %d: the engine refused the idle summary", chat.number)
            run.outcome = "error"
            await self._finish_idle(chat, run)
            return
        self._spawn(self._bound_idle(chat, run), name=f"portico-idle-{chat.number}")

    async def _bound_idle(self, chat: Chat, run: TurnRun) -> None:
        """A summary that does not finish is stopped, so the chat is never left busy with nothing on screen."""
        try:
            await asyncio.wait_for(run.finished.wait(), idle_mod.RUN_SECONDS)
            return
        except TimeoutError:
            pass
        engine = chat.engine
        if self._runs.get(chat.number) is not run or engine is None:
            return
        log.warning("chat %d: the idle summary did not finish; stopping it", chat.number)
        run.stop_requested = True
        try:
            await engine.interrupt()
        except Exception:
            log.exception("chat %d: could not interrupt the idle summary", chat.number)
        await self._await_stop(chat, run)

    async def _finish_idle(self, chat: Chat, run: TurnRun) -> None:
        """The summary ended: its line and the count when it worked, nothing on screen when it did not."""
        if self._runs.get(chat.number) is run:
            del self._runs[chat.number]
        self._sync_session(chat)
        if run.outcome == "done" and run.compacted:
            await self._note_compaction(chat, "idle")
        else:
            log.warning("chat %d: the idle summary ended %s", chat.number, run.outcome)
        run.finished.set()
        if chat.engine is not None:
            self._spawn(self._report_context(chat, chat.engine), name=f"portico-context-{chat.number}")
        if self._queues.get(chat.number):
            self._spawn(self._send_queued(chat), name=f"portico-queued-{chat.number}")

    async def _report_context(self, chat: Chat, engine: Engine) -> None:
        """After a turn: how full the context is, as ``context.usage``; kept on the record.

        Never breaks anything: an engine that cannot say is logged at
        WARNING and skipped, and ``None`` (unavailable) sends nothing.
        """
        try:
            usage = await engine.context_usage()
        except Exception as e:
            log.warning("chat %d: could not read the context usage: %s", chat.number, e)
            return
        if usage is None or chat.engine is not engine:
            return
        await self._keep_reading(chat, usage)

    async def _keep_reading(self, chat: Chat, usage: ContextReading) -> None:
        """Put a context reading on the record and send it."""
        model = usage.model
        chat.context_percent, chat.context_compact_percent = usage.percent, usage.compact_percent
        chat.context_tokens, chat.auto_compact = usage.tokens, usage.auto_compact
        self.registry.persist()
        # v0.30.2: the deployment's Claude settings file names models too; its env wins, as in the engine.
        environ = {**os.environ, **settings_env([], None, self.config.claude_settings)}
        await self.broadcast(
            ContextUsage(
                ts=_now(), chat=chat.number, percent=usage.percent, compact_percent=usage.compact_percent,
                model=model, model_name=friendly_model_name(model, environ),
            )
        )

    async def _restore_context(self) -> None:
        """v0.35.4: at start, a reading for each session that has a transcript and no reading; no message is sent.

        An index from before v0.35 has percentages of another scale, so they were dropped.
        The tokens are the transcript's; the window is that of the model the session would
        resume on, asked once for each folder. A failure leaves it to the next turn.
        """
        waiting: dict[Path, list[tuple[Chat, int]]] = {}
        for chat in self.registry.chats():
            if chat.ended is None and chat.context_percent is None and chat.folder.is_dir():
                tokens = await asyncio.to_thread(transcript_tokens, chat.session_id, chat.folder)
                if tokens is not None:
                    waiting.setdefault(chat.folder, []).append((chat, tokens))
        for folder, chats in waiting.items():
            model = self.registry.model
            try:
                found = await asyncio.wait_for(
                    self.engine_factory.probe_context(  # type: ignore[attr-defined]
                        folder, list(self.config.setting_sources),
                        model=model, claude_settings=self.config.claude_settings,
                    ),
                    self.model_probe_timeout,
                )
            except Exception as e:
                log.warning("could not read the context window for %s at start: %s", folder, str(e) or type(e).__name__)
                continue
            if found is None or self.registry.model != model:
                continue  # the person changed the model meanwhile: the next turn reads it
            for chat, tokens in chats:
                if chat.context_percent is not None or chat.ended is not None:
                    continue  # a turn ended meanwhile and read its own, or the session did
                await self._keep_reading(chat, context_reading(
                    {
                        "model": found.model, "totalTokens": tokens, "rawMaxTokens": found.window,
                        "autoCompactThreshold": found.compact_at, "isAutoCompactEnabled": found.compact_at is not None,
                    },
                    {},
                ))

    async def compacted(self, chat: Chat, trigger: str) -> None:
        """The engine is summarizing earlier conversation: ``chat.compacted`` (stamped), counted on the record.

        v0.35: one the gateway asked for while idle is said when it has finished (``_finish_idle``).
        """
        run = self._runs.get(chat.number)
        if run is not None and run.idle:
            run.compacted = True
            return
        await self._note_compaction(chat, trigger)

    async def _note_compaction(self, chat: Chat, trigger: str) -> None:
        chat.compactions += 1
        self.registry.persist()
        word = trigger if trigger in ("auto", "manual", "idle") else "auto"
        await self.emit(chat, ChatCompacted(ts=_now(), chat=chat.number, trigger=word))  # type: ignore[arg-type]

    # --- titles (v0.8) ------------------------------------------------------------

    def wants_title(self, chat: Chat) -> bool:
        """Whether a title would be generated for ``chat`` now: configured, a titler, and no alias."""
        return self.config.titles == "generated" and self.titler is not None and chat.alias is None

    async def _title_task(self, chat: Chat, run: TurnRun) -> None:
        """Ask for the session's title; store it and push ``chat.list`` when it may replace the current one.

        It replaces only the first-line title this turn set (or none): an
        alias given meanwhile, a removed chat, or a title from anywhere else
        stays as it is.
        """
        assert self.titler is not None and run.title_message is not None
        try:
            title = await generate_title(
                self.titler, run.title_message, run.reply, self.config.title_model, self.title_timeout, chat.folder
            )
        except Exception:
            log.exception("chat %d: generating a title failed", chat.number)
            return
        if title is None or chat.number not in self.registry or chat.alias is not None:
            return
        if chat.title not in (None, run.first_line_title):
            return
        chat.title = title
        log.info("chat %d: titled %r", chat.number, title)
        self.registry.persist()
        await self.send_chat_list()

    async def on_chat_retitle(self, msg: ChatRetitle, conn: ServerConnection) -> None:
        """v0.28, "Name it for me": write ``chat``'s name again from its conversation so far.

        From the first message of this launch, the newest one and the newest
        reply; allowed while a turn runs (it reads what has finished). The
        new name replaces the title and clears a typed alias. When no name
        can be written the name stays and the answer is ``titles.unavailable``.
        """
        chat = self.registry.get(msg.chat)
        if self.config.titles != "generated" or self.titler is None or chat.name_basis is None:
            raise ProtocolError("titles.unavailable", NO_NAME_MESSAGE)
        self._spawn(self._retitle_task(chat, msg, conn), name=f"portico-retitle-{chat.number}")

    async def _retitle_task(self, chat: Chat, msg: ChatRetitle, conn: ServerConnection) -> None:
        assert self.titler is not None and chat.name_basis is not None
        first, latest, reply = chat.name_basis
        said = first if latest == first else f"{first}\n\n(later)\n\n{latest}"
        try:
            title = await generate_title(self.titler, said, reply, self.config.title_model, self.title_timeout, chat.folder)
        except Exception:
            log.exception("chat %d: writing a name failed", chat.number)
            title = None
        if title is None or chat.number not in self.registry:
            await self._send(conn, self.error("titles.unavailable", NO_NAME_MESSAGE, chat=chat.number, id=msg.id))
            return
        chat.title = title
        chat.alias = None
        log.info("chat %d: named again %r", chat.number, title)
        self.registry.persist()
        await self.send_chat_list()

    async def _await_stop(self, chat: Chat, run: TurnRun) -> None:
        """After ``turn.stop``: give the engine its grace, then end the turn on its behalf."""
        try:
            await asyncio.wait_for(run.finished.wait(), STOP_GRACE_SECONDS)
            return
        except TimeoutError:
            pass
        if self._runs.get(chat.number) is not run:
            return
        log.warning(
            "chat %d: engine did not finish turn %d within %.0fs of stop; ending it and closing the engine",
            chat.number, run.turn, STOP_GRACE_SECONDS,
        )
        # An engine that ignored the interrupt is in an unknown state: close
        # it, as chat.stop does, so its finish for this turn can never arrive
        # during a later one (the adapter stamps events with the current
        # turn). The next send resumes the session on a fresh engine.
        await self._close_engine(chat)
        run.outcome = "stopped"
        if run.idle:
            await self._finish_idle(chat, run)
            return
        await self._report_artifacts(chat, run)
        await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="stopped"))
        await self._finish_run(chat, run)

    # --- artifacts ----------------------------------------------------------------

    async def _report_artifacts(self, chat: Chat, run: TurnRun) -> None:
        """Settle the turn's collector and send one ``artifact.created`` per artifact (newest viewable opens)."""
        await self._report_collected(chat, run.collector)

    async def _report_write(self, chat: Chat, tool: str, input: dict[str, Any]) -> None:
        """A file written with no turn in flight (v0.10), reported now as a turn would report it alone."""
        collector = TurnCollector(chat)
        collector.note_tool(tool, input)
        await self._report_collected(chat, collector)

    async def _report_collected(self, chat: Chat, collector: TurnCollector) -> None:
        # v0.11 (67): a written file opens only where ``show_in_viewer`` may show one.
        # v0.12: a space's file is shown (and counted a root) but never opened by a turn's write.
        never = self._spaces_folders()
        artifacts = collector.finish(chat.folder, open_within=self._shown_folders(chat, spaces=False), never_open=never)
        if not artifacts:
            # A document the turn wrote new and then showed is already listed; it is still named.
            await self._note_created(chat, collector)
            return
        for artifact in artifacts:
            artifact.space = self._space_of(artifact)
            chat.artifacts.append(artifact)
            await self.emit(chat, ArtifactCreated(ts=_now(), chat=chat.number, artifact=artifact))
        await self._note_created(chat, collector)
        self.registry.persist()

    async def _note_created(self, chat: Chat, collector: TurnCollector) -> None:
        """v0.31 (PORT-98): one quiet line naming the documents the turn made, each a link in the app.

        The documents the agent wrote new with its ``Write`` tool
        (``TurnCollector.created``), whether or not the viewer went to one
        of them. A space's file is not named (talking about a space
        switches to it, it is not a document of the chat's).
        """
        files = [a for a in collector.created if self._space_of(a) is None]
        if not files:
            return
        text = CREATED_NOTICE_PREFIX + ", ".join(a.title for a in files)
        named = [NoticeFile(title=a.title, location=a.location) for a in files]
        await self.emit(chat, ChatNotice(ts=_now(), chat=chat.number, text=text, kind=CREATED_NOTICE_KIND, files=named))

    def _spaces_folders(self) -> list[Path]:
        """The spaces folder (resolved) as a list: empty when none is configured."""
        if not self.config.spaces.folder:
            return []
        try:
            return [Path(self.config.spaces.folder).resolve()]
        except OSError:
            return []

    def _space_of(self, artifact: Artifact) -> str | None:
        """The id of the space an artifact's file is, else ``None``."""
        if artifact.kind != "file" or not self.config.spaces.folder:
            return None
        return spaces_mod.space_id_for(
            Path(self.config.spaces.folder), artifact.location, self.config.spaces.require_folder
        )

    def _shown_folders(self, chat: Chat, spaces: bool = True) -> list[Path]:
        """Where a file may be shown from: the chat's folder, the deployment's roots, and the spaces folder."""
        folders = [chat.folder, *(Path(root.path) for root in self.config.roots)]
        if spaces and self.config.spaces.folder:
            folders.append(Path(self.config.spaces.folder))
        out: list[Path] = []
        for folder in folders:
            try:
                out.append(Path(folder).expanduser().resolve())
            except OSError:
                continue
        return out

    def _showable(self, chat: Chat, raw: str) -> Path | str:
        """``raw`` as a file the viewer may show (resolved), or why not."""
        candidate = Path(raw).expanduser()
        if not candidate.is_absolute():
            candidate = chat.folder / candidate
        try:
            candidate = candidate.resolve()
        except OSError:
            return f"Not shown: there is no file at {raw}."
        if not candidate.is_file():
            return f"Not shown: there is no file at {raw}."
        if not any(candidate.is_relative_to(folder) for folder in self._shown_folders(chat)):
            return f"Not shown: {raw} is outside this session's folders."
        if not is_viewable(media_for(candidate)):
            return f"Not shown: the viewer shows pages, markdown, images and PDFs, and {candidate.name} is not one."
        return candidate

    async def show_files(self, chat: Chat, paths: list[str]) -> str | Shown | None:
        """Show ``paths`` in the viewer (v0.10 decision 6), all or none: ``None`` when shown, else why not.

        The agent's ``show_in_viewer`` and a caught ``open`` come here. Each
        file is reported as an artifact with ``open=true``, as a written
        file is at the end of a turn (same ids, media, ring and index), and
        the turn's collector is told, so the end of the turn does not
        report it again. v0.17: an ``http(s)`` address is shown as a URL
        artifact (no folder checks); the call holds the chat's viewer queue
        and waits for the app to say the last one has loaded, answering
        ``Shown(STILL_LOADING_TEXT)`` when it does not in time, and the
        app's words (``Shown("Not loaded: …")``) when it failed. A show that
        waited in the queue through a stop of its turn answers ``STOPPED``.
        """
        async with self.viewer.queued(chat.number) as live:
            if not live:
                return STOPPED
            shown: list[Path | str] = []
            for raw in paths:
                if is_url(raw):
                    if not _has_host(raw):
                        return f"Not shown: '{raw}' is not a web address."
                    if is_sign_in(raw) or is_sign_in_return(raw):
                        return SIGN_IN_NOT_SHOWN
                    shown.append(raw)
                    continue
                checked = self._showable(chat, raw)
                if isinstance(checked, str):
                    return checked
                shown.append(checked)
            if not shown:
                return "Not shown: give the path of a file."
            run = self._runs.get(chat.number)
            artifacts: list[Artifact] = []
            for item in shown:
                artifact = artifact_for_location(str(item), source="tool", open=True)
                artifact.space = self._space_of(artifact)
                chat.artifacts.append(artifact)
                artifacts.append(artifact)
                await self.emit(chat, ArtifactCreated(ts=_now(), chat=chat.number, artifact=artifact))
                if run is not None and isinstance(item, Path):
                    run.collector.note_shown(item)
            self.registry.persist()
            # The last one is the one in front: wait for it to load.
            loaded = await self.viewer.show(chat.number, artifacts[-1])
            if loaded is False:
                return Shown(STILL_LOADING_TEXT)
            if isinstance(loaded, str):
                # Shown, but the page did not load: the app says why. Not a
                # refusal, so a caught ``open`` is still not run.
                return Shown(loaded)
            return None

    def _turn_live(self, number: int) -> Callable[[], bool]:
        """v0.17: the turn running on chat ``number`` now, as "is it still running?" (always yes with none)."""
        run = self._runs.get(number)
        if run is None:
            return lambda: True
        return lambda: not run.stop_requested and not run.finished.is_set()

    async def _producer(self, request: HttpRequest) -> HttpResponse:
        """``POST /v1/artifact`` ``{chat, location, title?}``: report an artifact now, ``open=true``."""
        self.require_token(request)
        body = request.json()
        if not isinstance(body, dict):
            raise HttpError(http.HTTPStatus.BAD_REQUEST, "body must be a JSON object with chat and location")
        number = body.get("chat")
        if not isinstance(number, int) or isinstance(number, bool):
            raise HttpError(http.HTTPStatus.BAD_REQUEST, "chat is required: the chat number (an integer)")
        location = body.get("location")
        if not isinstance(location, str) or not location.strip():
            raise HttpError(http.HTTPStatus.BAD_REQUEST, "location is required: a file path or a URL")
        title = body.get("title")
        if title is not None and not isinstance(title, str):
            raise HttpError(http.HTTPStatus.BAD_REQUEST, "title must be a string")
        try:
            chat = self.registry.get(number)
        except UnknownChat as e:
            raise HttpError(http.HTTPStatus.NOT_FOUND, str(e)) from None
        artifact = artifact_for_location(
            location.strip(), source="producer", title=(title or "").strip() or None, open=True, folder=chat.folder
        )
        chat.artifacts.append(artifact)
        await self.emit(chat, ArtifactCreated(ts=_now(), chat=chat.number, artifact=artifact))
        self.registry.persist()
        return HttpResponse.json(http.HTTPStatus.CREATED, {"artifact": artifact.model_dump(mode="json")})

    async def on_artifact_opened(self, msg: ArtifactOpened, conn: ServerConnection) -> None:
        """Telemetry from the app; nothing to do and nothing to answer."""
        log.debug("chat %d: app opened artifact %s", msg.chat, msg.artifact_id)

    # --- MCP servers in Settings (v0.18 §3.1) -------------------------------------

    def _live_engines(self) -> list[tuple[Path, Engine]]:
        """Each live session's ``(folder, engine)``, most recently started first."""
        live = [c for c in self.registry.chats() if c.engine is not None and c.ended is None]
        live.sort(key=lambda c: self._engine_started.get(c.number, 0), reverse=True)
        return [(c.folder, c.engine) for c in live]  # type: ignore[misc]

    # --- diagnostics in Settings (v0.37, PORT-169) -------------------------------------

    async def diagnostics_state(self, id: str | None = None) -> DiagnosticsState:
        """The switch and the record as they are on disk now (the command line may have changed them)."""
        found = await asyncio.to_thread(diagnostics_mod.summary, self.state)
        return DiagnosticsState(
            ts=_now(), id=id, on=found.on, since=found.since, bytes=found.bytes, first=found.first,
            last=found.last, limit_bytes=diagnostics_mod.LIMIT_BYTES, last_capture=found.last_capture,
        )

    async def on_diagnostics_get(self, msg: DiagnosticsGet, conn: ServerConnection) -> None:
        await self._send(conn, await self.diagnostics_state(msg.id))

    async def on_diagnostics_set(self, msg: DiagnosticsSet, conn: ServerConnection) -> None:
        try:
            await asyncio.to_thread(diagnostics_mod.turn_on if msg.on else diagnostics_mod.turn_off, self.state)
        except OSError as e:
            raise ProtocolError("diagnostics.failed", f"could not turn diagnostics {'on' if msg.on else 'off'}: {e}") from e
        log.info("diagnostics turned %s from the app", "on" if msg.on else "off")
        await self._send(conn, await self.diagnostics_state(msg.id))

    async def on_diagnostics_delete(self, msg: DiagnosticsDelete, conn: ServerConnection) -> None:
        try:
            removed = await asyncio.to_thread(diagnostics_mod.clear, self.state)
        except OSError as e:
            raise ProtocolError("diagnostics.failed", f"could not delete the diagnostics record: {e}") from e
        log.info("diagnostics record deleted from the app (%d file(s))", removed)
        await self._send(conn, await self.diagnostics_state(msg.id))

    async def on_diagnostics_capture(self, msg: DiagnosticsCapture, conn: ServerConnection) -> None:
        """The app wrote a capture: answer at once, then run the deployment's command for it, if it names one."""
        folder = diagnostics_mod.capture_dir(self.state, msg.capture)
        if folder is None:
            raise ProtocolError("diagnostics.no_capture", f"no capture called {msg.capture}")
        await self._send(conn, await self.diagnostics_state(msg.id))
        command = self.config.diagnostics.capture_command
        if command:
            self._spawn(self._run_capture_command(command, folder), name="portico-diagnostics-capture")

    async def _run_capture_command(self, command: str, folder: Path) -> None:
        async def unread(_line: str) -> None:
            return None

        try:
            code = await run_shell_command(command, unread, self.capture_command_timeout, env={"PORTICO_CAPTURE_DIR": str(folder)})
            if code != 0:
                log.warning("diagnostics.capture_command exited %d", code)
        except TimeoutError:
            log.warning("diagnostics.capture_command was stopped after %g s", self.capture_command_timeout)
        except OSError as e:
            log.warning("diagnostics.capture_command could not start: %s", e)
        await self.broadcast(await self.diagnostics_state())

    async def on_mcp_list(self, msg: McpList, conn: ServerConnection) -> None:
        await self._send(conn, await self.mcp_settings.servers(msg.id))

    async def on_mcp_toggle(self, msg: McpToggle, conn: ServerConnection) -> None:
        # A task (R-c9): the write may wait for the config lock behind a CLI run.
        self._spawn_mcp(msg, conn, self.mcp_settings.toggle(msg.name, msg.enabled, msg.id))

    async def on_mcp_reconnect(self, msg: McpReconnect, conn: ServerConnection) -> None:
        # A task (PORT-108): a reconnect can take as long as its time limit, and
        # its refusal reaches the row as an ``error`` with the request's id.
        self._spawn_mcp(msg, conn, self.mcp_settings.reconnect(msg.name, msg.id))

    def _spawn_mcp(self, msg: Envelope, conn: ServerConnection, work: Coroutine[Any, Any, Any]) -> None:
        """Run a request that runs the CLI as a task (R-c6), so the app's other frames keep moving.

        The reply, or its ``error``, carries the request's ``id``.
        """

        async def task() -> None:
            try:
                reply = await work
            except ProtocolError as e:
                await self._send(conn, self.error(e.code, e.message, id=msg.id))
            except Exception as e:
                log.exception("%s failed", msg.type)
                # The CLI's text can carry a web address's userinfo or query: stripped first.
                text = strip_url_queries(f"{msg.type} failed: {e}")
                await self._send(conn, self.error("gateway.error", text, id=msg.id))
            else:
                await self._send(conn, reply)

        self._spawn(task(), name=f"portico-{msg.type}")

    async def on_mcp_remove(self, msg: McpRemove, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.mcp_settings.remove(msg.name, msg.id))

    async def on_mcp_add(self, msg: McpAdd, conn: ServerConnection) -> None:
        work = self.mcp_settings.add(msg.name, msg.transport, msg.where, url=msg.url, command=msg.command, id=msg.id)
        self._spawn_mcp(msg, conn, work)

    async def on_mcp_sign_in(self, msg: McpSignIn, conn: ServerConnection) -> None:
        await self._send(conn, await self.mcp_settings.sign_in(msg.name, msg.id))

    async def on_mcp_sign_in_cancel(self, msg: McpSignInCancel, conn: ServerConnection) -> None:
        await self._send(conn, await self.mcp_settings.cancel_sign_in(msg.name, msg.id))

    async def on_mcp_signin_dismiss(self, msg: McpSigninDismiss, conn: ServerConnection) -> None:
        await self._emit_signin(self.signin_cards.dismissed(msg.card))

    # --- v0.37: the card when a server needs a sign-in ------------------------------

    @staticmethod
    def _signin_session(chat: Chat) -> int:
        """Main and its threads are one session: a server's card shows once among them."""
        return chat.thread.parent if chat.thread is not None else chat.number

    async def _emit_signin(self, frames: list[McpSignin]) -> None:
        for frame in frames:
            try:
                chat = self.registry.get(frame.chat)
            except ProtocolError:
                continue  # the chat is gone, and its card with it
            await self.emit(chat, frame)

    async def _sign_in_changed(self, name: str, state: str) -> None:
        await self._emit_signin(self.signin_cards.changed(name, state))

    async def _signin_look(
        self, chat: Chat, engine: Engine, *, settle: bool = False, after_tool: str | None = None, tool: str | None = None
    ) -> None:
        """Ask ``engine`` which servers need a sign-in and emit the cards that follow.

        ``settle``: a start's look waits a little while servers are still
        connecting, so the ones that need a sign-in share one card. ``tool``
        (with ``after_tool``): the server tool that has just failed. Never
        raises: a card is never why a start or a turn fails.
        """
        try:
            rows = await self.mcp_settings.rows_of(engine)
            tries = self.signin_settle_tries if settle else 0
            while rows is not None and tries > 0 and any(r.status == "pending" for r in rows):
                tries -= 1
                await asyncio.sleep(self.signin_settle)
                if chat.engine is not engine:
                    return
                rows = await self.mcp_settings.rows_of(engine)
            if rows is None or chat.engine is not engine or chat.ended is not None:
                return
            failed_server = None
            if tool is not None:
                for row in rows:
                    if tool.startswith(f"mcp__{normalise_server(row.name)}__"):
                        failed_server = row.name
                        break
            observed = [(r.name, r.title, r.status) for r in rows]
            frames = self.signin_cards.observe(
                self._signin_session(chat), chat.number, observed, after_tool=after_tool, failed_server=failed_server
            )
            await self._emit_signin(frames)
        except Exception:
            log.exception("chat %d: the sign-in card could not be worked out", chat.number)

    async def on_mcp_sign_out(self, msg: McpSignOut, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.mcp_settings.sign_out(msg.name, msg.id))

    async def on_mcp_tool_policy(self, msg: McpToolPolicy, conn: ServerConnection) -> None:
        await self._send(conn, await self.mcp_settings.tool_policy(msg.server, msg.tool, msg.policy, msg.id))

    # --- plugins in Settings (v0.18 §3) -------------------------------------------
    #
    # Every plugin request runs the CLI, so each runs as a task replying by id (R-c6).

    async def on_plugins_list(self, msg: PluginsList, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.state(msg.id, available=msg.available))

    async def on_plugins_set_enabled(self, msg: PluginsSetEnabled, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.set_enabled(msg.plugin, msg.enabled, msg.id))

    async def on_plugins_install(self, msg: PluginsInstall, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.install(msg.plugin, msg.id))

    async def on_plugins_uninstall(self, msg: PluginsUninstall, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.uninstall(msg.plugin, msg.id))

    async def on_plugins_update(self, msg: PluginsUpdate, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.update(msg.plugin, msg.id))

    async def on_plugins_marketplace_add(self, msg: PluginsMarketplaceAdd, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.marketplace_add(msg.source, msg.id))

    async def on_plugins_marketplace_update(self, msg: PluginsMarketplaceUpdate, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.marketplace_update(msg.name, msg.id))

    async def on_plugins_details(self, msg: PluginsDetailsRequest, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.details(msg.plugin, msg.id))

    async def on_plugins_options(self, msg: PluginsOptionsRequest, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.options(msg.plugin, msg.id))

    async def on_plugins_configure(self, msg: PluginsConfigure, conn: ServerConnection) -> None:
        self._spawn_mcp(msg, conn, self.plugin_settings.configure(msg.plugin, msg.values, msg.id))

    # --- MCP Apps (v0.18 §2) -------------------------------------------------------
    #
    # A page's call and Reload run as tasks replying by id: a call may wait on a
    # person's consent, a Reload may start the engine.

    def _check_apps(self, conn: ServerConnection) -> None:
        """An ``app.*`` frame is refused when apps are off here, or from an app that didn't declare ``apps.v1``."""
        if not self.config.apps.enabled:
            raise ProtocolError("app.off", "MCP Apps are off in this gateway")
        if APPS_CAPABILITY not in _capabilities(conn):
            raise ProtocolError("protocol.capability", "app frames need apps.v1 in hello")

    async def on_app_call_tool(self, msg: AppCallTool, conn: ServerConnection) -> None:
        self._check_apps(conn)
        chat = self.registry.get(msg.chat)
        self._spawn(self.apps.call_tool(chat, msg, conn), name=f"portico-app-call-{chat.number}")

    async def on_app_message(self, msg: AppMessage, conn: ServerConnection) -> None:
        self._check_apps(conn)
        await self.apps.message(self.registry.get(msg.chat), msg, conn)

    async def on_app_context(self, msg: AppContext, conn: ServerConnection) -> None:
        self._check_apps(conn)
        await self.apps.context(self.registry.get(msg.chat), msg)

    async def on_app_reload(self, msg: AppReload, conn: ServerConnection) -> None:
        self._check_apps(conn)
        chat = self.registry.get(msg.chat)
        self._spawn(self.apps.reload(chat, msg, conn), name=f"portico-app-reload-{chat.number}")

    # --- cards ------------------------------------------------------------------

    async def _mcp_tool_ui(self, chat: Chat, full: str) -> Any:
        """The MCP tool ``full`` as the chat's engine reports it now (R-c33), or ``None`` when unknown.

        The apps host's UI map when it keeps one for this engine; else the
        engine's ``mcp_status()``, read once with a short wait. Any failure is
        ``None``: the tool asks.
        """
        try:
            return await asyncio.wait_for(self.apps.tool_ui(chat, full), READ_ONLY_LOOKUP_TIMEOUT)
        except LookupError:
            pass
        except Exception as e:
            log.warning("chat %d: could not read the apps map for %s: %s", chat.number, full, type(e).__name__)
            return None
        engine = chat.engine
        if engine is None:
            return None
        try:
            status = await asyncio.wait_for(engine.mcp_status(), READ_ONLY_LOOKUP_TIMEOUT)
        except Exception as e:
            log.warning("chat %d: could not read the MCP status for %s: %s", chat.number, full, type(e).__name__)
            return None
        return build_ui_map([s for s in status if isinstance(s, dict)]).full(full)

    async def ask_permission(
        self, chat: Chat, tool: str, input: dict[str, Any], suggestions: list[dict[str, Any]], tool_use_id: str
    ) -> PermissionDecision:
        """A permission card, unless a person already allowed the tool (for this chat, or in Settings) or it only reads.

        v0.18 (ruling 10, R-c33): an MCP tool follows the rule Settings shows —
        the person's choice, else a read-only tool runs without a card and the
        rest ask. Read-only comes from the engine's live MCP status; a tool it
        doesn't name (or names twice) is not read-only.
        """
        if tool.startswith("mcp__"):
            ui = await self._mcp_tool_ui(chat, tool)
            if ui is not None:
                server, bare, read_only = ui.server, ui.tool, ui.read_only
            else:
                # Matched on the full name exactly as Claude Code gives it (R-c8).
                server, bare, read_only = None, tool, False
            explicit = self.tool_policy.allows(tool)
            allowed = explicit or (
                server is not None and self.tool_policy.effective(server, bare, read_only) == "allow"
            )
            if allowed:
                # On the record like a session allow.
                chat.note_permission(tool_use_id, "session", POLICY_ALLOW_NOTE if explicit else READ_ONLY_ALLOW_NOTE)
                return "allow"
        if self.cards.allowed(chat, tool, input):
            chat.note_permission(tool_use_id, "session")
            return "allow"
        run = self._runs.get(chat.number)
        before = set(chat.chat_allows)
        try:
            decision = await self.cards.ask_permission(chat, tool, input, suggestions, tool_use_id, self._emit_card)
            if isinstance(decision, tuple) and decision[0] == "deny" and tool_use_id not in chat.permissions:
                # Cancelled (turn stopped, nobody there): declined, with the reason.
                chat.note_permission(tool_use_id, "declined", decision[1])
            return decision
        finally:
            if chat.chat_allows != before:
                # On the record at once: a gateway restart keeps the session's allows.
                self.registry.persist()
            await self._resume_working(chat, run)

    async def ask_question(
        self, chat: Chat, questions: list[dict[str, Any]], tool_use_id: str = ""
    ) -> dict[str, str | list[str]]:
        """A question card; raises ``QuestionDeclined`` (a deny to the engine) when nobody answered or the person declined.

        v0.16: the outcome (the answers, or which decline) is recorded by
        ``tool_use_id`` and on the record at once, so the question's
        ``tool.finished`` carries the answers, live and in a replay. A
        cancelled card records nothing.
        """
        run = self._runs.get(chat.number)
        try:
            try:
                answers = await self.cards.ask_question(chat, questions, self._emit_card, tool_use_id)
            except QuestionDeclined as e:
                if e.declined is not None and tool_use_id:
                    chat.note_answer(tool_use_id, QuestionOutcome(declined=e.declined))
                    self.registry.persist()
                raise
            if tool_use_id:
                chat.note_answer(tool_use_id, QuestionOutcome(answers=answers))
                self.registry.persist()
            return answers
        finally:
            await self._resume_working(chat, run)

    async def _emit_card(self, chat: Chat, msg: ServerMessage) -> ServerMessage:
        """The broker's ``send``: emit, and once a ``card.ask`` is out the chat is ``waiting on you``."""
        stamped = await self.emit(chat, msg)
        if isinstance(msg, CardAsk):
            await self.set_state(chat, "waiting on you")
        return stamped

    async def _resume_working(self, chat: Chat, run: TurnRun | None) -> None:
        """Back to ``working`` after a card, but only while the same turn is still running."""
        if run is not None and self._runs.get(chat.number) is run and chat.state == "waiting on you":
            await self.set_state(chat, "working")

    async def _send_viewer_act(self, conn: ServerConnection, act: ViewerAct) -> None:
        await conn.send(dump(act))

    # --- messages from the deployment (v0.22) -----------------------------------

    async def _watch_messages(self) -> None:
        while True:
            await asyncio.sleep(dmsg.POLL_SECONDS)
            try:
                await self._deliver_messages()
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("messages: looking at the drop folder failed; trying again")

    async def _deliver_messages(self) -> None:
        """Send each waiting drop file to the attached app (``messages.deployment.v1``) and delete it.

        A file that does not parse goes to ``failed/``. With no app that can show one,
        valid files wait, up to ``HOLD_MAX``; ``hello`` and the 2 s poll both come here.
        """
        async with self._messages_lock:
            folder = dmsg.messages_dir(self.state.path)
            ready: list[tuple[Path, DeploymentMessage]] = []
            for path in await asyncio.to_thread(dmsg.pending, folder):
                try:
                    ready.append((path, await asyncio.to_thread(dmsg.read_message, path)))
                except dmsg.DropError as e:
                    log.warning("messages: %s %s; moved to failed/", path.name, e)
                    await asyncio.to_thread(dmsg.quarantine, path)
            conn = self._app
            if conn is None or DEPLOYMENT_MESSAGE_CAPABILITY not in _capabilities(conn):
                await asyncio.to_thread(dmsg.trim, [path for path, _ in ready])
                return
            if not _hello_sent(conn):
                return  # attached, ``hello`` not out yet: the hello sequence delivers them
            for path, msg in ready:
                try:
                    await conn.send(dump(msg))
                except ConnectionClosed:
                    return  # the file stays for the next hello
                log.info("messages: %s sent", msg.id)
                try:
                    path.unlink()
                except OSError as e:
                    log.error("messages: %s could not be deleted after sending: %s", path.name, e)

    # --- spaces (v0.12) ---------------------------------------------------------

    @staticmethod
    def _space_info(space: Space) -> SpaceInfo:
        return SpaceInfo(
            id=space.id, title=space.title, icon=space.icon, order=space.order,
            location=space.location, media=space.media,  # type: ignore[arg-type]
            updated=space.updated,
            notice=space.notice, notice_target=space.notice_target,
            removable=False if not space.removable else None,  # v0.22: sent only when false
        )

    def _spaces_frame(self, spaces: list[Space]) -> SpacesList:
        return SpacesList(ts=_now(), spaces=[self._space_info(s) for s in spaces])

    async def _spaces_changed(self, spaces: list[Space]) -> None:
        await self.broadcast(self._spaces_frame(spaces))

    def _space_folder(self) -> Path:
        folder = self.config.spaces.folder
        if not folder:
            raise ProtocolError("space.not_configured", "this deployment has no spaces folder")
        return Path(folder)

    async def _spaces_answer(self) -> None:
        """The fresh list an action answers with (and the watcher's next look has nothing to add)."""
        assert self.spaces_watcher is not None
        before = self.spaces_watcher.spaces
        await self.spaces_watcher.poll()
        if self.spaces_watcher.spaces == before:
            # The poll said nothing; an action that changed nothing still gets its answer.
            await self.broadcast(self._spaces_frame(self.spaces_watcher.spaces))

    async def _space_action(self, id: str, action: Callable[[], Awaitable[None]], failed_code: str) -> None:
        try:
            await action()
        except SpaceError as e:
            await self._spaces_answer()
            raise ProtocolError(e.code if e.code != "space.failed" else failed_code, str(e)) from None
        await self._spaces_answer()

    def _spawn_space_action(
        self, msg: SpaceRefresh | SpaceAct | SpaceRemove, conn: ServerConnection,
        action: Callable[[], Awaitable[None]], failed_code: str,
    ) -> None:
        """Run a space command as a task, like ``service.restart``, so other frames keep moving.

        Its refusal or failure is an ``error`` frame carrying the request's ``id``.
        """

        async def task() -> None:
            try:
                await self._space_action(msg.id, action, failed_code)
            except ProtocolError as e:
                await self._send(conn, self.error(e.code, e.message, id=msg.id))
            except Exception as e:
                log.exception("%s for %s failed", msg.type, msg.id)
                await self._send(conn, self.error("gateway.error", f"{msg.type} failed: {e}", id=msg.id))

        self._spawn(task(), name=f"portico-{msg.type}-{msg.id}")

    async def on_space_refresh(self, msg: SpaceRefresh, conn: ServerConnection) -> None:
        folder = self._space_folder()
        command = self.config.spaces.refresh
        if not command:
            raise ProtocolError("space.no_refresh", "this deployment has no refresh for spaces")
        try:
            await asyncio.to_thread(spaces_mod.find, folder, msg.id, self.config.spaces.require_folder)  # not_found first
        except SpaceError as e:
            raise ProtocolError(e.code, str(e)) from None
        self._spawn_space_action(msg, conn, lambda: spaces_mod.refresh(msg.id, command), "space.refresh_failed")

    async def on_space_act(self, msg: SpaceAct, conn: ServerConnection) -> None:
        """v0.22: run ``[spaces] act`` for a space (``$PORTICO_ACTION``, ``$PORTICO_ITEM``); answered by the fresh list."""
        folder = self._space_folder()
        command = self.config.spaces.act
        if not command:
            raise ProtocolError("space.no_act", "this deployment has no actions for spaces")
        if not spaces_mod.ACT_NAME.fullmatch(msg.action) or (msg.item is not None and not spaces_mod.ACT_NAME.fullmatch(msg.item)):
            raise ProtocolError("protocol.invalid", "an action and an item are letters, digits and . _ : - (up to 128)")
        try:
            await asyncio.to_thread(spaces_mod.find, folder, msg.id, self.config.spaces.require_folder)  # not_found first
        except SpaceError as e:
            raise ProtocolError(e.code, str(e)) from None
        self._spawn_space_action(
            msg, conn, lambda: spaces_mod.act(msg.id, msg.action, msg.item, command), "space.act_failed"
        )

    async def on_space_rename(self, msg: SpaceRename, conn: ServerConnection) -> None:
        folder = self._space_folder()
        try:
            space = await asyncio.to_thread(spaces_mod.lookup, folder, msg.id, self.config.spaces.require_folder)
        except SpaceError as e:
            raise ProtocolError(e.code, str(e)) from None
        if not space.removable:
            raise ProtocolError("space.fixed", str(spaces_mod.fixed(space)))  # v0.22: before anything is touched

        async def do() -> None:
            await asyncio.to_thread(spaces_mod.rename, folder, msg.id, msg.title, self.config.spaces.require_folder)

        await self._space_action(msg.id, do, "space.rename_failed")

    async def on_space_remove(self, msg: SpaceRemove, conn: ServerConnection) -> None:
        folder = self._space_folder()
        require_folder = self.config.spaces.require_folder
        try:
            space = await asyncio.to_thread(spaces_mod.lookup, folder, msg.id, require_folder)  # not_found before anything runs
        except SpaceError as e:
            raise ProtocolError(e.code, str(e)) from None
        if not space.removable:
            raise ProtocolError("space.fixed", str(spaces_mod.fixed(space)))  # v0.22: the file never goes to the Trash
        self._spawn_space_action(
            msg,
            conn,
            lambda: spaces_mod.remove(folder, msg.id, self.config.spaces.remove, require_folder=require_folder),
            "space.remove_failed",
        )

    async def on_viewer_settings(self, msg: ViewerSettings, conn: ServerConnection) -> None:
        """The app's two viewer switches; this app is now the one acts go to."""
        self.viewer.set_target(conn, msg.can_see, msg.check_html)

    async def on_viewer_result(self, msg: ViewerResult, conn: ServerConnection) -> None:
        self.viewer.resolve(conn, msg)

    async def on_card_answer(self, msg: CardAnswer, conn: ServerConnection) -> None:
        chat = self.registry.get(msg.chat)
        # Said at INFO so the log shows which answer a card got; the ring's
        # card.answered carries none of it, and a review this week spent an
        # hour working out who had pressed Allow.
        log.info(
            "chat %d: card %s answered %s%s", chat.number, msg.id,
            msg.answer.get("decision", "submit") if isinstance(msg.answer, dict) else "submit",
            f" scope={msg.scope}" if msg.scope else "")
        card = next((c for c in self.cards.open_cards(chat) if c.id == msg.id), None)
        self.cards.answer(chat.number, msg.id, msg)
        if (chat.number, msg.id) in self._run_cards.values() and _answer_text(msg) is not None:
            # v0.38: a run's question was answered here. Said before anything is awaited, so a
            # ``thread.discard`` right behind this answer already finds the thread used.
            chat.answered_run = True
        closing = CardAnswered(ts=_now(), chat=chat.number, id=msg.id)
        if card is not None and card.kind == "permission":
            # One permission unit (v0.3): the closing says what was decided,
            # for the tool row; ``tool.finished`` carries it again.
            if msg.answer.get("decision") == "allow":
                outcome = "once" if msg.scope in (None, "once") else "session"  # ``always`` covers the session too
                note = None
            else:
                outcome, note = "declined", msg.note
            if card.tool_use_id:
                chat.note_permission(card.tool_use_id, outcome, note)
                # On the record at once, not only at ``tool.finished``: a
                # restart before the tool ends still knows who decided it.
                self.registry.persist()
            closing = closing.model_copy(update={"tool_use_id": card.tool_use_id, "outcome": outcome, "note": note})
        # The closing goes in the ring before the engine resumes (and the
        # state goes back to working): a replay closes what it opened.
        await self.emit(chat, closing)

    # --- handlers: chats --------------------------------------------------------

    async def on_chat_new(self, msg: ChatNew, conn: ServerConnection) -> None:
        folder = Path(msg.folder)
        if not folder.is_absolute() or not folder.is_dir():
            raise ProtocolError("chat.folder_invalid", f"not an absolute path to a directory: {msg.folder}")
        if self.config.presentation == "single":
            main = self.registry.main()
            if main is not None:
                raise ProtocolError(
                    "session.live",
                    f"this deployment keeps one session at a time and session {main.shown} is live; "
                    "end it with session.renew to start the next",
                )
        await self._preflight()
        chat = self.registry.create(folder, session_number=await self._new_session_number())
        try:
            await self._start_engine(chat)
        except Exception as e:
            log.exception("chat %d: engine failed to start", chat.number)
            self.registry.remove(chat.number)
            await self.send_chat_list()
            raise ProtocolError("engine.start_failed", f"the engine could not start in {msg.folder}: {e}") from e
        state = chat.set_state("idle")
        self.registry.persist()
        await self._send(conn, state.model_copy(update={"id": msg.id}))
        await self.send_chat_list()

    async def on_chat_open(self, msg: ChatOpen, conn: ServerConnection) -> None:
        chat = self.registry.get(msg.chat)
        events, truncated, artifacts = await self._history(chat, msg.since)
        # v0.18 (ruling 25): each saved app card after its tool.finished, frozen (no html).
        events = self.apps.replay(chat, events)
        await self._send(conn, ChatHistory(ts=_now(), chat=chat.number, id=msg.id, events=events, truncated=truncated))
        # Artifacts the index remembers from before this launch: listed, never opened.
        for artifact in artifacts:
            await self._send(conn, ArtifactCreated(ts=_now(), chat=chat.number, artifact=artifact.model_copy(update={"open": False})))
        await self._send(conn, ChatLive(ts=_now(), chat=chat.number, id=msg.id, seq=chat.seq))
        # The state word and the session's permission mode as they are now
        # (v0.3: the composer's mode chip reads it here). A direct reply like
        # ``chat.live`` — no ``seq``, not in the ring — so opening a chat
        # never adds to its history.
        await self._send(
            conn,
            ChatState(ts=_now(), chat=chat.number, id=msg.id, state=chat.state, mode=chat.mode, unlogged=chat.unlogged),
        )
        # Open cards again, as sent (same id and seq): the app de-duplicates by id.
        for card in self.cards.open_cards(chat):
            await self._send(conn, card)
        # v0.11: what is still waiting to go, an empty list too (it replaces the app's).
        await self._send(conn, self._queue_frame(chat))
        # v0.25: the sign-in wait, if one runs (not in the ring: sent as it stands).
        if chat.signin is not None:
            await self._send(conn, self._signin_frame(chat, chat.signin, "waiting"))
        # v0.16: the proposals made in this chat, as they stand (only to an app with threads.v1).
        for record in self.registry.proposals_for(chat.number):
            await self._send(conn, self._proposal_frame(record))
        # v0.28: this chat's share cards, as they stand (only to an app with team.v1).
        for card in self.registry.share_cards_for(chat.number):
            await self._send(conn, self._share_card_frame(card))

    async def _history(self, chat: Chat, since: int | None) -> tuple[list[ServerMessage], bool, list[Artifact]]:
        """What ``chat.open`` replays: ring events, or the transcript when the ring cannot serve.

        The ring serves when ``since`` is inside it, or when the chat was
        created this launch and the ring still reaches back to its first
        event. Otherwise the engine's transcript is read and translated;
        the chat's stored artifacts come with it, and the ring's notices
        from this launch are put back in (v0.7). When there is no
        transcript to read, the ring is the best the gateway has: it is
        sent ``truncated`` only for a ``since`` request (the app then asks
        from the beginning), never for a from-the-beginning one, which no
        refetch could serve better.

        A ``since`` of 0 is from the beginning. A ``since`` beyond the
        chat's current ``seq`` is a number from an earlier launch: the ring
        cannot serve it, so it is treated like one the ring no longer reaches.
        """
        if since is not None and since <= 0:
            since = None
        if since is not None and since > chat.seq:
            ring, truncated = chat.events_since(None)[0], True
        else:
            ring, truncated = chat.events_since(since)
        if not truncated and (since is not None or not chat.restored):
            return ring, truncated, []
        transcript = await asyncio.to_thread(self.history_reader, chat.session_id, chat.folder)
        times = await asyncio.to_thread(self.history_times_reader, chat.session_id, chat.folder) if transcript else {}
        events = [self._replayed_permission(chat, e) for e in history_events(transcript, chat.number, times=times, peer_label=lambda name: peer_label(name, chat.folder.name))]
        if not events:
            replayed = {e.artifact.id for e in ring if isinstance(e, ArtifactCreated)}
            return ring, truncated and since is not None, [a for a in chat.artifacts if a.id not in replayed]
        # Live turns continue the transcript's numbering when none has run yet this launch.
        turns = sum(1 for e in events if isinstance(e, TurnStarted))
        if chat.turn == 0 and chat.number not in self._runs:
            chat.turn = turns
        cards = self.signin_cards.frames_for(chat.number)
        return self._with_notices(events, chat.events_since(None)[0], cards), False, list(chat.artifacts)

    @staticmethod
    def _with_notices(
        events: list[ServerMessage], ring: list[ServerMessage], cards: Sequence[McpSignin] = ()
    ) -> list[ServerMessage]:
        """Transcript ``events`` with this launch's ``chat.notice`` lines from ``ring`` put back in.

        The transcript is the engine's and has no notices. Each goes after
        the ``turn.finished`` of the turn before it in the ring, else before
        the ``turn.started`` of the turn after it, else at the end. Unstamped,
        as the transcript's events are.

        v0.37: the sign-in cards are the gateway's own too, and go back the
        same way: each card once, as it last stood, where it first came, and
        not one the person closed. ``cards``: the cards still open as they
        stand now; one the ring no longer reaches goes at the end.
        """
        # (notice, turn it follows, turn it precedes), in ring order.
        notices: list[tuple[ServerMessage, int | None, int | None]] = []
        last_turn: int | None = None
        open_now = {c.card: c for c in cards}
        latest: dict[str, McpSignin] = {}
        for e in ring:
            if isinstance(e, McpSignin):
                latest[e.card] = e
        placed_cards: set[str] = set()
        for e in ring:
            if isinstance(e, ChatNotice) and e.kind == SIGNIN_CONTINUED_NOTICE:
                continue  # the transcript marks its continues itself (``history_events``)
            if isinstance(e, ChatNotice):
                notices.append((e.model_copy(update={"seq": None}), last_turn, None))
            elif isinstance(e, McpSignin):
                if e.card in placed_cards or latest[e.card].dismissed:
                    continue
                placed_cards.add(e.card)
                card = open_now.get(e.card, latest[e.card])
                notices.append((card.model_copy(update={"seq": None}), last_turn, None))
            elif isinstance(e, TurnStarted):
                if last_turn is None:
                    notices = [(n, None, e.turn) for n, _, _ in notices]
                last_turn = e.turn
        # A card still open that the ring no longer holds: no turn to sit by, so the end.
        notices.extend((c.model_copy(update={"seq": None}), None, None) for c in cards if c.card not in latest)
        if not notices:
            return events
        placed: set[int] = set()
        out: list[ServerMessage] = []
        for e in events:
            if isinstance(e, TurnStarted):
                for i, (n, _, nxt) in enumerate(notices):
                    if nxt == e.turn and i not in placed:
                        out.append(n)
                        placed.add(i)
            out.append(e)
            if isinstance(e, TurnFinished):
                for i, (n, prev, _) in enumerate(notices):
                    if prev == e.turn and i not in placed:
                        out.append(n)
                        placed.add(i)
        # Anchors the transcript does not have (a turn still running, one that
        # never reached the engine, or none at all) leave their notices at the end.
        out.extend(n for i, (n, _, _) in enumerate(notices) if i not in placed)
        return out

    @staticmethod
    def _replayed_permission(chat: Chat, event: ServerMessage) -> ServerMessage:
        """A transcript's ``tool.finished`` with the outcome (and, v0.16, the answers) recorded for it live."""
        if not isinstance(event, ToolFinished):
            return event
        event = GatewayServer._with_answers(chat, event)
        if event.permission is not None:
            return event
        decided = chat.permissions.get(event.tool_use_id)
        if decided is None:
            return event
        return event.model_copy(update={"permission": decided.outcome, "note": decided.note})

    async def on_chat_stop(self, msg: ChatStop, conn: ServerConnection) -> None:
        chat = self.registry.get(msg.chat)
        await self._end_signin(chat)
        run = self._runs.get(chat.number)
        if self._queues.pop(chat.number, None):
            # A stop is a stop: nothing held goes to the agent after it (v0.11).
            await self.broadcast(self._queue_frame(chat))
        await self.cards.cancel_all(chat, "chat stopped", self.emit)
        await self._close_engine(chat)
        if run is not None and not run.idle:
            if run.sent:
                chat.note_turn_done()
            await self._report_artifacts(chat, run)
            await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="stopped"))
        await self.set_state(chat, "stopped")

    async def on_chat_alias(self, msg: ChatAlias, conn: ServerConnection) -> None:
        chat = self.registry.get(msg.chat)
        chat.alias = msg.alias or None
        self.registry.persist()
        await self.send_chat_list()

    async def on_chat_remove(self, msg: ChatRemove, conn: ServerConnection) -> None:
        chat = self.registry.get(msg.chat)
        await self._end_signin(chat)
        await self.cards.cancel_all(chat, "chat removed", self.emit)
        await self._close_engine(chat)
        self._queues.pop(chat.number, None)
        self._edited.pop(chat.number, None)
        self.registry.remove(chat.number)
        self._engine_locks.pop(chat.number, None)
        await self.send_chat_list()

    # --- handlers: files --------------------------------------------------------

    def root_path(self, name: str, chat: int | None, conn: ServerConnection | None = None) -> Path:
        """The directory a root name stands for: the chat's folder, a config root, or a folder this connection added."""
        if name == CHAT_ROOT:
            if chat is None:
                raise ProtocolError("files.unknown_root", "root 'chat' needs a chat number")
            return self.registry.get(chat).folder
        for root in self.config.roots:
            if root.name == name:
                return Path(root.path)
        if conn is not None:
            for root in _extra_roots(conn):
                if root.name == name:
                    return Path(root.path)
        raise ProtocolError("files.unknown_root", f"no root named {name!r}")

    async def on_files_roots_set(self, msg: FilesRootsSet, conn: ServerConnection) -> None:
        """v0.19: this connection's added folders, replacing the last list; answered with every root it now has."""
        taken = {CHAT_ROOT, *(root.name for root in self.config.roots)}
        paths: list[Path] = []
        for raw in msg.paths:
            try:
                path = Path(raw).expanduser()
            except RuntimeError:  # "~nouser": no such home folder
                raise ProtocolError("files.invalid_root", f"a folder must be an absolute path: {raw}") from None
            if not path.is_absolute():
                raise ProtocolError("files.invalid_root", f"a folder must be an absolute path: {raw}")
            paths.append(path)
        # Looking at the disk can be slow (a network volume): off the event loop.
        found = await asyncio.to_thread(lambda: [path.is_dir() for path in paths])
        extras: list[Root] = []
        for path, there in zip(paths, found, strict=True):
            base = path.name or "folder"
            name, n = base, 1
            while name in taken:
                n += 1
                name = f"{base} {n}"
            taken.add(name)
            extras.append(Root(name=name, path=str(path), extra=True, missing=not there))
        setattr(conn, _EXTRA_ROOTS_ATTR, extras)
        await self._send(conn, FilesRoots(ts=_now(), id=msg.id, roots=[*self.config.roots, *extras]))

    async def on_files_edited(self, msg: FilesEdited, conn: ServerConnection) -> None:
        """v0.20: remember that the person saved ``msg.path``; the agent is told with the next message. No reply."""
        chat = self.registry.get(msg.chat)
        raw = msg.path
        # The path is interpolated into the agent's text: nothing that could end the note or
        # start a line of its own. Dropped silently (there is no reply).
        if not raw or len(raw) > EDITED_PATH_MAX or any(not_plain_path_char(c) for c in raw):
            log.info("chat %d: files.edited path dropped (not a plain path)", chat.number)
            return
        path = Path(os.path.normpath(raw))
        if not path.is_absolute():
            path = Path(os.path.normpath(chat.folder / path))
        edited = self._edited.setdefault(chat.number, [])
        if str(path) in edited:
            return
        edited.append(str(path))
        del edited[:-EDITED_MAX]

    def _take_edited_note(self, chat: Chat, text: str) -> tuple[str, list[str]]:
        """``text`` with the edits note first, the chat's edits cleared, and the paths taken
        (``_put_back_edited`` them if the text never goes); a slash command is left as it is."""
        if slash_command(text) is not None:
            return text, []
        paths = self._edited.pop(chat.number, None) or []
        return edited_note(paths, chat.folder) + text, paths

    def _put_back_edited(self, chat: Chat, paths: list[str]) -> None:
        """Edits whose note never reached the engine: first again, without repeating a newer save."""
        if not paths:
            return
        newer = self._edited.get(chat.number, [])
        merged = [*paths, *(p for p in newer if p not in paths)]
        self._edited[chat.number] = merged[-EDITED_MAX:]

    async def on_files_list(self, msg: FilesListRequest, conn: ServerConnection) -> None:
        root = self.root_path(msg.root, msg.chat, conn)
        rel, entries = await asyncio.to_thread(list_directory, root, msg.path)
        await self._send(conn, FilesList(ts=_now(), chat=msg.chat, id=msg.id, root=msg.root, path=rel, entries=entries))

    # --- handlers: sessions -----------------------------------------------------

    def has_log_step(self) -> bool:
        return self.plugins.renew is not None or bool(self.config.log_prompt)

    async def on_session_renew(self, msg: SessionRenew, conn: ServerConnection) -> None:
        """End session ``chat`` (after its log step, when asked) and open the next one in the same folder.

        Checked here, answered from a task: the log step is a whole turn,
        and the frames that answer its cards (or stop it) must still be read
        while it runs.
        """
        chat = self.registry.get(msg.chat)
        if chat.thread is not None:
            raise ProtocolError("thread.renew", RENEW_MESSAGE)
        if chat.ended is not None:
            raise ProtocolError("session.ended", f"session {chat.shown} has already ended")
        self._check_can_send(chat, waits_for_idle=True)
        self._renewing.add(chat.number)
        self._spawn(self._renew_task(chat, msg, conn), name=f"portico-renew-{chat.number}")

    async def _renew_task(self, chat: Chat, msg: SessionRenew, conn: ServerConnection) -> None:
        # Where anything the person queued meanwhile goes once this is over
        # (v0.11): the following session, or this one if the renewal failed.
        settled = chat
        try:
            settled = await self.renew(chat, msg.log, msg.id)
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, chat=chat.number, id=msg.id))
        except Exception as e:
            log.exception("chat %d: renew failed", chat.number)
            await self._send(conn, self.error("gateway.error", f"session.renew failed: {e}", chat=chat.number, id=msg.id))
        finally:
            self._renewing.discard(chat.number)
            if self._queues.get(settled.number):
                self._spawn(self._send_queued(settled), name=f"portico-queued-{settled.number}")

    async def renew(self, chat: Chat, log_first: bool, id: str | None = None) -> Chat:
        """Run the log step (when asked and one exists), end ``chat``, create the next; returns it.

        A log step that does not finish cleanly ends nothing (v0.36.2): a
        ``chat.notice`` says so, ``chat.state`` goes out as it stands, and
        ``session.not_logged`` is raised for the task to send.

        Sends ``chat.state`` for both, then ``session.renewed`` (with ``id``),
        then ``chat.list``. The next session's engine starts with its first
        message, as a restored chat's does.

        Recorded in both conversations as ``chat.notice`` lines (v0.7): what
        is happening, at once, in the ending session; that it ended and
        which session follows; and, first in the next, which one it continues.
        """
        # Review M3: the session is ending; a sign-in wait goes with it.
        await self._end_signin(chat)
        logging = log_first and self.has_log_step()
        text = "New — logging, then ending this session" if logging else "New — ending this session"
        await self.notice(chat, text)
        logged: bool | None = None
        if logging:
            logged = await self._noted_log_step(chat, ending=True)
            if not logged:
                # v0.36.2: an unlogged session is not ended behind the person's back. It stays
                # open, no session follows, and Start without logging is still theirs to choose.
                await self.notice(chat, RENEW_NOT_LOGGED)
                await self.set_state(chat, chat.state)
                raise ProtocolError("session.not_logged", RENEW_NOT_LOGGED)
            chat.note_logged(_now())
        await self.cards.cancel_all(chat, "session ended", self.emit)
        # A turn the engine began on its own after the log step ends with the session.
        run = self._runs.get(chat.number)
        await self._close_engine(chat)
        # v0.36: the person's new session is where the Board's finished work clears. With one
        # conversation and its threads that is everything finished, whoever owned it (Main's own
        # work just ended with its engine and goes too); otherwise only this session's.
        # v0.38: finished runs go with them either way. No conversation owns a run, so where
        # there is no Main a session's renewal is the new start that takes them.
        self.board.clear_finished(None if self.config.presentation == "single" else chat.number, runs=True)
        self._board_changed()
        if run is not None and not run.idle:
            await self._report_artifacts(chat, run)
            await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="stopped"))
        chat.ended = _now()
        await self._emit_signin(self.signin_cards.session_ended(chat.number))  # v0.37: a session's cards end with it
        chat.logged = logged
        await self.set_state(chat, "stopped")
        # v0.16 (ruling 7): its pending proposals end with it, kept as "Not started"; threads stay open.
        await self._dismiss_pending(chat)
        following = self.registry.create(
            chat.folder, parent=chat.number, session_number=await self._new_session_number()
        )
        # v0.11: what the person queued during the log step and is still held
        # was meant for the agent: it goes in the session that follows.
        held = self._queues.pop(chat.number, None)
        if held:
            self._queues[following.number] = held
            await self.broadcast(self._queue_frame(chat))
        await self.notice(chat, f"Session ended · continues in Session {following.shown}")
        await self.set_state(following, "idle")
        if self.registry.models:
            # v0.15: the next session's menu, before its engine starts.
            await self.broadcast(self._models_frame(following))
        log.info("chat %d: session ended (logged=%s); session %d follows", chat.number, logged, following.number)
        await self.broadcast(SessionRenewed(ts=_now(), id=id, ended=chat.summary(), next=following.summary()))
        await self.send_chat_list()
        return following

    async def _run_log_step(self, chat: Chat, ending: bool, raise_refusal: bool = False) -> bool:
        await self._end_signin(chat)  # review M3: a log step is a turn; the wait doesn't outlive it
        return await self._log_step_body(chat, ending, raise_refusal)

    async def _log_step_body(self, chat: Chat, ending: bool, raise_refusal: bool = False) -> bool:
        """The plug-in's ``on_renew``, else ``log_prompt`` as a message; whether it finished cleanly.

        ``ending`` tells the plug-in whether a renewal ends the session
        afterwards (``session.renew``) or it stays live (``session.log``).
        """

        # v0.16 (ruling 8), a thread's close only (``raise_refusal``): a turn that could not
        # start is a log step that could not start, through a plug-in too: it is raised, so
        # the thread stays open. New and Log session keep the plug-in's verdict as before.
        refused: list[ProtocolError] = []

        async def send(text: str) -> Outcome:
            # Turns are this method's own: the renew holds the chat.
            idle = self._runs.get(chat.number)
            if idle is not None and idle.idle:
                await idle.finished.wait()  # v0.35: the log step goes after the summary
            if chat.number in self._runs:
                raise ProtocolError("chat.busy", f"a turn is already running in chat {chat.number}")
            try:
                run = await self.start_turn(chat, text)
            except ProtocolError as e:
                refused.append(e)
                raise
            await run.finished.wait()
            return run.outcome or "stopped"

        hook = self.plugins.renew
        if hook is None:
            assert self.config.log_prompt
            return await send(self.config.log_prompt) == "done"
        # v0.37: the number the session shows, as the agent's PORTICO_CHAT and the person have it.
        ctx = RenewContext(
            chat=chat.shown, folder=chat.folder, log_prompt=self.config.log_prompt, send=send, ending=ending
        )
        try:
            return bool(await hook(ctx, chat.summary()))
        except Exception as e:
            if raise_refusal and refused and e is refused[-1]:
                raise
            log.exception("chat %d: the plug-in's on_renew failed; the session is not logged", chat.number)
            return False

    async def _noted_log_step(self, chat: Chat, ending: bool, raise_refusal: bool = False) -> bool:
        """``_run_log_step``; one that raises (its turn could not start) says so in the conversation first."""
        try:
            return await self._run_log_step(chat, ending, raise_refusal)
        except Exception:
            await self.notice(chat, LOG_STEP_UNFINISHED)
            raise

    async def notice(self, chat: Chat, text: str) -> None:
        """A quiet line in ``chat``'s conversation: stamped, so it is in the ring and replays."""
        await self.emit(chat, ChatNotice(ts=_now(), chat=chat.number, text=text))

    async def on_session_log(self, msg: SessionLog, conn: ServerConnection) -> None:
        """Run the log step in the live session ``chat`` without ending it (v0.4).

        Checked here, answered from a task, as a renewal is: the log step is
        a whole turn whose cards (or stop) arrive as frames meanwhile.
        """
        chat = self.registry.get(msg.chat)
        if chat.ended is not None:
            raise ProtocolError("session.ended", f"session {chat.shown} has ended; log the session that followed it")
        if not self.has_log_step():
            raise ProtocolError("session.cannot_log", "this deployment has no log step (no log_prompt, no plug-in on_renew)")
        self._check_can_send(chat, waits_for_idle=True)
        self._logging.add(chat.number)
        self._spawn(self._log_task(chat, msg, conn), name=f"portico-log-{chat.number}")

    async def _log_task(self, chat: Chat, msg: SessionLog, conn: ServerConnection) -> None:
        try:
            await self.log_session(chat, msg.id)
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, chat=chat.number, id=msg.id))
        except Exception as e:
            log.exception("chat %d: log failed", chat.number)
            await self._send(conn, self.error("gateway.error", f"session.log failed: {e}", chat=chat.number, id=msg.id))
        finally:
            self._logging.discard(chat.number)
            # Held through the log step (v0.11): the next turn, now that it is over.
            if self._queues.get(chat.number):
                self._spawn(self._send_queued(chat), name=f"portico-queued-{chat.number}")

    async def log_session(self, chat: Chat, id: str | None = None) -> None:
        """The log step in the live session; ``chat.state``, ``session.logged`` (with ``id``), then ``chat.list``.

        A log step that does not finish cleanly (an error, a stop) still
        answers: ``logged_at`` stays where it was, and ``unlogged`` is true,
        since the log turn itself finished and counts as work the log has
        not seen. The log turn's own ``chat.state idle`` goes out before the
        step's verdict is known (a plug-in may send more than one turn), so
        a ``chat.state`` follows the step with ``unlogged`` as it now stands.

        The conversation records it (v0.7): a ``chat.notice`` at once, and
        one with the verdict when the step is done.
        """
        await self.notice(chat, "Log session — running the log step")
        logged = await self._noted_log_step(chat, ending=False)
        if logged:
            chat.note_logged(_now())
        await self.notice(chat, "Session logged" if logged else LOG_STEP_UNFINISHED)
        await self.set_state(chat, chat.state)
        log.info("chat %d: session log step ran (logged=%s); the session stays live", chat.number, logged)
        # ``chat`` is a summary here, not a number: the frame names the session in it.
        await self.broadcast(SessionLogged(ts=_now(), id=id, chat=chat.summary()))
        await self.send_chat_list()

    # --- threads (v0.16) -------------------------------------------------------------

    def _proposal_frame(self, record: ProposalRecord, id: str | None = None) -> ThreadProposal:
        return ThreadProposal(
            ts=_now(), chat=record.chat, id=id, proposal=record.id, tool_use_id=record.tool_use_id,
            brief=record.brief, files=list(record.files), state=record.state, thread=record.thread,
        )

    async def _dismiss_pending(self, chat: Chat) -> None:
        """Main's session ended: its pending proposals become ``dismissed`` ("Not started"), each sent."""
        for record in self.registry.dismiss_pending(chat.number):
            await self.broadcast(self._proposal_frame(record))

    async def propose_thread(self, chat: Chat, brief: str, files: list[str], tool_use_id: str | None) -> str:
        """Main's ``open_thread``: store the proposal and send ``thread.proposal``; returns what the agent reads.

        A relative path is Main's folder's. An empty brief or a path that is
        not a file is refused and nothing is stored. The answer names the
        slot the thread would take now, or says the person picks one to close.
        """
        brief = brief.strip()
        if not brief:
            return EMPTY_BRIEF
        resolved: list[str] = []
        for raw in files:
            path = Path(raw).expanduser()
            if not path.is_absolute():
                path = chat.folder / path
            if not path.is_file():
                return not_a_file(raw)
            resolved.append(str(path))
        record = ProposalRecord(
            id=f"p-{uuid.uuid4().hex[:8]}", chat=chat.number, tool_use_id=tool_use_id, brief=brief,
            files=resolved, created=_now(), state="pending",
        )
        self.registry.add_proposal(record)
        log.info("chat %d: the agent proposed a thread (%s)", chat.number, record.id)
        await self.broadcast(self._proposal_frame(record))
        return proposed_text(self.registry.free_slot(self.config.threads.max), len(self.registry.open_threads()))

    def _pending_proposal(self, chat: Chat, id: str) -> ProposalRecord:
        """The proposal ``id`` made in ``chat``, still pending and not being started; else the refusal."""
        try:
            record = self.registry.proposal(id)
        except KeyError:
            raise ProtocolError("thread.proposal_unknown", f"no thread proposal {id} here") from None
        if record.chat != chat.number:
            raise ProtocolError("thread.proposal_unknown", f"no thread proposal {id} in session {chat.shown}")
        if record.state != "pending" or id in self._starting:
            raise ProtocolError("thread.proposal_resolved", f"thread proposal {id} was already {record.state}")
        return record

    def _closing_one_makes_room(self) -> bool:
        """Whether closing one open thread leaves fewer open than the limit.

        Not so where the limit was lowered under more threads than it allows by two
        or more: a close-and-start is then refused before anything is closed.
        """
        return len(self.registry.open_threads()) - 1 < self.config.threads.max

    def _open_thread(self, number: int) -> Chat:
        """The open thread ``number``; ``thread.not_open`` when it is not one (or is closing)."""
        chat = self.registry.get(number)
        if chat.thread is None or chat.ended is not None or number in self._closing:
            raise ProtocolError("thread.not_open", f"chat {number} is not an open thread")
        if number in self._renewing or number in self._logging:
            raise ProtocolError("chat.busy", f"a log step is running in chat {number}")
        return chat

    async def on_thread_start(self, msg: ThreadStart, conn: ServerConnection) -> None:
        """Start the thread proposal ``proposal`` on Main describes; at the limit, close ``close`` first.

        Checked here, run from a task (a close runs a log step, whose cards
        are answered meanwhile). Answered with ``chat.state idle`` for the new
        thread (with the request's ``id``), ``chat.list``, then ``thread.proposal``
        (``started``); the brief, with its files, is the thread's first message.
        Starting never changes which chat is Main.
        """
        if not self.threads_on():
            raise ProtocolError("threads.off", "this deployment has threads off")
        main = self.registry.get(msg.chat)
        record: ProposalRecord | None = None
        if msg.proposal is not None:
            record = self._pending_proposal(main, msg.proposal)
        elif main.thread is not None or main.ended is not None:
            # v0.28: the person's own thread opens beside Main, whichever chat they are looking at.
            raise ProtocolError("thread.not_main", f"chat {main.number} is not the main conversation")
        if self.registry.free_slot(self.config.threads.max) is None:
            if msg.close is None or not self._closing_one_makes_room():
                raise ProtocolError("thread.limit", limit_message(len(self.registry.open_threads())))
            self._open_thread(msg.close)
        if record is not None:
            self._starting.add(record.id)
        self._spawn(self._start_task(main, record, msg, conn), name=f"portico-thread-start-{main.number}")

    async def _start_task(
        self, main: Chat, record: ProposalRecord | None, msg: ThreadStart, conn: ServerConnection
    ) -> None:
        try:
            async with self._thread_lock:
                slot = self.registry.free_slot(self.config.threads.max)
                if slot is None:
                    if msg.close is None or not self._closing_one_makes_room():
                        raise ProtocolError("thread.limit", limit_message(len(self.registry.open_threads())))
                    target = self._open_thread(msg.close)
                    self._closing.add(target.number)
                    try:
                        await self.close_thread(target)
                    finally:
                        self._closing.discard(target.number)
                        self._resume_queued_after_close(target)
                    slot = self.registry.free_slot(self.config.threads.max)
                    if slot is None:
                        raise ProtocolError("thread.limit", limit_message(len(self.registry.open_threads())))
                # Main's New may have landed meanwhile (the lock, a close's log step): its
                # pending proposals were dismissed then, and nothing starts from them now.
                if record is not None and (record.state != "pending" or main.ended is not None):
                    raise ProtocolError("thread.proposal_resolved", f"thread proposal {record.id} was already {record.state}")
                if record is None and main.ended is not None:
                    raise ProtocolError("thread.not_main", f"chat {main.number} is not the main conversation")
                thread = await self._create_thread(main, record, slot, msg.id, conn)
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, chat=main.number, id=msg.id))
            return
        except Exception as e:
            log.exception("chat %d: thread.start failed", main.number)
            await self._send(conn, self.error("gateway.error", f"thread.start failed: {e}", chat=main.number, id=msg.id))
            return
        finally:
            if record is not None:
                self._starting.discard(record.id)
        if record is None:
            # v0.28: opened by the person. Nothing is sent: the thread waits for their first message.
            return
        # The request is answered (``chat.state`` carried its id): a brief that cannot go
        # (a file gone since the proposal) is said in the thread, not as a second answer.
        send = MessageSend(ts=_now(), chat=thread.number, text=record.brief, attachments=list(record.files))
        try:
            await self._send_message(thread, send, None)
        except ProtocolError as e:
            log.warning("chat %d: the thread's brief was not sent: %s", thread.number, e.message)
            await self.notice(thread, f"{BRIEF_NOT_SENT}: {e.message}")

    async def _create_thread(
        self, main: Chat, record: ProposalRecord | None, slot: int, id: str | None, conn: ServerConnection
    ) -> Chat:
        """The thread chat in Main's folder and mode, with the next session number; answered, the proposal started.

        Without a ``record`` (v0.28) the person opened it: no brief, no files, no proposal to mark.
        """
        info = ThreadInfo(
            label=thread_label(slot), slot=slot, parent=main.number, brief=record.brief if record else "",
            files=list(record.files) if record else [], opened_at=_now(),
        )
        # v0.37: a thread shows its Main's number and uses up none of the deployment's.
        thread = self.registry.create(main.folder, parent=main.number, thread=info, session_number=main.shown)
        thread.mode = main.mode
        state = thread.set_state("idle")
        self.registry.persist()
        log.info(
            "chat %d: %s started as chat %d (%s)", main.number, info.label, thread.number,
            record.id if record else "opened by the person",
        )
        await self._send(conn, state.model_copy(update={"id": id}))
        await self.send_chat_list()
        if record is not None:
            started = self.registry.resolve_proposal(record.id, "started", thread=thread.number)
            await self.broadcast(self._proposal_frame(started))
        if self.registry.models:
            await self.broadcast(self._models_frame(thread))
        return thread

    async def on_thread_dismiss(self, msg: ThreadDismiss, conn: ServerConnection) -> None:
        """"Not now": the proposal becomes ``dismissed``; answered with its ``thread.proposal`` (with the ``id``)."""
        main = self.registry.get(msg.chat)
        record = self._pending_proposal(main, msg.proposal)
        dismissed = self.registry.resolve_proposal(record.id, "dismissed")
        await self.broadcast(self._proposal_frame(dismissed, id=msg.id))

    async def on_thread_discard(self, msg: ThreadDiscard, conn: ServerConnection) -> None:
        """v0.28: take away an open thread nothing was sent to; no log step, nothing in History.

        ``thread.used`` once something was sent (a title, a turn or an engine
        session says so), or once a run's question was answered in it (v0.38):
        that thread closes with ``thread.close``.
        """
        chat = self._open_thread(msg.chat)
        if chat.sent_turn or chat.title is not None or chat.session_id is not None or self._busy(chat) or chat.answered_run:
            raise ProtocolError("thread.used", USED_MESSAGE)
        await self._end_signin(chat)
        await self.cards.cancel_all(chat, "thread discarded", self.emit)
        await self._close_engine(chat)
        await self._emit_signin(self.signin_cards.session_ended(chat.number))  # v0.37: its card goes with it; Main gets its own
        self._queues.pop(chat.number, None)
        self._edited.pop(chat.number, None)
        self.registry.remove(chat.number)
        self._engine_locks.pop(chat.number, None)
        log.info("chat %d: %s discarded unused", chat.number, chat.thread.label if chat.thread else "thread")
        await self.send_chat_list()

    async def on_thread_close(self, msg: ThreadClose, conn: ServerConnection) -> None:
        """Close the thread ``chat`` (``close_thread``), from a task; refusals answered with the ``id``."""
        chat = self._open_thread(msg.chat)
        self._closing.add(chat.number)
        self._spawn(self._close_task(chat, msg, conn), name=f"portico-thread-close-{chat.number}")

    async def _close_task(self, chat: Chat, msg: ThreadClose, conn: ServerConnection) -> None:
        try:
            await self.close_thread(chat, msg.id, log_step=msg.log)
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, chat=chat.number, id=msg.id))
        except Exception as e:
            log.exception("chat %d: closing the thread failed", chat.number)
            await self._send(conn, self.error("gateway.error", f"thread.close failed: {e}", chat=chat.number, id=msg.id))
        finally:
            self._closing.discard(chat.number)
            self._resume_queued_after_close(chat)

    def _resume_queued_after_close(self, chat: Chat) -> None:
        """A close that failed leaves the thread open: what it holds goes on, as after a log step."""
        if chat.ended is None and self._queues.get(chat.number):
            self._spawn(self._send_queued(chat), name=f"portico-queued-{chat.number}")

    async def close_thread(self, chat: Chat, id: str | None = None, log_step: bool = True) -> None:
        """Close the thread ``chat`` as New ends a session, opening nothing (spec §2.6).

        A running turn is stopped first, as ``turn.stop`` does, and its end
        waited for. Then the deployment's log step runs in the thread, when
        there is one; one that cannot start raises and leaves the thread open
        (ruling 8), one that runs but does not finish cleanly still closes
        (``logged: false``). The engine is closed, anything still queued goes
        back to the app, the thread gets ``ended`` and ``chat.state stopped``
        (with ``id``), then ``chat.list``; its slot is free again. Recorded in
        its conversation: "Close — logging, then closing this thread" (or
        "Close — closing this thread") and "Thread closed". With ``log_step``
        false (``thread.close log=false``) the log step is skipped and the
        thread ends ``logged: false``: the way out when the log step cannot start.
        """
        # v0.36: from here on, work of this thread that stops was stopped by the person closing it.
        self.board.closing(chat.number, "stopped")
        try:
            await self._close_thread(chat, id, log_step)
        except BaseException:
            self.board.closed(chat.number)  # the thread stays open: later ends are judged afresh
            raise
        # Its finished cards stay, and now say the thread is closed.
        self.board.touch(chat.number)
        self._board_changed()

    async def _close_thread(self, chat: Chat, id: str | None, log_step: bool) -> None:
        run = self._runs.get(chat.number)
        if run is not None:
            await self._return_queued(chat)
            run.stop_requested = True
            if chat.engine is not None:
                await self.cards.cancel_all(chat, "thread closing", self.emit)
                await chat.engine.interrupt()
                self._spawn(self._await_stop(chat, run), name=f"portico-stop-{chat.number}")
            await run.finished.wait()
        logging = log_step and self.has_log_step()
        await self.notice(chat, CLOSE_LOGGING if logging else CLOSE_PLAIN)
        logged: bool | None = False if self.has_log_step() else None
        if logging:
            logged = await self._noted_log_step(chat, ending=True, raise_refusal=True)
            if logged:
                chat.note_logged(_now())
        await self.cards.cancel_all(chat, "thread closed", self.emit)
        # A turn the engine began on its own after the log step ends with the thread.
        run = self._runs.get(chat.number)
        await self._close_engine(chat, board_cause="stopped")
        if run is not None and not run.idle:
            await self._report_artifacts(chat, run)
            await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="stopped"))
        await self._return_queued(chat)
        chat.ended = _now()
        await self._emit_signin(self.signin_cards.session_ended(chat.number))  # v0.37: a session's cards end with it
        chat.logged = logged
        state = chat.set_state("stopped")
        self.registry.persist()
        await self.broadcast(state.model_copy(update={"id": id}))
        await self.notice(chat, CLOSED)
        log.info("chat %d: thread closed (logged=%s)", chat.number, logged)
        await self.send_chat_list()

    async def _close_threads_at_start(self, threads: list[Chat]) -> None:
        """At start (ruling 9): close ``threads`` one by one; one that cannot close stays open and is logged."""
        for chat in threads:
            if chat.ended is not None or chat.number in self._closing:
                continue
            self._closing.add(chat.number)
            try:
                await self.close_thread(chat)
            except Exception:
                log.exception("chat %d: closing the thread at start failed; it stays open", chat.number)
            finally:
                self._closing.discard(chat.number)
                self._resume_queued_after_close(chat)

    # --- handlers: services -------------------------------------------------------

    async def _publish_services(self, services: list[Service]) -> None:
        await self.broadcast(ServicesStatus(ts=_now(), services=services))

    async def on_service_restart(self, msg: ServiceRestart, conn: ServerConnection) -> None:
        """Restart one service and check it again; the ``services.status`` frames that follow are the answer.

        Refusals (``service.unknown``, ``service.no_restart``, and v0.8
        ``services.busy`` while a restart of all services runs) are checked
        here; the restart itself runs as a task so other frames keep moving.
        """
        self.services.check_restart(msg.service)
        self.services.check_not_restarting_all()
        self._spawn(self._restart_task(msg, conn), name=f"portico-restart-{msg.service}")

    async def _restart_task(self, msg: ServiceRestart, conn: ServerConnection) -> None:
        try:
            await self.services.restart(msg.service)
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, id=msg.id))
        except Exception as e:
            log.exception("service %s: restart failed", msg.service)
            await self._send(conn, self.error("gateway.error", f"service.restart failed: {e}", id=msg.id))

    async def on_services_restart_all(self, msg: ServicesRestartAll, conn: ServerConnection) -> None:
        """Restart all the deployment's services (v0.8); the ``services.status`` frames that follow are the answer.

        ``services.no_restart_all`` (nothing to run) and ``services.busy``
        (one already running) are checked here; the restart runs as a task.
        A restart that fails ends with ``error code=services.restart_failed``
        and the request's ``id``, after the status read once it was done.
        """
        if not self.services.can_restart_all:
            raise ProtocolError("services.no_restart_all", "this deployment has no restart for all its services")
        if self.services.restarting_all:
            raise ProtocolError("services.busy", "a restart of all services is already running")
        self._spawn(self._restart_all_task(msg, conn), name="portico-restart-all")

    async def _restart_all_task(self, msg: ServicesRestartAll, conn: ServerConnection) -> None:
        try:
            await self.services.restart_all()
        except ProtocolError as e:
            await self._send(conn, self.error(e.code, e.message, id=msg.id))
        except Exception as e:
            log.exception("services: restart all failed")
            await self._send(conn, self.error("services.restart_failed", f"services.restart_all failed: {e}", id=msg.id))

    async def on_update_check(self, msg: UpdateCheck, conn: ServerConnection) -> None:
        """Check for an update now (v0.35.2). Runs as a task: a check may take as long as any deployment command."""
        if not (self.config.update.check and self.config.update.run):
            raise ProtocolError("update.not_configured", "this deployment has no update check, or no update command")
        self._spawn(self._update_check_task(msg, conn), name="portico-update-check-now")

    async def _update_check_task(self, msg: UpdateCheck, conn: ServerConnection) -> None:
        try:
            result = await self.check_update()
        except Exception as e:
            log.exception("update check failed")
            result = CheckResult(error=f"the update check failed: {e}")
        if result.error is not None:
            await self._send(conn, self.error("update.check_failed", result.error, id=msg.id))
            return
        # None now, though one was found before: an app that attaches later is not offered it.
        self.update_version = result.version
        await self._send(conn, UpdateChecked(ts=_now(), id=msg.id, version=result.version))

    # --- handlers: team knowledge (v0.27) ---------------------------------------------

    async def _publish_team(self, state: TeamState) -> bool:
        """Send the snapshot to the attached app; whether an app that draws team knowledge got it."""
        app = self._app
        if app is None or TEAM_CAPABILITY not in _capabilities(app):
            return False
        await self._send(app, state)
        return True

    def _team_on(self) -> TeamMonitor:
        if not self.team.active:
            raise ProtocolError("team.off", "this deployment has no team knowledge")
        return self.team

    async def on_team_check(self, msg: TeamCheck, conn: ServerConnection) -> None:
        """Check now; the ``team.state`` that follows is the answer."""
        self._team_on().check_now()

    async def on_team_interval_set(self, msg: TeamIntervalSet, conn: ServerConnection) -> None:
        team = self._team_on()
        if msg.minutes not in TEAM_INTERVALS:
            allowed = ", ".join(str(m) for m in TEAM_INTERVALS)
            raise ProtocolError("team.interval", f"the interval must be one of {allowed} minutes")
        await team.set_interval(msg.minutes)

    async def on_team_seen(self, msg: TeamSeen, conn: ServerConnection) -> None:
        await self._team_on().seen(msg.path, msg.rev)

    async def on_team_share_prepare(self, msg: TeamSharePrepare, conn: ServerConnection) -> None:
        team = self._team_on()
        if not msg.id:
            raise ProtocolError("team.no_id", "team.share.prepare needs an id: it names the draft")
        refused = await team.prepare(msg.id, msg.paths)
        if refused is not None:
            await self._send(conn, refused)

    async def on_team_share_cancel(self, msg: TeamShareCancel, conn: ServerConnection) -> None:
        if msg.id:
            await self._team_on().cancel(msg.id)
            # v0.28: a card in a conversation is removed by Cancel; its record says so after a restart.
            cancelled = self.registry.resolve_share_card(msg.id, "cancelled")
            if cancelled is not None:
                await self.broadcast(self._share_card_frame(cancelled))

    # --- the share card in a conversation (v0.28) ----------------------------------

    def _share_card_frame(self, record: ShareCardRecord) -> TeamShareCard:
        return TeamShareCard(
            ts=_now(), chat=record.chat, share=record.id, tool_use_id=record.tool_use_id, paths=list(record.paths),
            note=record.note, state=record.state, at=record.at,  # type: ignore[arg-type]
        )

    def _team_path(self, path: Path) -> str:
        """A file as the team kinds name it: inside the deployment's first root, relative to it; else absolute."""
        if self.config.roots:
            base = Path(self.config.roots[0].path).expanduser()
            with contextlib.suppress(ValueError):
                return path.resolve().relative_to(base.resolve()).as_posix()
        return str(path)

    async def propose_share(self, chat: Chat, files: list[str], note: str, tool_use_id: str | None) -> str:
        """The agent's ``share_with_team``: start a draft for ``chat`` and send its card; returns what the agent reads.

        A relative path is the chat's folder's. No files, a path that is not
        a file, a file outside the chat's folder, the roots and the spaces
        folder (once ``..`` and links are resolved), or a draft the
        deployment refuses is answered as a refusal and nothing is kept. Nothing reaches the team source here: only the
        person's Share (``team.share.send``) does.
        """
        if not self.team.active:
            return f"{SHARE_REFUSAL_PREFIX}this deployment has no team knowledge."
        if not files:
            return f"{SHARE_REFUSAL_PREFIX}name the files to share."
        paths: list[str] = []
        for raw in files:
            path = Path(raw).expanduser()
            if not path.is_absolute():
                path = chat.folder / path
            try:
                path = path.resolve()
            except OSError:
                return f"{SHARE_REFUSAL_PREFIX}{raw} isn't a file."
            if not path.is_file():
                return f"{SHARE_REFUSAL_PREFIX}{raw} isn't a file."
            if not any(path.is_relative_to(folder) for folder in self._shown_folders(chat)):
                return f"{SHARE_REFUSAL_PREFIX}{raw} is outside this session's folders."
            paths.append(self._team_path(path))
        id = f"s-{uuid.uuid4().hex[:8]}"
        refused = await self.team.prepare(id, paths, note=note or None, chat=chat.number)
        if refused is not None:
            return f"{SHARE_REFUSAL_PREFIX}{refused.reason or 'the files cannot be shared now.'}"
        record = ShareCardRecord(
            id=id, chat=chat.number, tool_use_id=tool_use_id, paths=paths, note=note or None, created=_now(), state="draft"
        )
        self.registry.add_share_card(record)
        log.info("chat %d: the agent offered a share of %d file(s) (%s)", chat.number, len(paths), id)
        await self.broadcast(self._share_card_frame(record))
        return SHARE_OFFERED

    async def on_team_request(
        self, msg: TeamGet | TeamSendNow | TeamSendingSet | TeamStop | TeamResolve | TeamShareSend, conn: ServerConnection
    ) -> None:
        """A request the deployment carries out, done once per ``id`` and answered by ``team.result``.

        It runs beside the app's other frames: a Get may take as long as the deployment's command does.
        """
        self._team_on()
        if not msg.id:
            raise ProtocolError("team.no_id", f"{msg.type} needs an id: its team.result answers by it")
        self._spawn(self._team_task(msg, conn), name="portico-team-request")

    async def _team_task(
        self, msg: TeamGet | TeamSendNow | TeamSendingSet | TeamStop | TeamResolve | TeamShareSend, conn: ServerConnection
    ) -> None:
        team, id = self.team, msg.id or ""
        try:
            if isinstance(msg, TeamGet):
                result = await team.request(id, "get", {"shares": msg.shares})
            elif isinstance(msg, TeamSendNow):
                result = await team.request(id, "send", {"paths": msg.paths})
            elif isinstance(msg, TeamSendingSet):
                result = await team.request(id, "sending", {"paths": msg.paths, "paused": msg.paused})
            elif isinstance(msg, TeamStop):
                result = await team.request(id, "stop", {"paths": msg.paths})
            elif isinstance(msg, TeamResolve):
                result = await team.request(id, "resolve", {"path": msg.path, "conflict": msg.conflict, "use": msg.use})
            else:
                result = await team.share(id, msg.rev, msg.note, msg.remove, bool(msg.unchecked))
                if result.ok:
                    # v0.28: a share started in a conversation: its card now reads Shared, for good.
                    shared = self.registry.resolve_share_card(id, "shared", at=_now())
                    if shared is not None:
                        if msg.note is not None:
                            shared.note = msg.note
                            self.registry.persist()
                        await self.broadcast(self._share_card_frame(shared))
        except asyncio.CancelledError:
            raise
        except Exception as e:
            log.exception("%s failed", msg.type)
            await self._send(conn, self.error("gateway.error", f"{msg.type} failed: {e}", id=msg.id))
            return
        # The app that asked may be gone; the one attached now hears the outcome.
        await self.broadcast(result)

    async def on_session_mode(self, msg: SessionMode, conn: ServerConnection) -> None:
        """Change the session's permission mode: the running engine at once, every later engine from the record.

        Answered with ``chat.state`` (stamped, carrying ``mode`` and the
        request's ``id``). A mode the engine refuses leaves the record as it was.
        """
        chat = self.registry.get(msg.chat)
        if chat.ended is not None:
            raise ProtocolError("session.ended", f"session {chat.shown} has ended")
        if chat.engine is not None:
            await chat.engine.set_permission_mode(msg.mode)
        chat.mode = msg.mode
        log.info("chat %d: permission mode %s", chat.number, msg.mode)
        event = chat.set_state(chat.state)
        self.registry.persist()
        await self._send(conn, event.model_copy(update={"id": msg.id}))

    async def on_files_search(self, msg: FilesSearch, conn: ServerConnection) -> None:
        """Hits for ``query`` under a root (named as ``files.list`` names them): a plug-in's, else Spotlight's."""
        root = self.root_path(msg.root, msg.chat, conn)
        if not root.is_dir():
            raise ProtocolError("files.not_found", f"root {msg.root!r} is not a directory")
        if self.plugins.search is not None:
            base = root.resolve()
            hits = clean_hits(base, await self.plugins.run_search(base, msg.query), msg.query)
        else:
            hits = await search_files(root, msg.query, self.search_runner)
        await self._send(
            conn, FilesResults(ts=_now(), chat=msg.chat, id=msg.id, root=msg.root, query=msg.query, hits=hits)
        )

    # --- handlers: turns --------------------------------------------------------

    async def on_message_send(self, msg: MessageSend, conn: ServerConnection) -> None:
        await self.send_or_queue(self.registry.get(msg.chat), msg, conn)

    async def send_or_queue(self, chat: Chat, msg: MessageSend, conn: ServerConnection, via: str | None = None) -> None:
        """A typed message (v0.18: or an MCP app's, ``via`` its title): queued during a turn, else a turn of its own."""
        if self._busy(chat) and chat.ended is None and QUEUE_CAPABILITY in _capabilities(conn):
            await self._enqueue(chat, msg, conn, via)
            return
        await self._send_message(chat, msg, conn, via)

    async def _send_message(
        self, chat: Chat, msg: MessageSend, conn: ServerConnection | None, via: str | None = None
    ) -> None:
        """A ``message.send`` as a turn of its own; ``conn`` hears a refusal (``None``: whichever app is attached).

        v0.18 (ruling 27): ``via`` labels an MCP app's message on its ``user.text``;
        the apps' kept context goes first in what the engine receives (never
        before a slash command, which must stay first to run).
        """
        self._check_can_send(chat)
        attachments = check_attachments(msg.attachments)
        # v0.25 §4.4: the person's message goes as usual; a wait stops, and the count starts again.
        await self._end_signin(chat)
        chat.signin_waits = 0
        # The session's title: the first line of the first thing the person
        # said (never a log step's message, which does not come this way).
        # A chat restored from a v0.1 index keeps no title rather than
        # taking a later message's. No ``chat.list`` is pushed for it: the
        # app has the same first line in ``user.text``, and the next
        # ``chat.list`` (renew, new, alias, reattach) carries the title.
        command = slash_command(msg.text)
        if command in SETTINGS_COMMANDS:
            await self._unknown_command(chat, command, msg.text, attachments, notice=SETTINGS_NOTICE)
            return
        if command is not None and not await self._knows_command(chat, command):
            await self._unknown_command(chat, command, msg.text, attachments)
            return
        title = None
        # First: no message.send has started an agent turn on this chat yet
        # (an unknown command's empty turn does not count, v0.8).
        first = chat.title is None and not chat.sent_turn and not chat.restored
        if first:
            title = title_from(msg.text)
        # v0.20: what goes to the engine is the note, the typed text, then the attachment
        # block (the apps' context goes before all of it); the echo is only the typed text.
        text = with_attachments(msg.text, attachments)
        # v0.19 (spec §8.4): the echo is what was typed, the attachments apart
        # (``for_app`` gives an app without ``messages.attachments.v1`` the full text).
        run = await self._echo_turn(chat, msg.text, via, attachments)
        chat.sent_turn = True
        if msg.text.strip():
            run.message = msg.text
        if first and msg.text.strip():
            # v0.8: this turn may name the session once it finishes cleanly.
            run.title_message = msg.text
            run.first_line_title = title
        # The note leads, ahead of the apps' context, so replay's leading strip finds it.
        engine_text, context = self._with_app_context(chat, text)
        engine_text, edited = self._take_edited_note(chat, engine_text)
        # The engine start and the send run from a task (v0.7): a cold engine
        # takes seconds, and the frames that stop the turn must be read meanwhile.
        # v0.19 (spec §8.3): images go as images too, their paths still in the
        # text; a slash command goes as a string, as the engine reads commands.
        images_from = [] if command is not None else attachments
        self._spawn(
            self._send_task(chat, run, engine_text, title, msg, conn, context, images_from, edited),
            name=f"portico-send-{chat.number}",
        )

    async def _image_blocks(self, paths: list[str]) -> tuple[list[dict[str, Any]], list[str]]:
        """``images.image_blocks`` off the event loop (files are read and encoded); nothing for no paths."""
        if not paths:
            return [], []
        try:
            return await asyncio.to_thread(image_blocks, paths)
        except Exception:
            log.exception("reading image attachments failed; they go as paths only")
            return [], []

    async def _not_image_notices(self, chat: Chat, notices: list[str]) -> None:
        """One ``chat.notice`` per image that goes to the agent as a path only (v0.19, spec §8.3)."""
        for text in notices:
            await self.emit(chat, ChatNotice(ts=_now(), chat=chat.number, text=text, kind=NOT_IMAGE_NOTICE_KIND))

    def _with_app_context(self, chat: Chat, text: str) -> tuple[str, dict[str, tuple[str, str]]]:
        """``text`` as the engine gets it, MCP apps' kept context first unless it is a command (v0.18),
        and the blocks taken for it (``AppHost.put_back`` them if it never goes, R-c17)."""
        if command := slash_command(text):
            log.debug("chat %d: /%s goes without the apps' context; it waits", chat.number, command)
            return text, {}
        blocks = self.apps.take_context(chat)
        return self.apps.render(blocks) + text, blocks

    async def _send_task(
        self,
        chat: Chat,
        run: TurnRun,
        text: str,
        title: str | None,
        msg: MessageSend,
        conn: ServerConnection | None,
        context: dict[str, tuple[str, str]] | None = None,
        image_paths: list[str] | None = None,
        edited: list[str] | None = None,
    ) -> None:
        """``_begin_turn`` for a ``message.send``; a refusal goes to the sender with the request's ``id``.

        v0.18 (R-c17): when the text never reached the engine, the apps' context taken for it is kept.
        v0.19: ``image_paths`` are read here, after the echo (the echo goes first, v0.7), and
        each image that goes as a path only gets its notice while the turn is still this one.
        """
        try:
            images, notices = await self._image_blocks(list(image_paths or []))
            if notices and self._runs.get(chat.number) is run:
                await self._not_image_notices(chat, notices)
            await self._begin_turn(chat, run, text, images)
        except ProtocolError as e:
            self.apps.put_back(chat, context or {})
            self._put_back_edited(chat, edited or [])
            await self._reply(conn, self.error(e.code, e.message, chat=chat.number, id=msg.id))
            return
        except Exception as e:
            self.apps.put_back(chat, context or {})
            self._put_back_edited(chat, edited or [])
            log.exception("chat %d: message.send failed", chat.number)
            if self._runs.get(chat.number) is run:
                await self._fail_turn(chat, run)
            await self._reply(conn, self.error("gateway.error", f"message.send failed: {e}", chat=chat.number, id=msg.id))
            return
        if not run.sent:
            self.apps.put_back(chat, context or {})
            self._put_back_edited(chat, edited or [])
        if title is not None and chat.title is None:
            chat.title = title
            if chat.thread is not None:
                # v0.28: a thread's row leads with its name, so the app hears it at once.
                await self.send_chat_list()
            self.registry.persist()

    async def _reply(self, conn: ServerConnection | None, msg: ServerMessage | Error) -> None:
        """To ``conn``; with none (a queued message the gateway sends itself), to the attached app."""
        if conn is None:
            await self.broadcast(msg)  # type: ignore[arg-type]
        else:
            await self._send(conn, msg)

    # --- the queue (v0.11, item 74) ---------------------------------------------

    def _busy(self, chat: Chat) -> bool:
        """A turn, a log step or (v0.16) a thread's close is running: a send now would be ``chat.busy`` (or queued)."""
        return (
            chat.number in self._runs
            or chat.number in self._renewing
            or chat.number in self._logging
            or chat.number in self._closing
        )

    def _only_idle(self, chat: Chat) -> bool:
        """Nothing but an idle summary (v0.35) is running: the app shows the chat idle."""
        run = self._runs.get(chat.number)
        return run is not None and run.idle and not (
            chat.number in self._renewing or chat.number in self._logging or chat.number in self._closing
        )

    def queued(self, chat: int) -> list[QueuedMessage]:
        """The messages ``chat`` holds for the agent, oldest first."""
        return list(self._queues.get(chat, []))

    def _queue_frame(self, chat: Chat) -> ChatQueue:
        return ChatQueue(ts=_now(), chat=chat.number, items=self.queued(chat.number))

    async def _enqueue(self, chat: Chat, msg: MessageSend, conn: ServerConnection, via: str | None = None) -> None:
        """Hold a send made during a turn: ``chat.queued`` to the sender, then ``chat.queue`` to the app.

        Its attachments are checked now, as a send's are: a missing file is
        refused at once, not when the message would go.
        """
        check_attachments(msg.attachments)
        item = QueuedMessage(id=msg.id or str(uuid.uuid4()), text=msg.text, attachments=list(msg.attachments))
        if via is not None:
            self._queued_via[(chat.number, item.id)] = via
        self._queues.setdefault(chat.number, []).append(item)
        log.info("chat %d: a message was queued during a turn (%d waiting)", chat.number, len(self._queues[chat.number]))
        await self._send(conn, ChatQueued(ts=_now(), chat=chat.number, id=item.id))
        await self.broadcast(self._queue_frame(chat))

    async def on_chat_unqueue(self, msg: ChatUnqueue, conn: ServerConnection) -> None:
        """Take a held message back; ``chat.not_queued`` when it has gone (or never was)."""
        chat = self.registry.get(msg.chat)
        held = self._queues.get(chat.number, [])
        kept = [item for item in held if item.id != msg.id]
        if len(kept) == len(held):
            raise ProtocolError("chat.not_queued", "that message is not waiting: it has gone to the agent already")
        if kept:
            self._queues[chat.number] = kept
        else:
            self._queues.pop(chat.number, None)
        await self.broadcast(self._queue_frame(chat))

    async def _return_queued(self, chat: Chat) -> None:
        """A stop: hand everything held back to the app, oldest first, for its composer (v0.11, Larry 10-30).

        One ``chat.queue`` with no items and the messages as ``returned``;
        nothing when nothing is held. With no app attached the frame is
        dropped, as any is, and the messages with it.
        """
        held = self._queues.pop(chat.number, None)
        if not held:
            return
        log.info("chat %d: a stop returned %d queued message(s) to the app", chat.number, len(held))
        await self.broadcast(ChatQueue(ts=_now(), chat=chat.number, items=[], returned=held))

    async def _deliver_queued(self, chat: Chat, run: TurnRun) -> None:
        """The main agent's step ended: write what is held into the turn, in order.

        Each goes to the engine with ``inject`` and becomes the person's
        ``user.text`` in this turn. A slash command is not something to
        write mid-turn (the engine reads commands only as a turn's message):
        it, and everything behind it, waits for the turn's end. A write the
        engine refuses stays queued, for the turn's end.
        """
        held = self._queues.get(chat.number)
        engine = chat.engine
        if not held or engine is None or self._runs.get(chat.number) is not run:
            return
        if run.stop_requested:
            return  # an interrupted turn may drop the write; the stopped turn's end returns it
        while held and slash_command(held[0].text) is None:
            item = held[0]
            if item.attachments:
                # v0.19: read the images first; a stop or a queue change meanwhile wins.
                images, notices = await self._image_blocks(list(item.attachments))
                if run.stop_requested or self._runs.get(chat.number) is not run or chat.engine is not engine:
                    return
                held = self._queues.get(chat.number)
                if not held:
                    return
                if held[0] is not item:
                    continue  # taken back meanwhile: the next one, from the top
            else:
                images, notices = [], []
            engine_text, context = self._with_app_context(chat, with_attachments(item.text, item.attachments))
            engine_text, edited = self._take_edited_note(chat, engine_text)
            try:
                await engine.inject(engine_text, images)
            except Exception:
                self.apps.put_back(chat, context)
                self._put_back_edited(chat, edited)
                log.exception("chat %d: writing a queued message into turn %d failed; it waits", chat.number, run.turn)
                break
            held.pop(0)
            log.info("chat %d: a queued message went into turn %d", chat.number, run.turn)
            if not held:
                self._queues.pop(chat.number, None)
            await self.broadcast(self._queue_frame(chat))
            via = self._queued_via.pop((chat.number, item.id), None)
            await self.emit(
                chat,
                UserText(
                    ts=_now(), chat=chat.number, turn=run.turn, text=item.text, via=via, attachments=list(item.attachments)
                ),
            )
            await self._not_image_notices(chat, notices)

    async def _send_queued(self, chat: Chat) -> None:
        """No turn running and something held: the oldest goes as the next turn.

        Nothing while a log step or renewal holds the chat (it calls again
        when done) or once the session has ended. The rest stay queued for
        that turn's next step or its end.
        """
        if self._busy(chat) or chat.ended is not None:
            return
        held = self._queues.get(chat.number)
        if not held:
            return
        item = held.pop(0)
        if not held:
            self._queues.pop(chat.number, None)
        await self.broadcast(self._queue_frame(chat))
        send = MessageSend(ts=_now(), chat=chat.number, id=item.id, text=item.text, attachments=item.attachments)
        via = self._queued_via.pop((chat.number, item.id), None)
        try:
            await self._send_message(chat, send, None, via)
        except ProtocolError as e:
            if e.code == "chat.busy":
                # Another send started the turn first: this one waits for it.
                if via is not None:
                    self._queued_via[(chat.number, item.id)] = via
                self._queues.setdefault(chat.number, []).insert(0, item)
                await self.broadcast(self._queue_frame(chat))
                return
            await self.broadcast(self.error(e.code, e.message, chat=chat.number, id=item.id))
        except Exception as e:
            log.exception("chat %d: sending a queued message failed", chat.number)
            await self.broadcast(self.error("gateway.error", f"message.send failed: {e}", chat=chat.number, id=item.id))

    def deployment_commands(self) -> set[str]:
        """Command names (no ``/``) the deployment offers: ``hello.commands`` and its actions' slash text."""
        hello = hello_for(self.config, self.epoch, self.version, self.plugins, layers=self.config_layers)
        names = {c.strip().lstrip("/").split()[0] for c in hello.commands if c.strip().lstrip("/")}
        for action in hello.actions:
            name = slash_command(action.text)
            if name:
                names.add(name)
        return names

    async def _knows_command(self, chat: Chat, command: str) -> bool:
        """Whether someone knows ``/command``: Portico, the deployment, or the engine.

        The engine's commands are only known once it runs, so a chat without
        one has its engine started first (as the send would). An engine that
        cannot say is trusted: the message goes to it as typed.
        """
        if command in PORTICO_COMMANDS or command in self.deployment_commands():
            return True
        engine = await self._ensure_engine(chat)
        known = engine.slash_commands()
        return known is None or command in known

    async def _unknown_command(
        self, chat: Chat, command: str, text: str, attachments: list[str] | None = None, notice: str | None = None
    ) -> None:
        """An empty turn: what was typed, one ``chat.notice`` (``notice``, else "No command /x here"), done. Nothing reaches the agent."""
        if notice is None:
            log.info("chat %d: no command /%s here; not sent to the agent", chat.number, command)
        else:
            log.info("chat %d: /%s is the app's; not sent to the agent", chat.number, command)
        chat.turn += 1
        turn = chat.turn
        await self.emit(chat, TurnStarted(ts=_now(), chat=chat.number, turn=turn))
        await self.emit(chat, UserText(ts=_now(), chat=chat.number, turn=turn, text=text, attachments=list(attachments or [])))
        await self.emit(chat, ChatNotice(ts=_now(), chat=chat.number, text=notice or f"No command /{command} here"))
        await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=turn, outcome="done"))
        await self.set_state(chat, "idle")

    async def _ensure_engine(self, chat: Chat) -> Engine:
        """The chat's engine, started (resuming its session) when it has none."""
        engine = chat.engine
        if engine is not None:
            return engine
        async with self._engine_locks.setdefault(chat.number, asyncio.Lock()):
            # Another start may have finished while this one waited.
            if chat.engine is not None:
                return chat.engine
            return await self._start_or_refuse(chat)

    async def _start_or_refuse(self, chat: Chat) -> Engine:
        """Start ``chat``'s engine; a failure is ``engine.start_failed`` unless the preflight refused.

        v0.22.1: a chat whose folder is gone (deleted, moved, or a file now) is
        ``chat.folder_missing``, in words for the person, and no engine starts.
        """
        if not chat.folder.is_dir():
            log.warning("chat %d: its folder %s no longer exists; the engine is not started", chat.number, chat.folder)
            raise ProtocolError("chat.folder_missing", folder_missing_message(chat.folder))
        try:
            return await self._start_engine(chat)
        except ProtocolError:
            raise  # the preflight refused: lifecycle.before_first_chat_failed, as on chat.new
        except Exception as e:
            log.exception("chat %d: engine failed to start", chat.number)
            raise ProtocolError("engine.start_failed", f"the engine could not start in {chat.folder}: {e}") from e

    def _check_can_send(self, chat: Chat, waits_for_idle: bool = False) -> None:
        """Refuse what cannot go now; ``waits_for_idle`` (a log step, New) is not refused for an idle summary (v0.35)."""
        if chat.ended is not None:
            raise ProtocolError("session.ended", f"session {chat.shown} has ended; send to the session that followed it")
        if self._busy(chat) and not (waits_for_idle and self._only_idle(chat)):
            raise ProtocolError("chat.busy", f"a turn is already running in chat {chat.number}")

    async def start_turn(self, chat: Chat, text: str) -> TurnRun:
        """Start one turn of ``text`` in ``chat`` (starting its engine if needed); returns the run.

        The caller has checked the chat can take a turn. ``run.finished`` is
        set when the turn ends, with ``run.outcome`` saying how.

        The echo goes first (v0.7): ``turn.started``, ``user.text`` and
        ``chat.state working`` precede starting or resuming the engine, so
        the person's message shows at once however long a cold engine takes.
        An engine that cannot start ends the turn ``error``, as a refused
        send does, and the start's ``ProtocolError`` is raised.

        Awaited whole by the log step, whose own task it runs in; a
        ``message.send`` echoes here and begins from a task.
        """
        run = await self._echo_turn(chat, text)
        await self._begin_turn(chat, run, text)
        return run

    async def _echo_turn(
        self,
        chat: Chat,
        text: str,
        via: str | None = None,
        attachments: list[str] | None = None,
        echo_user: bool = True,
    ) -> TurnRun:
        """Register the next turn and send its echo: ``turn.started``, ``user.text``, ``chat.state working``.

        ``echo_user`` False (v0.25, carrying on after a sign-in) sends no
        ``user.text``: the text is the gateway's, not the person's.
        """
        chat.turn += 1
        run = TurnRun(turn=chat.turn, collector=TurnCollector(chat))
        # Registered before the engine starts: a second send meanwhile is busy.
        self._runs[chat.number] = run
        await self.emit(chat, TurnStarted(ts=_now(), chat=chat.number, turn=chat.turn))
        # The person's words go in the ring too, as the engine receives them,
        # so a replay from this launch reads as a conversation, not a monologue.
        if echo_user:
            await self.emit(
                chat, UserText(ts=_now(), chat=chat.number, turn=chat.turn, text=text, via=via, attachments=list(attachments or []))
            )
        await self.set_state(chat, "working")
        return run

    async def _begin_turn(self, chat: Chat, run: TurnRun, text: str, images: list[dict[str, Any]] | None = None) -> None:
        """Start or resume the engine for an echoed ``run`` and send ``text``, unless the turn ended meanwhile."""
        run.started_epoch = time.time()
        try:
            engine = await self._ensure_engine(chat)
        except ProtocolError:
            if self._runs.get(chat.number) is not run:
                # Ended while the engine started (chat.stop, chat.remove,
                # gateway stop): that reported the turn, and a failure now
                # has no turn left to end.
                log.info("chat %d: engine failed to start for turn %d after it ended", chat.number, run.turn)
                return
            await self._fail_turn(chat, run)
            raise
        if self._runs.get(chat.number) is not run:
            # Ended while the engine started (chat.stop, chat.remove, gateway
            # stop): that reported the turn; the fresh engine goes as well.
            if chat.number not in self._runs:
                await self._close_engine(chat)
            return
        if run.stop_requested:
            # turn.stop while the engine started: nothing was sent to stop.
            run.outcome = "stopped"
            await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="stopped"))
            await self._finish_run(chat, run)
            return
        # ``send`` advances the engine's own turn counter; align it so the
        # engine's events carry this turn even after an engine restart.
        engine.turn = run.turn - 1
        # From here the turn counts as work and a reply, a refused send too:
        # the engine may have taken part of it.
        run.sent = True
        try:
            await engine.send(text, images)
        except Exception as e:
            log.exception("chat %d: engine send failed", chat.number)
            await self._fail_turn(chat, run)
            raise ProtocolError("engine.send_failed", f"the engine refused the message: {e}") from e

    async def _fail_turn(self, chat: Chat, run: TurnRun) -> None:
        """End ``run`` with ``error``: the engine could not start, or refused the message."""
        run.outcome = "error"
        await self.emit(chat, TurnFinished(ts=_now(), chat=chat.number, turn=run.turn, outcome="error"))
        await self._finish_run(chat, run)

    async def on_turn_stop(self, msg: TurnStop, conn: ServerConnection) -> None:
        """Interrupt the running turn; what is held goes back to the app's composer at once (v0.11, Larry 10-30)."""
        chat = self.registry.get(msg.chat)
        await self._return_queued(chat)
        run = self._runs.get(chat.number)
        if run is None:
            return  # nothing running: a stop is harmless
        run.stop_requested = True
        # v0.36: what this turn started and the stop ends, the person stopped.
        self.board.stop_requested(chat.number, self.board.open_ids(chat.number, run.turn))
        # v0.18 (R-c16): a page being read is given up; what waited behind it goes on now.
        self.apps.abort_open(chat.number)
        if chat.engine is None:
            return  # the engine is still starting: ``_begin_turn`` ends the turn stopped instead of sending
        # An open card would keep the engine's permission call waiting past the interrupt.
        await self.cards.cancel_all(chat, "turn stopped", self.emit)
        await chat.engine.interrupt()
        self._spawn(self._await_stop(chat, run), name=f"portico-stop-{chat.number}")

    # --- sending --------------------------------------------------------------

    async def broadcast(self, msg: ServerMessage) -> None:
        """Send to the attached app; dropped silently when none is attached."""
        app = self._app
        if app is not None:
            await self._send(app, msg)

    @staticmethod
    async def _send(conn: ServerConnection, msg: ServerMessage | Error) -> None:
        shown = for_app(msg, _capabilities(conn))
        if shown is None:
            return
        try:
            await conn.send(wire(shown, _capabilities(conn)))
        except ConnectionClosed:
            pass

    # --- plain HTTP -----------------------------------------------------------

    async def _handle_http(self, request: HttpRequest) -> HttpResponse:
        handler = self.http_routes.get((request.method, request.path))
        if handler is None:
            return HttpResponse.json(http.HTTPStatus.NOT_FOUND, {"error": f"no route {request.method} {request.path}"})
        return await handler(request)

    async def _health(self, request: HttpRequest) -> HttpResponse:
        return HttpResponse.json(http.HTTPStatus.OK, {"epoch": self.epoch, "protocol": PROTOCOL_VERSION})

    def require_token(self, request: HttpRequest) -> None:
        """Refuse a producer call without ``Authorization: Bearer <token>`` (401)."""
        presented = request.bearer()
        if not presented or self.token is None or not secrets.compare_digest(presented, self.token):
            raise HttpError(http.HTTPStatus.UNAUTHORIZED, "the gateway token is required")
