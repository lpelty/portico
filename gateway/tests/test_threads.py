"""v0.16: threads in the index, ``threads.v1``, Main detection, and (Task 2) opening, starting and closing threads.

A thread is a chat with a ``thread`` record (label, slot, parent, brief,
files, opened_at). Main is the newest live chat without one, everywhere the
gateway looks Main up: ``status()``, the ``chat.new`` refusal, the welcome's
number preview and following ``default_folder``. Proposals live in the
index until started, dismissed, or Main's session ends. Main's agent
proposes a thread with ``open_thread`` (called here through
``MainChatCallbacks.on_open_thread`` directly, as ``Show`` goes through
``on_show``); ``thread.start`` / ``thread.dismiss`` / ``thread.close``
start, dismiss and close them. Real ``websockets`` client, ``FakeEngine``
behind every chat: no model.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway.chats import ChatRegistry
from portico_gateway.config import ConfigError, hello_for, load_config
from portico_gateway.engine import OPEN_THREAD_TOOL_NAME, build_options, build_thread_hook, build_thread_tool
from portico_gateway.messages import (
    ChatList,
    ChatNew,
    ChatNotice,
    ChatOpen,
    ChatQueue,
    ChatQueued,
    ChatState,
    Error,
    HelloClient,
    HelloServer,
    MessageSend,
    ServerMessage,
    ServicesStatus,
    SessionLog,
    SessionMode,
    SessionRenew,
    SessionRenewed,
    ThreadClose,
    ThreadDiscard,
    ThreadDismiss,
    ThreadInfo,
    ThreadProposal,
    ThreadStart,
    TurnFinished,
    dump,
    parse_server,
)
from portico_gateway.plugins import Plugins
from portico_gateway.server import RENEW_NOT_LOGGED, GatewayServer, MainChatCallbacks, for_app, with_attachments
from portico_gateway.state import ProposalRecord, StateDir
from portico_gateway.status import describe
from portico_gateway.threads import MAIN_PROMPT, limit_message, peer_label, peer_name, peers_prompt, proposed_text, thread_prompt
from tests.conftest import Block, Pause, fake_result, make_config
from tests.test_server import attach, ws_url
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

TS = "2026-11-02T14:05:00Z"
BRIEF = "Review the Acme pricing page"


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "acme"
    path.mkdir()
    return path


@pytest.fixture
async def servers() -> AsyncIterator[list[GatewayServer]]:
    started: list[GatewayServer] = []
    yield started
    for srv in started:
        await srv.shutdown()


def thread_info(slot: int = 1, parent: int = 3) -> ThreadInfo:
    return ThreadInfo(label=f"Thread {slot}", slot=slot, parent=parent, brief=BRIEF, files=[], opened_at=TS)


def registry_on(state_dir: StateDir) -> ChatRegistry:
    return ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=100)


def seed(state_dir: StateDir, folder: Path, *, main_ended: bool = False, threads: int = 1) -> ChatRegistry:
    """Chats 1 and 2 (ended), 3 (Main) and 4… (threads, newer), saved to the index."""
    registry = registry_on(state_dir)
    for _ in range(2):
        registry.create(folder).ended = TS
    main = registry.create(folder)
    assert main.number == 3
    if main_ended:
        main.ended = TS
    for slot in range(1, threads + 1):
        registry.create(folder, parent=3, thread=thread_info(slot))
    registry.persist()
    return registry


def proposal(id: str, chat: int = 3) -> ProposalRecord:
    return ProposalRecord(id=id, chat=chat, tool_use_id=f"toolu_{id}", brief=BRIEF, files=[], created=TS, state="pending")


# --- the model ------------------------------------------------------------------


def test_thread_round_trips_the_index(state_dir: StateDir, folder: Path) -> None:
    registry = seed(state_dir, folder)
    assert registry.get(4).thread == thread_info()
    reloaded = registry_on(state_dir)
    assert reloaded.get(4).thread == thread_info()
    assert reloaded.get(4).summary().thread == thread_info()
    assert reloaded.get(3).thread is None and reloaded.get(3).summary().thread is None


def test_main_ignores_threads(state_dir: StateDir, folder: Path) -> None:
    registry = seed(state_dir, folder)
    main = registry.main()
    assert main is not None and main.number == 3
    assert [c.number for c in registry.open_threads()] == [4]
    assert registry.free_slot(2) == 2
    registry.create(folder, parent=3, thread=thread_info(2))
    assert [c.thread.slot for c in registry.open_threads() if c.thread] == [1, 2]
    assert registry.free_slot(2) is None
    registry.get(4).ended = TS
    assert registry.free_slot(2) == 1, "a closed thread frees its slot"
    assert [c.number for c in registry.open_threads()] == [5]
    assert registry.main() is not None and registry.main().number == 3  # type: ignore[union-attr]


def test_no_main_when_only_threads_are_live(state_dir: StateDir, folder: Path) -> None:
    registry = seed(state_dir, folder, main_ended=True)
    assert registry.main() is None
    assert [c.number for c in registry.open_threads()] == [4]


def test_proposals_persist_and_prune(state_dir: StateDir, folder: Path) -> None:
    registry = seed(state_dir, folder)
    registry.add_proposal(proposal("p1"))
    registry.add_proposal(proposal("p2"))
    registry.add_proposal(proposal("p3"))
    started = registry.resolve_proposal("p1", "started", thread=4)
    assert started.state == "started" and started.thread == 4
    assert [p.id for p in registry.dismiss_pending(3)] == ["p2", "p3"]

    reloaded = registry_on(state_dir)
    assert reloaded.proposal("p1").state == "started" and reloaded.proposal("p1").thread == 4
    assert [p.state for p in reloaded.proposals_for(3)] == ["started", "dismissed", "dismissed"]
    with pytest.raises(KeyError):
        reloaded.proposal("nope")

    reloaded.remove(3)
    assert reloaded.proposals_for(3) == []
    assert registry_on(state_dir).proposals_for(3) == [], "the removal is saved"

    for n in range(101):
        reloaded.add_proposal(proposal(f"q{n}", chat=4))
    kept = registry_on(state_dir).proposals_for(4)
    assert len(kept) == 100
    assert kept[0].id == "q1" and kept[-1].id == "q100", "the newest 100 are kept"


# --- the protocol ----------------------------------------------------------------


def test_capability_by_config(tmp_path: Path) -> None:
    assert "threads.v1" in hello_for(make_config(presentation="single"), "e", "0.16.0").capabilities
    assert "threads.v1" not in hello_for(make_config(presentation="single", threads={"max": 0}), "e", "0.16.0").capabilities
    assert "threads.v1" not in hello_for(make_config(presentation="multiple"), "e", "0.16.0").capabilities
    path = tmp_path / "config.toml"
    path.write_text("[threads]\nmax = 1\n")
    assert load_config(path).threads.max == 1
    path.write_text("[threads]\nmax = 3\n")
    assert load_config(path).threads.max == 3
    path.write_text("[threads]\nmax = 4\n")
    with pytest.raises(ConfigError) as e:
        load_config(path)
    assert "threads.max" in str(e.value) and "0 to 3" in str(e.value)
    assert "threads" in e.value.keys


def test_hello_carries_threads_max() -> None:
    assert hello_for(make_config(presentation="single"), "e", "0.16.0").threads_max == 2
    assert hello_for(make_config(presentation="single", threads={"max": 1}), "e", "0.16.0").threads_max == 1
    assert hello_for(make_config(presentation="single", threads={"max": 3}), "e", "0.16.0").threads_max == 3
    assert hello_for(make_config(presentation="single", threads={"max": 0}), "e", "0.16.0").threads_max is None
    assert hello_for(make_config(presentation="multiple"), "e", "0.16.0").threads_max is None


def test_thread_proposal_not_sent_to_old_app() -> None:
    msg = ThreadProposal(ts=TS, chat=3, proposal="p1", brief=BRIEF, state="pending")
    assert for_app(msg, frozenset()) is None
    assert for_app(msg, frozenset({"threads.v1"})) is msg


# --- Main detection in the server -----------------------------------------------


async def test_status_reports_main_and_threads(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    registry = seed(state_dir, folder)
    registry.get(4).title = "Acme pricing page"
    registry.persist()
    srv = await start_server(state_dir, factory, presentation="single")
    servers.append(srv)
    status = srv.status()
    assert status["session"] == 3
    assert status["threads"] == [{"label": "Thread 1", "title": "Acme pricing page", "state": "idle"}]
    line = describe(status, state_dir)
    assert "session 3 (idle" in line and line.endswith("; threads: Thread 1 (idle)")


async def test_status_without_threads_has_no_threads_key(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder, threads=0)
    srv = await start_server(state_dir, factory, presentation="single")
    servers.append(srv)
    assert srv.status()["session"] == 3 and "threads" not in srv.status()
    assert "; threads:" not in describe(srv.status(), state_dir)


async def test_chat_new_refusal_ignores_threads(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder)
    srv = await start_server(state_dir, factory, presentation="single")
    servers.append(srv)
    conn = await attach(srv)
    try:
        await conn.send(dump(ChatNew(ts=TS, id="req-1", folder=str(folder))))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "session.live"
        assert "session 3 is live" in err.message, "Main, not the newer thread"
    finally:
        await conn.close()


async def test_chat_new_starts_main_when_only_a_thread_is_live(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder, main_ended=True)
    srv = await start_server(state_dir, factory, presentation="single")
    servers.append(srv)
    conn = await attach(srv)
    try:
        number = await new_chat(conn, folder)
    finally:
        await conn.close()
    main = srv.registry.main()
    assert main is not None and main.number == number == 5
    assert srv.registry.get(4).ended is None, "the thread is untouched"


async def test_preview_next_number_ignores_threads(
    state_dir: StateDir, factory: EngineFactory, folder: Path, tmp_path: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder, main_ended=True)
    ran = tmp_path / "ran"
    srv = await start_server(
        state_dir, factory, presentation="single", sessions={"next_number": f"touch {ran}; echo 40"}
    )
    servers.append(srv)
    assert ran.exists(), "only a thread is live: the welcome's number is asked"
    listing = srv.chat_list()
    assert (listing.next_chat, listing.next_session) == (5, 40), "v0.37: the number shown, beside the identity"


async def test_follow_default_folder_moves_main_not_a_thread(
    state_dir: StateDir, factory: EngineFactory, folder: Path, tmp_path: Path, servers: list[GatewayServer]
) -> None:
    registry = seed(state_dir, folder)
    registry.record_default_folder(str(folder.resolve()))
    new = tmp_path / "acme-two"
    new.mkdir()
    srv = await start_server(state_dir, factory, presentation="single", default_folder=str(new))
    servers.append(srv)
    assert srv.registry.get(3).ended is not None, "Main is the one ended"
    assert srv.registry.get(4).parent == 3, "the newer thread is not followed as the live session"
    main = srv.registry.main()
    assert main is not None and main.number == 5 and main.parent == 3 and main.folder == new.resolve()


# --- Task 2: the tool, start, dismiss, close ----------------------------------------

LOG = "/log-it"


async def attach_threads(srv: GatewayServer) -> ClientConnection:
    """``attach`` for an app that lists ``threads.v1`` (and ``queue.v1``)."""
    conn = await connect(ws_url(srv, srv.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.16.0", capabilities=["threads.v1", "queue.v1"])))
    assert isinstance(parse_server(await conn.recv()), HelloServer)
    assert isinstance(parse_server(await conn.recv()), ChatList)
    assert isinstance(parse_server(await conn.recv()), ServicesStatus)
    return conn


async def threads_server(state_dir: StateDir, factory: EngineFactory, servers: list[GatewayServer], **config: Any) -> GatewayServer:
    srv = await start_server(state_dir, factory, presentation="single", **config)
    servers.append(srv)
    return srv


async def propose(srv: GatewayServer, main: int, conn: ClientConnection, files: list[str] | None = None, use: str = "tu-1") -> tuple[str, ThreadProposal]:
    """Main's agent calls ``open_thread``; returns its answer and the ``thread.proposal`` the app got."""
    callbacks = srv.registry.get(main).engine.callbacks  # type: ignore[union-attr]
    assert isinstance(callbacks, MainChatCallbacks)
    callbacks.note_thread_use(use, {"brief": BRIEF, "files": list(files or [])})
    answer = await callbacks.on_open_thread(BRIEF, list(files or []))
    frame = (await recv_until(conn, ThreadProposal))[-1]
    assert isinstance(frame, ThreadProposal)
    return answer, frame


