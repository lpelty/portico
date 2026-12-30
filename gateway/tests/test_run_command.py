"""v0.38 (PORT-150): ``portico-gateway board``, the command a deployment's script reports its work with.

The command is run the way a script runs it: against a gateway this file
starts, found through the state folder. Every process here is one this
file starts and ends.
"""

from __future__ import annotations

import asyncio
import io
import json
import os
import subprocess
import sys
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from websockets.asyncio.client import ClientConnection

from portico_gateway import REPO_ROOT
from portico_gateway.__main__ import main
from portico_gateway.messages import BoardAnswer, BoardStop, CardAnswer, CardAsk, dump
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.test_board_answer_server import CAPS, eventually, row
from tests.test_board_runs_server import TS, attach, begin, deaf_process, process, report, start, unused_pid
from tests.test_runs import terminal_leader
from tests.test_turns import new_chat, recv_until

SAMPLE = REPO_ROOT / "examples" / "board-sample" / "run.sh"
JOBS = [
    {"id": "inbox", "name": "Inbox triage", "owner": "Main", "when": "Weekdays 7:00 AM"},
    {"id": "metrics", "name": "Weekly metrics", "owner": "Metrics agent", "next_run": "2026-12-28T16:00:00Z"},
]


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "demo"
    path.mkdir()
    return path


@pytest.fixture
async def server(state_dir: StateDir) -> AsyncIterator[GatewayServer]:
    srv = await start(state_dir, presentation="single")
    try:
        yield srv
    finally:
        await srv.shutdown()


async def board(*argv: str) -> int:
    """``portico-gateway board <argv>``, off the event loop the gateway under test runs on."""
    return await asyncio.to_thread(main, ["board", *argv])


async def app(server: GatewayServer, folder: Path) -> tuple[ClientConnection, int]:
    """An app with ``board.v2`` and a Main to answer in."""
    conn, _ = await attach(server, CAPS)
    return conn, await new_chat(conn, folder)


async def answer_on_the_card(conn: ClientConnection, server: GatewayServer, text: str) -> CardAsk:
    """Wait for run ``r1`` to ask, put its question in Main and answer it there."""
    await eventually(lambda: server.board.run_task("r1") is not None and row(server).can_answer)
    await conn.send(dump(BoardAnswer(ts=TS, id="ans", task="run-r1", where="main")))
    card = (await recv_until(conn, CardAsk))[-1]
    assert card.questions
    await conn.send(dump(CardAnswer(ts=TS, chat=card.chat, id=card.id, answer={"answers": {card.questions[0].question: text}})))
    return card


# --- a run, start to end -----------------------------------------------------------------


