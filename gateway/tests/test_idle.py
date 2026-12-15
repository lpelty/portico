"""v0.35: long conversations summarized while idle, the switch for it, and since when there is work."""

from __future__ import annotations

import json
import os
import time
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from claude_agent_sdk import SessionMessage, TaskStartedMessage
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway import engine as engine_mod
from portico_gateway import idle
from portico_gateway.chats import ChatRegistry
from portico_gateway.engine import history_events, read_history
from portico_gateway.messages import (
    ChatNotice,
    ModelSet,
    IDLE_CAPABILITY, QUEUE_CAPABILITY, ChatCompacted, ChatQueued, ChatState, ContextUsage, HelloClient, IdleSettings,
    IdleState, MessageSend, ServicesStatus, SessionLog, SessionLogged, SessionRenew, SessionRenewed, TurnFinished,
    TurnStarted, UserText, dump,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import ChatRecord, Index, StateDir
from tests.conftest import Block, Compact, FakeEngine, fake_result
from tests.test_server import ws_url
from tests.test_sessions import drain, start_server
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

TS = "2026-12-15T12:00:00Z"
LONG = (30.0, "m", 36.7, 300_000, True)


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "demo"
    path.mkdir()
    return path


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """The person's Claude folder, never the real one."""
    path = tmp_path / "claude-home"
    path.mkdir()
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(path))
    monkeypatch.delenv(idle.MIN_TOKENS_ENV, raising=False)
    return path


@pytest.fixture
async def server(state_dir: StateDir, factory: EngineFactory, home: Path) -> AsyncIterator[GatewayServer]:
    srv = await start_server(state_dir, factory, log_prompt="Log it")
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach_idle(server: GatewayServer) -> tuple[ClientConnection, IdleState]:
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.35.0", capabilities=[IDLE_CAPABILITY, QUEUE_CAPABILITY])))
    state = (await recv_until(conn, IdleState))[-1]
    await recv_until(conn, ServicesStatus)
    assert isinstance(state, IdleState)
    return conn, state


async def a_long_chat(server: GatewayServer, conn: ClientConnection, factory: EngineFactory, folder: Path) -> tuple[int, FakeEngine]:
    """A chat that has had one turn, with a long conversation in the one-hour cache."""
    number = await new_chat(conn, folder)
    engine = factory.last
    engine.context, engine.one_hour_cache = LONG, True
    await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
    await recv_until(conn, ContextUsage)
    return number, engine


def sends(engine: FakeEngine) -> list[str]:
    return [text for kind, text in engine.calls if kind == "send"]


# --- the switch's file ---------------------------------------------------------------


def test_the_switch_goes_into_the_deployments_file_and_leaves_the_rest(tmp_path: Path) -> None:
    real = tmp_path / "override.json"
    real.write_text('{"env": {"A": "é"}, "idleCompaction": true, "permissions": {"deny": ["X"]}}')
    real.chmod(0o640)
    link = tmp_path / "link.json"
    link.symlink_to(real)
    assert idle.switch_file(str(link), {}) == link
    idle.write_switch(link, False)
    assert json.loads(real.read_text()) == {"env": {"A": "é"}, "idleCompaction": False, "permissions": {"deny": ["X"]}}
    assert link.is_symlink() and real.stat().st_mode & 0o777 == 0o640
    assert sorted(p.name for p in tmp_path.iterdir()) == ["link.json", "override.json"], "nothing left behind"


def test_a_missing_file_is_made_and_a_broken_one_is_left_alone(tmp_path: Path) -> None:
    path = tmp_path / "settings.json"
    idle.write_switch(path, False)
    assert json.loads(path.read_text()) == {"idleCompaction": False}
    for broken in ("{not json", "[1]"):
        path.write_text(broken)
        with pytest.raises(idle.NotSaved):
            idle.write_switch(path, True)
        assert path.read_text() == broken
    with pytest.raises(idle.NotSaved):
        idle.write_switch(tmp_path / "no-such-folder" / "settings.json", True)


