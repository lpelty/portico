"""v0.38 (PORT-150): a deployment's runs and schedule through the gateway.

What is reported over HTTP, what an app with ``board.v2`` is sent, what the
gateway does when a run's process goes, Stop, a new session, and a restart.
Every process here is one this file starts and ends.
"""

from __future__ import annotations

import asyncio
import json
import os
import signal
import subprocess
from collections.abc import AsyncIterator, Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import Any

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway import __version__, runs as process_runs
from portico_gateway.chats import ChatRegistry
from portico_gateway.messages import (
    BOARD2_CAPABILITY, BOARD_CAPABILITY, QUEUE_CAPABILITY, BoardCleared, BoardEarlier, BoardHistory, BoardSchedule,
    BoardSnapshot, BoardStop, BoardTaskChanged, BoardTaskRow, Error, HelloClient, HelloServer, MessageSend,
    ServicesStatus, SessionRenew, SessionRenewed, dump,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.conftest import fake_result, make_config
from tests.test_agents import notified, started
from tests.test_runs import terminal_leader, terminal_login_shell
from tests.test_server import ws_url
from tests.test_sessions import drain
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

TS = "2026-12-23T12:00:00Z"
V1 = ["agents.v1", "tasks.v1", QUEUE_CAPABILITY, BOARD_CAPABILITY]
V2 = [*V1, BOARD2_CAPABILITY]

JOBS = {
    "jobs": [
        {"id": "metrics", "name": "Weekly metrics", "owner": "Metrics agent", "when": "Mondays 8:00 AM"},
        {"id": "inbox", "name": "Inbox triage", "owner": "Main", "next_run": "2026-12-24T07:00:00-08:00", "when": "Weekdays 7:00 AM"},
    ]
}


# --- this file's own processes, gateway and app -------------------------------------


@contextmanager
def process(argv: list[str] | None = None, **kwargs: Any) -> Iterator[subprocess.Popen[bytes]]:
    """A process of this test's own, in its own group, ended with whatever it started when the block is left."""
    p = subprocess.Popen(argv or ["sleep", "30"], start_new_session=True, **kwargs)
    try:
        yield p
    finally:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        p.wait()
        for pipe in (p.stdout, p.stderr, p.stdin):
            if pipe is not None:
                pipe.close()


@contextmanager
def deaf_process() -> Iterator[subprocess.Popen[bytes]]:
    """A process that ignores SIGTERM, and has said so before the block begins."""
    with process(["sh", "-c", "trap '' TERM; echo ready; sleep 30"], stdout=subprocess.PIPE) as p:
        assert p.stdout is not None and p.stdout.readline().strip() == b"ready"
        yield p


async def group_is_empty(pgid: int) -> bool:
    """Whether nothing is left in the process group, given a moment for the last of it to go."""
    for _ in range(100):
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        await asyncio.sleep(0.05)
    return False


def unused_pid() -> int:
    """The id of a process this test started and saw end."""
    p = subprocess.Popen(["true"])
    p.wait()
    return p.pid


async def start(state_dir: StateDir, factory: EngineFactory | None = None, **config: object) -> GatewayServer:
    """A gateway on ``state_dir`` that sends the Board at once and looks at its runs every 50 ms."""
    cfg = make_config(**config)
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=cfg.history_buffer)
    srv = GatewayServer(
        config=cfg, state=state_dir, registry=registry, engine_factory=factory or EngineFactory(), version=__version__
    )
    srv.board_delay = 0.0
    srv.run_watch = 0.05
    await srv.serve(0)
    return srv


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
    srv = await start(state_dir, factory)
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach(server: GatewayServer, capabilities: list[str] | None = None) -> tuple[ClientConnection, list]:
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.38.0", capabilities=V2 if capabilities is None else capabilities)))
    return conn, await recv_until(conn, ServicesStatus)


async def http(server: GatewayServer, method: str, path: str, body: Any = None, *, token: str | None = "") -> tuple[int, dict]:
    """One plain HTTP/1.1 request to the gateway; the status and the JSON body. ``token`` none sends no token."""
    presented = server.token if token == "" else token
    payload = b"" if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    auth = f"Authorization: Bearer {presented}\r\n" if presented else ""
    head = (
        f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n{auth}Content-Type: application/json\r\n"
        f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n"
    )
    reader, writer = await asyncio.open_connection("127.0.0.1", server.port)
    writer.write(head.encode() + payload)
    await writer.drain()
    raw = await asyncio.wait_for(reader.read(), 10)
    writer.close()
    header, _, raw_body = raw.partition(b"\r\n\r\n")
    return int(header.decode().split("\r\n")[0].split(" ")[1]), (json.loads(raw_body) if raw_body else {})


async def report(server: GatewayServer, run: str = "r1", **fields: Any) -> tuple[int, dict]:
    return await http(server, "POST", "/v1/board/run", {"run": run, **fields})


async def begin(server: GatewayServer, p: subprocess.Popen[bytes], run: str = "r1", **fields: Any) -> dict:
    """The first report of ``run`` as the process ``p``; the gateway's answer."""
    given = {"name": "Inbox triage", "owner": "Mail agent", "pid": p.pid, **fields}
    status, body = await report(server, run, **given)
    assert status == 200, body
    return body


