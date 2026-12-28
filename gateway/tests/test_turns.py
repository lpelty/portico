"""Task 7: turns — chat.new, message.send streaming with seq, turn.stop, chat.stop, attachments, chat.open replay.

A real ``websockets`` client against the server on an ephemeral port; the
engine behind every chat is the scripted ``FakeEngine`` from ``conftest``,
so nothing here touches a model.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import pytest
from claude_agent_sdk import AssistantMessage, StreamEvent, TextBlock, ToolResultBlock, ToolUseBlock, UserMessage
from websockets.asyncio.client import ClientConnection

from portico_gateway import __version__
from portico_gateway.chats import ChatRegistry
from portico_gateway.config import Config
from portico_gateway.engine import EngineCallbacks
from portico_gateway.messages import (
    ChatAlias,
    ChatHistory,
    ChatList,
    ChatLive,
    ChatNew,
    ChatOpen,
    ChatRemove,
    ChatState,
    ChatStop,
    Error,
    MessageSend,
    ServerMessage,
    SessionLog,
    SessionLogged,
    TextDelta,
    ToolFinished,
    ToolStarted,
    TurnFinished,
    TurnStarted,
    TurnStop,
    UserText,
    dump,
    parse_server,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.conftest import Block, FakeEngine, fake_result, make_config
from tests.test_server import attach

TS = "2026-10-27T12:00:00Z"


# --- fixtures -----------------------------------------------------------------


class EngineFactory:
    """Hands out ``FakeEngine``s and remembers them in creation order."""

    def __init__(self, late_session: bool = False) -> None:
        self.engines: list[FakeEngine] = []
        self.late_session = late_session

    def __call__(self) -> FakeEngine:
        engine = FakeEngine(late_session=self.late_session)
        self.engines.append(engine)
        return engine

    @property
    def last(self) -> FakeEngine:
        assert self.engines, "no engine was created"
        return self.engines[-1]


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
async def server(state_dir: StateDir, factory: EngineFactory) -> AsyncIterator[GatewayServer]:
    config: Config = make_config(setting_sources=["project"])
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=config.history_buffer)
    srv = GatewayServer(config=config, state=state_dir, registry=registry, engine_factory=factory, version=__version__)
    await srv.serve(0)
    try:
        yield srv
    finally:
        await srv.shutdown()


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "demo"
    path.mkdir()
    return path


async def recv(conn: ClientConnection, timeout: float = 5.0) -> ServerMessage:
    return parse_server(await asyncio.wait_for(conn.recv(), timeout))


async def recv_until(conn: ClientConnection, kind: type, timeout: float = 5.0) -> list[ServerMessage]:
    """Every frame up to and including the first of ``kind``."""
    got: list[ServerMessage] = []
    while True:
        msg = await recv(conn, timeout)
        got.append(msg)
        if isinstance(msg, kind):
            return got


async def new_chat(conn: ClientConnection, folder: Path, id: str = "req-new") -> int:
    """``chat.new`` and the ``chat.state idle`` + ``chat.list`` replies; returns the number."""
    await conn.send(dump(ChatNew(ts=TS, id=id, folder=str(folder))))
    state = await recv(conn)
    assert isinstance(state, ChatState), state
    assert state.state == "idle"
    assert state.id == id
    listing = await recv(conn)
    assert isinstance(listing, ChatList), listing
    assert state.chat in [c.chat for c in listing.chats]
    return state.chat


def text_delta(text: str) -> StreamEvent:
    return StreamEvent(
        uuid="u1",
        session_id="fake-session",
        event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}},
    )


def tool_use(tool_use_id: str, tool: str, input: dict) -> AssistantMessage:
    return AssistantMessage(content=[ToolUseBlock(id=tool_use_id, name=tool, input=input)], model="fake")


def tool_result(tool_use_id: str, content: str, is_error: bool = False) -> UserMessage:
    return UserMessage(content=[ToolResultBlock(tool_use_id=tool_use_id, content=content, is_error=is_error)])


# --- chat.new -----------------------------------------------------------------


async def test_new_chat_starts_engine_in_folder_with_project_setting_sources(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        assert number == 1

        engine = factory.last
        assert engine.started
        assert engine.chat == 1
        assert engine.calls[0] == ("start", (folder, None, ["project"]))

        chat = server.registry.get(1)
        assert chat.engine is engine
        assert chat.folder == folder
        assert chat.state == "idle"
        assert chat.session_id == "fake-session"

        # Persisted at once: the index on disk knows the chat and its session.
        records = state_dir.load_index().chats
        assert [(r.chat, r.folder, r.session_id) for r in records] == [(1, str(folder), "fake-session")]
    finally:
        await conn.close()


async def test_session_id_learned_after_start_is_persisted(state_dir: StateDir, folder: Path) -> None:
    # The real engine names its session with the first turn, not at start:
    # the chat must learn it then, keep it in the index, and resume with it.
    factory = EngineFactory(late_session=True)
    config: Config = make_config(setting_sources=["project"])
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=config.history_buffer)
    srv = GatewayServer(config=config, state=state_dir, registry=registry, engine_factory=factory, version=__version__)
    await srv.serve(0)
    conn = await attach(srv)
    try:
        number = await new_chat(conn, folder)
        chat = srv.registry.get(number)
        assert chat.session_id is None, "start named no session"
        assert state_dir.load_index().chats[0].session_id is None

        engine = factory.last
        engine._session_id = "real-session-abc"
        engine.script(text_delta("hi"), fake_result(session_id="real-session-abc"))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, TurnFinished)
        await recv(conn)  # idle

        assert chat.session_id == "real-session-abc"
        assert state_dir.load_index().chats[0].session_id == "real-session-abc"

        # After chat.stop the next send starts a fresh engine on the learned session.
        await conn.send(dump(ChatStop(ts=TS, chat=number)))
        await recv_until(conn, ChatState)
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="back")))
        await recv_until(conn, TurnFinished)
        assert factory.last is not engine
        assert factory.last.calls[0] == ("start", (folder, "real-session-abc", ["project"]))
    finally:
        await conn.close()
        await srv.shutdown()


async def test_new_chat_refuses_a_folder_that_is_not_a_directory(
    server: GatewayServer, factory: EngineFactory, tmp_path: Path
) -> None:
    conn = await attach(server)
    try:
        await conn.send(dump(ChatNew(ts=TS, id="req-bad", folder=str(tmp_path / "nope"))))
        err = await recv(conn)
        assert isinstance(err, Error)
        assert err.code == "chat.folder_invalid"
        assert err.id == "req-bad"
        assert factory.engines == []
        assert len(server.registry) == 0
    finally:
        await conn.close()


# --- message.send -------------------------------------------------------------


async def test_send_streams_text_and_tool_events_with_seq(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(
            text_delta("Hello"),
            tool_use("toolu_1", "Read", {"file_path": str(folder / "a.md")}),
            tool_result("toolu_1", "read 3 lines"),
            text_delta(" world"),
            fake_result(),
        )

        await conn.send(dump(MessageSend(ts=TS, chat=number, id="req-send", text="hi")))
        frames = await recv_until(conn, TurnFinished)
        # One more frame: the chat goes back to idle after the turn.
        idle = await recv(conn)

        assert engine.calls[-1] == ("send", "hi")
        kinds = [type(m) for m in frames]
        assert kinds == [TurnStarted, UserText, ChatState, TextDelta, ToolStarted, ToolFinished, TextDelta, TurnFinished]

        started, said, working, d1, t_on, t_off, d2, finished = frames
        assert isinstance(started, TurnStarted) and started.turn == 1 and started.chat == number
        assert isinstance(said, UserText) and said.text == "hi" and said.turn == 1
        assert isinstance(working, ChatState) and working.state == "working"
        assert isinstance(d1, TextDelta) and d1.text == "Hello" and d1.turn == 1
        assert isinstance(t_on, ToolStarted) and t_on.tool == "Read" and t_on.summary == str(folder / "a.md")
        assert isinstance(t_off, ToolFinished) and t_off.ok and t_off.tool_use_id == "toolu_1"
        assert isinstance(d2, TextDelta) and d2.text == " world"
        assert isinstance(finished, TurnFinished) and finished.outcome == "done" and finished.turn == 1
        assert isinstance(idle, ChatState) and idle.state == "idle"

        # Every chat-scoped event is stamped with a gapless seq, starting after chat.new's idle (seq 1).
        seqs = [m.seq for m in [*frames, idle]]
        assert seqs == list(range(2, 2 + len(seqs)))

        chat = server.registry.get(number)
        assert chat.state == "idle" and chat.turn == 1 and chat.seq == seqs[-1]
        assert [m.seq for m in chat.ring] == list(range(1, chat.seq + 1))
    finally:
        await conn.close()


async def test_send_while_working_is_busy_error(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(Block())

        await conn.send(dump(MessageSend(ts=TS, chat=number, text="first")))
        await recv_until(conn, ChatState)  # turn.started, chat.state working
        await engine.wait_blocked()

        await conn.send(dump(MessageSend(ts=TS, chat=number, id="req-2", text="second")))
        err = await recv(conn)
        assert isinstance(err, Error)
        assert err.code == "chat.busy"
        assert err.chat == number and err.id == "req-2"
        assert [c for c in engine.calls if c[0] == "send"] == [("send", "first")]

        # The busy refusal is a reply, not history: nothing landed in the ring.
        assert not any(isinstance(m, Error) for m in server.registry.get(number).ring)

        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        await recv_until(conn, TurnFinished)
    finally:
        await conn.close()


async def test_send_to_unknown_chat_is_error(server: GatewayServer) -> None:
    conn = await attach(server)
    try:
        await conn.send(dump(MessageSend(ts=TS, chat=9, id="req-x", text="hi")))
        err = await recv(conn)
        assert isinstance(err, Error)
        assert err.code == "chat.unknown" and err.chat == 9 and err.id == "req-x"
    finally:
        await conn.close()


# --- turn.stop / chat.stop ----------------------------------------------------


async def test_turn_stop_interrupts_and_finishes_stopped(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(text_delta("thinking"), Block())

        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, TextDelta)
        await engine.wait_blocked()

        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        frames = await recv_until(conn, TurnFinished)
        idle = await recv(conn)

        assert ("interrupt", None) in engine.calls
        finished = frames[-1]
        assert isinstance(finished, TurnFinished)
        assert finished.outcome == "stopped" and finished.turn == 1
        assert isinstance(idle, ChatState) and idle.state == "idle"

        # The engine is still there: the next send goes to the same engine as turn 2.
        engine.script(fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="again")))
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[0], TurnStarted) and frames[0].turn == 2
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "done"
        assert not engine.closed
    finally:
        await conn.close()


async def test_turn_stop_when_idle_is_harmless(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        await conn.send(dump(ChatAlias(ts=TS, chat=number, alias="ping")))
        # Nothing but the alias's chat.list comes back: no error, no turn.finished.
        listing = await recv(conn)
        assert isinstance(listing, ChatList)
        assert factory.last.calls[-1][0] == "start"
    finally:
        await conn.close()


async def test_chat_stop_closes_engine_and_state_stopped(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(Block())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, ChatState)
        await engine.wait_blocked()

        await conn.send(dump(ChatStop(ts=TS, chat=number)))
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "stopped"
        stopped = await recv(conn)
        assert isinstance(stopped, ChatState) and stopped.state == "stopped"

        assert engine.closed
        chat = server.registry.get(number)
        assert chat.engine is None and chat.state == "stopped"
        assert state_dir.load_index().chats[0].state == "stopped"

        # A send after stop starts a fresh engine on the same session and the chat comes back idle.
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="back")))
        frames = await recv_until(conn, TurnFinished)
        assert factory.last is not engine
        assert factory.last.calls[0] == ("start", (folder, "fake-session", ["project"]))
        assert isinstance(frames[0], TurnStarted) and frames[0].turn == 2
        kinds = [type(m) for m in frames]
        assert kinds == [TurnStarted, UserText, ChatState, TurnFinished]
    finally:
        await conn.close()


# --- attachments --------------------------------------------------------------


async def test_attachment_appended_in_exact_form(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    one = folder / "notes.md"
    two = folder / "data.csv"
    one.write_text("a")
    two.write_text("b")
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        await conn.send(
            dump(MessageSend(ts=TS, chat=number, text="Summarise these.", attachments=[str(one), str(two)]))
        )
        await recv_until(conn, TurnFinished)
        assert factory.last.calls[-1] == ("send", f"Summarise these.\n\nAttached files:\n- {one}\n- {two}")
    finally:
        await conn.close()


async def test_send_without_attachments_is_unchanged(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="plain")))
        await recv_until(conn, TurnFinished)
        assert factory.last.calls[-1] == ("send", "plain")
    finally:
        await conn.close()


async def test_send_with_missing_attachment_is_refused(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    present = folder / "here.md"
    present.write_text("x")
    missing = folder / "gone.md"
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last

        await conn.send(dump(MessageSend(ts=TS, chat=number, id="req-a", text="hi", attachments=[str(present), str(missing)])))
        err = await recv(conn)
        assert isinstance(err, Error)
        assert err.code == "attachment.missing" and err.id == "req-a" and err.chat == number
        assert str(missing) in err.message

        # A directory is not an attachment either.
        await conn.send(dump(MessageSend(ts=TS, chat=number, id="req-b", text="hi", attachments=[str(folder)])))
        err = await recv(conn)
        assert isinstance(err, Error)
        assert err.code == "attachment.missing" and err.id == "req-b"

        # Nothing reached the engine, no turn started, the chat is still idle.
        assert [c for c in engine.calls if c[0] == "send"] == []
        chat = server.registry.get(number)
        assert chat.state == "idle" and chat.turn == 0
        assert not any(isinstance(m, TurnStarted) for m in chat.ring)
    finally:
        await conn.close()


# --- chat.open ----------------------------------------------------------------


async def test_chat_open_since_replays_ring_then_live(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(text_delta("one"), text_delta("two"), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, TurnFinished)
        idle = await recv(conn)
        assert isinstance(idle, ChatState)
        last_seq = idle.seq
        assert last_seq is not None

        # From the beginning: every stamped event, in order, with its original seq.
        await conn.send(dump(ChatOpen(ts=TS, chat=number, id="req-open")))
        history = await recv(conn)
        assert isinstance(history, ChatHistory)
        assert history.id == "req-open" and not history.truncated
        assert [m.seq for m in history.events] == list(range(1, last_seq + 1))
        assert [type(m) for m in history.events] == [
            ChatState, TurnStarted, UserText, ChatState, TextDelta, TextDelta, TurnFinished, ChatState
        ]
        live = await recv(conn)
        assert isinstance(live, ChatLive)
        assert isinstance(await recv(conn), ChatState)  # v0.3: state and mode after live
        assert live.chat == number and live.seq == last_seq and live.id == "req-open"

        # Since the turn.started (seq 2): only what came after it.
        await conn.send(dump(ChatOpen(ts=TS, chat=number, since=2)))
        history = await recv(conn)
        assert isinstance(history, ChatHistory)
        assert [m.seq for m in history.events] == list(range(3, last_seq + 1))
        live = await recv(conn)
        assert isinstance(live, ChatLive) and live.seq == last_seq
        assert isinstance(await recv(conn), ChatState)  # v0.3: state and mode after live

        # Up to date: empty history, still followed by live.
        await conn.send(dump(ChatOpen(ts=TS, chat=number, since=last_seq)))
        history = await recv(conn)
        assert isinstance(history, ChatHistory) and history.events == []
        assert isinstance(await recv(conn), ChatLive)
        assert isinstance(await recv(conn), ChatState)  # v0.3: state and mode after live

        # chat.open neither stamps nor advances the sequence.
        assert server.registry.get(number).seq == last_seq
    finally:
        await conn.close()


async def test_same_launch_replay_carries_user_text(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    # Quit the app, reopen, pick the chat: the ring must show what the person
    # said, not only the agent's replies (done-when 5).
    note = folder / "notes.md"
    note.write_text("n")
    conn = await attach(server)
    number = await new_chat(conn, folder)
    factory.last.script(text_delta("sure"), fake_result())
    await conn.send(dump(MessageSend(ts=TS, chat=number, text="Summarise this.", attachments=[str(note)])))
    frames = await recv_until(conn, TurnFinished)
    await recv(conn)  # idle
    kinds = [type(m) for m in frames]
    assert kinds == [TurnStarted, UserText, ChatState, TextDelta, TurnFinished]
    live_text = frames[1]
    assert isinstance(live_text, UserText) and live_text.turn == 1 and live_text.seq is not None
    # The text as the engine received it, attachments included, like the transcript keeps it
    # (an app without messages.attachments.v1; v0.19's apps: ``test_images``).
    assert live_text.text == f"Summarise this.\n\nAttached files:\n- {note}" and live_text.attachments == []
    await conn.close()

    again = await attach(server)
    try:
        await again.send(dump(ChatOpen(ts=TS, chat=number)))
        history = await recv(again)
        assert isinstance(history, ChatHistory) and not history.truncated
        replayed = [m for m in history.events if isinstance(m, UserText)]
        assert [(m.text, m.attachments) for m in replayed] == [(live_text.text, [])]
        assert replayed[0].seq == live_text.seq
        assert isinstance(await recv(again), ChatLive)
        assert isinstance(await recv(again), ChatState)  # v0.3: state and mode after live
    finally:
        await again.close()


async def test_chat_open_reports_truncation_when_since_fell_off_the_ring(
    state_dir: StateDir, factory: EngineFactory, folder: Path
) -> None:
    config = make_config(history_buffer=3)
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=3)
    srv = GatewayServer(config=config, state=state_dir, registry=registry, engine_factory=factory, version=__version__)
    await srv.serve(0)
    conn = await attach(srv)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(text_delta("a"), text_delta("b"), text_delta("c"), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, TurnFinished)
        await recv(conn)  # idle

        await conn.send(dump(ChatOpen(ts=TS, chat=number, since=1)))
        history = await recv(conn)
        assert isinstance(history, ChatHistory)
        assert history.truncated
        assert len(history.events) == 3
        assert isinstance(await recv(conn), ChatLive)
        assert isinstance(await recv(conn), ChatState)  # v0.3: state and mode after live
    finally:
        await conn.close()
        await srv.shutdown()


async def test_events_while_detached_are_kept_for_reattach(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    number = await new_chat(conn, folder)
    engine = factory.last
    engine.script(text_delta("while you were away"), Block())
    await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
    seen = await recv_until(conn, TextDelta)
    last_seq = seen[-1].seq
    assert last_seq is not None
    await engine.wait_blocked()

    # The app goes away mid-turn; the turn ends with nobody listening.
    await conn.close()
    await asyncio.sleep(0.05)
    assert not server.attached
    await engine.interrupt()
    await engine.wait_idle()

    again = await attach(server)
    try:
        await again.send(dump(ChatOpen(ts=TS, chat=number, since=last_seq)))
        history = await recv(again)
        assert isinstance(history, ChatHistory) and not history.truncated
        assert [type(m) for m in history.events] == [TurnFinished, ChatState]
        assert isinstance(history.events[0], TurnFinished) and history.events[0].outcome == "done"
        assert isinstance(await recv(again), ChatLive)
        assert isinstance(await recv(again), ChatState)  # v0.3: state and mode after live
    finally:
        await again.close()


# --- chat.alias / chat.remove -------------------------------------------------


async def test_chat_alias_sets_and_clears(server: GatewayServer, folder: Path, state_dir: StateDir) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        await conn.send(dump(ChatAlias(ts=TS, chat=number, alias="report draft")))
        listing = await recv(conn)
        assert isinstance(listing, ChatList)
        assert listing.chats[0].alias == "report draft"
        assert state_dir.load_index().chats[0].alias == "report draft"

        await conn.send(dump(ChatAlias(ts=TS, chat=number)))
        listing = await recv(conn)
        assert isinstance(listing, ChatList)
        assert listing.chats[0].alias is None
    finally:
        await conn.close()


async def test_chat_remove_closes_engine_and_drops_from_list(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        first = await new_chat(conn, folder, id="a")
        second = await new_chat(conn, folder, id="b")
        engine_first = factory.engines[0]

        await conn.send(dump(ChatRemove(ts=TS, chat=first)))
        listing = await recv(conn)
        assert isinstance(listing, ChatList)
        assert [c.chat for c in listing.chats] == [second]
        assert engine_first.closed
        assert [r.chat for r in state_dir.load_index().chats] == [second]

        await conn.send(dump(ChatOpen(ts=TS, chat=first)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "chat.unknown"
    finally:
        await conn.close()


async def test_stop_watchdog_closes_a_wedged_engine_so_no_late_finish_can_arrive(
    server: GatewayServer, factory: EngineFactory, folder: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # The engine ignores the interrupt. After the stop grace the gateway ends
    # the turn itself and closes that engine: its late finish for turn 1 can
    # then never arrive during turn 2 (the real adapter would stamp it with
    # the current turn and end turn 2 early). The next send starts a fresh
    # engine on the same session, as after chat.stop.
    from portico_gateway import server as server_module

    monkeypatch.setattr(server_module, "STOP_GRACE_SECONDS", 0.1)
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(Block(stubborn=True))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="one")))
        await recv_until(conn, ChatState)
        await engine.wait_blocked()

        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        frames = await recv_until(conn, TurnFinished)
        finished = frames[-1]
        assert isinstance(finished, TurnFinished) and finished.outcome == "stopped" and finished.turn == 1
        idle = await recv(conn)
        assert isinstance(idle, ChatState) and idle.state == "idle"
        assert engine.closed and server.registry.get(number).engine is None

        await conn.send(dump(MessageSend(ts=TS, chat=number, text="two")))
        frames = await recv_until(conn, TurnFinished)
        assert factory.last is not engine
        assert factory.last.calls[0] == ("start", (folder, "fake-session", ["project"]))
        assert isinstance(frames[0], TurnStarted) and frames[0].turn == 2
        finished = frames[-1]
        assert isinstance(finished, TurnFinished) and finished.turn == 2 and finished.outcome == "done"
        idle = await recv(conn)
        assert isinstance(idle, ChatState) and idle.state == "idle"
        assert number not in server._runs
    finally:
        await conn.close()


async def test_engine_event_for_another_turn_is_dropped(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    # Belt and braces for any Engine implementation: an event stamped with a
    # turn other than the running one never touches the running turn.
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(Block())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, ChatState)
        await engine.wait_blocked()
        chat = server.registry.get(number)
        seq = chat.seq

        await server.engine_event(chat, TurnFinished(ts=TS, chat=number, turn=7, outcome="done"))
        await server.engine_event(chat, TextDelta(ts=TS, chat=number, turn=7, text="stale"))
        assert chat.seq == seq and chat.state == "working" and number in server._runs
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.2)

        await engine.interrupt()
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].turn == 1
    finally:
        await conn.close()


# --- v0.3: a slash command nobody knows ------------------------------------------


async def test_unknown_slash_command_is_an_empty_turn_with_a_notice(
    server: GatewayServer, factory: EngineFactory, folder: Path, caplog: pytest.LogCaptureFixture
) -> None:
    from portico_gateway.messages import ChatNotice

    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.commands = {"compact", "plug:do"}
        caplog.set_level("INFO", logger="portico_gateway.server")
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="/foo bar")))
        frames = await recv_until(conn, TurnFinished)
        idle = await recv(conn)
        assert [type(m) for m in frames] == [TurnStarted, UserText, ChatNotice, TurnFinished]
        notice = frames[2]
        assert isinstance(notice, ChatNotice) and notice.text == "No command /foo here" and notice.seq is not None
        assert isinstance(frames[3], TurnFinished) and frames[3].outcome == "done"
        assert isinstance(idle, ChatState) and idle.state == "idle"
        assert [c for c in engine.calls if c[0] == "send"] == [], "never sent to the agent"
        assert "No command /foo here" not in caplog.text and "no command /foo here" in caplog.text

        # What the engine, the deployment (an action's text) or Portico knows goes through as typed.
        for text in ("/compact", "/plug:do now", "/review", "/new", "/Users/me/file.md is a path", "plain text",
                     "/tmp please summarize", "/etc", "/file.md summarize", "/notes.v2 look"):
            await conn.send(dump(MessageSend(ts=TS, chat=number, text=text)))
            frames = await recv_until(conn, TurnFinished)
            await recv(conn)
            assert not any(isinstance(m, ChatNotice) for m in frames), text
            assert engine.calls[-1] == ("send", text)
    finally:
        await conn.close()


async def test_unknown_slash_command_check_starts_the_engine_first_and_trusts_one_that_cannot_say(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    from portico_gateway.messages import ChatNotice

    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        await conn.send(dump(ChatStop(ts=TS, chat=number)))
        await recv(conn)
        assert server.registry.get(number).engine is None
        # The next engine cannot say what it knows (commands None): the message goes to it.
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="/whatever")))
        frames = await recv_until(conn, TurnFinished)
        await recv(conn)
        assert not any(isinstance(m, ChatNotice) for m in frames)
        assert factory.last.calls[-1] == ("send", "/whatever")
    finally:
        await conn.close()


# --- v0.7: the echo before the engine ---------------------------------------------


class GatedEngine(FakeEngine):
    """A ``FakeEngine`` whose ``start`` waits for ``gate`` (a cold engine), or raises ``fail``."""

    def __init__(self, gate: asyncio.Event, fail: Exception | None = None) -> None:
        super().__init__()
        self.gate = gate
        self.fail = fail

    async def start(
        self, folder: Path, resume: str | None, setting_sources: list[str], callbacks: EngineCallbacks, **mcp: Any
    ) -> str:
        await self.gate.wait()
        if self.fail is not None:
            raise self.fail
        return await super().start(folder, resume, setting_sources, callbacks, **mcp)


class GatedFactory(EngineFactory):
    """Hands out ``GatedEngine``s once ``gated`` is set; plain ``FakeEngine``s before (for ``chat.new``)."""

    def __init__(self) -> None:
        super().__init__()
        self.gated = False
        self.gate = asyncio.Event()
        self.fail: Exception | None = None

    def __call__(self) -> FakeEngine:
        engine = GatedEngine(self.gate, self.fail) if self.gated else FakeEngine()
        self.engines.append(engine)
        return engine


@pytest.fixture
async def gated(state_dir: StateDir) -> AsyncIterator[tuple[GatewayServer, GatedFactory]]:
    factory = GatedFactory()
    config: Config = make_config(setting_sources=["project"], log_prompt="/log-it")
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=config.history_buffer)
    srv = GatewayServer(config=config, state=state_dir, registry=registry, engine_factory=factory, version=__version__)
    await srv.serve(0)
    try:
        yield srv, factory
    finally:
        await srv.shutdown()


async def cold_chat(conn: ClientConnection, factory: GatedFactory, folder: Path) -> int:
    """A chat whose engine is gone (``chat.stop``): its next send starts a ``GatedEngine``."""
    number = await new_chat(conn, folder)
    await conn.send(dump(ChatStop(ts=TS, chat=number)))
    await recv(conn)
    factory.gated = True
    return number


async def test_the_echo_precedes_the_engine_start(gated: tuple[GatewayServer, GatedFactory], folder: Path) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="hello again")))
        frames = [await recv(conn) for _ in range(3)]
        assert [type(m) for m in frames] == [TurnStarted, UserText, ChatState]
        assert isinstance(frames[1], UserText) and frames[1].text == "hello again"
        assert isinstance(frames[2], ChatState) and frames[2].state == "working"
        engine = factory.last
        assert not engine.started and engine.calls == [], "the echo went out before the engine started"

        factory.gate.set()
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "done" and frames[-1].turn == 1
        assert engine.calls[0][0] == "start" and engine.calls[1] == ("send", "hello again")
        assert len(factory.engines) == 2, "one engine started for the turn"
    finally:
        await conn.close()


async def test_an_engine_that_cannot_start_ends_the_turn_with_an_error(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        factory.fail = RuntimeError("no such binary")
        factory.gate.set()
        await conn.send(dump(MessageSend(ts=TS, id="req-m", chat=number, text="hello again")))
        frames = await recv_until(conn, Error)
        assert [type(m) for m in frames] == [TurnStarted, UserText, ChatState, TurnFinished, ChatState, Error]
        assert isinstance(frames[3], TurnFinished) and frames[3].outcome == "error" and frames[3].turn == frames[0].turn
        assert isinstance(frames[4], ChatState) and frames[4].state == "idle"
        err = frames[-1]
        assert isinstance(err, Error) and err.code == "engine.start_failed" and err.id == "req-m" and err.chat == number
        assert "no such binary" in err.message
        chat = server.registry.get(number)
        assert chat.engine is None
        # Nothing reached the agent: no reply, and nothing for the log to see.
        assert chat.last_reply is None and not chat.work_since_log

        # Not busy afterwards: the next send starts an engine that works.
        factory.fail = None
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="and now?")))
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "done"
        assert factory.last.calls[-1] == ("send", "and now?")
    finally:
        await conn.close()


async def quiet(conn: ClientConnection, timeout: float = 0.3) -> list[ServerMessage]:
    """Whatever arrives within ``timeout`` (nothing, when all is well)."""
    got: list[ServerMessage] = []
    try:
        while True:
            got.append(await recv(conn, timeout))
    except TimeoutError:
        return got


async def test_a_stop_while_a_sends_engine_starts_ends_the_turn_without_sending(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    # The engine starts from a task: the stop is read while it starts.
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        await conn.send(dump(MessageSend(ts=TS, id="req-m", chat=number, text="hello again")))
        assert [type(await recv(conn)) for _ in range(3)] == [TurnStarted, UserText, ChatState]
        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        await asyncio.sleep(0.05)
        assert not factory.last.started, "the stop was read before the engine started"
        factory.gate.set()
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "stopped"
        idle = await recv(conn)
        assert isinstance(idle, ChatState) and idle.state == "idle" and not idle.unlogged
        assert ("send", "hello again") not in factory.last.calls
        chat = server.registry.get(number)
        assert chat.last_reply is None and not chat.work_since_log
        assert not [m for m in await quiet(conn) if isinstance(m, Error)]
    finally:
        await conn.close()


async def test_chat_stop_while_a_sends_engine_fails_to_start_reports_the_turn_once(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        factory.fail = RuntimeError("no such binary")
        await conn.send(dump(MessageSend(ts=TS, id="req-m", chat=number, text="hello again")))
        await recv_until(conn, ChatState)  # working
        await conn.send(dump(ChatStop(ts=TS, chat=number)))
        frames = await recv_until(conn, ChatState)
        assert [m.outcome for m in frames if isinstance(m, TurnFinished)] == ["stopped"]
        assert isinstance(frames[-1], ChatState) and frames[-1].state == "stopped"
        factory.gate.set()
        assert await quiet(conn) == [], "no second turn.finished, no idle, no error"
        chat = server.registry.get(number)
        assert chat.state == "stopped" and number not in server._runs
        assert chat.last_reply is None and not chat.work_since_log
    finally:
        await conn.close()


async def test_chat_remove_while_a_sends_engine_fails_to_start_sends_nothing_more(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        factory.fail = RuntimeError("no such binary")
        await conn.send(dump(MessageSend(ts=TS, id="req-m", chat=number, text="hello again")))
        await recv_until(conn, ChatState)  # working
        await conn.send(dump(ChatRemove(ts=TS, chat=number)))
        await recv_until(conn, ChatList)
        factory.gate.set()
        assert await quiet(conn) == [], "no frames for a removed chat"
        assert number not in server._runs
    finally:
        await conn.close()


# A log step's turn runs from its own task too, so a stop meets its starting engine the same way.


async def test_a_stop_while_the_engine_starts_ends_the_turn_without_sending(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        await conn.send(dump(SessionLog(ts=TS, id="req-l", chat=number)))
        await recv_until(conn, ChatState)  # working
        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        await asyncio.sleep(0.05)
        factory.gate.set()
        frames = await recv_until(conn, SessionLogged)
        assert [m.outcome for m in frames if isinstance(m, TurnFinished)] == ["stopped"]
        assert ("send", "/log-it") not in factory.last.calls
    finally:
        await conn.close()


async def test_chat_stop_while_the_engine_starts_closes_the_fresh_engine(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        await conn.send(dump(SessionLog(ts=TS, id="req-l", chat=number)))
        await recv_until(conn, ChatState)  # working
        await conn.send(dump(ChatStop(ts=TS, chat=number)))
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "stopped"
        factory.gate.set()
        await recv_until(conn, SessionLogged)
        engine = factory.last
        assert engine.closed and ("send", "/log-it") not in engine.calls
        assert server.registry.get(number).engine is None
    finally:
        await conn.close()


async def test_a_conversation_whose_folder_was_deleted_says_so(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    """v0.22.1: the chat's folder is gone; the turn ends with ``chat.folder_missing``
    and words for the person, and no engine is started for it."""
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        engines = len(factory.engines)
        folder.rmdir()
        factory.gate.set()
        await conn.send(dump(MessageSend(ts=TS, id="req-gone", chat=number, text="hello again")))
        frames = await recv_until(conn, Error)
        assert [type(m) for m in frames] == [TurnStarted, UserText, ChatState, TurnFinished, ChatState, Error]
        assert isinstance(frames[3], TurnFinished) and frames[3].outcome == "error"
        err = frames[-1]
        assert isinstance(err, Error) and err.code == "chat.folder_missing" and err.id == "req-gone" and err.chat == number
        assert err.message == (
            f"This conversation's folder no longer exists: {folder}. Start a new conversation in another folder."
        )
        assert len(factory.engines) == engines, "no engine was started"
        assert server.registry.get(number).engine is None

        # The folder is back: the next send works.
        folder.mkdir()
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="and again")))
        frames = await recv_until(conn, TurnFinished)
        assert isinstance(frames[-1], TurnFinished) and frames[-1].outcome == "done"
    finally:
        await conn.close()


async def test_a_folder_replaced_by_a_file_is_missing_too(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        folder.rmdir()
        folder.write_text("not a folder")
        factory.gate.set()
        await conn.send(dump(MessageSend(ts=TS, id="req-file", chat=number, text="hello")))
        err = (await recv_until(conn, Error))[-1]
        assert isinstance(err, Error) and err.code == "chat.folder_missing"
    finally:
        await conn.close()


async def test_a_log_step_in_a_deleted_folder_says_the_folder_is_gone(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        folder.rmdir()
        factory.gate.set()
        await conn.send(dump(SessionLog(ts=TS, id="req-l", chat=number)))
        frames = await recv_until(conn, Error)
        assert [m.outcome for m in frames if isinstance(m, TurnFinished)] == ["error"]
        err = frames[-1]
        assert isinstance(err, Error) and err.code == "chat.folder_missing" and err.id == "req-l"
    finally:
        await conn.close()


async def test_a_log_step_whose_engine_cannot_start_says_so(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    from portico_gateway.messages import ChatNotice
    from portico_gateway.server import LOG_STEP_UNFINISHED

    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        factory.fail = RuntimeError("no such binary")
        factory.gate.set()
        await conn.send(dump(SessionLog(ts=TS, id="req-l", chat=number)))
        frames = await recv_until(conn, Error)
        assert [m.outcome for m in frames if isinstance(m, TurnFinished)] == ["error"]
        assert [m.text for m in frames if isinstance(m, ChatNotice)] == ["Log session — running the log step", LOG_STEP_UNFINISHED]
        err = frames[-1]
        assert isinstance(err, Error) and err.code == "engine.start_failed" and err.id == "req-l"
    finally:
        await conn.close()


async def test_a_renewal_whose_log_step_cannot_start_ends_nothing(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    """v0.36.2: as before it, the start's own refusal is the answer; the session is still there."""
    from portico_gateway.messages import ChatNotice, SessionRenew, SessionRenewed
    from portico_gateway.server import LOG_STEP_UNFINISHED

    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        factory.fail = RuntimeError("no such binary")
        factory.gate.set()
        await conn.send(dump(SessionRenew(ts=TS, id="req-r", chat=number)))
        frames = await recv_until(conn, Error)
        assert [m.outcome for m in frames if isinstance(m, TurnFinished)] == ["error"]
        assert [m.text for m in frames if isinstance(m, ChatNotice)] == ["New — logging, then ending this session", LOG_STEP_UNFINISHED]
        err = frames[-1]
        assert isinstance(err, Error) and err.code == "engine.start_failed" and err.id == "req-r"
        assert not [m for m in frames if isinstance(m, SessionRenewed)]
        assert server.registry.get(number).ended is None
        assert [c.number for c in server.registry.chats()] == [number], "no session followed"
    finally:
        await conn.close()


