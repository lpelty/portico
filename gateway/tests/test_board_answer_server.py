"""v0.38 (PORT-152): a run's question, answered in a new thread or in Main.

The run asks over HTTP and waits; the person says on the Board where they
will answer; the gateway puts a question card in that conversation, and
what the person answers there goes back to the run. Every process here is
one this file starts and ends.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Callable
from pathlib import Path
from typing import Any

import pytest
from websockets.asyncio.client import ClientConnection

from portico_gateway.messages import (
    BoardAnswer, BoardSnapshot, BoardStop, BoardTaskChanged, BoardTaskRow, CardAnswer, CardAsk, CardCancel, ChatList,
    ChatNotice, ChatState, Error, MessageSend, SessionRenew, SessionRenewed, ThreadClose, ThreadDiscard, ThreadStart, dump,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.conftest import fake_result
from tests.test_agents import started
from tests.test_board_runs_server import TS, V2, attach as attach_app, begin, deaf_process, http, process, report, start
from tests.test_sessions import drain
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

CAPS = ["threads.v1", *V2]
RUN = "run-r1"
ASK: dict[str, Any] = {
    "id": "a1",
    "title": "Needs you to sign in to the survey tool",
    "detail": "Open the tool and sign in, then say done.",
    "options": ["Done", "Skip it today"],
}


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
    """One Main with its threads beside it (the default limit, two)."""
    srv = await start(state_dir, factory, presentation="single")
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach(server: GatewayServer) -> ClientConnection:
    conn, _ = await attach_app(server, CAPS)
    return conn


async def eventually(check: Callable[[], bool], timeout: float = 5.0) -> None:
    """Wait until ``check()`` holds."""
    deadline = asyncio.get_running_loop().time() + timeout
    while not check():
        assert asyncio.get_running_loop().time() < deadline, "it never came about"
        await asyncio.sleep(0.02)


def row(server: GatewayServer, task: str = RUN) -> BoardTaskRow:
    """The run's row as an app would be sent it now."""
    found = server.board.task(task)
    assert found is not None
    return server._board_row(found)


async def poll(server: GatewayServer, ask: str = "a1", run: str = "r1") -> dict:
    status, body = await http(server, "POST", "/v1/board/run/answer", {"run": run, "ask": ask})
    assert status == 200, body
    return body


async def asking(server: GatewayServer, conn: ClientConnection, folder: Path, p: Any, ask: dict | None = None) -> int:
    """Main exists, the run ``r1`` (the process ``p``) has asked; Main's number."""
    main = await new_chat(conn, folder)
    await begin(server, p)
    status, body = await report(server, ask=ASK if ask is None else ask)
    assert (status, body["state"]) == (200, "needs_you")
    await eventually(lambda: row(server).state == "needs_you")
    await drain(conn, 0.1)
    return main


async def answer_in(conn: ClientConnection, where: str, id: str = "ans") -> CardAsk:
    """``board.answer`` for the run, and the card that follows."""
    await conn.send(dump(BoardAnswer(ts=TS, id=id, task=RUN, where=where)))  # type: ignore[arg-type]
    card = (await recv_until(conn, CardAsk))[-1]
    assert isinstance(card, CardAsk)
    return card


async def give(conn: ClientConnection, card: CardAsk, text: str) -> None:
    """The person's answer on ``card``."""
    assert card.questions
    await conn.send(dump(CardAnswer(ts=TS, chat=card.chat, id=card.id, answer={"answers": {card.questions[0].question: text}})))


async def refused(conn: ClientConnection, id: str) -> Error:
    while True:
        msg = await recv(conn)
        if isinstance(msg, Error) and msg.id == id:
            return msg


# --- the question waits on the Board ---------------------------------------------------


