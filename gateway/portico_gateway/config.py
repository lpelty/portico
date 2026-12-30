"""The deployment's configuration and the ``hello`` built from it.

``config.toml`` lives in the state directory (``StateDir.config_path``). It
is read once at start; what a person sees of it goes out in ``hello``
(brand, actions, roots). Everything else steers the gateway itself.

Nothing here names a model, a provider, or a credential: those come from the
environment only.
"""

from __future__ import annotations

import json
import logging
import re
import tomllib
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import TYPE_CHECKING, Any, ClassVar, Literal

from pydantic import BaseModel, ConfigDict, Field, ValidationError, ValidationInfo, field_validator, model_validator

from .messages import APPS_CAPABILITY, BOARD_CAPABILITY, BOARD2_CAPABILITY, DIAGNOSTICS_CAPABILITY, MCP_SIGNIN_CAPABILITY, DEPLOYMENT_MESSAGE_CAPABILITY, FILES_EDITED_CAPABILITY, FILES_EXTRA_CAPABILITY, HISTORY_TIMES_CAPABILITY, IDLE_CAPABILITY, SIGNIN_CAPABILITY, SPEND_CAPABILITY, MESSAGES_ATTACHMENTS_CAPABILITY, TASKS_CAPABILITY, THREADS_CAPABILITY, THREADS_MAX_CEILING, THREADS_NEW_CAPABILITY, RETITLE_CAPABILITY, Action, Brand, HelloServer, LabItem, PermissionMode, Person, Presentation, Root, TeamHello, ViewerDefaults, Voice, ELEVENLABS_LAB, READ_ALOUD_LAB

if TYPE_CHECKING:
    from .plugins import Plugins

log = logging.getLogger(__name__)

EMPTY_SETTING_SOURCES_MESSAGE = (
    "setting_sources must not be empty: an empty list drops the folder's instructions and hooks"
)

# What this gateway can do beyond the protocol's baseline; the app keys
# optional UI on these.
# v0.10: ``agents.v1`` — this gateway sends subagent and workflow frames to an
# app that lists the same capability in its ``hello``.
# v0.11: ``queue.v1`` — a send during a turn is queued, not refused, for an
# app that lists it too (``messages.QUEUE_CAPABILITY``).
# v0.15: ``models.v1`` — the engine's model list (``models``) and ``model.set``;
# ``models`` goes only to an app that lists it too.
# v0.18: ``mcp.v1`` — the ``mcp.*`` requests (MCP servers in Settings) are answered;
# ``plugins.v1`` — the ``plugins.*`` requests (plugins in Settings) are answered.
MODELS_CAPABILITY = "models.v1"
MCP_CAPABILITY = "mcp.v1"
PLUGINS_CAPABILITY = "plugins.v1"
CAPABILITIES: list[str] = [
    "cards.form", "files", "producer", "sessions", "files.search", "context", "agents.v1", "queue.v1",
    MODELS_CAPABILITY, MCP_CAPABILITY, PLUGINS_CAPABILITY, MESSAGES_ATTACHMENTS_CAPABILITY,
    FILES_EXTRA_CAPABILITY, FILES_EDITED_CAPABILITY, TASKS_CAPABILITY, DEPLOYMENT_MESSAGE_CAPABILITY,
    # v0.25: replayed history carries the transcript's real times; a turn that
    # fails on an expired sign-in waits for an app that lists ``signin.v1`` too.
    HISTORY_TIMES_CAPABILITY, SIGNIN_CAPABILITY,
    # v0.30: the month's spend (``spend.summary``), for an app that lists it too.
    SPEND_CAPABILITY,
    # v0.35: summarizing while idle, and its switch.
    IDLE_CAPABILITY,
]

# v0.8: advertised when the deployment can restart all its services at once
# (``[deployment] restart`` or a plug-in's ``restart_services``); the app
# then offers Restart all services and sends ``services.restart_all``.
RESTART_ALL_CAPABILITY = "services.restart_all"
# v0.35.2: ``[update] check`` and ``run`` are both set: the app offers Check for Updates and sends ``update.check``.
UPDATE_CHECK_CAPABILITY = "update.check"

# v0.11: advertised in single presentation; the app's Settings then offers
# Clear earlier sessions… and sends ``sessions.clear``.
CLEAR_SESSIONS_CAPABILITY = "sessions.clear"

# v0.12: advertised with a spaces folder (v0.14: always, the folder defaults to ``<state dir>/spaces``); ``spaces.refresh`` also
# when ``[spaces] refresh`` is (the app then offers Refresh).
SPACES_CAPABILITY = "spaces.v1"
SPACES_REFRESH_CAPABILITY = "spaces.refresh"
# v0.22: also when ``[spaces] act`` is (the app then turns ``space-action:`` links in a page into ``space.act``).
SPACES_ACT_CAPABILITY = "spaces.act"

# Always usable by the agent in the viewer, whatever ``act_hosts`` says.
LOCAL_HOSTS = frozenset({"localhost", "127.0.0.1", "::1"})


class ConfigError(ValueError):
    """``config.toml`` cannot be used; the message says which key and why.

    ``keys`` names the top-level config keys the error is about (``services``,
    ``roots``, ...) when it came from validating them; it is empty when the
    file as a whole cannot be used (unreadable, not TOML). Callers that care
    which section failed read ``keys``, never the message.
    """

    def __init__(self, message: str, keys: frozenset[str] = frozenset()) -> None:
        super().__init__(message)
        self.keys = keys


