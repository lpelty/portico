"""Shared test helpers: a scripted FakeEngine, recording callbacks, state/config factories.

Everything here is model-free. ``FakeEngine`` speaks the ``Engine`` protocol
from ``portico_gateway.engine`` and emits SDK-shaped messages through the
real ``translate`` so the layers above see exactly what the SDK adapter
would produce.
"""

from __future__ import annotations

import asyncio
import os
from collections import deque
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import pytest
from claude_agent_sdk import ResultMessage, UserMessage

from portico_gateway.agents import AgentTracker
from portico_gateway.config import Config
from portico_gateway import server as server_mod
from portico_gateway.engine import (
    ContextReading,
    EngineCallbacks,
    PermissionDecision,
    QuestionDeclined,
    TurnErrors,
    opens_turn,
    peer_message,
    peer_notice,
    translate,
)
from portico_gateway.messages import Action, AgentCommand, Brand, ModelChoice, Root, ServerMessage, TurnFinished, TurnStarted
from portico_gateway.mcp_inventory import CliResult, invalidate_plugin_cache
from portico_gateway.state import StateDir

# --- script items -------------------------------------------------------------


@dataclass
class AskPermission:
    """Mid-turn: the engine asks ``on_permission`` for ``tool``."""

    tool: str
    input: dict[str, Any]
    suggestions: list[dict[str, Any]] = field(default_factory=list)
    tool_use_id: str = "toolu_fake"


@dataclass
class AskQuestion:
    """Mid-turn: the engine asks ``on_question`` (v0.16: with the question tool's ``tool_use_id``)."""

    questions: list[dict[str, Any]]
    tool_use_id: str = ""


@dataclass
class Show:
    """Mid-turn: the engine's ``show_in_viewer`` (or a caught ``open``) asks ``on_show`` (v0.10)."""

    paths: list[str]


@dataclass
class Block:
    """Mid-turn: the engine hangs until ``interrupt()``; then the turn ends.

    A ``stubborn`` block ignores ``interrupt()`` and never ends on its own
    (only ``close()`` ends it): a wedged engine, for the stop watchdog.
    """

    stubborn: bool = False


@dataclass
class Compact:
    """Mid-turn: the engine is about to summarize earlier conversation (its ``PreCompact`` hook fires)."""

    trigger: str = "auto"


@dataclass
class Pause:
    """Mid-turn: the engine waits here until the test sets ``go`` (v0.11); ``reached`` says it got here."""

    go: asyncio.Event = field(default_factory=asyncio.Event)
    reached: asyncio.Event = field(default_factory=asyncio.Event)


def fake_result(
    is_error: bool = False, session_id: str = "fake-session", errors: list[str] | None = None, result: str | None = None
) -> ResultMessage:
    return ResultMessage(
        subtype="error_during_execution" if is_error else "success",
        duration_ms=1,
        duration_api_ms=1,
        is_error=is_error,
        num_turns=1,
        session_id=session_id,
        errors=errors,
        result=result,
    )


# --- fakes --------------------------------------------------------------------


class RecordingCallbacks:
    """An ``EngineCallbacks`` that records everything and answers from presets."""

    def __init__(
        self,
        permission_decision: PermissionDecision = "allow",
        question_answers: dict[str, str | list[str]] | None = None,
    ) -> None:
        self.permission_decision = permission_decision
        self.question_answers = question_answers or {}
        self.events: list[ServerMessage] = []
        self.permissions: list[tuple[str, dict[str, Any], list[dict[str, Any]], str]] = []
        self.questions: list[list[dict[str, Any]]] = []
        self.question_ids: list[str] = []
        self.compactions: list[str] = []
        # v0.10: every ``on_show`` call, and what it answers (``None``: shown).
        self.shown: list[list[str]] = []
        self.show_refusal: str | None = None

    async def on_show(self, paths: list[str]) -> str | None:
        self.shown.append(list(paths))
        return self.show_refusal

    async def on_compacted(self, trigger: str) -> None:
        self.compactions.append(trigger)

    async def on_event(self, event: ServerMessage) -> None:
        self.events.append(event)

    async def on_permission(
        self, tool: str, input: dict[str, Any], suggestions: list[dict[str, Any]], tool_use_id: str
    ) -> PermissionDecision:
        self.permissions.append((tool, input, suggestions, tool_use_id))
        return self.permission_decision

    async def on_question(self, questions: list[dict[str, Any]], tool_use_id: str = "") -> dict[str, str | list[str]]:
        self.questions.append(questions)
        self.question_ids.append(tool_use_id)
        return dict(self.question_answers)