def test_the_setting_resolves_as_claude_code_does(tmp_path: Path, home: Path) -> None:
    override, project = tmp_path / "override.json", tmp_path / "p"
    (project / ".claude").mkdir(parents=True)
    files = idle.setting_files(str(override), os.environ, project)
    assert idle.is_on(files), "on when nothing says"
    (home / "settings.json").write_text('{"idleCompaction": false}')
    assert not idle.is_on(files)
    (project / ".claude" / "settings.json").write_text('{"idleCompaction": true}')
    assert idle.is_on(files)
    (project / ".claude" / "settings.local.json").write_text('{"idleCompaction": false}')
    assert not idle.is_on(files)
    override.write_text('{"idleCompaction": true}')
    assert idle.is_on(files), "the deployment's file wins"


def test_due_between_54_minutes_and_the_hour() -> None:
    assert not idle.is_due(1e6, None)
    assert [idle.is_due(1e6 + m * 60, 1e6) for m in (0, 53, 54, 59, 60, 600)] == [False, False, True, True, False, False]
    assert idle.min_tokens({}) == 200_000 and idle.min_tokens({idle.MIN_TOKENS_ENV: "5"}) == 5
    assert idle.min_tokens({idle.MIN_TOKENS_ENV: "x"}) == 200_000


async def test_the_app_hears_the_switch_and_sets_it(server: GatewayServer, home: Path) -> None:
    conn, first = await attach_idle(server)
    try:
        assert first.enabled is True and first.problem is None
        await conn.send(dump(IdleSettings(ts=TS, id="r1", enabled=False)))
        state = await recv(conn)
        assert isinstance(state, IdleState) and (state.id, state.enabled, state.problem) == ("r1", False, None)
        assert json.loads((home / "settings.json").read_text()) == {"idleCompaction": False}

        # Turned on again in a terminal: the app hears it at the next look.
        (home / "settings.json").write_text('{"idleCompaction": true}')
        await server.idle_check(time.time())
        state = await recv(conn)
        assert isinstance(state, IdleState) and state.enabled is True

        (home / "settings.json").write_text("{broken")
        await conn.send(dump(IdleSettings(ts=TS, id="r2", enabled=False)))
        state = await recv(conn)
        assert isinstance(state, IdleState) and state.enabled is True and state.problem and "not valid JSON" in state.problem
        assert (home / "settings.json").read_text() == "{broken"
    finally:
        await conn.close()


# --- the summary -----------------------------------------------------------------------


async def test_an_idle_conversation_is_summarized_once_with_only_its_line(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        chat = server.registry.get(number)
        before = (chat.last_reply, chat.work_since)
        await server.idle_check(time.time() + 50 * 60)
        assert sends(engine) == ["go"], "not yet"
        engine.script(Compact("manual"), fake_result())
        engine.context = (3.0, "m", 36.7, 30_000, True)
        await server.idle_check(time.time() + 55 * 60)
        got = await recv_until(conn, ContextUsage)
        assert sends(engine) == ["go", "/compact"]
        assert [m.trigger for m in got if isinstance(m, ChatCompacted)] == ["idle"]
        assert not [m for m in got if isinstance(m, (TurnStarted, TurnFinished, UserText, ChatState))]
        assert chat.compactions == 1 and state_dir.load_index().chats[0].compactions == 1
        assert (chat.last_reply, chat.work_since) == before, "not a reply, not work for the log"
        await server.idle_check(time.time() + 56 * 60)
        assert sends(engine) == ["go", "/compact"], "once for this idle spell"

        # The next message is an ordinary turn, and starts the clock again.
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="back")))
        assert (await recv_until(conn, TurnFinished))[-1].outcome == "done"  # type: ignore[union-attr]
        assert chat.idle_since is not None
    finally:
        await conn.close()