class ConfigBrand(Brand):
    """The protocol's ``Brand`` plus what only the install reads.

    ``app_icon`` is the deployment's 1024×1024 PNG for the ``.app`` bundle
    (``bin/install`` reads it with ``portico-gateway config-value
    brand.app_icon``). ``app_icon_assets`` (v0.5) is a precompiled asset
    catalog (``Assets.car`` from Icon Composer or actool) and
    ``app_icon_name`` the icon's name inside it; ``bin/install`` copies the
    catalog into the bundle and sets ``CFBundleIconName`` when both are set.
    None of the three is ever sent in ``hello``: ``hello_for`` builds the
    protocol ``Brand`` without them.
    """

    INSTALL_ONLY: ClassVar[frozenset[str]] = frozenset({"app_icon", "app_icon_assets", "app_icon_name"})

    app_icon: str | None = None
    app_icon_assets: str | None = None
    app_icon_name: str | None = None

    @field_validator("app_icon", "app_icon_assets", "header_image", "header_image_light")
    @classmethod
    def _absolute_path(cls, value: str | None, info: ValidationInfo) -> str | None:
        if value is None:
            return None
        path = Path(value).expanduser()
        if not path.is_absolute():
            raise ConfigError(
                f"brand.{info.field_name}: {value!r} is relative; it must be an absolute path (~ is expanded)"
            )
        return str(path)

    @field_validator("app_icon_name")
    @classmethod
    def _icon_name(cls, value: str | None) -> str | None:
        if value is None:
            return None
        if not value.strip() or "/" in value:
            raise ConfigError(
                f"brand.app_icon_name: {value!r} must be the icon's name in the asset catalog (not empty, no slashes)"
            )
        return value

    def for_hello(self) -> Brand:
        return Brand.model_validate(self.model_dump(exclude=set(self.INSTALL_ONLY)))


class UpdateConfig(BaseModel):
    """``[update]``: the deployment's own update commands, run with ``/bin/sh -c``.

    ``check`` exits 0 and prints a version when an update is available; exit 1
    or no output means none; any other exit is a failed check. ``run``
    performs the update.
    Portico owns when they run and the window around them; the deployment
    owns what they do.
    """

    model_config = ConfigDict(extra="forbid")

    check: str | None = None
    run: str | None = None


SERVICE_ID = re.compile(r"[a-z0-9-]+")


def is_web_address(value: str) -> bool:
    """An ``http`` or ``https`` address with a host (a service's ``view``)."""
    from urllib.parse import urlsplit

    try:
        parts = urlsplit(value)
        return parts.scheme in ("http", "https") and bool(parts.hostname)
    except ValueError:
        return False


class ServiceConfig(BaseModel):
    """``[[services]]`` (v0.4): one thing the deployment depends on, and how to tell it is up.

    ``check`` runs with ``/bin/sh -c``; exit 0 means up. ``restart``, when
    set, is what the menu's Restart runs. Exit 75 (EX_TEMPFAIL) means stuck (v0.17: running
    but not working); any other non-zero exit is down. ``up_detail`` is the line shown
    while it is up. ``timeout_seconds`` bounds each check (a restart is
    bounded by ``command_timeout_seconds``). Portico never knows what a
    service is.
    """

    model_config = ConfigDict(extra="forbid")

    id: str
    name: str
    check: str
    restart: str | None = None
    up_detail: str | None = None
    # v0.26.6: the service's own web page (its dashboard); the menu's View opens it in the viewer.
    view: str | None = None
    timeout_seconds: int = Field(default=10, ge=1)

    @field_validator("view")
    @classmethod
    def _view_is_a_web_address(cls, value: str | None) -> str | None:
        if value is None or not value.strip():
            return None
        if not is_web_address(value.strip()):
            raise ConfigError(
                f"services: view {value!r} must be an http or https address (like \"http://localhost:8080\")"
            )
        return value.strip()

    @field_validator("id")
    @classmethod
    def _id_shape(cls, value: str) -> str:
        if not SERVICE_ID.fullmatch(value):
            raise ConfigError(
                f"services: id {value!r} must be lowercase letters, digits and dashes (like \"memory\" or \"search-index\")"
            )
        return value

    @field_validator("name", "check")
    @classmethod
    def _not_blank(cls, value: str, info: Any) -> str:
        if not value.strip():
            raise ConfigError(f"services: {info.field_name} must not be empty")
        return value

    @field_validator("restart", "up_detail")
    @classmethod
    def _blank_is_unset(cls, value: str | None) -> str | None:
        return value if value is not None and value.strip() else None


class DeploymentConfig(BaseModel):
    """``[deployment]`` (v0.8): one restart and one status for all the deployment's services.

    Both run with ``/bin/sh -c``, bounded by ``command_timeout_seconds``.
    ``restart`` is what Restart all services runs (exit 0 is done).
    ``status`` prints ``{"services": [{"id", "name", "up", "detail"?}]}``;
    when set, the services menu shows its rows instead of running each
    ``[[services]]`` check, and a row's Restart comes from the
    ``[[services]]`` entry with the same ``id``, when one gives it.
    """

    model_config = ConfigDict(extra="forbid")

    restart: str | None = None
    status: str | None = None

    @field_validator("restart", "status")
    @classmethod
    def _blank_is_unset(cls, value: str | None) -> str | None:
        return value if value is not None and value.strip() else None


class TeamConfig(BaseModel):
    """``[team]`` (v0.27): team knowledge. One command per request, each run with ``/bin/sh -c``.

    A command reads the request as JSON on stdin and prints its answer as
    JSON (``team.py`` gives each shape). ``check`` turns team knowledge on;
    a plug-in's hook of the same name (``team_check`` …) takes precedence.
    ``label`` is what the app calls it; ``folder`` is where files from
    other people live.
    """

    model_config = ConfigDict(extra="forbid")

    label: str = "Team knowledge"
    folder: str = "_team"
    check: str | None = None
    get: str | None = None
    send: str | None = None
    sending: str | None = None
    stop: str | None = None
    resolve: str | None = None
    share_check: str | None = None
    share: str | None = None

    @field_validator("check", "get", "send", "sending", "stop", "resolve", "share_check", "share")
    @classmethod
    def _blank_is_unset(cls, value: str | None) -> str | None:
        return value if value is not None and value.strip() else None

    @field_validator("label", "folder")
    @classmethod
    def _not_blank(cls, value: str, info: ValidationInfo) -> str:
        if not value.strip():
            raise ConfigError(f"team: {info.field_name} must not be empty")
        return value.strip()

    def commands(self) -> dict[str, str | None]:
        return {name: getattr(self, name) for name in ("check", "get", "send", "sending", "stop", "resolve", "share_check", "share")}