async def test_a_run_gets_no_thread_before_the_person_answers(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await new_chat(conn, folder)
            await begin(server, p)
            assert (await report(server, ask=ASK))[1] == {"run": "r1", "state": "needs_you", "stop_requested": False}
            got = await drain(conn)
            sent = [m.task for m in got if isinstance(m, BoardTaskChanged)][-1]
            assert (sent.state, sent.line, sent.detail) == ("needs_you", ASK["title"], ASK["detail"])
            assert (sent.can_answer, sent.asked_in, sent.asks, sent.can_stop) == (True, None, [], True)
            assert not any(isinstance(m, CardAsk) for m in got)  # it is nobody's card yet
            assert [c.number for c in server.registry.chats()] == [main]
            assert server.registry.get(main).state == "idle"
            assert await poll(server) == {"state": "waiting", "answer": None, "stop_requested": False}
    finally:
        await conn.close()


async def test_answer_in_main_puts_a_question_card_in_main(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            assert (card.chat, card.kind, card.title, card.tool_use_id) == (main, "question", "Inbox triage", None)
            assert card.questions is not None and len(card.questions) == 1
            question = card.questions[0]
            assert (question.question, question.header, question.detail) == (ASK["title"], "Inbox triage", ASK["detail"])
            assert [(o.label, o.description) for o in question.options] == [("Done", ""), ("Skip it today", "")]
            assert question.multi_select is False
            await eventually(lambda: row(server).asked_in == main)
            assert (row(server).state, row(server).can_answer, row(server).asks) == ("needs_you", False, [])
            assert [c.number for c in server.registry.chats()] == [main]
            assert server.registry.get(main).state == "waiting on you"
            assert (await poll(server))["state"] == "waiting"
    finally:
        await conn.close()


async def test_answer_in_a_new_thread_opens_one_and_asks_there(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            await conn.send(dump(BoardAnswer(ts=TS, id="ans", task=RUN, where="thread")))
            got = await recv_until(conn, CardAsk)
            opened = next(m for m in got if isinstance(m, ChatState) and m.id == "ans")
            card = got[-1]
            [thread] = server.registry.open_threads()
            assert (opened.chat, opened.state) == (thread.number, "idle")
            assert any(isinstance(m, ChatList) and len(m.chats) == 2 for m in got)
            assert card.chat == thread.number != main and thread.parent == main
            assert len(server.registry.chats()) == 2
            await eventually(lambda: row(server).asked_in == thread.number)
            assert row(server).can_answer is False
            assert server.registry.get(main).state == "idle"  # Main was not touched
    finally:
        await conn.close()


async def test_the_answer_reaches_the_run_and_the_card_returns_to_working(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            assert (await poll(server))["state"] == "waiting"  # the run waits until then
            await give(conn, card, "Done")
            await eventually(lambda: row(server).state == "working")
            assert await poll(server) == {"state": "answered", "answer": "Done", "stop_requested": False}
            assert await poll(server) == {"state": "answered", "answer": "Done", "stop_requested": False}  # until its next report
            assert (row(server).can_answer, row(server).asked_in, row(server).detail) == (False, None, None)
            assert row(server).line != ASK["title"]  # the question is no longer what is happening
            await eventually(lambda: server.registry.get(main).state == "idle")
            assert (await report(server, line="Carrying on"))[1]["state"] == "working"
            assert (await poll(server))["state"] == "gone"  # the run went on: the answer is not kept
    finally:
        await conn.close()


async def test_an_answer_the_person_typed_is_handed_over_as_typed(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            await asking(server, conn, folder, p, {"id": "a1", "title": "Which list?"})
            card = await answer_in(conn, "main")
            assert card.questions is not None and card.questions[0].options == [] and card.questions[0].detail is None
            await give(conn, card, "The one from March, not the newest")
            await eventually(lambda: row(server).state == "working")
            assert (await poll(server))["answer"] == "The one from March, not the newest"
    finally:
        await conn.close()


async def test_the_conversation_keeps_a_record_of_the_question_and_the_answer(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            await give(conn, card, "Done")
            notice = (await recv_until(conn, ChatNotice))[-1]
            assert notice.chat == main and notice.seq is not None  # stamped: a replay of the conversation has it
            assert notice.text == f"Inbox triage asked: {ASK['title']}\nYou answered: Done"
    finally:
        await conn.close()


async def test_a_thread_that_answered_a_runs_question_is_not_discarded(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            await asking(server, conn, folder, p)
            card = await answer_in(conn, "thread")
            [thread] = server.registry.open_threads()
            # The answer and the person leaving the thread, one right after the other.
            await give(conn, card, "Done")
            await conn.send(dump(ThreadDiscard(ts=TS, id="gone", chat=thread.number)))
            assert (await refused(conn, "gone")).code == "thread.used"
            assert server.registry.open_threads() == [thread]
            await eventually(lambda: row(server).state == "working")
            assert (await poll(server))["answer"] == "Done"
    finally:
        await conn.close()


async def test_a_thread_whose_question_was_not_answered_can_still_be_discarded(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            await asking(server, conn, folder, p)
            card = await answer_in(conn, "thread")
            [thread] = server.registry.open_threads()
            await conn.send(dump(CardAnswer(ts=TS, chat=card.chat, id=card.id, answer={"declined": "dismissed"})))
            await eventually(lambda: row(server).can_answer)  # the question is back on the Board
            await conn.send(dump(ThreadDiscard(ts=TS, id="gone", chat=thread.number)))
            await eventually(lambda: server.registry.open_threads() == [])
            got = await drain(conn, 0.2)
            assert not any(isinstance(m, ChatNotice) for m in got)
    finally:
        await conn.close()


# --- where it may be answered ----------------------------------------------------------


async def test_at_the_thread_limit_a_thread_answer_is_refused_and_opens_nothing(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            for n in (1, 2):
                await conn.send(dump(ThreadStart(ts=TS, id=f"t{n}", chat=main)))
                await recv_until(conn, ChatList)
            assert len(server.registry.chats()) == 3
            await conn.send(dump(BoardAnswer(ts=TS, id="ans", task=RUN, where="thread")))
            assert (await refused(conn, "ans")).code == "thread.limit"
            assert not any(isinstance(m, CardAsk) for m in await drain(conn, 0.2))
            assert len(server.registry.chats()) == 3
            assert (row(server).can_answer, row(server).asked_in) == (True, None)
            assert (await answer_in(conn, "main", "ans2")).chat == main  # Main is still a place to answer
    finally:
        await conn.close()


async def test_where_there_are_no_threads_only_main_answers(state_dir: StateDir, folder: Path) -> None:
    server = await start(state_dir, presentation="multiple")
    conn = await attach(server)
    try:
        with process() as p:
            await begin(server, p)
            await report(server, ask=ASK)
            await eventually(lambda: row(server).can_answer)
            await conn.send(dump(BoardAnswer(ts=TS, id="none", task=RUN, where="main")))
            assert (await refused(conn, "none")).code == "board.no_conversation"  # nothing is open to answer in
            first = await new_chat(conn, folder, id="c1")
            newest = await new_chat(conn, folder, id="c2")
            await conn.send(dump(BoardAnswer(ts=TS, id="thr", task=RUN, where="thread")))
            assert (await refused(conn, "thr")).code == "threads.off"
            assert row(server).can_answer
            card = await answer_in(conn, "main")
            assert card.chat == newest != first
    finally:
        await conn.close()
        await server.shutdown()


async def test_answer_on_a_task_with_no_question_is_refused(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await new_chat(conn, folder)
            await begin(server, p)
            await conn.send(dump(BoardAnswer(ts=TS, id="b1", task="run-nope", where="main")))
            assert (await refused(conn, "b1")).code == "board.unknown"
            await conn.send(dump(BoardAnswer(ts=TS, id="b2", task=RUN, where="main")))
            assert (await refused(conn, "b2")).code == "board.no_question"  # it is working: it asked nothing
            factory.last.script(started("a1", "tu1", is_backgrounded=True), fake_result())
            await conn.send(dump(MessageSend(ts=TS, chat=main, text="go")))
            await eventually(lambda: server.board.task(f"{main}:t:1") is not None)
            await conn.send(dump(BoardAnswer(ts=TS, id="b3", task=f"{main}:t:1", where="main")))
            assert (await refused(conn, "b3")).code == "board.no_question"  # a conversation's work is answered there
            await report(server, ask=ASK)
            await eventually(lambda: row(server).can_answer)
            card = await answer_in(conn, "main", "b4")
            await conn.send(dump(BoardAnswer(ts=TS, id="b5", task=RUN, where="main")))
            assert (await refused(conn, "b5")).code == "board.no_question"  # it is in a conversation already
            assert [c.id for c in server.cards.open_cards(server.registry.get(main))] == [card.id]
    finally:
        await conn.close()


# --- the card goes away before it is answered -------------------------------------------


async def test_closing_the_thread_before_answering_offers_answer_again(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "thread")
            [thread] = server.registry.open_threads()
            await eventually(lambda: row(server).asked_in == thread.number)
            await conn.send(dump(ThreadClose(ts=TS, id="close", chat=thread.number, log=False)))
            got = await recv_until(conn, ChatList, timeout=10) + await drain(conn)
            assert [m.id for m in got if isinstance(m, CardCancel)] == [card.id]
            await eventually(lambda: row(server).can_answer)
            assert (row(server).state, row(server).asked_in, row(server).line) == ("needs_you", None, ASK["title"])
            assert (await poll(server))["state"] == "waiting"  # the run keeps waiting
            again = await answer_in(conn, "main", "ans2")
            assert again.chat == main and again.id != card.id
            await give(conn, again, "Done")
            await eventually(lambda: row(server).state == "working")
            assert (await poll(server))["answer"] == "Done"
    finally:
        await conn.close()


async def test_a_new_main_session_before_answering_offers_answer_again(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            await conn.send(dump(SessionRenew(ts=TS, id="new", chat=main, log=False)))
            got = await recv_until(conn, SessionRenewed) + await drain(conn)
            assert [m.id for m in got if isinstance(m, CardCancel)] == [card.id]
            await eventually(lambda: row(server).can_answer)
            assert row(server).state == "needs_you"  # asking is not finished work: the renewal leaves it
            following = server.registry.main()
            assert following is not None and following.number != main
            assert (await answer_in(conn, "main", "ans2")).chat == following.number
    finally:
        await conn.close()


async def test_a_question_the_person_dismisses_goes_back_to_the_board(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            await conn.send(dump(CardAnswer(ts=TS, chat=main, id=card.id, answer={"declined": "dismissed"})))
            await eventually(lambda: row(server).can_answer)
            assert (await poll(server))["state"] == "waiting"
            await eventually(lambda: server.registry.get(main).state == "idle")
    finally:
        await conn.close()


async def test_a_run_that_dies_while_its_card_is_open_cancels_the_card(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            await eventually(lambda: row(server).asked_in == main)
            p.kill()
            p.wait()
            cancel = (await recv_until(conn, CardCancel))[-1]
            assert (cancel.chat, cancel.id) == (main, card.id)
            await eventually(lambda: row(server).state == "finished")
            assert (row(server).outcome, row(server).can_answer, row(server).asked_in) == ("failed", False, None)
            assert (await poll(server))["state"] == "gone"
            await eventually(lambda: server.registry.get(main).state == "idle")
            assert server.cards.open_cards(server.registry.get(main)) == []
    finally:
        await conn.close()


async def test_stop_while_it_asks_ends_the_run_and_takes_the_card_away(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    server.run_kill_after = 60.0
    try:
        with deaf_process() as p:
            await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            await conn.send(dump(BoardStop(ts=TS, id="stop", task=RUN)))
            await eventually(lambda: server.board.run_stop_requested_at("r1") is not None)
            assert await poll(server) == {"state": "waiting", "answer": None, "stop_requested": True}
            p.kill()
            p.wait()
            assert (await recv_until(conn, CardCancel))[-1].id == card.id
            await eventually(lambda: row(server).state == "finished")
            assert row(server).outcome == "stopped"
            assert (await poll(server))["state"] == "gone"
    finally:
        await conn.close()


# --- a second question -----------------------------------------------------------------


async def test_a_second_question_replaces_the_first(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await asking(server, conn, folder, p)
            card = await answer_in(conn, "main")
            await eventually(lambda: row(server).asked_in == main)
            # The same question said again changes nothing: its card stays where it is.
            assert (await report(server, ask=ASK))[1]["state"] == "needs_you"
            assert not any(isinstance(m, CardCancel) for m in await drain(conn, 0.2))
            assert row(server).asked_in == main
            await report(server, ask={"id": "a2", "title": "Which account?", "options": ["Work", "Home"]})
            assert (await recv_until(conn, CardCancel))[-1].id == card.id  # the first one's card is withdrawn
            await eventually(lambda: row(server).can_answer)
            assert (row(server).line, row(server).detail, row(server).asked_in) == ("Which account?", None, None)
            assert (await poll(server, "a1"))["state"] == "gone"
            assert (await poll(server, "a2"))["state"] == "waiting"
            second = await answer_in(conn, "main", "ans2")
            assert second.questions is not None and [o.label for o in second.questions[0].options] == ["Work", "Home"]
            await give(conn, second, "Work")
            await eventually(lambda: row(server).state == "working")
            assert await poll(server, "a2") == {"state": "answered", "answer": "Work", "stop_requested": False}
            assert (await poll(server, "a1"))["state"] == "gone"
    finally:
        await conn.close()


# --- beside the conversation's own work ------------------------------------------------


async def test_a_runs_card_does_not_mark_a_conversation_task(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        with process() as p:
            main = await new_chat(conn, folder)
            factory.last.script(started("a1", "tu1", is_backgrounded=True), fake_result())
            await conn.send(dump(MessageSend(ts=TS, chat=main, text="go")))
            await eventually(lambda: server.board.task(f"{main}:t:1") is not None)
            await begin(server, p)
            await report(server, ask=ASK)
            await eventually(lambda: row(server).can_answer)
            await drain(conn, 0.2)
            card = await answer_in(conn, "main")
            await eventually(lambda: row(server).asked_in == main)
            own = row(server, f"{main}:t:1")
            assert (own.state, own.asks) == ("working", [])  # the card is the run's, not that task's
            await give(conn, card, "Done")
            await eventually(lambda: row(server).state == "working")
            assert row(server, f"{main}:t:1").state == "working"
    finally:
        await conn.close()


# --- a restart, and the route itself ---------------------------------------------------


async def test_a_question_asked_before_a_restart_can_still_be_answered(state_dir: StateDir, folder: Path) -> None:
    with process() as p:
        server = await start(state_dir, presentation="single")
        conn = await attach(server)
        try:
            main = await asking(server, conn, folder, p)
            await answer_in(conn, "main")
            await eventually(lambda: row(server).asked_in == main)
        finally:
            await conn.close()
            await server.shutdown()
        again = await start(StateDir(state_dir.path), presentation="single")
        conn, first = await attach_app(again, CAPS)
        try:
            [kept] = next(m for m in first if isinstance(m, BoardSnapshot)).tasks
            # The card went with the gateway that asked it; the question is back on the Board.
            assert (kept.state, kept.can_answer, kept.asked_in, kept.detail) == ("needs_you", True, None, ASK["detail"])
            assert (await poll(again))["state"] == "waiting"
            if again.registry.main() is None:
                await new_chat(conn, folder)
            card = await answer_in(conn, "main")
            assert card.questions is not None and [o.label for o in card.questions[0].options] == ASK["options"]
            await give(conn, card, "Done")
            await eventually(lambda: row(again).state == "working")
            assert (await poll(again))["answer"] == "Done"
        finally:
            await conn.close()
            await again.shutdown()


async def test_the_answer_route_asks_for_the_token_and_knows_no_other_run(server: GatewayServer) -> None:
    body = {"run": "r1", "ask": "a1"}
    assert (await http(server, "POST", "/v1/board/run/answer", body, token=None))[0] == 401
    assert await http(server, "POST", "/v1/board/run/answer", body) == (
        200, {"state": "gone", "answer": None, "stop_requested": False}
    )
    status, problem = await http(server, "POST", "/v1/board/run/answer", {"run": "r1"})
    assert status == 400 and problem["error"].startswith("ask:")


async def test_with_the_board_off_the_answer_route_is_404(state_dir: StateDir) -> None:
    server = await start(state_dir, board={"enabled": False})
    conn = await attach(server)
    try:
        body = {"run": "r1", "ask": "a1"}
        assert (await http(server, "POST", "/v1/board/run/answer", body))[0] == 404
        assert (await http(server, "POST", "/v1/board/run/answer", body, token=None))[0] == 401
        await conn.send(dump(BoardAnswer(ts=TS, id="b1", task=RUN, where="main")))
        assert (await refused(conn, "b1")).code == "board.unknown"
    finally:
        await conn.close()
        await server.shutdown()
