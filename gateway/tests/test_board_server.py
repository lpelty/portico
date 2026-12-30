"""v0.36 (PORT-144): the Board through the gateway: what an app is sent, stop, a new session, a restart."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway.messages import (
    BOARD_CAPABILITY, QUEUE_CAPABILITY, BoardCleared, BoardSnapshot, BoardStop, BoardTaskChanged, BoardTaskRow,
    CardAnswer, CardAsk, Error, HelloClient, HelloServer, MessageSend, ServicesStatus, SessionRenew, SessionRenewed,
    TurnFinished, dump,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.conftest import AskPermission, FakeEngine, fake_result
from tests.test_agents import notified, started, sub_call, updated
from tests.test_server import ws_url
from tests.test_sessions import drain, start_server
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

TS = "2026-12-23T12:00:00Z"
CAPS = ["agents.v1", "tasks.v1", QUEUE_CAPABILITY, BOARD_CAPABILITY]


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "demo"
    path.mkdir()
    return path


@pytest.fixture
async def server(state_dir: StateDir, factory: EngineFactory) -> AsyncIterator[GatewayServer]:
    srv = await start_server(state_dir, factory)
    srv.board_delay = 0.0
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach(server: GatewayServer, capabilities: list[str] | None = None) -> tuple[ClientConnection, list]:
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.36.0", capabilities=CAPS if capabilities is None else capabilities)))
    return conn, await recv_until(conn, ServicesStatus)


async def task_frame(conn: ClientConnection, want) -> BoardTaskRow:
    """The first ``board.task`` for which ``want(task)`` holds."""
    while True:
        msg = await recv(conn)
        if isinstance(msg, BoardTaskChanged) and want(msg.task):
            return msg.task


async def two_background_agents(conn: ClientConnection, factory: EngineFactory, folder: Path) -> tuple[int, FakeEngine, BoardTaskRow]:
    """A chat whose first turn starts two background subagents and ends; the task as the app was sent it."""
    number = await new_chat(conn, folder)
    engine = factory.last
    engine.script(
        started("a1", "tu1", is_backgrounded=True, subagent_type="Explore"),
        started("a2", "tu2", is_backgrounded=True),
        fake_result(),
    )
    await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
    task = await task_frame(conn, lambda t: len(t.agents) == 2)
    return number, engine, task


# --- what an app is sent ------------------------------------------------------


async def test_hello_is_followed_by_the_whole_board_for_an_app_that_asked(server: GatewayServer) -> None:
    conn, first = await attach(server)
    try:
        hello = next(m for m in first if isinstance(m, HelloServer))
        assert BOARD_CAPABILITY in hello.capabilities
        snapshot = next(m for m in first if isinstance(m, BoardSnapshot))
        assert (snapshot.tasks, snapshot.view) == ([], "tasks")
    finally:
        await conn.close()


async def test_an_app_that_did_not_ask_is_sent_no_board_frame(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, first = await attach(server, ["agents.v1", "tasks.v1", QUEUE_CAPABILITY])
    try:
        assert not any(isinstance(m, BoardSnapshot) for m in first)
        number = await new_chat(conn, folder)
        factory.last.script(started("a1", "tu1", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        got = await recv_until(conn, TurnFinished) + await drain(conn)
        assert not any(isinstance(m, (BoardTaskChanged, BoardSnapshot, BoardCleared)) for m in got)
    finally:
        await conn.close()


async def test_a_deployment_can_leave_the_board_out(state_dir: StateDir, factory: EngineFactory, folder: Path) -> None:
    server = await start_server(state_dir, factory, board={"enabled": False})
    conn, first = await attach(server)
    try:
        hello = next(m for m in first if isinstance(m, HelloServer))
        assert BOARD_CAPABILITY not in hello.capabilities
        assert not any(isinstance(m, BoardSnapshot) for m in first)
        number = await new_chat(conn, folder)
        factory.last.script(started("a1", "tu1", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        got = await recv_until(conn, TurnFinished) + await drain(conn)
        assert not any(isinstance(m, BoardTaskChanged) for m in got)
        assert server.board.tasks() == [] and not (state_dir.path / "board.json").exists()
        await conn.send(dump(BoardStop(ts=TS, id="s", task="1:t:1")))
        error = (await recv_until(conn, Error))[-1]
        assert error.code == "board.unknown"
    finally:
        await conn.close()
        await server.shutdown()


async def test_handed_off_work_is_one_task_and_finishes_when_the_last_agent_returns(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        number, engine, task = await two_background_agents(conn, factory, folder)
        assert (task.chat, task.name, task.state, task.counts) == (number, "task a1", "working", {"working": 2})
        assert [(a.id, a.kind, a.agent_type, a.can_stop) for a in task.agents] == [
            ("a1", "agent", "Explore", True), ("a2", "agent", "agent", True),
        ]
        assert not task.owner_closed
        await engine.arrive(notified("a1", "completed", "done"))
        assert (await task_frame(conn, lambda t: t.counts.get("done") == 1)).state == "working"
        await engine.arrive(notified("a2", "failed", "Ran out of turns"))
        task = await task_frame(conn, lambda t: t.state == "finished")
        assert (task.outcome, task.line) == ("failed", "Ran out of turns")
        assert not any(a.can_stop for a in task.agents)
    finally:
        await conn.close()


async def test_a_subagents_card_puts_its_task_in_needs_you_and_the_answer_returns_it(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(
            started("a1", "tu1"),
            sub_call("tu1", "toolu_sub", "Bash", {"command": "curl example.com"}),
            AskPermission("Bash", {"command": "curl example.com"}, tool_use_id="toolu_sub"),
            notified("a1", "completed", "done"),
            fake_result(),
        )
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        card = (await recv_until(conn, CardAsk))[-1]
        task = await task_frame(conn, lambda t: t.state == "needs_you")
        assert task.asks == [card.id] and task.line == card.title
        assert task.agents[0].state == "needs_you"
        await conn.send(dump(CardAnswer(ts=TS, chat=number, id=card.id, answer={"decision": "allow"})))
        task = await task_frame(conn, lambda t: t.state == "finished")  # the answer and the end may be one frame
        assert (task.asks, task.outcome) == ([], "done")
        assert server.board.tasks()[0].asks == {}
    finally:
        await conn.close()


async def test_the_conversations_own_card_is_not_the_boards(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(
            started("a1", "tu1", is_backgrounded=True),
            AskPermission("Bash", {"command": "ls"}, tool_use_id="toolu_main"),
            fake_result(),
        )
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        card = (await recv_until(conn, CardAsk))[-1]
        got = await drain(conn)
        assert [m.task.state for m in got if isinstance(m, BoardTaskChanged)] in ([], ["working"])
        assert server.board.tasks()[0].state == "working"
        await conn.send(dump(CardAnswer(ts=TS, chat=number, id=card.id, answer={"decision": "allow"})))
        await recv_until(conn, TurnFinished)
    finally:
        await conn.close()


# --- stop ---------------------------------------------------------------------


async def test_stop_one_agent_stops_that_one_and_it_shows_as_stopped_by_the_person(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        _, engine, task = await two_background_agents(conn, factory, folder)
        await conn.send(dump(BoardStop(ts=TS, id="s1", task=task.id, agent="a1")))
        await drain(conn)
        assert [c for c in engine.calls if c[0] == "stop_task"] == [("stop_task", "a1")]
        await engine.arrive(updated("a1", "killed"))
        task = await task_frame(conn, lambda t: t.counts.get("stopped") == 1)
        assert task.state == "working" and task.counts == {"stopped": 1, "working": 1}
        await engine.arrive(updated("a2", "killed"))  # nobody asked for this one
        task = await task_frame(conn, lambda t: t.state == "finished")
        assert task.counts == {"stopped": 1, "ended": 1} and task.outcome == "stopped"
    finally:
        await conn.close()


async def test_stop_all_stops_every_open_agent(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach(server)
    try:
        _, engine, task = await two_background_agents(conn, factory, folder)
        await conn.send(dump(BoardStop(ts=TS, id="s1", task=task.id)))
        await drain(conn)
        assert [c[1] for c in engine.calls if c[0] == "stop_task"] == ["a1", "a2"]
        await engine.arrive(updated("a1", "killed"), updated("a2", "killed"))
        task = await task_frame(conn, lambda t: t.state == "finished")
        assert task.counts == {"stopped": 2} and task.outcome == "stopped"
    finally:
        await conn.close()


async def test_stop_refusals(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    conn, _ = await attach(server)
    try:
        _, engine, task = await two_background_agents(conn, factory, folder)

        async def refused(msg: BoardStop) -> str:
            await conn.send(dump(msg))
            return (await recv_until(conn, Error))[-1].code

        assert await refused(BoardStop(ts=TS, id="s1", task="9:t:9")) == "board.unknown"
        assert await refused(BoardStop(ts=TS, id="s2", task=task.id, agent="nobody")) == "board.unknown"
        engine.stop_task_error = RuntimeError("the engine said no")
        assert await refused(BoardStop(ts=TS, id="s3", task=task.id, agent="a1")) == "board.stop_failed"
        engine.stop_task_error = None
        await engine.arrive(notified("a1", "completed", "done"), notified("a2", "completed", "done"))
        await task_frame(conn, lambda t: t.state == "finished")
        assert await refused(BoardStop(ts=TS, id="s4", task=task.id)) == "board.not_running"
        assert await refused(BoardStop(ts=TS, id="s5", task=task.id, agent="a1")) == "board.not_running"
    finally:
        await conn.close()


# --- a new session; a restart --------------------------------------------------


async def test_a_new_session_clears_finished_work_and_its_own_running_work_with_it(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        number, engine, task = await two_background_agents(conn, factory, folder)
        await engine.arrive(notified("a1", "completed", "done"))
        await task_frame(conn, lambda t: t.counts.get("done") == 1)
        await conn.send(dump(SessionRenew(ts=TS, id="r1", chat=number, log=False)))
        got = await recv_until(conn, SessionRenewed) + await drain(conn)
        cleared = [m for m in got if isinstance(m, BoardCleared)]
        assert [m.tasks for m in cleared] == [[task.id]]
        assert server.board.tasks() == []
    finally:
        await conn.close()


async def test_finished_work_is_still_there_after_a_restart_and_nothing_is_working(
    state_dir: StateDir, factory: EngineFactory, folder: Path
) -> None:
    server = await start_server(state_dir, factory)
    server.board_delay = 0.0
    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(started("a1", "tu1", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="one")))
        await task_frame(conn, lambda t: t.state == "working")
        await drain(conn)  # the turn's end may come before or after the board's frame
        await engine.arrive(notified("a1", "completed", "done"))
        await task_frame(conn, lambda t: t.state == "finished")
        engine.script(started("a2", "tu2", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="two")))
        await task_frame(conn, lambda t: t.state == "working")
    finally:
        await conn.close()
        await server.shutdown()
    again = await start_server(StateDir(state_dir.path), EngineFactory())
    conn, first = await attach(again)
    try:
        snapshot = next(m for m in first if isinstance(m, BoardSnapshot))
        by = {t.name: t for t in snapshot.tasks}
        assert (by["task a1"].state, by["task a1"].outcome) == ("finished", "done")
        assert (by["task a2"].state, by["task a2"].outcome) == ("finished", "ended")
        # v0.37 (PORT-176): it ended with the gateway that was stopped, and says so.
        assert (by["task a2"].ended_why, by["task a1"].ended_why) == ("restart", None)
        assert [a.ended_why for a in by["task a2"].agents] == ["restart"]
        assert not any(a.can_stop for t in snapshot.tasks for a in t.agents)
    finally:
        await conn.close()
        await again.shutdown()


# --- threads (rule 38) ----------------------------------------------------------


async def test_closing_a_thread_stops_its_work_keeps_its_finished_cards_and_main_clears_them(
    state_dir: StateDir, factory: EngineFactory, folder: Path
) -> None:
    from portico_gateway.messages import ChatList, ThreadClose, ThreadStart

    server = await start_server(state_dir, factory, presentation="single")
    server.board_delay = 0.0
    conn, _ = await attach(server, ["threads.v1", *CAPS])
    try:
        main = await new_chat(conn, folder)
        await conn.send(dump(ThreadStart(ts=TS, id="req-o", chat=main)))
        await recv_until(conn, ChatList, timeout=10)
        [thread] = server.registry.open_threads()
        # The thread's engine starts with its first message.
        await conn.send(dump(MessageSend(ts=TS, chat=thread.number, text="hello")))
        await recv_until(conn, TurnFinished)
        engine = server.registry.get(thread.number).engine
        assert isinstance(engine, FakeEngine) and engine is not server.registry.get(main).engine
        engine.script(started("a1", "tu1", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=thread.number, text="one")))
        first = await task_frame(conn, lambda t: t.state == "working")
        assert (first.chat, first.thread, first.owner_closed) == (thread.number, 1, False)
        await drain(conn)
        await engine.arrive(notified("a1", "completed", "done"))
        await task_frame(conn, lambda t: t.id == first.id and t.state == "finished")
        engine.script(started("a2", "tu2", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=thread.number, text="two")))
        second = await task_frame(conn, lambda t: t.id != first.id and t.state == "working")
        await drain(conn)

        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=thread.number, log=False)))
        got = await recv_until(conn, ChatList, timeout=10) + await drain(conn)
        last = {m.task.id: m.task for m in got if isinstance(m, BoardTaskChanged)}
        assert (last[second.id].state, last[second.id].outcome) == ("finished", "stopped"), "closing its thread is the person's stop"
        assert (last[first.id].outcome, last[first.id].thread, last[first.id].owner_closed) == ("done", 1, True)
        assert last[second.id].owner_closed and not any(isinstance(m, BoardCleared) for m in got), "closing a thread clears nothing"

        await conn.send(dump(SessionRenew(ts=TS, id="r1", chat=main, log=False)))
        got = await recv_until(conn, SessionRenewed) + await drain(conn)
        cleared = [m for m in got if isinstance(m, BoardCleared)]
        assert sorted(cleared[0].tasks) == sorted([first.id, second.id]), "everything finished clears with Main, whoever owned it"
        assert server.board.tasks() == []
    finally:
        await conn.close()
        await server.shutdown()


# --- found by the first review (run 20261223-140245-5d3387) ----------------------


async def test_stopping_the_turn_is_the_persons_stop_of_the_work_it_started(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    from portico_gateway.messages import TurnStop
    from tests.conftest import Block

    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        engine.script(started("a1", "tu1"), Block())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        task = await task_frame(conn, lambda t: t.state == "working")
        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        await recv_until(conn, TurnFinished)
        await engine.arrive(updated("a1", "killed"))
        done = await task_frame(conn, lambda t: t.id == task.id and t.state == "finished")
        assert (done.outcome, done.agents[0].state) == ("stopped", "stopped")
    finally:
        await conn.close()


async def test_stop_all_says_so_when_the_engine_refuses_one_of_them(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        _, engine, task = await two_background_agents(conn, factory, folder)
        engine.stop_task_refuses = {"a2"}
        await conn.send(dump(BoardStop(ts=TS, id="s1", task=task.id)))
        error = (await recv_until(conn, Error))[-1]
        assert (error.code, error.id) == ("board.stop_failed", "s1")
        assert "1 of 2" in error.message
        # a1's stop was the person's; a2's was refused, so a later end of its own is not.
        await engine.arrive(updated("a1", "killed"), updated("a2", "killed"))
        done = await task_frame(conn, lambda t: t.state == "finished")
        assert {a.id: a.state for a in done.agents} == {"a1": "stopped", "a2": "ended"}
    finally:
        await conn.close()


async def test_a_change_made_while_a_frame_is_being_sent_is_sent_too(
    server: GatewayServer, factory: EngineFactory, folder: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    conn, _ = await attach(server)
    try:
        _, engine, task = await two_background_agents(conn, factory, folder)
        await drain(conn)
        real = server.broadcast
        once = [True]

        async def slow(msg):  # the socket is busy: the last agent ends while this frame waits
            if isinstance(msg, BoardTaskChanged) and once[0]:
                once[0] = False
                server.board.finished(task.chat, "a2", "done", ts=TS)
                server._board_changed()
            await real(msg)

        monkeypatch.setattr(server, "broadcast", slow)
        await engine.arrive(notified("a1", "completed", "done"))
        done = await task_frame(conn, lambda t: t.state == "finished")
        assert done.outcome == "done"
    finally:
        await conn.close()


async def test_work_handed_off_after_a_restart_is_its_own_task(
    state_dir: StateDir, factory: EngineFactory, folder: Path
) -> None:
    server = await start_server(state_dir, factory)
    server.board_delay = 0.0
    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(started("a1", "tu1", is_backgrounded=True), fake_result())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="one")))
        old = await task_frame(conn, lambda t: t.state == "working")
        await drain(conn)
        await factory.last.arrive(notified("a1", "completed", "done"))
        await task_frame(conn, lambda t: t.state == "finished")
    finally:
        await conn.close()
        await server.shutdown()
    class Scripted(EngineFactory):  # its engine hands work off in its very first turn
        def __call__(self) -> FakeEngine:
            engine = super().__call__()
            engine.script(started("b1", "tu9", is_backgrounded=True), fake_result())
            return engine

    again = await start_server(StateDir(state_dir.path), Scripted())
    again.board_delay = 0.0
    conn, _ = await attach(again)
    try:
        # Sent without opening the conversation first: its turn count starts again at 1.
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="two")))
        new = await task_frame(conn, lambda t: t.state == "working")
        assert new.id != old.id and [a.id for a in new.agents] == ["b1"]
        kept = again.board.task(old.id)
        assert kept is not None and (kept.state, kept.outcome, list(kept.agents)) == ("finished", "done", ["a1"])
    finally:
        await conn.close()
        await again.shutdown()


async def test_stop_all_refused_for_an_agent_already_stopping_leaves_it_stopped_by_the_person(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        _, engine, task = await two_background_agents(conn, factory, folder)
        await conn.send(dump(BoardStop(ts=TS, id="s1", task=task.id, agent="a1")))
        for _ in range(200):  # the engine took the first stop
            if ("stop_task", "a1") in engine.calls:
                break
            await asyncio.sleep(0.01)
        assert ("stop_task", "a1") in engine.calls
        engine.stop_task_refuses = {"a1"}  # it is already going down
        await conn.send(dump(BoardStop(ts=TS, id="s2", task=task.id)))
        error = (await recv_until(conn, Error))[-1]
        assert (error.code, error.id) == ("board.stop_failed", "s2")
        await engine.arrive(updated("a1", "killed"), updated("a2", "killed"))
        done = await task_frame(conn, lambda t: t.state == "finished")
        assert {a.id: a.state for a in done.agents} == {"a1": "stopped", "a2": "stopped"}
    finally:
        await conn.close()