class FilesConfig(BaseModel):
    """``[files]`` (v0.11): what the app's Files pane lists.

    ``hide_session_folder`` leaves the session's own folder (the ``chat``
    root) out of the pane, for a deployment whose roots already cover it.
    The folder still resolves: a path in it shows, and the agent works in it.
    """

    model_config = ConfigDict(extra="forbid")

    hide_session_folder: bool = False


class DiagnosticsConfig(BaseModel):
    """``[diagnostics]`` (v0.37): what a deployment adds to a capture.

    ``capture_command`` is a command (``/bin/sh -c``) run when the person
    chooses Capture app state. It is given ``PORTICO_CAPTURE_DIR``, the
    folder of that capture, and may write files of its own there; it has
    thirty seconds, and its output is not kept.
    """

    model_config = ConfigDict(extra="forbid")

    capture_command: str | None = None

    @field_validator("capture_command")
    @classmethod
    def _blank_is_unset(cls, v: str | None) -> str | None:
        return v if v and v.strip() else None


class SessionsConfig(BaseModel):
    """``[sessions]`` (v0.11): how sessions are numbered.

    ``next_number`` is a command (``/bin/sh -c``) whose stdout is the number
    the next session shows, run when a new session starts (and, for the
    welcome's title, when the gateway starts with no live session),
    bounded by two seconds. v0.37: the number is shown whatever Portico's
    own counter says; a failure, or anything but a whole number above zero,
    leaves the session showing Portico's own number.
    """

    model_config = ConfigDict(extra="forbid")

    next_number: str | None = None
    # v0.19 (spec 4.1): the deployment fixes "Works in" (the agent's home).
    lock_folder: bool = False

    @field_validator("next_number")
    @classmethod
    def _blank_is_unset(cls, value: str | None) -> str | None:
        return value if value is not None and value.strip() else None


class ViewerConfig(BaseModel):
    """``[viewer]`` (v0.12): what the agent may do in the app's viewer.

    ``agent_can_see`` and ``agent_checks_html`` are the defaults for the two
    Settings switches. ``act_hosts`` are the outside sites the agent may click
    and type on (it can only look at and scroll the rest); an entry is a bare
    host name matching that host and its subdomains. Set by the deployment only.
    ``properties`` (v0.17) is how a front-matter Properties block first opens
    in the app, until the person folds or unfolds one.
    """

    model_config = ConfigDict(extra="forbid")

    agent_can_see: bool = True
    agent_checks_html: bool = True
    act_hosts: list[str] = []
    properties: Literal["folded", "open"] = "folded"

    @field_validator("act_hosts")
    @classmethod
    def _hosts_are_bare(cls, value: list[str]) -> list[str]:
        out: list[str] = []
        for raw in value:
            if (
                any(token in raw for token in ("://", "/", ":", "*"))
                or any(c.isspace() for c in raw)
                or not raw
                or raw.startswith(".")
                or raw.endswith(".")
                or "." not in raw
            ):
                raise ConfigError(
                    f"viewer: act_hosts entry {raw!r} must be a bare host name like \"figma.com\" "
                    "(no scheme, path, port, wildcard, spaces or leading/trailing dot, and at least one dot; "
                    "it already covers subdomains)"
                )
            out.append(raw.lower())
        return out


class SpacesConfig(BaseModel):
    """``[spaces]`` (v0.12): a folder of files the agent keeps current, shown in the app's switcher.

    ``refresh``, ``remove`` and (v0.22) ``act`` are commands (``/bin/sh -c``, 30 s, with
    ``$PORTICO_SPACE`` set to the space's id; ``act`` also gets ``$PORTICO_ACTION``
    and ``$PORTICO_ITEM``). ``require_folder`` (v0.21): a
    page is a space only with a folder of its name beside it (``brief.html``
    and ``brief/``), so other files there, such as a README for the agent,
    are not listed.
    """

    model_config = ConfigDict(extra="forbid")

    folder: str | None = None
    refresh: str | None = None
    remove: str | None = None
    act: str | None = None
    require_folder: bool = False

    @field_validator("folder")
    @classmethod
    def _folder_exists(cls, value: str | None) -> str | None:
        if value is None or not value.strip():
            return None
        path = Path(value.strip()).expanduser()
        if not path.is_dir():
            raise ConfigError(f"spaces: folder {str(path)!r} does not exist; create it or remove the key")
        # Absolute from here on: it goes to the agent's add_dirs and prompt.
        return str(path.resolve())

    @field_validator("refresh", "remove", "act")
    @classmethod
    def _blank_is_unset(cls, value: str | None) -> str | None:
        return value if value is not None and value.strip() else None