async def task_frame(conn: ClientConnection, want) -> BoardTaskRow:  # noqa: ANN001
    """The first ``board.task`` for which ``want(task)`` holds."""
    while True:
        msg = await recv(conn)
        if isinstance(msg, BoardTaskChanged) and want(msg.task):
            return msg.task


async def schedule_frame(conn: ClientConnection) -> list[str]:
    """The names in the next ``board.schedule``."""
    return [job.name for job in (await recv_until(conn, BoardSchedule))[-1].jobs]


def row_of(server: GatewayServer, run: str = "r1") -> BoardTaskRow:
    """The row an app is sent for ``run``."""
    return next(t for t in server.board_snapshot().tasks if t.id == f"run-{run}")


async def eventually_finished(server: GatewayServer, run: str = "r1") -> None:
    for _ in range(200):
        task = server.board.run_task(run)
        if task is not None and task.state == "finished":
            return
        await asyncio.sleep(0.02)
    raise AssertionError(f"run {run} did not finish")


def finished(task: BoardTaskRow) -> bool:
    return task.state == "finished"


# --- a run is reported, and the gateway watches its process -------------------------


async def test_a_reported_run_appears_working_with_its_owner(server: GatewayServer) -> None:
    conn, first = await attach(server)
    try:
        hello = next(m for m in first if isinstance(m, HelloServer))
        assert BOARD2_CAPABILITY in hello.capabilities
        assert (await http(server, "PUT", "/v1/board/schedule", JOBS))[0] == 200
        with process() as p:
            body = await begin(server, p, job="inbox", line="Reading 40 messages")
            assert body == {"run": "r1", "state": "working", "stop_requested": False}
            task = await task_frame(conn, lambda t: True)
            assert (task.id, task.chat, task.thread, task.state) == ("run-r1", None, None, "working")
            assert (task.name, task.owner, task.job, task.when) == ("Inbox triage", "Mail agent", "inbox", "Weekdays 7:00 AM")
            assert (task.line, task.can_stop, task.can_answer, task.owner_closed) == ("Reading 40 messages", True, False, False)
            assert [(a.id, a.kind, a.state, a.can_stop) for a in task.agents] == [("run-r1", "run", "working", True)]
    finally:
        await conn.close()