async def start_thread(conn: ClientConnection, main: int, proposal: str, id: str = "req-s", close: int | None = None) -> list[ServerMessage]:
    """``thread.start`` and everything up to the thread's first turn finishing."""
    await conn.send(dump(ThreadStart(ts=TS, id=id, chat=main, proposal=proposal, close=close)))
    got = await recv_until(conn, ThreadProposal, timeout=10)
    got += await recv_until(conn, TurnFinished)
    got.append(await recv(conn))  # the thread's chat.state idle
    return got


def thread_notices(frames: list[ServerMessage], chat: int) -> list[str]:
    return [m.text for m in frames if isinstance(m, ChatNotice) and m.chat == chat]


def test_proposed_text() -> None:
    assert proposed_text(1, 2) == "Proposed as Thread 1; it opens if the person starts it."
    assert proposed_text(None, 2) == "Proposed; two threads are open, so the person picks one to close before it starts."
    assert proposed_text(None, 1) == "Proposed; a thread is open, so the person picks one to close before it starts."
    assert limit_message(2) == "two threads are open; close one to start another"
    assert limit_message(1) == "a thread is open; close it to start another"
    assert proposed_text(3, 3) == "Proposed as Thread 3; it opens if the person starts it."
    assert proposed_text(None, 3) == "Proposed; three threads are open, so the person picks one to close before it starts."
    assert limit_message(3) == "three threads are open; close one to start another"
    assert thread_prompt(2) == (
        "This is Thread 2, opened from the person's main conversation for the brief below. "
        "Work on it here; the person answers here."
    )