class ThreadsConfig(BaseModel):
    """``[threads]`` (v0.16): how many threads Main may have open beside it.

    ``max`` is 0 to ``THREADS_MAX_CEILING`` (default 2); 0 turns threads off: Main's agent gets no
    ``open_thread`` tool and the gateway does not offer ``threads.v1``.
    Threads are single presentation only.

    ``messages`` (v0.28): Main and its threads may message each other through
    the engine's peer messaging. ``allow`` (the default since v0.32, PORT-107)
    sends without a card; ``ask`` puts every message the engine sends (to
    another session or to one of its own subagents) behind the person's
    permission card.
    """

    model_config = ConfigDict(extra="forbid")

    max: int = 2
    messages: Literal["ask", "allow"] = "allow"

    @field_validator("max")
    @classmethod
    def _max_in_range(cls, value: int) -> int:
        if not 0 <= value <= THREADS_MAX_CEILING:
            raise ValueError(f"must be 0 to {THREADS_MAX_CEILING}, not {value}")
        return value


class BoardConfig(BaseModel):
    """``[board]`` (v0.36): the Board, every unit of work and the agents on it.

    ``enabled`` false leaves the Board out: the gateway does not offer
    ``board.v1``, keeps no list and sends no board frame, and the app shows
    no trace of it. ``view`` is the view that opens first, ``tasks`` or
    ``agents``; the app remembers the person's own choice after that.
    """

    model_config = ConfigDict(extra="forbid")

    enabled: bool = True
    view: Literal["tasks", "agents"] = "tasks"


class McpConfig(BaseModel):
    """``[mcp]`` (v0.18): MCP servers.

    ``core`` names servers in the agent folder's ``.mcp.json`` that are part of
    the deployment itself; Settings lists them as built in, beside Portico's
    own server, instead of as shipped servers a person may turn off.
    """

    model_config = ConfigDict(extra="forbid")

    core: list[str] = []


class AppsConfig(BaseModel):
    """``[apps]`` (v0.18 §2): MCP Apps, a tool's ``ui://`` page shown in the chat.

    ``enabled`` (default true) starts every engine as an MCP Apps host
    (``CLAUDE_CODE_MCP_APPS_HOST=1``) and offers ``apps.v1``; false keeps
    every tool a plain tool row.
    """

    model_config = ConfigDict(extra="forbid")

    enabled: bool = True


def with_default_spaces(config: Config, state_path: Path) -> Config:
    """v0.14: with no ``[spaces] folder``, the spaces folder is ``<state dir>/spaces``, created if missing.

    A configured folder is returned untouched (``SpacesConfig`` already checked that it exists).
    """
    if config.spaces.folder:
        return config
    folder = Path(state_path) / "spaces"
    folder.mkdir(parents=True, exist_ok=True)
    spaces = config.spaces.model_copy(update={"folder": str(folder.resolve())})
    return config.model_copy(update={"spaces": spaces})


def host_allowed(host: str, act_hosts: list[str]) -> bool:
    """Whether the agent may click and type on ``host``: a local host, or an ``act_hosts`` entry or its subdomain.

    Used by the tests; the app is what enforces it (the gateway only sends
    ``act_hosts`` in ``hello``).
    """
    h = host.lower()
    if h.endswith("."):  # a fully qualified name: "figma.com." is "figma.com"
        h = h[:-1]
    if h in LOCAL_HOSTS:
        return True
    return any(h == e.lower() or h.endswith("." + e.lower()) for e in act_hosts)


class LinksConfig(BaseModel):
    """v0.19 (spec 10): ``[links] sites``, host suffix to the name a link chip shows."""

    model_config = ConfigDict(extra="forbid")

    sites: dict[str, str] = {}


class PersonConfig(BaseModel):
    """v0.23: ``[person] name``, the person's real name for comments, sent in ``hello``.

    Optional: without it the app uses the computer's full user name. A
    deployment's plug-in may fill ``hello.person`` itself (``on_hello``)."""

    model_config = ConfigDict(extra="forbid")

    name: str | None = None


class ElevenLabsConfig(BaseModel):
    """v0.26 (PORT-23): ``[voice.elevenlabs] enabled``, ElevenLabs voices for Read aloud (a Labs item; needs ``read_aloud``).

    Only the switch lives here. The API key is never in config: the app keeps
    it in the macOS Keychain and calls ElevenLabs itself, so the gateway never
    sees the key, the voice or the text (``extra="forbid"`` refuses an
    ``api_key``).
    """

    model_config = ConfigDict(extra="forbid")

    enabled: bool = False


class VoiceConfig(BaseModel):
    """v0.24: ``[voice] read_aloud``, Read aloud on each reply, shown in Settings when true (sent in ``hello``).

    The person's on/off choice stays in the app. False keeps the app's own
    hidden flag, so a machine that already turned it on keeps it.
    """

    model_config = ConfigDict(extra="forbid")

    read_aloud: bool = False
    elevenlabs: ElevenLabsConfig = Field(default_factory=lambda: ElevenLabsConfig())


class SigninKindConfig(BaseModel):
    """v0.25 §4.5 (ruling 9): one sign-in kind's settings (``[signin.aws-sso]``, ``[signin.claude]``); unset keeps the kind's default.

    ``patterns`` are Python regular expressions, searched case-insensitively in
    each piece of a failed turn's error detail. ``check`` is a command that
    exits 0 when the sign-in is current again; ``open`` the command the card's
    Open sign-in page runs (its output's first URL and code show under
    Trouble signing in?). ``title`` and ``body`` word the card.
    """

    model_config = ConfigDict(extra="forbid")

    patterns: list[str] | None = None
    check: str | None = None
    open: str | None = None
    title: str | None = None
    body: str | None = None

    @field_validator("patterns")
    @classmethod
    def _patterns_compile(cls, value: list[str] | None) -> list[str] | None:
        for pattern in value or []:
            try:
                re.compile(pattern, re.IGNORECASE)
            except re.error as e:
                raise ValueError(f"patterns: {pattern!r} is not a regular expression: {e}") from None
        return value

    @field_validator("check", "open", "title", "body")
    @classmethod
    def _blank_is_unset(cls, value: str | None) -> str | None:
        return value if value is not None and value.strip() else None