class FakeEngine:
    """Scripted ``Engine``: one script (a list of SDK messages and ask items) per ``send``.

    Records every call in ``calls``; decisions and answers it received in
    ``decisions`` / ``answers``. ``wait_idle()`` awaits the running turn;
    ``wait_blocked()`` returns once a ``Block`` item is reached.
    """

    def __init__(self, chat: int = 0, session_id: str = "fake-session", late_session: bool = False) -> None:
        self.chat = chat
        self.chat_shown: int | None = None
        self.turn = 0
        self.session_id: str | None = None
        self.permission_mode = "default"
        # The deployment's system prompt, as the owner set it before ``start``.
        self.system_prompt: Any = None
        # The slash commands the engine knows; ``None``: it cannot say.
        self.commands: set[str] | None = None
        # v0.11 (item 66): the commands with descriptions ``command_list``
        # answers (``None``: it cannot say); ``command_error`` makes it raise.
        self.command_entries: list[AgentCommand] | None = None
        self.command_error: Exception | None = None
        # Every ``set_permission_mode`` call, in order (not in ``calls``).
        self.mode_changes: list[str] = []
        # v0.15: the model to start on, as the owner set it; what ``models``
        # answers (``None``: it cannot say); every ``set_model`` call, in order
        # (not in ``calls``); the model ``start`` was called with.
        self.model: str | None = None
        self.model_entries: list[ModelChoice] | None = None
        self.model_switches: list[str | None] = []
        self.started_model: str | None = None
        self._session_id = session_id
        # Like the real engine: ``start`` names no session; the id arrives
        # with the first turn's messages.
        self.late_session = late_session
        self.callbacks: EngineCallbacks | None = None
        self.scripts: deque[list[Any]] = deque()
        self.calls: list[tuple[str, Any]] = []
        # v0.36: what ``stop_task`` raises, when a test wants the engine to refuse.
        self.stop_task_error: Exception | None = None
        # The task ids ``stop_task`` refuses, when only some are to fail.
        self.stop_task_refuses: set[str] = set()
        # v0.19: the image blocks each ``send`` / ``inject`` carried, in call order (not in ``calls``).
        self.sent_images: list[list[dict[str, Any]]] = []
        self.decisions: list[PermissionDecision] = []
        self.answers: list[dict[str, str | list[str]] | tuple[str, str]] = []
        # What each ``Show`` item's ``on_show`` answered (``None``: shown).
        self.show_answers: list[str | None] = []
        self.started = False
        self.closed = False
        self._task: asyncio.Task[None] | None = None
        self._interrupted = asyncio.Event()
        self._blocked = asyncio.Event()
        # What ``context_usage`` answers: ``(percent, model)`` and, v0.35, the rest of a
        # ``ContextReading``; ``None`` for unavailable; ``context_error`` makes it raise instead.
        self.context: tuple[Any, ...] | None = None
        # v0.35: whether the last turn wrote the one-hour prompt cache.
        self.one_hour_cache = False
        self.context_error: Exception | None = None
        self.context_reads = 0
        # v0.10: subagents and workflows, as the real engine follows them.
        self.agents = AgentTracker()
        # v0.25: the turn's error detail, attached to its ``turn.finished`` as the real adapter does.
        self.errors = TurnErrors()
        # The last turn a result closed: an ``opens_turn`` message after it
        # begins a turn nobody sent, as in the real adapter.
        self.finished_turn = 0
        # v0.18: what ``start`` was given of the person's MCP servers and plugins.
        self.started_servers: dict[str, dict] = {}
        self.started_plugins: list[str] = []
        # v0.18 (ruling 29): the MCP seam, scripted. ``mcp_status_value`` is what
        # ``mcp_status`` answers; ``toggles`` and ``reconnects`` record calls;
        # ``app_reads`` answers ``mcp_app_read`` by ``(server, uri)`` (an exception
        # value is raised; a missing key raises ``KeyError``); ``app_calls``
        # records ``mcp_app_call`` and ``app_call_result`` is its answer (an
        # exception value is raised). ``apps_capable`` is set by the test.
        self.apps_capable = False
        # Set by the owner from ``[apps] enabled`` before ``start``.
        self.apps_host = False
        # Set by the owner from ``claude_settings`` before ``start``.
        self.claude_settings: str | None = None
        self.mcp_status_value: list[dict[str, Any]] = []
        self.toggles: list[tuple[str, bool]] = []
        self.reconnects: list[str] = []
        self.app_reads: dict[tuple[str, str], dict[str, Any] | Exception] = {}
        self.app_calls: list[tuple[str, dict[str, Any]]] = []
        self.app_call_result: dict[str, Any] | Exception = {"content": []}

    def script(self, *items: Any) -> None:
        self.scripts.append(list(items))

    def slash_commands(self) -> set[str] | None:
        return set(self.commands) if self.commands is not None else None

    def command_list(self) -> list[AgentCommand] | None:
        if self.command_error is not None:
            raise self.command_error
        return list(self.command_entries) if self.command_entries is not None else None

    async def set_permission_mode(self, mode: str) -> None:
        self.mode_changes.append(mode)
        self.permission_mode = mode

    def models(self) -> list[ModelChoice] | None:
        return list(self.model_entries) if self.model_entries is not None else None

    async def set_model(self, value: str | None) -> None:
        self.model_switches.append(value)
        self.model = value

    async def start(
        self,
        folder: Path,
        resume: str | None,
        setting_sources: list[str],
        callbacks: EngineCallbacks,
        *,
        extra_servers: dict[str, dict] | None = None,
        plugin_paths: list[str] | None = None,
    ) -> str:
        self.calls.append(("start", (folder, resume, list(setting_sources))))
        self.started_servers = dict(extra_servers or {})
        self.started_plugins = list(plugin_paths or [])
        self.started_mode = self.permission_mode
        self.started_model = self.model
        self.callbacks = callbacks
        self.started = True
        self.session_id = resume or (None if self.late_session else self._session_id)
        return self.session_id or ""

    async def send(self, text: str, images: list[dict[str, Any]] | None = None) -> None:
        self.calls.append(("send", text))
        self.sent_images.append(list(images or []))
        if self.callbacks is None:
            raise RuntimeError("FakeEngine.send before start")
        self.turn += 1
        self.errors.reset()
        if self.session_id is None:
            self.session_id = self._session_id
        self._interrupted.clear()
        self._blocked.clear()
        items = self.scripts.popleft() if self.scripts else [fake_result(session_id=self.session_id or "fake")]
        self._task = asyncio.create_task(self._run(items))

    async def _run(self, items: list[Any]) -> None:
        assert self.callbacks is not None
        cb = self.callbacks
        for item in items:
            if isinstance(item, AskPermission):
                decision = await cb.on_permission(item.tool, item.input, list(item.suggestions), item.tool_use_id)
                self.decisions.append(decision)
            elif isinstance(item, AskQuestion):
                try:
                    self.answers.append(await cb.on_question(item.questions, item.tool_use_id))
                except QuestionDeclined as e:
                    self.answers.append(("declined", str(e)))
            elif isinstance(item, Compact):
                await cb.on_compacted(item.trigger)
            elif isinstance(item, Show):
                self.show_answers.append(await cb.on_show(item.paths))  # type: ignore[attr-defined]
            elif isinstance(item, Pause):
                item.reached.set()
                await item.go.wait()
            elif isinstance(item, Block):
                self._blocked.set()
                if item.stubborn:
                    await asyncio.Event().wait()
                await self._interrupted.wait()
                for ev in translate(fake_result(session_id=self.session_id or "fake"), self.chat, self.turn, self.agents):
                    if isinstance(ev, TurnFinished):
                        self.finished_turn = ev.turn
                    await cb.on_event(ev)
                return
            else:
                # v0.28: a peer's message begins a turn too, as in the real adapter.
                peer = peer_message(item.content) if isinstance(item, UserMessage) and item.parent_tool_use_id is None else None
                idle = self.turn <= self.finished_turn
                if (0 < self.turn and idle and opens_turn(item)) or (peer is not None and idle):
                    self.turn += 1
                    self.errors.reset()
                    await cb.on_event(TurnStarted(ts="2026-10-29T12:00:00Z", chat=self.chat, turn=self.turn))
                if peer is not None:
                    await cb.on_event(peer_notice(peer, self.chat, "2026-10-29T12:00:00Z", getattr(cb, "peer_label", None)))
                self.errors.note(item)
                for ev in translate(item, self.chat, self.turn, self.agents):
                    if isinstance(ev, TurnFinished):
                        self.finished_turn = ev.turn
                    await cb.on_event(self.errors.attach(ev))

    async def arrive(self, *items: Any) -> None:
        """Messages the engine produces with no ``send`` (v0.28: a peer's message and the reply to it)."""
        await self._run(list(items))

    async def inject(self, text: str, images: list[dict[str, Any]] | None = None) -> None:
        """A message written into the turn in flight (v0.11): recorded; the script goes on as it was."""
        self.calls.append(("inject", text))
        self.sent_images.append(list(images or []))
        if self.callbacks is None:
            raise RuntimeError("FakeEngine.inject before start")

    async def context_usage(self) -> ContextReading | None:
        self.context_reads += 1  # not in ``calls``: tests read ``calls[-1]`` as the last send
        if self.context_error is not None:
            raise self.context_error
        return ContextReading(*self.context) if self.context is not None else None

    def _require_started(self) -> None:
        if not self.started or self.closed:
            raise RuntimeError("engine not started")

    async def mcp_status(self) -> list[dict[str, Any]]:
        self._require_started()
        return [dict(s) for s in self.mcp_status_value]

    async def mcp_toggle(self, name: str, enabled: bool) -> None:
        self._require_started()
        self.toggles.append((name, enabled))

    async def mcp_reconnect(self, name: str) -> None:
        self._require_started()
        self.reconnects.append(name)

    async def mcp_app_read(self, server: str, uri: str) -> dict[str, Any]:
        self._require_started()
        reply = self.app_reads[(server, uri)]
        if isinstance(reply, Exception):
            raise reply
        return reply

    async def mcp_app_call(self, tool: str, arguments: dict[str, Any]) -> dict[str, Any]:
        self._require_started()
        self.app_calls.append((tool, dict(arguments)))
        if isinstance(self.app_call_result, Exception):
            raise self.app_call_result
        return self.app_call_result

    async def interrupt(self) -> None:
        self.calls.append(("interrupt", None))
        self._interrupted.set()

    async def stop_task(self, task_id: str) -> None:
        self.calls.append(("stop_task", task_id))
        if self.stop_task_error is not None:
            raise self.stop_task_error
        if task_id in self.stop_task_refuses:
            raise RuntimeError(f"no such task {task_id}")

    async def close(self) -> None:
        self.calls.append(("close", None))
        self.closed = True
        self._interrupted.set()
        if self._task is not None and not self._task.done():
            self._task.cancel()
            try:
                await self._task
            except (asyncio.CancelledError, Exception):
                pass

    async def wait_idle(self, timeout: float = 5.0) -> None:
        if self._task is not None:
            await asyncio.wait_for(self._task, timeout)

    async def wait_blocked(self, timeout: float = 5.0) -> None:
        await asyncio.wait_for(self._blocked.wait(), timeout)