async def test_killing_the_process_finishes_the_card_within_the_watch(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            p.kill()
            p.wait()
            task = await task_frame(conn, finished)
            assert (task.outcome, task.line, task.can_stop) == ("failed", "ended without saying why", False)
            assert [a.can_stop for a in task.agents] == [False]
    finally:
        await conn.close()


async def test_a_run_whose_starter_never_collects_it_still_finishes(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            os.kill(p.pid, signal.SIGKILL)  # this test does not wait on it: it has exited and is not collected
            assert (await task_frame(conn, finished)).outcome == "failed"
            assert p.returncode is None
    finally:
        await conn.close()


async def test_done_reported_then_exit_is_done(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            assert (await report(server, outcome="done"))[1]["state"] == "working"
            p.kill()
            p.wait()
            task = await task_frame(conn, finished)
            assert (task.outcome, task.line) == ("done", None)
    finally:
        await conn.close()


async def test_failed_reported_then_exit_keeps_the_words(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await report(server, outcome="failed", reason="the source site was down")
            p.kill()
            p.wait()
            task = await task_frame(conn, finished)
            assert (task.outcome, task.line) == ("failed", "the source site was down")
    finally:
        await conn.close()


async def test_a_report_cannot_finish_a_live_run(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            status, body = await report(server, outcome="done", line="All done")
            assert (status, body["state"]) == (200, "working")
            got = await drain(conn, 0.3)
            assert all(m.task.state == "working" for m in got if isinstance(m, BoardTaskChanged))
            assert server.board.task("run-r1").state == "working"  # type: ignore[union-attr]
    finally:
        await conn.close()


async def test_a_second_report_changes_the_labels_and_never_the_process(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p, process() as other:
            await begin(server, p, line="One")
            await task_frame(conn, lambda t: t.line == "One")
            status, _ = await report(server, name="Inbox triage, again", owner="Main", pid=other.pid, job="metrics", line="Two")
            assert status == 200
            task = await task_frame(conn, lambda t: t.line == "Two")
            assert (task.name, task.owner, task.job) == ("Inbox triage, again", "Main", None)
            assert server.board.task("run-r1").process[0] == p.pid  # type: ignore[union-attr,index]
            other.kill()
            other.wait()
            assert all(not finished(m.task) for m in await drain(conn, 0.3) if isinstance(m, BoardTaskChanged))
    finally:
        await conn.close()


# --- what is refused ----------------------------------------------------------------


async def test_an_unknown_pid_is_refused(server: GatewayServer) -> None:
    status, body = await report(server, "r9", name="X", owner="Main", pid=unused_pid())
    assert (status, body) == (409, {"error": "no process with that id"})
    assert server.board.tasks() == []


async def test_a_first_report_needs_the_process_the_name_and_the_owner(server: GatewayServer) -> None:
    with process() as p:
        for fields in ({"name": "X", "owner": "Main"}, {"pid": p.pid, "owner": "Main"}, {"pid": p.pid, "name": "X"}, {"pid": p.pid, "line": "hello"}):
            status, body = await report(server, "r9", **fields)
            assert status == 400 and "first report" in body["error"], body
        status, body = await report(server, "r9", name="X", owner="Main", pid=os.getpid())
        assert status == 400 and "gateway" in body["error"]  # Stop would end the gateway itself
    assert server.board.tasks() == []


async def test_a_terminals_own_shell_is_refused_and_nothing_is_recorded(server: GatewayServer) -> None:
    # Pasted at a prompt, `--pid $$` names the person's shell, and Stop would end their terminal.
    for shell in (terminal_leader, terminal_login_shell):
        with shell() as pid:
            status, body = await report(server, "r9", name="Inbox triage", owner="Main", pid=pid)
            assert status == 400 and "terminal's own shell" in body["error"] and "script" in body["error"], body
            assert server.board.tasks() == [] and server.board.run_task("r9") is None
            os.kill(pid, 0)  # and it was not signalled
    with process(["sh", "-c", "sleep 30; :"]) as p:  # a script's own process is taken
        await begin(server, p, "r9")


async def test_a_later_report_for_a_run_never_heard_of_is_unknown_not_refused(server: GatewayServer) -> None:
    # Its start was sent while no gateway ran. That is not the job's mistake, and not "that run has ended".
    for fields in ({"line": "hello"}, {"outcome": "done"}, {"ask": {"id": "q1", "title": "Carry on?"}}, {}):
        status, body = await report(server, "r9", **fields)
        assert status == 404 and body["code"] == "board.unknown_run", body
        assert "start" in body["error"]
    assert server.board.tasks() == []


# --- a look that failed is not a death -----------------------------------------------


class Ps:
    """``ps`` as the gateway calls it, made to time out while ``failing``; ``looks`` counts the ones that did."""

    def __init__(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self.failing, self.looks, real = False, 0, subprocess.run

        def run(*args: Any, **kwargs: Any) -> Any:
            if not self.failing:
                return real(*args, **kwargs)
            self.looks += 1
            raise subprocess.TimeoutExpired("ps", 2.0)

        monkeypatch.setattr(process_runs.subprocess, "run", run)

    async def fail_for(self, looks: int) -> None:
        """Every look fails until ``looks`` of them have; then they are real again."""
        self.failing, self.looks = True, 0
        for _ in range(200):
            if self.looks >= looks:
                break
            await asyncio.sleep(0.02)
        self.failing = False
        assert self.looks >= looks


async def test_a_look_that_failed_leaves_the_run_as_it_was(server: GatewayServer, monkeypatch: pytest.MonkeyPatch) -> None:
    ps = Ps(monkeypatch)
    with process() as p:
        await begin(server, p, line="Reading 40 messages")
        await ps.fail_for(2)  # the watch could not look, twice
        task = server.board.run_task("r1")
        assert task is not None and (task.state, task.outcome, task.line) == ("working", None, "Reading 40 messages")
        assert await report(server, line="Still here") == (200, {"run": "r1", "state": "working", "stop_requested": False})
        assert row_of(server).can_stop and p.poll() is None
        p.kill()
        p.wait()
        await eventually_finished(server)  # and the next look that works sees it go
        assert task.outcome == "failed"


async def test_stop_on_a_look_that_failed_signals_nothing_and_records_no_stop(
    server: GatewayServer, monkeypatch: pytest.MonkeyPatch
) -> None:
    ps = Ps(monkeypatch)
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            ps.failing = True
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            error = (await recv_until(conn, Error))[-1]
            assert (error.code, error.id) == ("board.stop_failed", "s1") and "again" in error.message
            task = server.board.run_task("r1")
            assert task is not None and (task.state, task.outcome) == ("working", None)
            assert server.board.run_stop_requested_at("r1") is None and p.poll() is None
            ps.failing = False
            await conn.send(dump(BoardStop(ts=TS, id="s2", task="run-r1")))  # pressed again, it stops
            assert await asyncio.to_thread(p.wait, 5) == -signal.SIGTERM
            assert (await task_frame(conn, finished)).outcome == "stopped"
    finally:
        await conn.close()


async def test_a_second_stop_on_a_look_that_failed_keeps_the_first(server: GatewayServer, monkeypatch: pytest.MonkeyPatch) -> None:
    ps = Ps(monkeypatch)
    conn, _ = await attach(server)
    server.run_kill_after = 60.0
    try:
        with deaf_process() as p:
            await begin(server, p)
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            for _ in range(100):
                if server.board.run_stop_requested_at("r1") is not None:
                    break
                await asyncio.sleep(0.02)
            asked = server.board.run_stop_requested_at("r1")
            assert asked is not None
            ps.failing = True
            await conn.send(dump(BoardStop(ts=TS, id="s2", task="run-r1")))
            assert (await recv_until(conn, Error))[-1].code == "board.stop_failed"
            ps.failing = False
            assert server.board.run_stop_requested_at("r1") == asked  # the person did ask, the first time
            p.kill()
            p.wait()
            assert (await task_frame(conn, finished)).outcome == "stopped"
    finally:
        await conn.close()


async def test_the_kill_after_stop_waits_for_a_look_that_works(server: GatewayServer, monkeypatch: pytest.MonkeyPatch) -> None:
    ps = Ps(monkeypatch)
    conn, _ = await attach(server)
    server.run_kill_after = 0.2
    try:
        with deaf_process() as p:
            await begin(server, p)
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            for _ in range(100):
                if server.board.run_stop_requested_at("r1") is not None:
                    break
                await asyncio.sleep(0.02)
            await ps.fail_for(8)  # past the wait, with no look that worked
            task = server.board.run_task("r1")
            assert task is not None and task.state == "working"
            assert await asyncio.to_thread(p.wait, 5) == -signal.SIGKILL
            assert (await task_frame(conn, finished)).outcome == "stopped"
    finally:
        await conn.close()


async def test_a_first_report_on_a_look_that_failed_is_refused_and_nothing_is_recorded(
    server: GatewayServer, monkeypatch: pytest.MonkeyPatch
) -> None:
    ps = Ps(monkeypatch)
    with process() as p:
        ps.failing = True
        status, body = await report(server, name="Inbox triage", owner="Main", pid=p.pid)
        ps.failing = False
        assert status == 503 and "again" in body["error"], body
        assert server.board.tasks() == [] and p.poll() is None
        await begin(server, p)  # reported again, it is taken
        task = server.board.run_task("r1")
        assert task is not None and task.state == "working"


async def test_a_look_that_fails_at_startup_ends_no_run(state_dir: StateDir, monkeypatch: pytest.MonkeyPatch) -> None:
    ps = Ps(monkeypatch)
    with process() as p:
        first = await start(state_dir)
        await begin(first, p)
        await first.shutdown()
        ps.failing = True
        second = await start(state_dir)
        try:
            task = second.board.run_task("r1")
            assert task is not None and (task.state, task.outcome) == ("working", None)
            ps.failing = False
            await asyncio.sleep(0.2)
            assert task.state == "working" and p.poll() is None
        finally:
            await second.shutdown()


async def test_a_body_that_does_not_fit_is_refused_naming_the_field(server: GatewayServer) -> None:
    with process() as p:
        status, body = await report(server, "../x", name="X", owner="Main", pid=p.pid)
        assert status == 400 and body["error"].startswith("run:")
        status, body = await report(server, "r1", name="X", owner="Main", pid=p.pid, surprise=1)
        assert status == 400 and "surprise" in body["error"]
        status, body = await http(server, "POST", "/v1/board/run", b"{not json")
        assert status == 400 and "JSON" in body["error"]
        status, body = await http(server, "PUT", "/v1/board/schedule", {"jobs": [{"id": "x", "name": "X", "owner": "Main"}]})
        assert status == 400 and "a time or words" in body["error"]
    assert server.board.tasks() == [] and server.schedule.jobs() == []


async def test_a_report_for_an_ended_run_is_refused(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            p.kill()
            p.wait()
            before = await task_frame(conn, finished)
        with process() as later:
            for fields in ({"line": "Still here"}, {"outcome": "done"}, {"name": "X", "owner": "Main", "pid": later.pid}):
                assert await report(server, **fields) == (409, {"error": "that run has ended"})
        assert all(not isinstance(m, BoardTaskChanged) for m in await drain(conn, 0.2))
        assert (before.outcome, server.board.task("run-r1").outcome) == ("failed", "failed")  # type: ignore[union-attr]
    finally:
        await conn.close()


async def test_no_token_is_refused(server: GatewayServer) -> None:
    for method, path, body in (
        ("PUT", "/v1/board/schedule", JOBS),
        ("GET", "/v1/board/schedule", None),
        ("POST", "/v1/board/run", {"run": "r1"}),
    ):
        assert (await http(server, method, path, body, token=None))[0] == 401
        assert (await http(server, method, path, body, token="wrong"))[0] == 401
    assert server.schedule.jobs() == []


async def test_board_off_answers_404_and_writes_nothing(state_dir: StateDir) -> None:
    server = await start(state_dir, board={"enabled": False})
    conn, first = await attach(server)
    try:
        hello = next(m for m in first if isinstance(m, HelloServer))
        assert BOARD_CAPABILITY not in hello.capabilities and BOARD2_CAPABILITY not in hello.capabilities
        assert not any(isinstance(m, (BoardSnapshot, BoardSchedule)) for m in first)
        with process() as p:
            for method, path, body in (
                ("PUT", "/v1/board/schedule", JOBS),
                ("GET", "/v1/board/schedule", None),
                ("POST", "/v1/board/run", {"run": "r1", "name": "X", "owner": "Main", "pid": p.pid}),
            ):
                assert (await http(server, method, path, body))[0] == 404
                assert (await http(server, method, path, body, token=None))[0] == 401  # the token is asked for first
        await conn.send(dump(BoardEarlier(ts=TS, id="e1")))
        assert not any(isinstance(m, BoardHistory) for m in await drain(conn, 0.2))
        assert server.board.tasks() == [] and server.schedule.jobs() == []
        for name in ("board.json", "schedule.json", "board-earlier.json"):
            assert not (state_dir.path / name).exists()
    finally:
        await conn.close()
        await server.shutdown()


async def test_at_most_so_many_runs_are_open_at_once(server: GatewayServer) -> None:
    server.run_limit = 2
    with process() as p:
        await begin(server, p, "r1")
        await begin(server, p, "r2")
        status, body = await report(server, "r3", name="X", owner="Main", pid=p.pid)
        assert status == 400 and "2 runs" in body["error"]
        assert (await report(server, "r1", line="still reporting"))[0] == 200  # an open run is not shut out


# --- Stop ----------------------------------------------------------------------------


async def test_stop_ends_the_process_and_shows_stopped_by_you(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process(["sh", "-c", "sleep 30 & sleep 30"]) as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            assert await asyncio.to_thread(p.wait, 5) == -signal.SIGTERM
            task = await task_frame(conn, finished)
            assert (task.outcome, task.line) == ("stopped", None)
            assert await group_is_empty(p.pid)  # what it started went with it
            await conn.send(dump(BoardStop(ts=TS, id="s2", task="run-r1")))
            error = (await recv_until(conn, Error))[-1]
            assert (error.code, error.id) == ("board.not_running", "s2")
    finally:
        await conn.close()


async def test_stop_by_the_runs_one_agent_is_the_same_stop(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await conn.send(dump(BoardStop(ts=TS, id="s0", task="run-r1", agent="nobody")))
            assert (await recv_until(conn, Error))[-1].code == "board.unknown"
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1", agent="run-r1")))
            await asyncio.to_thread(p.wait, 5)
            assert (await task_frame(conn, finished)).outcome == "stopped"
    finally:
        await conn.close()


async def test_a_run_is_told_that_stop_was_pressed(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    server.run_kill_after = 60.0
    try:
        with deaf_process() as p:
            await begin(server, p)
            assert (await report(server, line="Working"))[1]["stop_requested"] is False
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            for _ in range(100):
                if server.board.run_stop_requested_at("r1") is not None:
                    break
                await asyncio.sleep(0.02)
            status, body = await report(server, line="Putting things away", outcome="done")
            assert (status, body) == (200, {"run": "r1", "state": "working", "stop_requested": True})
            p.kill()
            p.wait()
            # The person asked first: the end is theirs, whatever the run said of it afterwards.
            assert (await task_frame(conn, finished)).outcome == "stopped"
    finally:
        await conn.close()


async def test_a_run_that_ignores_term_is_killed(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    server.run_kill_after = 0.3
    try:
        with deaf_process() as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            assert await asyncio.to_thread(p.wait, 5) == -signal.SIGKILL
            assert (await task_frame(conn, finished)).outcome == "stopped"
    finally:
        await conn.close()


async def test_a_reused_id_is_not_signalled(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    server.run_watch = 60.0  # Stop gets there before the watch does
    await asyncio.sleep(0.1)
    try:
        with process() as p, process() as bystander:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            p.kill()
            p.wait()
            # The run's id is in use again, by a process that started at another time.
            task = server.board.task("run-r1")
            assert task is not None and task.process is not None
            task.process = (bystander.pid, task.process[1] + " (earlier)")
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            assert (await task_frame(conn, finished)).state == "finished"
            await asyncio.sleep(0.2)
            assert bystander.poll() is None  # the newcomer was left alone
    finally:
        await conn.close()


# --- an app that knows only board.v1 -------------------------------------------------

# What v0.37.0 sent for a conversation's task that is working, and for each of its agents.
V037_TASK_KEYS = {"id", "chat", "name", "state", "started", "owner_closed", "line", "asks", "counts", "models", "agents"}
V037_AGENT_KEYS = {"id", "kind", "description", "state", "started", "agent_type", "can_stop"}


async def raw_frames(conn: ClientConnection, until: str, timeout: float = 5.0) -> list[dict]:
    """Frames as they came off the wire, through the first of type ``until``."""
    got: list[dict] = []
    while True:
        got.append(json.loads(await asyncio.wait_for(conn.recv(), timeout)))
        if got[-1]["type"] == until:
            return got


async def test_a_v1_app_sees_no_run_and_no_schedule(server: GatewayServer, factory: EngineFactory, folder: Path) -> None:
    assert (await http(server, "PUT", "/v1/board/schedule", JOBS))[0] == 200
    with process() as p:
        await begin(server, p)
        conn, first = await attach(server, V1)
        try:
            snapshot = next(m for m in first if isinstance(m, BoardSnapshot))
            assert snapshot.tasks == [] and not any(isinstance(m, BoardSchedule) for m in first)
            await report(server, line="A new line")
            await http(server, "PUT", "/v1/board/schedule", {"jobs": JOBS["jobs"][:1]})
            p.kill()
            p.wait()
            for _ in range(100):
                if not server.board.open_runs():
                    break
                await asyncio.sleep(0.02)
            assert server.board.task("run-r1").state == "finished"  # type: ignore[union-attr]
            await conn.send(dump(BoardEarlier(ts=TS, id="e1")))
            number = await new_chat(conn, folder)
            await conn.send(dump(SessionRenew(ts=TS, id="r1", chat=number, log=False)))
            got = await recv_until(conn, SessionRenewed) + await drain(conn)
            assert not any(isinstance(m, (BoardTaskChanged, BoardSchedule, BoardHistory, BoardCleared)) for m in got)
            assert server.board.tasks() == []  # the run did leave: the app was only never told of it
        finally:
            await conn.close()


async def test_a_v1_app_is_sent_a_row_with_exactly_the_keys_it_had(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server, V1)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(started("a1", "tu1", is_backgrounded=True, subagent_type="Explore"), fake_result())
        await conn.send(json.dumps({"type": "message.send", "ts": TS, "chat": number, "text": "go"}))
        frame = (await raw_frames(conn, "board.task"))[-1]
        assert set(frame["task"]) == V037_TASK_KEYS
        assert [set(agent) for agent in frame["task"]["agents"]] == [V037_AGENT_KEYS]
    finally:
        await conn.close()
    again = await connect(ws_url(server, server.token))
    try:
        await again.send(dump(HelloClient(ts=TS, app_version="0.37.0", capabilities=V1)))
        snapshot = next(f for f in await raw_frames(again, "services.status") if f["type"] == "board.snapshot")
        assert [set(task) for task in snapshot["tasks"]] == [V037_TASK_KEYS]
    finally:
        await again.close()


async def test_a_v2_app_is_told_a_conversations_task_cannot_be_answered_or_stopped_whole(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(started("a1", "tu1", is_backgrounded=True), fake_result())
        await conn.send(json.dumps({"type": "message.send", "ts": TS, "chat": number, "text": "go"}))
        frame = (await raw_frames(conn, "board.task"))[-1]
        assert set(frame["task"]) == V037_TASK_KEYS | {"can_answer", "can_stop"}
        assert (frame["task"]["can_answer"], frame["task"]["can_stop"]) == (False, False)
    finally:
        await conn.close()


def test_what_an_app_without_v2_is_not_sent() -> None:
    from portico_gateway.messages import CardAsk, ChatHistory, Option, Question
    from portico_gateway.server import for_app

    v1, v2 = frozenset(V1), frozenset(V2)
    cleared = BoardCleared(ts=TS, tasks=["1:t:3", "run-r1", "2:w:wf-1"])
    assert for_app(cleared, v2) is cleared
    assert for_app(cleared, v1).tasks == ["1:t:3", "2:w:wf-1"]
    assert for_app(BoardCleared(ts=TS, tasks=["run-r1"]), v1) is None
    assert for_app(BoardSchedule(ts=TS, jobs=[]), v1) is None and for_app(BoardHistory(ts=TS), v1) is None
    assert for_app(BoardSchedule(ts=TS, jobs=[]), v2) is not None and for_app(BoardHistory(ts=TS), v2) is not None
    # A run's question in a conversation: an app from before runs gets the card without the new key.
    question = Question(question="Sign in?", header="Inbox triage", options=[Option(label="Done", description="")], detail="Open the tool.")
    card = CardAsk(ts=TS, chat=1, seq=4, id="c1", kind="question", title="Inbox triage", questions=[question])
    assert for_app(card, v2) is card
    assert for_app(card, v1).questions[0].detail is None and "detail" not in dump(for_app(card, v1))
    history = ChatHistory(ts=TS, chat=1, events=[card])
    assert "detail" not in dump(for_app(history, v1)) and "detail" in dump(for_app(history, v2))


# --- the schedule --------------------------------------------------------------------


async def test_the_schedule_reaches_a_v2_app_and_hides_a_job_while_it_runs(server: GatewayServer) -> None:
    conn, first = await attach(server)
    try:
        assert not any(isinstance(m, BoardSchedule) for m in first)  # nothing reported yet: no schedule is sent
        assert await http(server, "PUT", "/v1/board/schedule", JOBS) == (200, {"jobs": 2})
        sent = (await recv_until(conn, BoardSchedule))[-1]
        assert [(j.id, j.name, j.owner, j.next_run, j.when) for j in sent.jobs] == [
            ("inbox", "Inbox triage", "Main", "2026-12-24T15:00:00Z", "Weekdays 7:00 AM"),
            ("metrics", "Weekly metrics", "Metrics agent", None, "Mondays 8:00 AM"),
        ]
        assert await http(server, "PUT", "/v1/board/schedule", JOBS) == (200, {"jobs": 2})  # the same again: nothing to say
        with process() as p:
            await begin(server, p, job="inbox")
            assert await schedule_frame(conn) == ["Weekly metrics"]
            status, kept = await http(server, "GET", "/v1/board/schedule")
            assert status == 200 and [j["id"] for j in kept["jobs"]] == ["metrics", "inbox"]  # as sent, running or not
            assert kept["jobs"][1] == {
                "id": "inbox", "name": "Inbox triage", "owner": "Main", "next_run": "2026-12-24T15:00:00Z", "when": "Weekdays 7:00 AM",
            }
            p.kill()
            p.wait()
            assert await schedule_frame(conn) == ["Inbox triage", "Weekly metrics"]  # its run is over: it waits again
        assert await http(server, "PUT", "/v1/board/schedule", {"jobs": []}) == (200, {"jobs": 0})
        assert await schedule_frame(conn) == []
    finally:
        await conn.close()


async def test_the_schedule_outlives_the_gateway(state_dir: StateDir) -> None:
    server = await start(state_dir)
    try:
        assert (await http(server, "PUT", "/v1/board/schedule", JOBS))[0] == 200
    finally:
        await server.shutdown()
    again = await start(StateDir(state_dir.path))
    conn, first = await attach(again)
    try:
        kinds = [type(m) for m in first]
        assert kinds.index(BoardSchedule) == kinds.index(BoardSnapshot) + 1  # right after the snapshot
        assert [j.name for j in next(m for m in first if isinstance(m, BoardSchedule)).jobs] == ["Inbox triage", "Weekly metrics"]
    finally:
        await conn.close()
        await again.shutdown()


async def test_no_schedule_is_sent_until_a_deployment_reports_one(state_dir: StateDir) -> None:
    server = await start(state_dir)
    conn, first = await attach(server)
    try:
        assert any(isinstance(m, BoardSnapshot) for m in first)
        assert not any(isinstance(m, BoardSchedule) for m in first)
        # A run with no schedule behind it starts and ends: still no schedule to tell of.
        with process() as p:
            await begin(server, p)
            await task_frame(conn, lambda t: t.state == "working")
            p.kill()
            p.wait()
            got: list = []
            while not (isinstance(got[-1:] and got[-1], BoardTaskChanged) and finished(got[-1].task)):
                got.append(await recv(conn))
            assert not any(isinstance(m, BoardSchedule) for m in got)
        assert not (state_dir.path / "schedule.json").exists()
    finally:
        await conn.close()
        await server.shutdown()


async def test_a_reported_schedule_that_is_empty_is_still_sent(state_dir: StateDir) -> None:
    server = await start(state_dir)
    conn, first = await attach(server)
    try:
        assert not any(isinstance(m, BoardSchedule) for m in first)
        # The first report is an empty list: the deployment has a schedule, with nothing in it.
        assert await http(server, "PUT", "/v1/board/schedule", {"jobs": []}) == (200, {"jobs": 0})
        assert await schedule_frame(conn) == []
    finally:
        await conn.close()
        await server.shutdown()
    again = await start(StateDir(state_dir.path))
    conn, first = await attach(again)
    try:
        assert next(m for m in first if isinstance(m, BoardSchedule)).jobs == []  # kept: the column stays
    finally:
        await conn.close()
        await again.shutdown()


# --- a restart -----------------------------------------------------------------------


async def test_a_run_survives_a_gateway_restart(state_dir: StateDir) -> None:
    with process() as p:
        server = await start(state_dir)
        try:
            await begin(server, p, line="Reading 40 messages")
        finally:
            await server.shutdown()
        assert p.poll() is None  # stopping the gateway stops no run
        again = await start(StateDir(state_dir.path))
        conn, first = await attach(again)
        try:
            snapshot = next(m for m in first if isinstance(m, BoardSnapshot))
            assert [(t.id, t.state, t.line, t.can_stop) for t in snapshot.tasks] == [("run-r1", "working", "Reading 40 messages", True)]
            assert (await report(again, line="Still reading"))[0] == 200
            p.kill()
            p.wait()
            assert (await task_frame(conn, finished)).outcome == "failed"  # and it is still watched
        finally:
            await conn.close()
            await again.shutdown()


async def test_a_run_that_died_while_the_gateway_was_down_is_failed_in_the_first_snapshot(state_dir: StateDir) -> None:
    with process() as p:
        server = await start(state_dir)
        try:
            await begin(server, p)
        finally:
            await server.shutdown()
        p.kill()
        p.wait()
    again = await start(StateDir(state_dir.path))
    again.run_watch = 60.0  # the first snapshot has it, not a later look
    conn, first = await attach(again)
    try:
        snapshot = next(m for m in first if isinstance(m, BoardSnapshot))
        assert [(t.id, t.state, t.outcome, t.line) for t in snapshot.tasks] == [
            ("run-r1", "finished", "failed", "ended without saying why")
        ]
    finally:
        await conn.close()
        await again.shutdown()


async def test_a_run_stopped_just_before_a_restart_still_ends_as_stopped(state_dir: StateDir) -> None:
    with deaf_process() as p:
        server = await start(state_dir)
        server.run_kill_after = 60.0
        conn, _ = await attach(server)
        try:
            await begin(server, p)
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            for _ in range(100):
                if server.board.run_stop_requested_at("r1") is not None:
                    break
                await asyncio.sleep(0.02)
            assert server.board.run_stop_requested_at("r1") is not None and p.poll() is None
        finally:
            await conn.close()
            await server.shutdown()
        again = await start(StateDir(state_dir.path))
        again.run_kill_after = 60.0
        conn, first = await attach(again)
        try:
            snapshot = next(m for m in first if isinstance(m, BoardSnapshot))
            assert [(t.id, t.state) for t in snapshot.tasks] == [("run-r1", "working")]
            assert (await report(again, line="Nearly out"))[1]["stop_requested"] is True  # the new gateway still knows
            p.kill()
            p.wait()
            assert (await task_frame(conn, finished)).outcome == "stopped"
        finally:
            await conn.close()
            await again.shutdown()


async def test_the_wait_before_the_kill_is_counted_across_a_restart(state_dir: StateDir) -> None:
    with deaf_process() as p:
        server = await start(state_dir)
        server.run_kill_after = 60.0
        conn, _ = await attach(server)
        try:
            await begin(server, p)
            await conn.send(dump(BoardStop(ts=TS, id="s1", task="run-r1")))
            for _ in range(100):
                if server.board.run_stop_requested_at("r1") is not None:
                    break
                await asyncio.sleep(0.02)
        finally:
            await conn.close()
            await server.shutdown()
        # The stop is on record as asked long enough ago: the gateway that starts now finishes it.
        kept = json.loads((state_dir.path / "board.json").read_text())
        kept["tasks"][0]["stop_requested"] = "2026-01-01T00:00:00Z"
        (state_dir.path / "board.json").write_text(json.dumps(kept))
        again = await start(StateDir(state_dir.path))
        try:
            assert await asyncio.to_thread(p.wait, 5) == -signal.SIGKILL
            for _ in range(100):
                if not again.board.open_runs():
                    break
                await asyncio.sleep(0.02)
            assert again.board.task("run-r1").outcome == "stopped"  # type: ignore[union-attr]
        finally:
            await again.shutdown()


# --- a new session, and earlier ------------------------------------------------------


async def test_main_renewal_clears_a_finished_run_into_earlier(state_dir: StateDir, folder: Path) -> None:
    server = await start(state_dir, presentation="single")
    conn, _ = await attach(server)
    try:
        number = await new_chat(conn, folder)
        with process() as p, process() as q:
            await begin(server, p, "r1", job="inbox")
            await begin(server, q, "r2", name="Weekly metrics", owner="Metrics agent")
            await report(server, "r1", outcome="failed", reason="the source site was down")
            p.kill()
            p.wait()
            await task_frame(conn, finished)
            await conn.send(dump(SessionRenew(ts=TS, id="n1", chat=number, log=False)))
            got = await recv_until(conn, SessionRenewed) + await drain(conn)
            assert [m.tasks for m in got if isinstance(m, BoardCleared)] == [["run-r1"]]
            assert [t.id for t in server.board.tasks()] == ["run-r2"]  # a run still working stays
            await conn.send(dump(BoardEarlier(ts=TS, id="e1")))
            history = (await recv_until(conn, BoardHistory))[-1]
            assert (history.id, history.more, history.cursor) == ("e1", False, None)
            assert [(r.id, r.name, r.owner, r.outcome, r.reason) for r in history.runs] == [
                ("run-r1", "Inbox triage", "Mail agent", "failed", "the source site was down")
            ]
            assert history.runs[0].started and history.runs[0].ended
            assert (state_dir.path / "board-earlier.json").exists()
    finally:
        await conn.close()
        await server.shutdown()


async def test_where_there_is_no_main_a_sessions_renewal_clears_the_finished_runs_too(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    assert server.config.presentation == "multiple"
    conn, _ = await attach(server)
    try:
        one = await new_chat(conn, folder, id="c1")
        two = await new_chat(conn, folder, id="c2")
        for number, agent in ((one, "a1"), (two, "a2")):
            engine = factory.engines[-1 if number == two else -2]
            engine.script(started(agent, f"tu-{agent}", is_backgrounded=True), fake_result())
            await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
            await task_frame(conn, lambda t: t.chat == number and t.state == "working")
            await drain(conn)
            await engine.arrive(notified(agent, "completed", "done"))
            await task_frame(conn, lambda t: t.chat == number and finished(t))
        with process() as p, process() as q:
            await begin(server, p, "r1")
            await begin(server, q, "r2")
            p.kill()
            p.wait()
            await task_frame(conn, lambda t: t.id == "run-r1" and finished(t))
            await conn.send(dump(SessionRenew(ts=TS, id="n1", chat=one, log=False)))
            got = await recv_until(conn, SessionRenewed) + await drain(conn)
            cleared = [m.tasks for m in got if isinstance(m, BoardCleared)]
            assert [sorted(ids) for ids in cleared] == [[f"{one}:t:1", "run-r1"]]
            assert sorted(t.id for t in server.board.tasks()) == [f"{two}:t:1", "run-r2"]  # the other session's work stays
            await conn.send(dump(BoardEarlier(ts=TS, id="e1")))
            assert [r.id for r in (await recv_until(conn, BoardHistory))[-1].runs] == ["run-r1"]
    finally:
        await conn.close()


async def test_earlier_is_paged_and_a_page_may_end_among_runs_that_ended_together(server: GatewayServer) -> None:
    conn, _ = await attach(server)
    try:
        for i in range(45):  # 45 runs that all ended in one second
            server.earlier.add({
                "id": f"run-t{i:02d}", "name": f"Run {i}", "owner": "Main", "job": None, "outcome": "done", "reason": None,
                "started": "2026-12-23T10:00:00Z", "ended": "2026-12-23T10:05:00Z",
            })
        seen: list[str] = []
        cursor: str | None = None
        sizes: list[int] = []
        for page in range(4):
            await conn.send(dump(BoardEarlier(ts=TS, id=f"e{page}", cursor=cursor)))
            history = (await recv_until(conn, BoardHistory))[-1]
            assert history.id == f"e{page}"
            sizes.append(len(history.runs))
            seen += [r.id for r in history.runs]
            assert (history.cursor is not None) == history.more
            if not history.more:
                break
            cursor = history.cursor
        assert sizes == [20, 20, 5]
        assert seen == [f"run-t{i:02d}" for i in reversed(range(45))]  # each once, none skipped
    finally:
        await conn.close()