class AwsSsoSigninConfig(SigninKindConfig):
    """``[signin.aws-sso]``: also ``sso_start_url``, the SSO start URL whose cached token counts (any, unset)."""

    sso_start_url: str | None = None


class SigninConfig(BaseModel):
    """v0.25 §4.5/§4.6: the sign-in kinds a turn can pause on (``[signin.aws-sso]``, ``[signin.claude]``)."""

    model_config = ConfigDict(extra="forbid", populate_by_name=True)

    aws_sso: AwsSsoSigninConfig = Field(default_factory=AwsSsoSigninConfig, alias="aws-sso")
    claude: SigninKindConfig = Field(default_factory=SigninKindConfig)


class Config(BaseModel):
    model_config = ConfigDict(extra="forbid")

    brand: ConfigBrand = ConfigBrand(name="Portico", agent_name="Agent")
    actions: list[Action] = []
    roots: list[Root] = []
    setting_sources: list[str] = ["project"]
    before_first_chat: str | None = None
    on_stop: str | None = None
    # Bounds are checked at load so a typo fails here with the key named,
    # not downstream: a timeout of 0 or less can never elapse, a ring of 0
    # drops every event. A hold of 0 is a choice (deny at once when nobody
    # is attached); a negative one is not.
    command_timeout_seconds: int = Field(default=120, ge=1)
    default_folder: str | None = None
    card_hold_seconds: int = Field(default=600, ge=0)
    history_buffer: int = Field(default=2000, ge=1)
    # Sessions (v0.2): ``single`` shows one live session at a time and
    # renews it; ``multiple`` is the v0.1 list of chats. ``log_prompt`` is
    # the default log step a renewal runs in the ending session, sent as a
    # message (a slash command the folder already has, typically).
    presentation: Presentation = "single"
    log_prompt: str | None = None
    # Plug-ins: module names, imported at start; ``plugin_paths`` are the
    # directories (outside the checkout) put on ``sys.path`` first.
    plugins: list[str] = []
    plugin_paths: list[str] = []
    # v0.3: how a new session's engine decides on tool use (the SDK's
    # ``permission_mode``); ``session.mode`` changes it per session.
    permission_mode: PermissionMode = "auto"
    update: UpdateConfig = UpdateConfig()
    # v0.4: the deployment's services, checked every
    # ``services_interval_seconds`` (at least 5) and shown in the app's
    # services menu.
    services: list[ServiceConfig] = []
    services_interval_seconds: int = Field(default=30, ge=5)
    # v0.8: the deployment's one restart and one status command.
    deployment: DeploymentConfig = DeploymentConfig()
    # v0.27: team knowledge, one command per request.
    team: TeamConfig = TeamConfig()
    # v0.8: a session's title. ``generated`` asks a small model for one
    # after the first turn finishes cleanly (the first line until then, and
    # if the call fails); ``first_line`` makes no extra model call.
    # ``title_model`` overrides the model (default: the provider's small
    # model, by the alias ``haiku``).
    titles: Literal["generated", "first_line"] = "generated"
    title_model: str | None = None
    # v0.10: the agent's system prompt. ``claude_code`` is Claude Code's own
    # (the agent behaves as in a terminal; ``default`` is the same, v0.24);
    # ``custom`` (v0.24) is ``system_prompt_file``'s text as the whole prompt;
    # ``none`` is the SDK's empty prompt, as before v0.10 (legacy).
    # ``system_prompt_append`` is a file added after it, in any mode. Both
    # files are read at each engine start. Portico's own lines always come last.
    system_prompt: Literal["claude_code", "custom", "none"] = "claude_code"
    system_prompt_file: str | None = None
    system_prompt_append: str | None = None
    # v0.11: started from the app, the gateway has launchd's bare PATH. With
    # ``login_shell_path`` it asks the person's login shell for theirs and
    # puts it first, so the engine and its MCP servers find npx, node, uvx
    # and the like. ``false`` keeps the inherited PATH.
    login_shell_path: bool = True
    # v0.30.2: the deployment's own Claude settings file, an absolute path. Each
    # session passes it to the engine (``--settings``) when, at that moment, it
    # is a JSON object (``usable_claude_settings``); it need not exist at load.
    claude_settings: str | None = None
    # v0.11: the Files pane (``[files] hide_session_folder``).
    files: FilesConfig = FilesConfig()
    # v0.11: the deployment's own session numbers (``[sessions] next_number``).
    sessions: SessionsConfig = SessionsConfig()
    # v0.37: what the deployment adds to a capture (``[diagnostics] capture_command``).
    diagnostics: DiagnosticsConfig = DiagnosticsConfig()
    # v0.12: the viewer (``[viewer]``) and spaces (``[spaces]``).
    viewer: ViewerConfig = ViewerConfig()
    spaces: SpacesConfig = SpacesConfig()
    # v0.16: threads beside Main (``[threads] max``).
    threads: ThreadsConfig = ThreadsConfig()
    # v0.36: the Board (``[board] enabled``, ``view``).
    board: BoardConfig = BoardConfig()
    # v0.19: names for the sites a link points at (``[links] sites``).
    links: LinksConfig = LinksConfig()
    # v0.18: MCP servers (``[mcp] core``).
    mcp: McpConfig = McpConfig()
    # v0.18: MCP Apps (``[apps] enabled``).
    apps: AppsConfig = AppsConfig()
    # v0.23: the person's name for comments (``[person] name``).
    person: PersonConfig = PersonConfig()
    # v0.24: voice (``[voice] read_aloud``).
    voice: VoiceConfig = VoiceConfig()
    # v0.25: the sign-ins a turn waits on (``[signin.aws-sso]``, ``[signin.claude]``).
    signin: SigninConfig = Field(default_factory=SigninConfig)

    @field_validator("title_model")
    @classmethod
    def _title_model_blank_is_unset(cls, value: str | None) -> str | None:
        return value.strip() if value is not None and value.strip() else None

    @field_validator("services")
    @classmethod
    def _service_ids_unique(cls, value: list[ServiceConfig]) -> list[ServiceConfig]:
        seen: set[str] = set()
        for service in value:
            if service.id in seen:
                raise ConfigError(f"services: id {service.id!r} is used twice; each service needs its own id")
            seen.add(service.id)
        return value

    @field_validator("brand", mode="before")
    @classmethod
    def _brand_from_protocol_brand(cls, value: Any) -> Any:
        # A plain protocol ``Brand`` (code and tests build one) is taken as its fields.
        if isinstance(value, Brand) and not isinstance(value, ConfigBrand):
            return value.model_dump()
        return value

    @field_validator("setting_sources")
    @classmethod
    def _sources_not_empty(cls, value: list[str]) -> list[str]:
        if not value:
            raise ConfigError(EMPTY_SETTING_SOURCES_MESSAGE)
        return value

    @field_validator("roots")
    @classmethod
    def _roots_absolute(cls, value: list[Root]) -> list[Root]:
        # The gateway is a detached process with no working directory a
        # person could mean: a root is an absolute path, written with a
        # leading ``~`` if they like. The expanded path is what ``hello``
        # carries and what ``files.list`` reads.
        out: list[Root] = []
        for root in value:
            path = Path(root.path).expanduser()
            if not path.is_absolute():
                raise ConfigError(
                    f"roots: {root.name!r} has the relative path {root.path!r}; a root must be an absolute path (~ is expanded)"
                )
            out.append(Root(name=root.name, path=str(path)))
        return out

    @field_validator("system_prompt", mode="before")
    @classmethod
    def _default_is_claude_code(cls, value: Any) -> Any:
        return "claude_code" if value == "default" else value

    @field_validator("system_prompt_append", "system_prompt_file")
    @classmethod
    def _prompt_file_exists(cls, value: str | None, info: ValidationInfo) -> str | None:
        if value is None or not value.strip():
            return None
        path = Path(value.strip()).expanduser()
        if not path.is_absolute():
            raise ConfigError(
                f"{info.field_name}: {value!r} is relative; it must be an absolute path (~ is expanded)"
            )
        if not path.is_file():
            raise ConfigError(f"{info.field_name}: {path} is not a file")
        return str(path)

    @field_validator("claude_settings")
    @classmethod
    def _claude_settings_absolute(cls, value: str | None) -> str | None:
        if value is None:
            return None
        path = Path(value).expanduser()
        if not path.is_absolute():
            raise ConfigError(f"claude_settings: {value!r} is relative; it must be an absolute path (~ is expanded)")
        return str(path)

    @model_validator(mode="after")
    def _custom_has_a_file(self) -> Config:
        if self.system_prompt == "custom" and not self.system_prompt_file:
            raise ConfigError(
                'system_prompt: "custom" needs system_prompt_file, the file with the whole prompt',
                keys=frozenset({"system_prompt"}),
            )
        return self

    @field_validator("plugin_paths")
    @classmethod
    def _plugin_paths_absolute(cls, value: list[str]) -> list[str]:
        out: list[str] = []
        for raw in value:
            path = Path(raw).expanduser()
            if not path.is_absolute():
                raise ConfigError(
                    f"plugin_paths: {raw!r} is relative; a plug-in directory must be an absolute path (~ is expanded)"
                )
            out.append(str(path))
        return out