# --- fixtures -----------------------------------------------------------------


@pytest.fixture
def state_dir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> StateDir:
    """A fresh state directory, also exported as ``PORTICO_HOME``."""
    home = tmp_path / "portico-home"
    monkeypatch.setenv("PORTICO_HOME", str(home))
    return StateDir(home)


def make_config(**overrides: Any) -> Config:
    """A ``Config`` with a visible brand and one action/root unless overridden.

    Tests open several chats side by side, so they run in ``multiple``
    presentation unless they ask for ``single`` (the v0.3 default).
    """
    base: dict[str, Any] = {
        "presentation": "multiple",
        "brand": Brand(name="Portico", agent_name="Agent"),
        "actions": [Action(label="Review", text="/review")],
        "roots": [Root(name="projects", path="/Users/someone/projects")],
    }
    base.update(overrides)
    return Config(**base)


@pytest.fixture
def config() -> Config:
    return make_config()


@pytest.fixture
def fake_engine() -> FakeEngine:
    return FakeEngine()


class FakeCli:
    """``CliRunner`` (v0.18) that never runs the real ``claude``: every command answers ``result``; ``calls`` records them."""

    def __init__(self, result: CliResult | None = None) -> None:
        self.result = result or CliResult(code=0, stdout="[]", stderr="")
        self.calls: list[tuple[list[str], Path, float, str | None]] = []

    async def run(self, args: list[str], *, cwd: Path, timeout: float, stdin_text: str | None = None, terminal: bool = False) -> CliResult:
        self.calls.append((list(args), Path(cwd), timeout, stdin_text))
        return self.result


@pytest.fixture(autouse=True)
def _no_real_claude_config(tmp_path_factory: pytest.TempPathFactory, monkeypatch: pytest.MonkeyPatch) -> None:
    """v0.18: no test reads the person's ``~/.claude.json`` or runs the real ``claude`` CLI.

    ``CLAUDE_CONFIG_DIR`` points at an empty throwaway folder, always (with
    ``PORTICO_LIVE=1`` too: the live checks run the gateway as a subprocess
    and set their own), the server's default CLI runner is ``FakeCli``, and
    the plugin cache starts empty.
    """
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path_factory.mktemp("claude-config")))
    monkeypatch.setattr(server_mod, "SubprocessCli", FakeCli)
    invalidate_plugin_cache()


@pytest.fixture(autouse=True)
def _home_env_restored() -> Iterator[None]:
    """``portico-gateway run`` exports its folder (v0.17); a test that runs ``main(["run", ...])`` must not leak it."""
    saved = {name: os.environ.get(name) for name in ("PORTICO_HOME", "PORTICO_HOME_SOURCE")}
    yield
    for name, value in saved.items():
        if value is None:
            os.environ.pop(name, None)
        else:
            os.environ[name] = value