async def test_stop_then_send_while_the_engine_starts_starts_one_engine(
    gated: tuple[GatewayServer, GatedFactory], folder: Path
) -> None:
    # Stop during a cold start, then send again before the first start ends:
    # the second send waits for that start and uses its engine, so no
    # engine is started twice or left running unowned.
    server, factory = gated
    conn = await attach(server)
    try:
        number = await cold_chat(conn, factory, folder)
        before = len(factory.engines)
        await conn.send(dump(MessageSend(ts=TS, id="req-a", chat=number, text="first")))
        await recv_until(conn, ChatState)  # working
        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        await asyncio.sleep(0.05)
        await conn.send(dump(ChatStop(ts=TS, chat=number)))
        await recv_until(conn, ChatState)  # stopped
        await conn.send(dump(MessageSend(ts=TS, id="req-b", chat=number, text="second")))
        await recv_until(conn, ChatState)  # working
        factory.gate.set()
        await recv_until(conn, TurnFinished)
        await quiet(conn)
        started = factory.engines[before:]
        assert len(started) == 1, f"{len(started)} engines started for one chat"
        engine = started[0]
        assert not engine.closed and server.registry.get(number).engine is engine
        assert ("send", "second") in engine.calls and ("send", "first") not in engine.calls
    finally:
        await conn.close()