def usable_claude_settings(path: str | None) -> dict[str, Any] | None:
    """``claude_settings``'s file as it is right now: its JSON object, or ``None`` when it cannot be used.

    Read at every call and never kept, so a file the deployment rewrites is
    seen by the next caller. Unset or missing says nothing. A file that
    cannot be read, or is not a JSON object, is logged at WARNING with its
    path: the engine would stop on it, so the caller goes on without it.
    """
    if path is None:
        return None
    try:
        data: Any = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as e:
        log.warning("claude_settings: %s could not be read (%s); going on without it", path, e)
        return None
    if not isinstance(data, dict):
        log.warning("claude_settings: %s is not a JSON object; going on without it", path)
        return None
    return data


LOCAL_CONFIG_NAME = "config.local.toml"
DEFAULT_SOURCE = "default"


def local_config_path(config_path: Path) -> Path:
    """v0.24: the person's own overrides, beside whichever ``config.toml`` the gateway reads."""
    return Path(config_path).with_name(LOCAL_CONFIG_NAME)


def merge_tables(base: dict[str, Any], local: dict[str, Any]) -> dict[str, Any]:
    """``local`` over ``base``: tables merge key by key, recursively; any other value (arrays too) replaces.

    Neither argument is changed.
    """
    out = dict(base)
    for key, value in local.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = merge_tables(out[key], value)
        else:
            out[key] = value
    return out


def _read_toml(path: Path, label: str) -> dict[str, Any]:
    try:
        return tomllib.loads(path.read_text(encoding="utf-8"))
    except OSError as e:
        raise ConfigError(f"{label}: cannot read: {e}") from e
    except tomllib.TOMLDecodeError as e:
        raise ConfigError(f"{label}: not valid TOML: {e}") from e