async def test_the_tool_answers_and_refuses() -> None:
    class Owner:
        def __init__(self) -> None:
            self.calls: list[tuple[str, list[str]]] = []

        async def on_open_thread(self, brief: str, files: list[str]) -> str:
            self.calls.append((brief, files))
            return "Not proposed: gone.md isn't a file." if "gone.md" in files else proposed_text(1, 2)

    owner = Owner()
    tool = build_thread_tool(owner)
    ok = await tool.handler({"brief": BRIEF, "files": ["pricing.html"]})
    assert ok == {"content": [{"type": "text", "text": proposed_text(1, 2)}]}
    refused = await tool.handler({"brief": BRIEF, "files": ["gone.md"]})
    assert refused["is_error"] is True
    empty = await tool.handler({"brief": "  "})
    assert empty == {
        "content": [{"type": "text", "text": "Not proposed: give a brief of one or two sentences."}],
        "is_error": True,
    }
    assert owner.calls == [(BRIEF, ["pricing.html"]), (BRIEF, ["gone.md"])], "an empty brief never reaches the owner"


async def test_only_main_gets_the_tool(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        engine = factory.last
        options = build_options(folder, None, [], engine.callbacks, system_prompt=engine.system_prompt)  # type: ignore[arg-type]
        assert OPEN_THREAD_TOOL_NAME in (options.allowed_tools or [])
        assert MAIN_PROMPT in options.system_prompt["append"]  # type: ignore[index]
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        thread = factory.last
        assert thread is not engine
        options = build_options(folder, None, [], thread.callbacks, system_prompt=thread.system_prompt)  # type: ignore[arg-type]
        assert OPEN_THREAD_TOOL_NAME not in (options.allowed_tools or [])
        append = options.system_prompt["append"]  # type: ignore[index]
        assert MAIN_PROMPT not in append and thread_prompt(1) in append
    finally:
        await conn.close()


async def test_no_tool_with_max_zero(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, threads={"max": 0})
    conn = await attach(srv)
    try:
        await new_chat(conn, folder)
        engine = factory.last
        assert not isinstance(engine.callbacks, MainChatCallbacks)
        options = build_options(folder, None, [], engine.callbacks, system_prompt=engine.system_prompt)  # type: ignore[arg-type]
        assert OPEN_THREAD_TOOL_NAME not in (options.allowed_tools or [])
        assert MAIN_PROMPT not in options.system_prompt["append"]  # type: ignore[index]
    finally:
        await conn.close()


async def test_open_thread_stores_and_shows(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    (folder / "pricing.html").write_text("<p>Acme</p>")
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        answer, frame = await propose(srv, main, conn, ["pricing.html"])
        assert answer == "Proposed as Thread 1; it opens if the person starts it."
        [record] = srv.registry.proposals_for(main)
        assert record.tool_use_id == "tu-1" and record.state == "pending" and record.brief == BRIEF
        assert record.files == [str(folder / "pricing.html")]
        assert frame.proposal == record.id and frame.tool_use_id == "tu-1" and frame.state == "pending"
        assert frame.chat == main and frame.files == record.files
        assert registry_on(state_dir).proposal(record.id).state == "pending", "stored in the index"

        callbacks = srv.registry.get(main).engine.callbacks  # type: ignore[union-attr]
        assert await callbacks.on_open_thread(BRIEF, ["missing.html"]) == "Not proposed: missing.html isn't a file."
        assert await callbacks.on_open_thread(BRIEF, [str(folder)]) == f"Not proposed: {folder} isn't a file."
        assert await callbacks.on_open_thread(" ", []) == "Not proposed: give a brief of one or two sentences."
        assert len(srv.registry.proposals_for(main)) == 1, "a refusal stores nothing"
    finally:
        await conn.close()


async def test_start_opens_a_thread(
    state_dir: StateDir, factory: EngineFactory, folder: Path, tmp_path: Path, servers: list[GatewayServer]
) -> None:
    (folder / "pricing.html").write_text("<p>Acme</p>")
    counter = tmp_path / "next"
    counter.write_text("3")
    srv = await threads_server(state_dir, factory, servers, sessions={"next_number": f"cat {counter}"})
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        assert main == 1 and srv.registry.get(main).shown == 3
        await conn.send(dump(SessionMode(ts=TS, id="req-m", chat=main, mode="acceptEdits")))
        assert isinstance(await recv(conn), ChatState)
        _, frame = await propose(srv, main, conn, ["pricing.html"])
        counter.write_text("14")
        got = await start_thread(conn, main, frame.proposal, id="req-s")
        state, listing, started = got[0], got[1], got[2]
        assert isinstance(state, ChatState) and state.state == "idle" and state.id == "req-s" and state.chat == 2
        assert isinstance(listing, ChatList) and 2 in [c.chat for c in listing.chats]
        assert isinstance(started, ThreadProposal) and started.state == "started" and started.thread == 2
        thread = srv.registry.get(2)
        assert thread.shown == 3, "v0.37: a thread shows its Main's number and asks the deployment for none"
        assert thread.thread is not None
        assert thread.thread.label == "Thread 1" and thread.thread.slot == 1 and thread.thread.parent == main
        assert thread.thread.brief == BRIEF and thread.thread.files == [str(folder / "pricing.html")]
        assert thread.folder == srv.registry.get(main).folder and thread.mode == "acceptEdits"
        engine = factory.last
        assert engine.started_mode == "acceptEdits"
        sends = [arg for call, arg in engine.calls if call == "send"]
        assert sends[0] == with_attachments(BRIEF, [str(folder / "pricing.html")])
        assert srv.registry.proposal(frame.proposal).state == "started"
        assert srv.registry.proposal(frame.proposal).thread == 2
        assert srv.registry.main() is srv.registry.get(main), "starting a thread never changes Main"
        assert [m.turn for m in got if isinstance(m, TurnFinished) and m.chat == 2] == [1]
    finally:
        await conn.close()


async def test_start_twice(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        # A double click: both go before either is answered.
        await conn.send(dump(ThreadStart(ts=TS, id="req-1", chat=main, proposal=frame.proposal)))
        await conn.send(dump(ThreadStart(ts=TS, id="req-2", chat=main, proposal=frame.proposal)))
        got = await recv_until(conn, TurnFinished)
        errors = [m for m in got if isinstance(m, Error)]
        assert [(e.code, e.id) for e in errors] == [("thread.proposal_resolved", "req-2")]
        await recv(conn)  # idle
        # And again once it has started (Start after a restart re-sent the card).
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main, proposal=frame.proposal)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.proposal_resolved" and err.id == "req-3"
        assert len(srv.registry.open_threads()) == 1
        await conn.send(dump(ThreadStart(ts=TS, id="req-4", chat=main, proposal="p-nope")))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.proposal_unknown" and err.id == "req-4"
    finally:
        await conn.close()


async def test_dismiss(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await conn.send(dump(ThreadDismiss(ts=TS, id="req-d", chat=main, proposal=frame.proposal)))
        dismissed = await recv(conn)
        assert isinstance(dismissed, ThreadProposal) and dismissed.state == "dismissed" and dismissed.id == "req-d"
        assert registry_on(state_dir).proposal(frame.proposal).state == "dismissed", "persisted"
        await conn.send(dump(ThreadStart(ts=TS, id="req-s", chat=main, proposal=frame.proposal)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.proposal_resolved" and err.id == "req-s"
        assert srv.registry.open_threads() == []
    finally:
        await conn.close()


async def test_limit(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        for n in (1, 2):
            _, frame = await propose(srv, main, conn, use=f"tu-{n}")
            await start_thread(conn, main, frame.proposal, id=f"req-{n}")
        first, second = srv.registry.open_threads()
        answer, frame = await propose(srv, main, conn, use="tu-3")
        assert answer == "Proposed; two threads are open, so the person picks one to close before it starts."
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main, proposal=frame.proposal)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.limit" and err.id == "req-3"
        assert err.message == "two threads are open; close one to start another"
        await conn.send(dump(ThreadStart(ts=TS, id="req-4", chat=main, proposal=frame.proposal, close=main)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.not_open" and err.id == "req-4"

        await conn.send(dump(ThreadStart(ts=TS, id="req-5", chat=main, proposal=frame.proposal, close=first.number)))
        got = await recv_until(conn, ThreadProposal, timeout=10)
        assert thread_notices(got, first.number) == ["Close — logging, then closing this thread", "Thread closed"]
        assert first.ended is not None and first.logged is True
        assert ("send", LOG) in factory.engines[1].calls, "Thread 1's own engine ran the log step"
        new = srv.registry.get(got[-1].thread)  # type: ignore[attr-defined]
        assert new.thread is not None and new.thread.slot == 1 and new.thread.label == "Thread 1"
        assert [t.number for t in srv.registry.open_threads()] == [new.number, second.number]
        await recv_until(conn, TurnFinished)
    finally:
        await conn.close()


async def test_limit_copy_at_max_1(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG, threads={"max": 1})
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn, use="tu-1")
        await start_thread(conn, main, frame.proposal, id="req-1")
        answer, frame = await propose(srv, main, conn, use="tu-2")
        assert answer == "Proposed; a thread is open, so the person picks one to close before it starts."
        await conn.send(dump(ThreadStart(ts=TS, id="req-2", chat=main, proposal=frame.proposal)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.limit" and err.id == "req-2"
        assert err.message == "a thread is open; close it to start another"
    finally:
        await conn.close()


async def test_a_third_thread_opens_at_max_3_and_a_fourth_is_refused(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG, threads={"max": 3})
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        for n in (1, 2, 3):
            answer, frame = await propose(srv, main, conn, use=f"tu-{n}")
            assert answer == f"Proposed as Thread {n}; it opens if the person starts it."
            await start_thread(conn, main, frame.proposal, id=f"req-{n}")
        opened = srv.registry.open_threads()
        assert [(t.thread.slot, t.thread.label) for t in opened if t.thread] == [
            (1, "Thread 1"), (2, "Thread 2"), (3, "Thread 3"),
        ]
        # Main's agent and the person are each told the limit, with the config's number.
        answer, frame = await propose(srv, main, conn, use="tu-4")
        assert answer == "Proposed; three threads are open, so the person picks one to close before it starts."
        await conn.send(dump(ThreadStart(ts=TS, id="req-4", chat=main, proposal=frame.proposal)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.limit" and err.id == "req-4"
        assert err.message == "three threads are open; close one to start another"
        # One the person opens themselves is refused the same way.
        await conn.send(dump(ThreadStart(ts=TS, id="req-5", chat=main)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.limit" and err.id == "req-5"
        assert err.message == "three threads are open; close one to start another"
        assert len(srv.registry.open_threads()) == 3
        # Closing the second frees its slot: the next thread is Thread 2 again.
        await conn.send(dump(ThreadStart(ts=TS, id="req-6", chat=main, proposal=frame.proposal, close=opened[1].number)))
        got = await recv_until(conn, ThreadProposal, timeout=10)
        new = srv.registry.get(got[-1].thread)  # type: ignore[attr-defined]
        assert new.thread is not None and new.thread.slot == 2 and new.thread.label == "Thread 2"
        assert [t.thread.slot for t in srv.registry.open_threads() if t.thread] == [1, 2, 3]
        await recv_until(conn, TurnFinished)
    finally:
        await conn.close()


def test_each_conversation_is_told_every_slot_of_the_limit() -> None:
    for limit, named in ((1, ["Thread 1"]), (2, ["Thread 1", "Thread 2"]), (3, ["Thread 1", "Thread 2", "Thread 3"])):
        told = peers_prompt("acme", "ab12", None, limit)
        assert [f"Thread {n}" for n in (1, 2, 3) if f"Thread {n} is acme-ab12-thread-{n}" in told] == named
    in_three = peers_prompt("acme", "ab12", 3, 3)
    assert "Your peer name is acme-ab12-thread-3." in in_three
    assert "Thread 1 is acme-ab12-thread-1, Thread 2 is acme-ab12-thread-2" in in_three and "Thread 3 is" not in in_three
    assert peer_label("acme-ab12-thread-3", "acme") == "Thread 3"


def test_a_thread_open_above_a_lowered_limit_is_still_named_to_the_others() -> None:
    # Thread 3 was opened under a limit of three and is still open under a limit of two.
    told = peers_prompt("acme", "ab12", None, 2, held=[1, 3])
    assert "Thread 1 is acme-ab12-thread-1, Thread 2 is acme-ab12-thread-2, Thread 3 is acme-ab12-thread-3" in told
    in_three = peers_prompt("acme", "ab12", 3, 2, held=[1, 3])
    assert "Your peer name is acme-ab12-thread-3." in in_three and "Thread 3 is" not in in_three
    assert "Thread 1 is acme-ab12-thread-1, Thread 2 is acme-ab12-thread-2" in in_three
    # With nothing above the limit the words are the ones the limit alone gives.
    assert peers_prompt("acme", "ab12", None, 2, held=[1, 2]) == peers_prompt("acme", "ab12", None, 2)


async def test_under_a_lowered_limit_main_is_told_the_thread_that_is_still_open_above_it(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder, threads=3).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder), threads={"max": 2})
    main = srv.registry.get(3)
    await srv._ensure_engine(main)
    told = factory.last.system_prompt["append"]
    assert f"Thread 3 is {peer_name(folder.name, srv.peer_token, 3)}" in told


async def test_three_threads_open_before_a_restart_stay_open(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder, threads=3).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder), threads={"max": 3})
    assert srv.startup_closes is None
    assert [(t.number, t.thread.slot) for t in srv.registry.open_threads() if t.thread] == [(4, 1), (5, 2), (6, 3)]
    assert srv.registry.free_slot(3) is None


async def test_two_threads_open_before_the_limit_rose_stay_open_and_a_third_joins_them(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    # A state folder written while the limit was two, read by a gateway whose limit is three.
    seed(state_dir, folder, threads=2).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder), threads={"max": 3})
    assert srv.startup_closes is None
    assert [(t.number, t.thread.slot) for t in srv.registry.open_threads() if t.thread] == [(4, 1), (5, 2)]
    conn = await attach_threads(srv)
    try:
        await conn.send(dump(ThreadStart(ts=TS, id="req-1", chat=3)))
        got = await recv_until(conn, ChatState)
        new = [m for m in got if isinstance(m, ChatState) and m.id == "req-1"][0]
        assert srv.registry.get(new.chat).thread.slot == 3  # type: ignore[union-attr]
        assert srv.registry.get(new.chat).thread.label == "Thread 3"  # type: ignore[union-attr]
    finally:
        await conn.close()


def test_the_limit_counts_the_threads_that_are_open_not_their_slots(state_dir: StateDir, folder: Path) -> None:
    registry = seed(state_dir, folder, threads=3)
    assert registry.free_slot(3) is None and registry.free_slot(2) is None, "three open: no room under a limit of two"
    registry.get(4).ended = TS
    assert registry.free_slot(2) is None, "slots 2 and 3 held: two open, the limit is two"
    assert registry.free_slot(3) == 1
    registry.get(5).ended = TS
    assert registry.free_slot(2) == 1, "only slot 3 held: one open under a limit of two, so the lowest slot"
    registry.get(4).ended = None
    assert registry.free_slot(3) == 2, "slots 1 and 3 held under a limit of three: the gap"


async def test_a_lowered_limit_closes_nothing_and_opens_nothing_until_fewer_are_open(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    # Three threads opened under a limit of three; the gateway starts again with a limit of two.
    seed(state_dir, folder, threads=3).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder), threads={"max": 2})
    assert srv.startup_closes is None
    assert [(t.number, t.thread.slot) for t in srv.registry.open_threads() if t.thread] == [(4, 1), (5, 2), (6, 3)]
    main = srv.registry.get(3)
    conn = await attach_threads(srv)

    async def refused(id: str, count: str) -> None:
        # Main's agent and the person are each told how many are open.
        answer = await srv.propose_thread(main, BRIEF, [], f"tu-{id}")
        assert answer == f"Proposed; {count} open, so the person picks one to close before it starts."
        await recv_until(conn, ThreadProposal)
        await conn.send(dump(ThreadStart(ts=TS, id=id, chat=3)))
        err = (await recv_until(conn, Error))[-1]
        assert isinstance(err, Error) and err.code == "thread.limit" and err.id == id
        assert err.message == f"{count} open; close one to start another"

    try:
        await refused("req-1", "three threads are")
        await srv.close_thread(srv.registry.get(4))
        assert [t.thread.slot for t in srv.registry.open_threads() if t.thread] == [2, 3]
        await refused("req-2", "two threads are")
        assert len(srv.registry.open_threads()) == 2, "two open under a limit of two: slot 1 is free and nothing takes it"
        await srv.close_thread(srv.registry.get(5))
        answer = await srv.propose_thread(main, BRIEF, [], "tu-3")
        assert answer == "Proposed as Thread 1; it opens if the person starts it."
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=3)))
        got: list[ServerMessage] = []
        while not any(isinstance(m, ChatState) and m.id == "req-3" for m in got):
            got.append(await recv(conn, timeout=10))
        new = [m for m in got if isinstance(m, ChatState) and m.id == "req-3"][0]
        assert srv.registry.get(new.chat).thread.slot == 1  # type: ignore[union-attr]
        assert [t.thread.slot for t in srv.registry.open_threads() if t.thread] == [1, 3]
    finally:
        await conn.close()


async def test_a_close_and_start_that_cannot_make_room_closes_nothing(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    # Three open under a limit of two: closing one leaves two, which is still the limit.
    seed(state_dir, folder, threads=3).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder), threads={"max": 2}, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        await conn.send(dump(ThreadStart(ts=TS, id="req-1", chat=3, close=4)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.limit" and err.id == "req-1"
        assert err.message == "three threads are open; close one to start another"
        assert [(t.number, t.ended) for t in srv.registry.open_threads()] == [(4, None), (5, None), (6, None)]
        assert not [m for t in srv.registry.open_threads() for m in t.ring if isinstance(m, ChatNotice)], "no close began"
        assert not factory.engines, "no log step ran"
        # With one closed on its own (two open, the limit), a close-and-start makes room as it always did.
        await srv.close_thread(srv.registry.get(6), log_step=False)
        await conn.send(dump(ThreadStart(ts=TS, id="req-2", chat=3, close=4)))
        got: list[ServerMessage] = []
        while not any(isinstance(m, ChatState) and m.id == "req-2" for m in got):
            got.append(await recv(conn, timeout=10))
        new = [m for m in got if isinstance(m, ChatState) and m.id == "req-2"][0]
        assert srv.registry.get(4).ended is not None
        assert [t.number for t in srv.registry.open_threads()] == [new.chat, 5]
    finally:
        await conn.close()


async def test_at_a_full_limit_of_three_a_close_and_start_closes_one_and_opens_one(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder, threads=3).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder), threads={"max": 3})
    conn = await attach_threads(srv)
    try:
        await conn.send(dump(ThreadStart(ts=TS, id="req-1", chat=3, close=5)))
        got: list[ServerMessage] = []
        while not any(isinstance(m, ChatState) and m.id == "req-1" for m in got):
            got.append(await recv(conn, timeout=10))
        new = [m for m in got if isinstance(m, ChatState) and m.id == "req-1"][0]
        assert srv.registry.get(5).ended is not None, "the named thread closed"
        assert srv.registry.get(new.chat).thread.slot == 2  # type: ignore[union-attr]
        assert [t.number for t in srv.registry.open_threads()] == [4, new.chat, 6]
    finally:
        await conn.close()


async def test_close_and_start_when_the_log_step_cannot_start(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    async def on_renew(ctx: Any, chat: Any) -> bool:
        return await ctx.send("log this thread") == "done"

    plugins = Plugins.none()
    plugins.renew = on_renew
    srv = await start_server(state_dir, factory, plugins=plugins, presentation="single")
    servers.append(srv)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        for n in (1, 2):
            _, frame = await propose(srv, main, conn, use=f"tu-{n}")
            await start_thread(conn, main, frame.proposal, id=f"req-{n}")
        first, _ = srv.registry.open_threads()
        engine = first.engine
        assert engine is not None
        real_send = engine.send

        async def refuse(text: str, images: list[dict[str, Any]] | None = None) -> None:
            raise RuntimeError("the engine is gone")

        engine.send = refuse  # type: ignore[method-assign]
        _, frame = await propose(srv, main, conn, use="tu-3")
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main, proposal=frame.proposal, close=first.number)))
        got = await recv_until(conn, Error, timeout=10)
        assert got[-1].code == "engine.send_failed" and got[-1].id == "req-3"  # type: ignore[attr-defined]
        assert first.ended is None, "Thread 1 stays open"
        assert len(srv.registry.open_threads()) == 2, "nothing new started"
        assert srv.registry.proposal(frame.proposal).state == "pending"
        assert not any(isinstance(m, ThreadProposal) for m in got)

        # The limit card is usable again.
        engine.send = real_send  # type: ignore[method-assign]
        await conn.send(dump(ThreadStart(ts=TS, id="req-4", chat=main, proposal=frame.proposal, close=first.number)))
        got = await recv_until(conn, ThreadProposal, timeout=10)
        assert got[-1].state == "started" and first.ended is not None  # type: ignore[attr-defined]
    finally:
        await conn.close()


async def test_close_runs_the_log_step(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=thread.number)))
        got = await recv_until(conn, ChatList, timeout=10)
        assert thread_notices(got, thread.number) == ["Close — logging, then closing this thread", "Thread closed"]
        state, closed = got[-3], got[-2]
        assert isinstance(state, ChatState) and state.state == "stopped" and state.id == "req-c"
        assert isinstance(closed, ChatNotice) and closed.text == "Thread closed", "chat.state, then the notice"
        assert thread.ended is not None and thread.logged is True
        assert srv.registry.free_slot(2) == 1 and srv.registry.open_threads() == []
        assert ("send", LOG) in factory.last.calls
        await conn.send(dump(ThreadClose(ts=TS, id="req-again", chat=thread.number)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.not_open" and err.id == "req-again"
        await conn.send(dump(ThreadClose(ts=TS, id="req-main", chat=main)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.not_open"
    finally:
        await conn.close()


async def test_a_close_whose_log_message_a_hook_blocked_closes_unlogged_and_says_why(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    """v0.36.2: a blocked message is a failed turn, so the thread is no longer recorded as logged."""
    from tests.test_engine_translate import BLOCKED_WORDS, _blocked_by_hook

    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        factory.last.script(_blocked_by_hook(), fake_result())
        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=thread.number)))
        got = await recv_until(conn, ChatList, timeout=10)
        assert BLOCKED_WORDS in thread_notices(got, thread.number)
        assert thread.ended is not None and thread.logged is False
    finally:
        await conn.close()


async def test_close_without_a_log_step(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=thread.number)))
        got = await recv_until(conn, ChatList)
        assert thread_notices(got, thread.number) == ["Close — closing this thread", "Thread closed"]
        assert thread.ended is not None and thread.logged is None
    finally:
        await conn.close()