@pytest.mark.parametrize("why", ["short", "five-minute cache", "auto-compact off", "switch off", "too late", "background work"])
async def test_what_is_left_alone(why: str, server: GatewayServer, factory: EngineFactory, folder: Path, home: Path) -> None:
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        chat, minutes = server.registry.get(number), 55
        if why == "short":
            chat.context_tokens = 199_999
        elif why == "five-minute cache":
            engine.one_hour_cache = False
        elif why == "auto-compact off":
            chat.auto_compact = False
        elif why == "switch off":
            (folder / ".claude").mkdir()
            (folder / ".claude" / "settings.json").write_text('{"idleCompaction": false}')
        elif why == "too late":
            minutes = 61
        else:
            engine.agents.translate(
                TaskStartedMessage(
                    subtype="task_started", data={}, task_id="t1", description="d", uuid="u", session_id="s",
                    tool_use_id="tu1", task_type="local_agent",
                ), number, 1, TS,
            )
            assert engine.agents.any_open()
        await server.idle_check(time.time() + minutes * 60)
        assert sends(engine) == ["go"]
    finally:
        await conn.close()


async def test_a_message_meanwhile_waits_and_then_goes(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        engine.script(Compact("manual"), Block())
        await server.idle_check(time.time() + 55 * 60)
        await engine.wait_blocked()
        await conn.send(dump(MessageSend(ts=TS, chat=number, id="m1", text="I'm back")))
        await recv_until(conn, ChatQueued)
        engine._interrupted.set()  # the summary ends
        got = await recv_until(conn, TurnFinished)
        assert [m.text for m in got if isinstance(m, UserText)] == ["I'm back"]
        assert [m.trigger for m in got if isinstance(m, ChatCompacted)] == ["idle"]
        assert sends(engine) == ["go", "/compact", "I'm back"]
    finally:
        await conn.close()


async def test_log_and_new_wait_for_the_summary(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        engine.script(Compact("manual"), Block())
        await server.idle_check(time.time() + 55 * 60)
        await engine.wait_blocked()
        await conn.send(dump(SessionLog(ts=TS, chat=number, id="l1")))
        await drain(conn)
        assert sends(engine) == ["go", "/compact"], "the log step waits"
        engine._interrupted.set()
        logged = (await recv_until(conn, SessionLogged))[-1]
        assert logged.chat.logged_at is not None  # type: ignore[union-attr]
        assert sends(engine) == ["go", "/compact", "Log it"]
    finally:
        await conn.close()


async def test_new_without_a_log_ends_the_session_under_a_summary(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        engine.script(Compact("manual"), Block())
        await server.idle_check(time.time() + 55 * 60)
        await engine.wait_blocked()
        await conn.send(dump(SessionRenew(ts=TS, chat=number, id="n1", log=False)))
        got = await recv_until(conn, SessionRenewed)
        assert engine.closed and not [m for m in got if isinstance(m, TurnFinished)]
    finally:
        await conn.close()


async def test_a_failed_summary_shows_nothing(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        engine.script(Compact("manual"), fake_result(is_error=True))
        await server.idle_check(time.time() + 55 * 60)
        await engine.wait_idle()
        got = await drain(conn)
        assert not [m for m in got if isinstance(m, (ChatCompacted, TurnFinished, ChatState))]
        assert server.registry.get(number).compactions == 0 and number not in server._runs
    finally:
        await conn.close()


async def test_a_summary_that_hangs_is_stopped(
    server: GatewayServer, factory: EngineFactory, folder: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(idle, "RUN_SECONDS", 0.05)
    monkeypatch.setattr("portico_gateway.server.STOP_GRACE_SECONDS", 0.05)
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        engine.script(Block(stubborn=True))
        await server.idle_check(time.time() + 55 * 60)
        got = await drain(conn)
        assert number not in server._runs and engine.closed
        assert not [m for m in got if isinstance(m, (ChatCompacted, TurnFinished, ChatState))]
    finally:
        await conn.close()


# --- since when there is work ---------------------------------------------------------------


async def test_work_since_is_the_first_reply_after_the_log(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach_idle(server)
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        assert chat.summary().work_since is None
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="one")))
        await recv_until(conn, TurnFinished)
        idle_state = await recv(conn)
        assert isinstance(idle_state, ChatState) and idle_state.work_since == chat.last_reply
        chat.work_since = "2026-12-14T09:00:00Z"
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="two")))
        await recv_until(conn, TurnFinished)
        assert chat.work_since == "2026-12-14T09:00:00Z", "the earliest, not the latest"
        assert chat.record().work_since == "2026-12-14T09:00:00Z"
        await recv(conn)
        await conn.send(dump(SessionLog(ts=TS, chat=number, id="l")))
        logged = (await recv_until(conn, SessionLogged))[-1]
        assert logged.chat.work_since is None  # type: ignore[union-attr]
    finally:
        await conn.close()