@dataclass
class ConfigLayers:
    """v0.24: the deployment's file and the person's local file, as read (each ``{}`` when absent)."""

    base: dict[str, Any]
    local: dict[str, Any]
    base_path: Path
    local_path: Path

    @property
    def base_label(self) -> str:
        return self.base_path.name

    def merged(self) -> dict[str, Any]:
        return merge_tables(self.base, self.local)

    def _has(self, data: dict[str, Any], parts: list[str]) -> bool:
        node: Any = data
        for part in parts:
            if not isinstance(node, dict) or part not in node:
                return False
            node = node[part]
        return True

    def source_of(self, dotted: str) -> str:
        """Where the value at ``dotted`` comes from: ``config.local.toml``, the base file's name, or ``default``.

        The deepest path either file sets wins: ``brand.accent`` set only
        locally is the local file's even when ``[brand]`` is in both.
        """
        return self.source_of_parts([p for p in dotted.split(".") if p])

    def source_of_parts(self, parts: list[str]) -> str:
        """``source_of`` for a key given as its parts (a table key may itself hold dots, like ``a.com``)."""
        for depth in range(len(parts), 0, -1):
            prefix = parts[:depth]
            if self._has(self.local, prefix) and (
                depth == len(parts) or not isinstance(self._get(self.local, prefix), dict)
            ):
                return LOCAL_CONFIG_NAME
            if self._has(self.base, prefix) and (
                depth == len(parts) or not isinstance(self._get(self.base, prefix), dict)
            ):
                return self.base_label
        return DEFAULT_SOURCE

    @staticmethod
    def _get(data: dict[str, Any], parts: list[str]) -> Any:
        node: Any = data
        for part in parts:
            node = node[part]
        return node


def read_config_layers(config_path: Path) -> ConfigLayers:
    """Read ``config.toml`` and the ``config.local.toml`` beside it; a missing file is ``{}``.

    A file that can't be read or isn't TOML is a ``ConfigError``; the local
    file's names it as ``config.local.toml``.
    """
    path = Path(config_path)
    local_path = local_config_path(path)
    base = _read_toml(path, str(path)) if path.exists() else {}
    local = _read_toml(local_path, LOCAL_CONFIG_NAME) if local_path.exists() else {}
    return ConfigLayers(base=base, local=local, base_path=path, local_path=local_path)


def _describe(label: str, e: ValidationError) -> str:
    parts = []
    for err in e.errors():
        loc = ".".join(str(p) for p in err["loc"]) or "<root>"
        parts.append(f"{loc}: {err['msg']}")
    return f"{label}: " + "; ".join(parts)


def _from_local(layers: ConfigLayers | None, errors: Any) -> bool:
    """Whether every located error points at a value the local file set (v0.24 ruling 6)."""
    if layers is None or not layers.local:
        return False
    locs = [".".join(str(p) for p in err["loc"] if not isinstance(p, int)) for err in errors if err.get("loc")]
    return bool(locs) and all(layers.source_of(loc) == LOCAL_CONFIG_NAME for loc in locs)


_spend_said = False


def _validate(path: Path, data: dict[str, Any], layers: ConfigLayers | None = None) -> Config:
    if "spend" in data:
        # v0.30.1: v0.30.0's ``[spend]`` (rates, multiplier, thresholds) is gone; a config that still has it starts.
        global _spend_said
        if not _spend_said:  # once a process: doctor and the commands read the config many times
            _spend_said = True
            log.warning("%s: [spend] is no longer used (the spend figure comes from the deployment's own source); ignored", path)
        data = {key: value for key, value in data.items() if key != "spend"}
    try:
        return Config.model_validate(data)
    except ConfigError:
        raise
    except ValidationError as e:
        local = _from_local(layers, e.errors())
        prefix = f"{LOCAL_CONFIG_NAME}: " if local else ""
        # A ConfigError raised inside a field validator is wrapped by
        # pydantic; surface its exact text rather than the wrapped form,
        # naming the top-level key it was raised for.
        for err in e.errors():
            ctx = err.get("ctx") or {}
            inner = ctx.get("error")
            if isinstance(inner, ConfigError):
                keys = _top_keys([err]) or inner.keys
                if not err.get("loc") and inner.keys:  # a model-level check names its keys itself
                    local = layers is not None and all(layers.source_of(k) == LOCAL_CONFIG_NAME for k in inner.keys)
                    prefix = f"{LOCAL_CONFIG_NAME}: " if local else ""
                raise ConfigError(prefix + str(inner), keys=keys) from None
        label = LOCAL_CONFIG_NAME if local else str(path)
        raise ConfigError(_describe(label, e), keys=_top_keys(e.errors())) from e


def _top_keys(errors: Any) -> frozenset[str]:
    """The top-level config keys pydantic's errors are located under."""
    return frozenset(str(err["loc"][0]) for err in errors if err.get("loc"))


def load_config(path: Path) -> Config:
    """Read ``config.toml`` with the ``config.local.toml`` beside it merged over it (v0.24); missing files mean defaults."""
    layers = read_config_layers(Path(path))
    if not layers.base and not layers.local and not layers.base_path.exists() and not layers.local_path.exists():
        return Config()
    return _validate(Path(path), layers.merged(), layers)