async def test_start_without_a_pid_is_a_usage_error(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    # The process named is the one Stop ends. There is no guessing it: typed at a terminal, the caller is the person's shell.
    assert await board("run", "start", "r1", "--name", "Inbox triage", "--owner", "Mail agent", "--job", "inbox") == 2
    out, err = capsys.readouterr()
    assert out == "" and len(err.splitlines()) == 1 and "--pid $$" in err and "the process that does the work" in err
    assert server.board.tasks() == []


async def test_start_takes_a_pid_and_line_says_what_it_is_doing(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    with process() as p:
        assert await board("run", "start", "r1", "--name", "Inbox triage", "--owner", "Main", "--pid", str(p.pid)) == 0
        task = server.board.run_task("r1")
        assert task is not None and task.process is not None and task.process[0] == p.pid
        assert await board("run", "line", "r1", "Filing the receipts") == 0
        assert task.line == "Filing the receipts"
    assert capsys.readouterr() == ("", "")  # nothing to say when it went well: a script's output stays its own


async def test_end_failed_carries_the_reason(server: GatewayServer) -> None:
    with process() as p:
        await begin(server, p)
        assert await board("run", "end", "r1", "failed", "--reason", "the source site was down") == 0
        task = server.board.run_task("r1")
        assert task is not None and task.state == "working"  # said, not done: the process is still there
        p.kill()
        p.wait()
        await eventually(lambda: task.state == "finished")
        assert (task.outcome, task.line) == ("failed", "the source site was down")


async def test_end_done_names_the_end(server: GatewayServer) -> None:
    with process() as p:
        await begin(server, p)
        assert await board("run", "end", "r1", "done") == 0
        p.kill()
        p.wait()
        task = server.board.run_task("r1")
        assert task is not None
        await eventually(lambda: task.state == "finished")
        assert task.outcome == "done"


async def test_a_report_the_gateway_refuses_is_exit_1_with_its_words(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    assert await board("run", "start", "r9", "--name", "Inbox triage", "--owner", "Main", "--pid", str(unused_pid())) == 1
    out, err = capsys.readouterr()
    assert out == "" and "no process with that id" in err and len(err.splitlines()) == 1
    with terminal_leader() as shell:
        assert await board("run", "start", "r9", "--name", "Inbox triage", "--owner", "Main", "--pid", str(shell)) == 1
        out, err = capsys.readouterr()
        assert out == "" and "terminal's own shell" in err and len(err.splitlines()) == 1
    assert server.board.tasks() == []
    with process() as p:
        await begin(server, p)
        p.kill()
        p.wait()
        await eventually(lambda: not server.board.open_runs())
        assert await board("run", "end", "r1", "done") == 1
        assert "that run has ended" in capsys.readouterr().err


# --- asking ------------------------------------------------------------------------------


async def test_ask_prints_the_answer(server: GatewayServer, folder: Path, capsys: pytest.CaptureFixture[str]) -> None:
    conn, _ = await app(server, folder)
    try:
        with process() as p:
            await begin(server, p)
            asking = asyncio.create_task(board(
                "run", "ask", "r1", "--title", "Needs you to sign in to the survey tool",
                "--detail", "Open the tool and sign in, then say done.", "--option", "Done", "--option", "Skip it today",
                "--poll", "0.05",
            ))
            card = await answer_on_the_card(conn, server, "Done")
            assert card.questions is not None
            question = card.questions[0]
            assert (question.question, question.detail) == ("Needs you to sign in to the survey tool", "Open the tool and sign in, then say done.")
            assert [o.label for o in question.options] == ["Done", "Skip it today"]
            assert await asyncio.wait_for(asking, 10) == 0
            assert capsys.readouterr().out == "Done\n"
    finally:
        await conn.close()


async def test_ask_exits_3_when_stopped(server: GatewayServer, folder: Path, capsys: pytest.CaptureFixture[str]) -> None:
    conn, _ = await app(server, folder)
    server.run_kill_after = 60.0
    try:
        with deaf_process() as p:
            await begin(server, p)
            asking = asyncio.create_task(board("run", "ask", "r1", "--title", "Carry on?", "--poll", "0.05"))
            await eventually(lambda: row(server).can_answer)
            await conn.send(dump(BoardStop(ts=TS, id="stop", task="run-r1")))
            assert await asyncio.wait_for(asking, 10) == 3
            assert capsys.readouterr().out == ""
    finally:
        await conn.close()


async def test_ask_exits_4_on_timeout(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    with process() as p:
        await begin(server, p)
        assert await board("run", "ask", "r1", "--title", "Carry on?", "--timeout", "0.3", "--poll", "0.05") == 4
        assert capsys.readouterr().out == ""
        assert row(server).state == "needs_you"  # the question is still the person's to answer


async def test_ask_exits_5_when_the_question_is_gone(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    with process() as p:
        await begin(server, p)
        asking = asyncio.create_task(board("run", "ask", "r1", "--title", "Carry on?", "--poll", "0.05"))
        await eventually(lambda: row(server).can_answer)
        await report(server, ask={"id": "another", "title": "Something else"})
        assert await asyncio.wait_for(asking, 10) == 5
        assert capsys.readouterr().out == ""


# --- the gateway came up after the run began ---------------------------------------------


async def test_a_run_the_gateway_never_heard_of_does_not_fail_the_job(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    # ``start`` was sent while no gateway ran (exit 0, nothing recorded); the app was opened mid-run.
    for form in (["run", "line", "r1", "Reading"], ["run", "end", "r1", "done"], ["run", "end", "r1", "failed", "--reason", "it broke"]):
        assert await board(*form) == 0, form
        out, err = capsys.readouterr()
        assert out == "" and len(err.splitlines()) == 1 and "nothing was reported" in err and "start" in err, (form, err)
    assert server.board.tasks() == []


async def test_ask_for_a_run_the_gateway_never_heard_of_is_exit_6(server: GatewayServer, capsys: pytest.CaptureFixture[str]) -> None:
    assert await board("run", "ask", "r1", "--title", "Carry on?", "--poll", "0.05") == 6  # as with no gateway: nobody can answer
    out, err = capsys.readouterr()
    assert out == "" and len(err.splitlines()) == 1 and "nobody can answer" in err
    assert server.board.tasks() == []


# --- no gateway, or no Board -------------------------------------------------------------


def test_no_gateway_is_exit_0_and_one_line(
    state_dir: StateDir, tmp_path: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    jobs = tmp_path / "jobs.json"
    jobs.write_text(json.dumps({"jobs": JOBS}))
    forms: list[list[str]] = [
        ["schedule", str(jobs)],
        ["run", "start", "r1", "--name", "Inbox triage", "--owner", "Main", "--pid", "4242"],
        ["run", "line", "r1", "Reading"],
        ["run", "end", "r1", "done"],
        ["run", "end", "r1", "failed", "--reason", "it broke"],
    ]
    for form in forms:
        # A scheduled job does not fail because Portico is closed.
        assert main(["board", *form]) == 0, form
        out, err = capsys.readouterr()
        assert out == "" and len(err.splitlines()) == 1 and "no gateway" in err, (form, err)
    assert list(state_dir.path.iterdir()) == []  # and looking for one wrote nothing


def test_ask_with_no_gateway_is_exit_6(state_dir: StateDir, capsys: pytest.CaptureFixture[str]) -> None:
    assert main(["board", "run", "ask", "r1", "--title", "Carry on?"]) == 6  # nobody can answer
    out, err = capsys.readouterr()
    assert out == "" and len(err.splitlines()) == 1 and "no gateway" in err


async def test_with_the_board_off_it_is_exit_0_and_one_line(state_dir: StateDir, capsys: pytest.CaptureFixture[str]) -> None:
    server = await start(state_dir, board={"enabled": False})
    capsys.readouterr()  # the gateway's own ready line
    try:
        with process() as p:
            assert await board("run", "start", "r1", "--name", "Inbox triage", "--owner", "Main", "--pid", str(p.pid)) == 0
            out, err = capsys.readouterr()
            assert out == "" and len(err.splitlines()) == 1 and "Board is off" in err
            assert await board("run", "ask", "r1", "--title", "Carry on?", "--poll", "0.05") == 6
    finally:
        await server.shutdown()


# --- the schedule ------------------------------------------------------------------------


async def test_schedule_reads_standard_input(server: GatewayServer, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sys, "stdin", io.StringIO(json.dumps({"jobs": JOBS})))
    assert await board("schedule", "-") == 0
    assert [(j.id, j.when, j.next_run) for j in server.schedule.jobs()] == [
        ("inbox", "Weekdays 7:00 AM", None), ("metrics", None, "2026-12-28T16:00:00Z"),
    ]


async def test_schedule_reads_a_file_holding_the_jobs_alone(
    server: GatewayServer, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    jobs = tmp_path / "jobs.json"
    jobs.write_text(json.dumps(JOBS[:1]))  # the list, with no {"jobs": …} around it
    assert await board("schedule", str(jobs)) == 0
    assert [j.id for j in server.schedule.jobs()] == ["inbox"]
    jobs.write_text("{not json")
    assert await board("schedule", str(jobs)) == 2
    assert await board("schedule", str(tmp_path / "missing.json")) == 2
    jobs.write_text(json.dumps([{"id": "x", "name": "X", "owner": "Main"}]))
    assert await board("schedule", str(jobs)) == 1  # read, sent, and refused: a job needs a time or words
    assert "a time or words" in capsys.readouterr().err
    assert [j.id for j in server.schedule.jobs()] == ["inbox"]  # a refused list changes nothing


# --- the sample a deployment copies ------------------------------------------------------


async def test_the_sample_script_is_a_whole_run(server: GatewayServer, folder: Path) -> None:
    conn, _ = await app(server, folder)
    env = {
        **os.environ,
        "PORTICO_GATEWAY_CLI": f"{sys.executable} -m portico_gateway",
        "PYTHONPATH": str(REPO_ROOT / "gateway"),
        "BOARD_SAMPLE_PAUSE": "0",
        "BOARD_SAMPLE_RUN": "r1",
    }
    try:
        with process(["sh", str(SAMPLE)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            await eventually(lambda: server.board.run_task("r1") is not None, timeout=10)
            task = server.board.run_task("r1")
            assert task is not None and task.process is not None and task.process[0] == p.pid
            assert [j.id for j in server.schedule.jobs()] == ["sample-inbox", "sample-metrics", "sample-tidy"]
            assert task.job == "sample-inbox" and "sample-inbox" not in [j.id for j in server.board_schedule().jobs]
            await answer_on_the_card(conn, server, "Done")
            assert await asyncio.to_thread(p.wait, 20) == 0
            await eventually(lambda: task.state == "finished")
            assert task.outcome == "done"
            assert p.stdout is not None and b"Done" in p.stdout.read()
    finally:
        await conn.close()


async def test_the_sample_script_does_not_fail_when_the_gateway_came_up_after_its_start(
    server: GatewayServer, tmp_path: Path
) -> None:
    # The command as it is with no gateway for ``run start`` (exit 0, nothing sent), and the real one for the rest.
    cli = tmp_path / "cli"
    cli.write_text(
        '#!/bin/sh\nif [ "$1 $2 $3" = "board run start" ]; then exit 0; fi\n'
        f'exec "{sys.executable}" -m portico_gateway "$@"\n'
    )
    cli.chmod(0o755)
    env = {
        **os.environ,
        "PORTICO_GATEWAY_CLI": str(cli),
        "PYTHONPATH": str(REPO_ROOT / "gateway"),
        "BOARD_SAMPLE_PAUSE": "0",
        "BOARD_SAMPLE_RUN": "r1",
    }
    with process(["sh", str(SAMPLE)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
        assert await asyncio.to_thread(p.wait, 30) == 0
        assert p.stdout is not None and b"going on without an answer" in p.stdout.read()
    assert server.board.tasks() == []
    assert [j.id for j in server.schedule.jobs()] == ["sample-inbox", "sample-metrics", "sample-tidy"]


async def test_the_sample_script_reports_failed_when_it_is_cut_short(server: GatewayServer) -> None:
    env = {
        **os.environ,
        "PORTICO_GATEWAY_CLI": f"{sys.executable} -m portico_gateway",
        "PYTHONPATH": str(REPO_ROOT / "gateway"),
        "BOARD_SAMPLE_PAUSE": "0",
        "BOARD_SAMPLE_RUN": "r1",
    }
    with process(["sh", str(SAMPLE)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
        await eventually(lambda: server.board.run_task("r1") is not None and row(server).state == "needs_you", timeout=10)
        os.killpg(p.pid, 15)  # not the person's Stop: something else ended it, and what it started, while it waited
        await asyncio.to_thread(p.wait, 10)
        task = server.board.run_task("r1")
        assert task is not None
        await eventually(lambda: task.state == "finished")
        assert task.outcome == "failed" and task.line and "cut short" in task.line