def test_an_older_index_keeps_its_work_and_drops_its_percent(state_dir: StateDir) -> None:
    base = {"folder": "/tmp", "state": "idle", "created": "2026-12-10T09:00:00Z", "context_percent": 90.0}
    index = Index(chats=[
        ChatRecord(chat=1, **base, work_since_log=True, last_reply="2026-12-11T09:00:00Z"),
        ChatRecord(chat=2, **base, work_since_log=False, last_reply="2026-12-11T09:00:00Z"),
        ChatRecord(chat=3, **base, context_whole=True, context_compact_percent=96.7),
    ], next_chat=4)
    one, two, three = ChatRegistry(index=index, state=state_dir, history_buffer=100).summaries()
    assert (one.work_since, one.context_percent) == ("2026-12-11T09:00:00Z", None)
    assert two.work_since is None
    assert (three.context_percent, three.context_compact_percent) == (90.0, 96.7)


async def test_the_model_can_be_changed_under_a_summary(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    """The app shows the chat idle, so nothing there says to wait for a reply."""
    conn, _ = await attach_idle(server)
    try:
        number, engine = await a_long_chat(server, conn, factory, folder)
        engine.script(Compact("manual"), Block())
        await server.idle_check(time.time() + 55 * 60)
        await engine.wait_blocked()
        await conn.send(dump(ModelSet(ts=TS, chat=number, value="haiku", id="m1")))
        assert (await recv_until(conn, ChatNotice))[-1].text == "Model: haiku"  # type: ignore[union-attr]
        assert engine.model == "haiku"
    finally:
        await conn.close()


def test_a_replay_draws_the_line_for_a_marked_summary_only(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """The transcript as Claude Code 2.1.310 leaves it after ``/compact``: the summary is marked
    ``isCompactSummary``. The same words without the mark are the person's, pasted."""
    words = "This session is being continued from a previous conversation that ran out of context. The summary below: colours."
    texts = [
        words,
        "<command-name>/compact</command-name>\n            <command-message>compact</command-message>",
        "<local-command-stdout>Compacted </local-command-stdout>",
        words,
    ]
    session = "11111111-2222-4333-8444-555555555555"
    lines = [
        {"type": "user", "uuid": f"u{i}", "parentUuid": f"u{i - 1}" if i else None, "sessionId": session,
         "timestamp": TS, "message": {"role": "user", "content": text}}
        for i, text in enumerate(texts)
    ]
    lines[0]["isCompactSummary"] = True
    path = tmp_path / f"{session}.jsonl"
    path.write_text("".join(json.dumps(line) + "\n" for line in lines), encoding="utf-8")
    monkeypatch.setattr(engine_mod, "_session_file", lambda *_: path)
    monkeypatch.setattr(engine_mod, "get_session_messages", lambda *_, **__: [
        SessionMessage(type="user", uuid=line["uuid"], session_id=session, message=line["message"]) for line in lines
    ])
    events = history_events(read_history(session, tmp_path), chat=1)
    assert [e.type for e in events] == ["chat.compacted", "turn.started", "user.text", "turn.finished"]
    assert [e.text for e in events if isinstance(e, UserText)] == [words]