def _now() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def hello_for(
    config: Config,
    epoch: str,
    gateway_version: str,
    plugins: Plugins | None = None,
    config_stale: bool = False,
    layers: ConfigLayers | None = None,
) -> HelloServer:
    """The ``hello`` the gateway sends first on every connection.

    ``can_log`` is true when renewing has a log step to run: ``log_prompt``
    is set or a plug-in provides ``on_renew``. Each plug-in's ``on_hello``
    then sees the result, in list order. ``config_stale`` is the server's
    reading of the config file's modification time; ``can_update`` is
    whether ``[update] run`` is set; ``permission_mode`` is the mode a new
    session starts in; ``commands`` lists ``log`` when the deployment can log;
    ``hide_session_folder`` (v0.11) is ``[files] hide_session_folder``.
    ``capabilities`` (v0.8) adds ``services.restart_all`` when the
    deployment can restart all its services, (v0.11) ``sessions.clear``
    in single presentation, and (v0.16) ``threads.v1`` in single
    presentation with ``[threads] max`` above 0, with ``threads_max`` set to it,
    and (v0.18) ``apps.v1`` when ``[apps] enabled``, and (v0.22) ``spaces.act`` with ``[spaces] act``
    (``messages.deployment.v1`` is always listed: the gateway can send ``deployment.message``).
    ``labs`` (v0.25) lists each built-in Preview feature the config turns on
    (``voice.read_aloud``), its ``source`` read from ``layers`` (``config.toml``
    without them); plug-ins add their own Local items in ``on_hello``.
    """
    can_log = bool(config.log_prompt) or (plugins is not None and plugins.renew is not None)
    capabilities = list(CAPABILITIES)
    if can_restart_all(config, plugins):
        capabilities.append(RESTART_ALL_CAPABILITY)
    if config.update.check and config.update.run:
        capabilities.append(UPDATE_CHECK_CAPABILITY)
    if config.presentation == "single":
        capabilities.append(CLEAR_SESSIONS_CAPABILITY)
        if config.threads.max > 0:
            capabilities.append(THREADS_CAPABILITY)
            capabilities.append(THREADS_NEW_CAPABILITY)
    if config.titles == "generated":
        capabilities.append(RETITLE_CAPABILITY)
    if config.board.enabled:
        capabilities.append(BOARD_CAPABILITY)
        # v0.38: runs outside a conversation, the schedule and the earlier list.
        capabilities.append(BOARD2_CAPABILITY)
    capabilities.append(DIAGNOSTICS_CAPABILITY)
    capabilities.append(MCP_SIGNIN_CAPABILITY)
    if config.apps.enabled:
        capabilities.append(APPS_CAPABILITY)
    if config.spaces.folder:
        capabilities.append(SPACES_CAPABILITY)
        if config.spaces.refresh:
            capabilities.append(SPACES_REFRESH_CAPABILITY)
        if config.spaces.act:
            capabilities.append(SPACES_ACT_CAPABILITY)
    hello = HelloServer(
        ts=_now(),
        gateway_version=gateway_version,
        epoch=epoch,
        brand=config.brand.for_hello(),
        actions=list(config.actions),
        roots=list(config.roots),
        # Portico's own commands the deployment offers (v0.4: ``log`` when it
        # can log; the app turns a typed ``/log`` into ``session.log``).
        commands=["log"] if can_log else [],
        capabilities=capabilities,
        presentation=config.presentation,
        can_log=can_log,
        config_stale=config_stale,
        can_update=bool(config.update.run),
        default_folder=str(Path(config.default_folder).expanduser()) if config.default_folder else None,
        permission_mode=config.permission_mode,
        hide_session_folder=config.files.hide_session_folder,
        lock_folder=config.sessions.lock_folder,
        link_sites=dict(config.links.sites),
        viewer_defaults=ViewerDefaults(**config.viewer.model_dump()),
        threads_max=config.threads.max if THREADS_CAPABILITY in capabilities else None,
        person=Person(name=config.person.name) if config.person.name else None,
        voice=Voice(read_aloud=config.voice.read_aloud),
        labs=_labs(config, layers) or None,
        team=team_hello(config, plugins),
    )
    return plugins.on_hello(hello) if plugins is not None else hello


# v0.26: the config key that turns on ElevenLabs voices.
ELEVENLABS_ENABLED_KEY = "voice.elevenlabs.enabled"


def _labs(config: Config, layers: ConfigLayers | None) -> list[LabItem]:
    """v0.25: the built-in Preview features this config turns on, as Labs items."""
    items: list[LabItem] = []
    if config.voice.read_aloud:
        items.append(
            LabItem(
                key=READ_ALOUD_LAB,
                title="Read aloud",
                detail="A Play button on each reply; replies are read as they arrive while it's on.",
                tag="preview",
                source=layers.source_of(READ_ALOUD_LAB) if layers is not None else "config.toml",
                home="voice",
            )
        )
        # v0.26 (PORT-23): listed only with Read aloud, which it needs; the app draws it inside Read aloud's block.
        if config.voice.elevenlabs.enabled:
            items.append(
                LabItem(
                    key=ELEVENLABS_LAB,
                    title="ElevenLabs voices",
                    detail=(
                        "Read aloud can use an ElevenLabs voice. The app calls ElevenLabs itself, "
                        "with a key kept in this Mac's Keychain."
                    ),
                    tag="preview",
                    source=layers.source_of(ELEVENLABS_ENABLED_KEY) if layers is not None else "config.toml",
                    home="voice",
                )
            )
    return items


def has_team(config: Config, plugins: Plugins | None = None) -> bool:
    """v0.27: whether the deployment has team knowledge: a ``team_check`` hook or ``[team] check``."""
    return bool(config.team.check) or (plugins is not None and "check" in plugins.team)


def team_hello(config: Config, plugins: Plugins | None = None) -> TeamHello | None:
    """``hello.team``, or ``None`` when the deployment has no team knowledge."""
    if not has_team(config, plugins):
        return None
    return TeamHello(label=config.team.label, folder=config.team.folder, intervals=[15, 30, 60])


def can_restart_all(config: Config, plugins: Plugins | None = None) -> bool:
    """Whether Restart all services has something to run: a plug-in's ``restart_services`` or ``[deployment] restart``."""
    return bool(config.deployment.restart) or (plugins is not None and plugins.restart_services is not None)


def config_value(config: Config, dotted: str) -> Any:
    """The value at ``dotted`` (``brand.name``, ``update.run``…), or ``None`` when there is no such key."""
    node: Any = config
    for part in dotted.split("."):
        if isinstance(node, BaseModel):
            if part not in type(node).model_fields:
                return None
            node = getattr(node, part)
        elif isinstance(node, dict):
            node = node.get(part)
        else:
            return None
        if node is None:
            return None
    return node