async def test_close_a_working_thread(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        engine = factory.last
        engine.script(Block())
        await conn.send(dump(MessageSend(ts=TS, id="req-w", chat=thread.number, text="keep going")))
        await engine.wait_blocked()
        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=thread.number)))
        got = await recv_until(conn, ChatList, timeout=10)
        kinds = [
            ("finished", m.turn, m.outcome) if isinstance(m, TurnFinished) else ("notice", m.text)
            for m in got
            if isinstance(m, (TurnFinished, ChatNotice))
        ]
        assert kinds == [
            ("finished", 2, "stopped"),
            ("notice", "Close — logging, then closing this thread"),
            ("finished", 3, "done"),
            ("notice", "Thread closed"),
        ]
        assert thread.ended is not None and thread.logged is True and engine.closed
    finally:
        await conn.close()


async def test_new_leaves_threads_and_dismisses_proposals(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn, use="tu-1")
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        engine = factory.last
        engine.script(Block())
        await conn.send(dump(MessageSend(ts=TS, id="req-w", chat=thread.number, text="keep going")))
        await engine.wait_blocked()
        _, pending = await propose(srv, main, conn, use="tu-2")

        await conn.send(dump(SessionRenew(ts=TS, id="req-r", chat=main, log=False)))
        got = await recv_until(conn, SessionRenewed)
        dismissed = [m for m in got if isinstance(m, ThreadProposal)]
        assert [(m.proposal, m.state) for m in dismissed] == [(pending.proposal, "dismissed")]
        assert srv.registry.proposal(pending.proposal).state == "dismissed"
        assert srv.registry.proposal(frame.proposal).state == "started", "a started one stays started"
        assert thread.ended is None and thread.number in srv._runs, "the thread keeps working"
        following = srv.registry.main()
        assert following is not None and following.number == got[-1].next.chat  # type: ignore[attr-defined]
        await recv(conn)  # chat.list
        await conn.send(dump(ThreadStart(ts=TS, id="req-s", chat=main, proposal=pending.proposal)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.proposal_resolved"
        await engine.interrupt()
    finally:
        await conn.close()


async def test_renew_refused_on_a_thread(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        await conn.send(dump(SessionRenew(ts=TS, id="req-r", chat=thread.number)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.renew" and err.id == "req-r"
        assert err.message == "a thread closes rather than renews; close it with thread.close"
        assert thread.ended is None
    finally:
        await conn.close()


async def test_start_refused_with_threads_off(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, threads={"max": 0})
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        await conn.send(dump(ThreadStart(ts=TS, id="req-s", chat=main, proposal="p-1")))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "threads.off" and err.id == "req-s"
    finally:
        await conn.close()


async def test_threads_survive_a_restart(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await start_server(state_dir, factory, presentation="single")
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
    finally:
        await conn.close()
        await srv.shutdown()

    again = await threads_server(state_dir, factory, servers)
    restored = again.registry.get(thread.number)
    assert restored.thread == thread.thread and restored.ended is None
    conn = await attach_threads(again)
    try:
        await conn.send(dump(MessageSend(ts=TS, id="req-m", chat=thread.number, text="carry on")))
        await recv_until(conn, TurnFinished)
        assert thread_prompt(1) in factory.last.system_prompt["append"]
        assert not isinstance(factory.last.callbacks, MainChatCallbacks)
        await recv(conn)  # idle
        await conn.send(dump(ChatOpen(ts=TS, id="req-o", chat=main)))
        got = await recv_until(conn, ThreadProposal)
        assert isinstance(got[-2], ChatQueue), "after the queue, the chat's proposals"
        assert got[-1].proposal == frame.proposal and got[-1].state == "started"  # type: ignore[attr-defined]
        assert got[-1].thread == thread.number  # type: ignore[attr-defined]
    finally:
        await conn.close()


async def test_folder_change_closes_threads(
    state_dir: StateDir, factory: EngineFactory, folder: Path, tmp_path: Path, servers: list[GatewayServer]
) -> None:
    registry = seed(state_dir, folder)
    registry.add_proposal(proposal("p1"))
    registry.record_default_folder(str(folder.resolve()))
    new = tmp_path / "acme-two"
    new.mkdir()
    srv = await threads_server(state_dir, factory, servers, default_folder=str(new), log_prompt=LOG)
    assert srv.startup_closes is not None
    await srv.startup_closes
    thread = srv.registry.get(4)
    assert thread.ended is not None and thread.logged is True, "closed with its log step"
    assert [("send", LOG)] == [c for c in factory.last.calls if c[0] == "send"]
    assert [m.text for m in thread.ring if isinstance(m, ChatNotice)] == [
        "Close — logging, then closing this thread",
        "Thread closed",
    ]
    assert srv.registry.proposal("p1").state == "dismissed", "Main's session ended"
    main = srv.registry.main()
    assert main is not None and main.number == 5 and main.folder == new.resolve()


async def test_no_closes_at_start_without_cause(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder).record_default_folder(str(folder.resolve()))
    srv = await threads_server(state_dir, factory, servers, default_folder=str(folder))
    assert srv.startup_closes is None
    assert srv.registry.get(4).ended is None


async def test_max_zero_closes_open_threads(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    seed(state_dir, folder)
    srv = await threads_server(state_dir, factory, servers, threads={"max": 0}, log_prompt=LOG)
    assert srv.startup_closes is not None
    await srv.startup_closes
    assert srv.registry.get(4).ended is not None and srv.registry.get(4).logged is True
    conn = await attach(srv)
    try:
        await conn.send(dump(MessageSend(ts=TS, id="req-m", chat=3, text="hello")))
        await recv_until(conn, TurnFinished)
        engine = factory.last
        assert not isinstance(engine.callbacks, MainChatCallbacks), "no tool for Main"
        assert MAIN_PROMPT not in engine.system_prompt.get("append", "")
    finally:
        await conn.close()


def test_a_thread_slot_is_1_to_3() -> None:
    from pydantic import ValidationError

    for slot in (0, 4):
        with pytest.raises(ValidationError):
            ThreadInfo(label="Thread 4", slot=slot, parent=1, brief=BRIEF, opened_at=TS)
    assert ThreadInfo(label="Thread 3", slot=3, parent=1, brief=BRIEF, opened_at=TS).slot == 3


# --- Task 2, fix round 1 ------------------------------------------------------------


def refusing_plugins() -> Plugins:
    async def on_renew(ctx: Any, chat: Any) -> bool:
        return await ctx.send("log this") == "done"

    plugins = Plugins.none()
    plugins.renew = on_renew
    return plugins


def refuse_once(engine: Any) -> None:
    """The engine's next ``send`` is refused (the log step cannot start); later ones go through."""
    real = engine.send

    async def refuse(text: str, images: list[dict[str, Any]] | None = None) -> None:
        engine.send = real
        raise RuntimeError("the engine is gone")

    engine.send = refuse


async def test_thread_use_ids_match_by_input(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        callbacks = factory.last.callbacks
        tool, hook = build_thread_tool(callbacks), build_thread_hook(callbacks)

        async def call(use: str, args: dict[str, Any]) -> dict[str, Any]:
            await hook({"tool_name": OPEN_THREAD_TOOL_NAME, "tool_input": args, "tool_use_id": use}, use, None)
            return await tool.handler(args)

        assert (await call("tu-empty", {"brief": " "}))["is_error"] is True
        await call("tu-ok", {"brief": BRIEF})
        # Side by side: both hooks before either handler, answered in the other order.
        await hook({"tool_input": {"brief": "Draft A"}, "tool_use_id": "tu-a"}, "tu-a", None)
        await hook({"tool_input": {"brief": "Draft B", "files": []}, "tool_use_id": "tu-b"}, "tu-b", None)
        await tool.handler({"brief": "Draft B", "files": []})
        await tool.handler({"brief": "Draft A"})
        uses = {p.brief: p.tool_use_id for p in srv.registry.proposals_for(main)}
        assert uses == {BRIEF: "tu-ok", "Draft B": "tu-b", "Draft A": "tu-a"}
    finally:
        await conn.close()


async def test_new_during_a_close_and_start_starts_nothing(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        for n in (1, 2):
            _, frame = await propose(srv, main, conn, use=f"tu-{n}")
            await start_thread(conn, main, frame.proposal, id=f"req-{n}")
        first, second = srv.registry.open_threads()
        _, frame = await propose(srv, main, conn, use="tu-3")
        pause = Pause()
        first.engine.script(pause, fake_result())  # type: ignore[union-attr]
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main, proposal=frame.proposal, close=first.number)))
        await asyncio.wait_for(pause.reached.wait(), 5)
        await conn.send(dump(SessionRenew(ts=TS, id="req-r", chat=main, log=False)))
        await recv_until(conn, SessionRenewed)
        pause.go.set()
        got = await recv_until(conn, Error, timeout=10)
        assert got[-1].code == "thread.proposal_resolved" and got[-1].id == "req-3"  # type: ignore[attr-defined]
        assert first.ended is not None, "the close itself went through"
        assert srv.registry.open_threads() == [second], "no thread was created"
        assert srv.registry.proposal(frame.proposal).state == "dismissed", "the card reads Not started"
        assert not any(isinstance(m, ThreadProposal) and m.state == "started" for m in got)
    finally:
        await conn.close()


async def test_close_and_start_refused_while_the_thread_logs(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        for n in (1, 2):
            _, frame = await propose(srv, main, conn, use=f"tu-{n}")
            await start_thread(conn, main, frame.proposal, id=f"req-{n}")
        first, _ = srv.registry.open_threads()
        engine = first.engine
        engine.script(Block())  # type: ignore[union-attr]
        await conn.send(dump(SessionLog(ts=TS, id="req-l", chat=first.number)))
        await engine.wait_blocked()  # type: ignore[union-attr]
        _, frame = await propose(srv, main, conn, use="tu-3")
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main, proposal=frame.proposal, close=first.number)))
        err = (await recv_until(conn, Error))[-1]
        assert err.code == "chat.busy" and err.id == "req-3"  # type: ignore[attr-defined]
        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=first.number)))
        err = (await recv_until(conn, Error))[-1]
        assert err.code == "chat.busy" and err.id == "req-c"  # type: ignore[attr-defined]
        assert first.ended is None and srv.registry.proposal(frame.proposal).state == "pending"
        await engine.interrupt()  # type: ignore[union-attr]
    finally:
        await conn.close()


async def test_new_with_a_refusing_plugin_keeps_main_open(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    """v0.36.2: Main, like a thread, is not ended when its log step did not run."""
    srv = await start_server(state_dir, factory, plugins=refusing_plugins(), presentation="single")
    servers.append(srv)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        refuse_once(factory.last)
        await conn.send(dump(SessionRenew(ts=TS, id="req-r", chat=main)))
        got = await recv_until(conn, Error, timeout=10)
        assert got[-1].code == "session.not_logged" and got[-1].id == "req-r"  # type: ignore[attr-defined]
        assert got[-1].message == RENEW_NOT_LOGGED  # type: ignore[attr-defined]
        assert thread_notices(got, main)[-1] == RENEW_NOT_LOGGED
        assert not any(isinstance(m, SessionRenewed) for m in got)
        assert srv.registry.get(main).ended is None
    finally:
        await conn.close()


async def test_close_with_a_refusing_plugin_stays_open_then_closes_without_logging(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    gate = asyncio.Event()

    async def on_renew(ctx: Any, chat: Any) -> bool:
        await gate.wait()
        return await ctx.send("log this") == "done"

    plugins = Plugins.none()
    plugins.renew = on_renew
    srv = await start_server(state_dir, factory, plugins=plugins, presentation="single")
    servers.append(srv)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn)
        await start_thread(conn, main, frame.proposal)
        [thread] = srv.registry.open_threads()
        engine = factory.last
        refuse_once(engine)
        await conn.send(dump(ThreadClose(ts=TS, id="req-c", chat=thread.number)))
        await recv_until(conn, ChatNotice)  # "Close — logging, then closing this thread"
        await conn.send(dump(MessageSend(ts=TS, id="req-held", chat=thread.number, text="held for later")))
        assert isinstance((await recv_until(conn, ChatQueued))[-1], ChatQueued)
        gate.set()
        got = await recv_until(conn, Error, timeout=10)
        assert got[-1].code == "engine.send_failed" and got[-1].id == "req-c"  # type: ignore[attr-defined]
        assert thread.ended is None, "the thread stays open"
        await recv_until(conn, TurnFinished)  # the held message went as the next turn
        assert ("send", "held for later") in engine.calls
        await recv(conn)  # idle

        await conn.send(dump(ThreadClose(ts=TS, id="req-c2", chat=thread.number, log=False)))
        got = await recv_until(conn, ChatList, timeout=10)
        assert thread_notices(got, thread.number)[-2:] == ["Close — closing this thread", "Thread closed"]
        assert thread.ended is not None and thread.logged is False
        assert ("send", "log this") not in engine.calls
    finally:
        await conn.close()


async def test_a_brief_that_cannot_go_is_said_in_the_thread(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    gone = folder / "pricing.html"
    gone.write_text("<p>Acme</p>")
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        _, frame = await propose(srv, main, conn, ["pricing.html"])
        gone.unlink()
        await conn.send(dump(ThreadStart(ts=TS, id="req-s", chat=main, proposal=frame.proposal)))
        got = await recv_until(conn, ChatNotice)
        [thread] = srv.registry.open_threads()
        assert got[-1].chat == thread.number  # type: ignore[attr-defined]
        assert got[-1].text == f"The brief wasn't sent: attachment does not exist: {gone}"  # type: ignore[attr-defined]
        assert [type(m) for m in got] == [ChatState, ChatList, ThreadProposal, ChatNotice]
        assert got[0].id == "req-s", "the request is answered once, by chat.state"  # type: ignore[attr-defined]
    finally:
        await conn.close()


# --- v0.28: the person opens a thread themselves (threads.new.v1) ---------------------


async def open_own(conn: ClientConnection, main: int, id: str = "req-o", close: int | None = None) -> list[ServerMessage]:
    """``thread.start`` with no proposal, up to the ``chat.list`` that shows the new thread."""
    await conn.send(dump(ThreadStart(ts=TS, id=id, chat=main, close=close)))
    return await recv_until(conn, ChatList, timeout=10)


def test_the_gateway_offers_opening_a_thread_wherever_it_offers_threads(tmp_path: Path) -> None:
    single = hello_for(make_config(presentation="single"), "e", "0.28.0")
    assert "threads.v1" in single.capabilities and "threads.new.v1" in single.capabilities
    off = hello_for(make_config(presentation="single", threads={"max": 0}), "e", "0.28.0")
    assert "threads.new.v1" not in off.capabilities
    assert "threads.new.v1" not in hello_for(make_config(presentation="multiple"), "e", "0.28.0").capabilities
    assert thread_prompt(1, "") == (
        "This is Thread 1, a conversation the person opened beside their main one. It starts fresh: nothing "
        "from the main conversation is here. The person says what it is for and answers here."
    )
    assert thread_prompt(1, BRIEF) == thread_prompt(1)


async def test_the_person_opens_an_empty_thread(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        engines = len(factory.engines)
        got = await open_own(conn, main)
        state, listing = got[0], got[-1]
        assert isinstance(state, ChatState) and state.state == "idle" and state.id == "req-o"
        thread = srv.registry.get(state.chat)
        assert thread.thread is not None and thread.thread.slot == 1 and thread.thread.parent == main
        assert thread.thread.brief == "" and thread.thread.files == [] and thread.title is None
        assert isinstance(listing, ChatList) and state.chat in [c.chat for c in listing.chats]
        assert not [m for m in got if isinstance(m, ThreadProposal)], "no proposal is involved"
        assert len(factory.engines) == engines, "nothing is sent: no engine, no first message"
        assert srv.registry.main() is srv.registry.get(main)

        # Its first message names it at once (the first line), and its agent hears the plain prompt.
        await conn.send(dump(MessageSend(ts=TS, chat=thread.number, text="Draft the onboarding copy\nfor new accounts")))
        got = await recv_until(conn, TurnFinished)
        assert thread.title == "Draft the onboarding copy"
        assert [c.title for m in got if isinstance(m, ChatList) for c in m.chats if c.chat == thread.number] == [
            "Draft the onboarding copy"
        ], "the list hears a thread's name with its first message"
        options = build_options(folder, None, [], factory.last.callbacks, system_prompt=factory.last.system_prompt)  # type: ignore[arg-type]
        assert thread_prompt(1, "") in options.system_prompt["append"]  # type: ignore[index]
        sends = [arg for call, arg in factory.last.calls if call == "send"]
        assert sends == ["Draft the onboarding copy\nfor new accounts"], "none of Main's conversation, no brief"
    finally:
        await conn.close()


async def test_opening_a_thread_is_only_from_main(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        first = (await open_own(conn, main))[0]
        await conn.send(dump(ThreadStart(ts=TS, id="req-x", chat=first.chat)))  # type: ignore[union-attr]
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.not_main" and err.id == "req-x"
    finally:
        await conn.close()


async def test_an_unused_thread_is_discarded_and_frees_its_slot(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers, log_prompt=LOG)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        one = (await open_own(conn, main, id="req-1"))[0].chat  # type: ignore[union-attr]
        two = (await open_own(conn, main, id="req-2"))[0].chat  # type: ignore[union-attr]
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main)))
        err = await recv(conn)
        assert isinstance(err, Error) and err.code == "thread.limit"

        await conn.send(dump(ThreadDiscard(ts=TS, id="req-d", chat=two)))
        listing = await recv(conn)
        assert isinstance(listing, ChatList) and two not in [c.chat for c in listing.chats], "gone, not in History"
        assert two not in srv.registry and [t.number for t in srv.registry.open_threads()] == [one]
        assert not [call for e in factory.engines for call, arg in e.calls if arg == LOG], "no log step ran"
        third = (await open_own(conn, main, id="req-4"))[0]
        assert isinstance(third, ChatState) and srv.registry.get(third.chat).thread.slot == 2  # type: ignore[union-attr]

        # A thread something was sent to is not discarded: it closes.
        await conn.send(dump(MessageSend(ts=TS, chat=one, text="Draft the onboarding copy")))
        await recv_until(conn, TurnFinished)
        await recv(conn)
        await conn.send(dump(ThreadDiscard(ts=TS, id="req-e", chat=one)))
        got = await recv_until(conn, Error)
        err = got[-1]
        assert isinstance(err, Error) and err.code == "thread.used" and err.id == "req-e"
        assert one in srv.registry
        await conn.send(dump(ThreadDiscard(ts=TS, id="req-f", chat=main)))
        err = (await recv_until(conn, Error))[-1]
        assert isinstance(err, Error) and err.code == "thread.not_open"
    finally:
        await conn.close()


async def test_at_the_limit_the_persons_thread_opens_after_one_is_closed(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await threads_server(state_dir, factory, servers)
    conn = await attach_threads(srv)
    try:
        main = await new_chat(conn, folder)
        one = (await open_own(conn, main, id="req-1"))[0].chat  # type: ignore[union-attr]
        await open_own(conn, main, id="req-2")
        await conn.send(dump(MessageSend(ts=TS, chat=one, text="Draft the onboarding copy")))
        await recv_until(conn, TurnFinished)
        await recv(conn)
        await conn.send(dump(ThreadStart(ts=TS, id="req-3", chat=main, close=one)))
        got: list[ServerMessage] = []
        while not any(isinstance(m, ChatState) and m.id == "req-3" for m in got):
            got.append(await recv(conn, timeout=10))
        assert thread_notices(got, one) == ["Close — closing this thread", "Thread closed"]
        assert srv.registry.get(one).ended is not None, "the closed thread is in History"
        new = [m for m in got if isinstance(m, ChatState) and m.id == "req-3"][0]
        assert srv.registry.get(new.chat).thread.slot == 1  # type: ignore[union-attr]
    finally:
        await conn.close()
