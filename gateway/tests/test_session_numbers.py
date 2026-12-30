"""v0.11 decision 5 (item 55), v0.37 (PORT-172): the number a session shows.

``[sessions] next_number`` is a deployment command whose stdout is the number
the next session shows, run when a new session starts (and once at start for
the welcome). A chat's identity is Portico's own counter; the deployment's
number is shown beside it, also when it is below the counter or repeats.
Anything unusable leaves the chat showing its own number, logged. Real
``websockets`` client, ``FakeEngine`` behind every chat: no model.
"""

from __future__ import annotations

import logging
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from websockets.asyncio.client import connect

from portico_gateway.chats import ChatRegistry
from portico_gateway.config import ConfigError, load_config
from portico_gateway.messages import ChatList, ChatNotice, HelloClient, HelloServer, SessionRenew, SessionRenewed, dump, parse_server
from portico_gateway.server import GatewayServer
from portico_gateway.session_numbers import NoNumber, number_from_command, shown_number
from portico_gateway.state import Index, StateDir
from tests.test_server import attach, ws_url
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

TS = "2026-10-30T12:00:00Z"


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "demo"
    path.mkdir()
    return path


@pytest.fixture
async def servers() -> AsyncIterator[list[GatewayServer]]:
    started: list[GatewayServer] = []
    yield started
    for srv in started:
        await srv.shutdown()


async def first_list(srv: GatewayServer) -> ChatList:
    """The ``chat.list`` a fresh attach is sent."""
    conn = await connect(ws_url(srv, srv.token))
    try:
        await conn.send(dump(HelloClient(ts=TS, app_version="0.11.0")))
        assert isinstance(parse_server(await conn.recv()), HelloServer)
        listing = parse_server(await conn.recv())
        assert isinstance(listing, ChatList)
        return listing
    finally:
        await conn.close()


# --- the command ------------------------------------------------------------------


async def test_the_command_s_stdout_is_the_number() -> None:
    assert await number_from_command("echo 42") == 42
    assert await number_from_command("echo '  7 '; echo progress >&2") == 7, "stderr is not the number"


@pytest.mark.parametrize(
    ("command", "reason"),
    [
        ("exit 3", "exited 3"),
        ("echo soon", "not a whole number"),
        ("echo 0", "above zero"),
        ("echo 4; echo 5", "not a whole number"),
        ("sleep 5", "timed out"),
    ],
)
async def test_an_unusable_command_says_why(command: str, reason: str) -> None:
    with pytest.raises(NoNumber) as e:
        await number_from_command(command, timeout=0.3)
    assert reason in str(e.value)


async def test_anything_unusable_falls_back_to_portico_s_counter_and_logs(caplog: pytest.LogCaptureFixture) -> None:
    caplog.set_level(logging.WARNING, logger="portico_gateway.session_numbers")
    assert await shown_number(None) is None
    assert await shown_number("echo 80") == 80
    assert await shown_number("echo 3") == 3, "v0.37: the deployment's number is believed, however low"
    assert await shown_number("exit 1") is None
    assert await shown_number("sleep 5", timeout=0.3) is None
    lines = [r.getMessage() for r in caplog.records]
    assert any("exited 1" in line and "shows Portico's own number" in line for line in lines)
    assert any("timed out" in line for line in lines)


def test_the_config_key_loads_and_blank_is_unset(tmp_path: Path) -> None:
    path = tmp_path / "config.toml"
    path.write_text('[sessions]\nnext_number = "acme-sessions next"\n')
    assert load_config(path).sessions.next_number == "acme-sessions next"
    path.write_text('[sessions]\nnext_number = "  "\n')
    assert load_config(path).sessions.next_number is None
    path.write_text("[sessions]\nnumber = 3\n")
    with pytest.raises(ConfigError):
        load_config(path)


def test_the_registry_files_a_chat_under_its_own_counter_and_shows_the_number_given(state_dir: StateDir) -> None:
    registry = ChatRegistry(index=Index(next_chat=4), state=state_dir, history_buffer=10)
    high = registry.create(Path("/tmp"), session_number=40)
    assert (high.number, high.shown) == (4, 40), "the identity is the counter's, whatever is shown"
    low = registry.create(Path("/tmp"), session_number=2)
    assert (low.number, low.shown) == (5, 2), "a number below the counter is shown all the same"
    again = registry.create(Path("/tmp"), session_number=2)
    assert (again.number, again.shown) == (6, 2), "two chats may show one number and stay two chats"
    plain = registry.create(Path("/tmp"))
    assert (plain.number, plain.shown, plain.session_number) == (7, 7, None)
    same = registry.create(Path("/tmp"), session_number=8)
    assert same.session_number is None and same.shown == 8, "nothing is stored when it is the chat's own"
    assert low.summary().session_number == 2 and plain.summary().session_number is None
    reloaded = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=10)
    assert [c.shown for c in (reloaded.get(4), reloaded.get(5), reloaded.get(6), reloaded.get(7))] == [40, 2, 2, 7]


def test_an_index_from_before_the_field_shows_each_chats_own_number(state_dir: StateDir) -> None:
    registry = ChatRegistry(index=Index(next_chat=9), state=state_dir, history_buffer=10)
    registry.create(Path("/tmp"))
    raw = state_dir.index_path.read_text()
    assert '"session_number"' in raw
    state_dir.index_path.write_text(raw.replace('"session_number": null,', ""))
    reloaded = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=10)
    assert reloaded.get(9).shown == 9


# --- through the gateway -------------------------------------------------------------


async def test_chat_list_names_the_next_number(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    state_dir.save_index(Index(next_chat=17))
    srv = await start_server(state_dir, factory, presentation="single")
    servers.append(srv)
    first = await first_list(srv)
    assert first.next_chat == 17, "not Session 1 whatever the counter says"
    assert first.next_session is None, "no deployment number: the welcome shows the counter's"
    conn = await attach(srv)
    try:
        number = await new_chat(conn, folder)
        assert number == 17
        assert srv.chat_list().next_chat == 18
    finally:
        await conn.close()


async def test_the_command_numbers_the_session_and_the_welcome(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    counter = folder.parent / "acme-counter"
    counter.write_text("78")
    srv = await start_server(
        state_dir, factory, presentation="single", sessions={"next_number": f"cat {counter}"}
    )
    servers.append(srv)
    first = await first_list(srv)
    assert (first.next_chat, first.next_session) == (1, 78), "the welcome shows the deployment's number"
    conn = await attach(srv)
    try:
        assert await new_chat(conn, folder) == 1, "the chat is filed under Portico's own counter"
        assert srv.registry.get(1).shown == 78
        assert srv.chat_list().next_session is None, "the number shown at start is used up"
        counter.write_text("81")
        await conn.send(dump(SessionRenew(ts=TS, id="r1", chat=1, log=False)))
        frames = await recv_until(conn, SessionRenewed)
        renewed = frames[-1]
        assert isinstance(renewed, SessionRenewed)
        assert (renewed.next.chat, renewed.next.session_number) == (2, 81), "run again when the next session starts"
        assert renewed.ended.session_number == 78
        notices = [f.text for f in frames if isinstance(f, ChatNotice)]
        assert "Session ended · continues in Session 81" in notices
        listing = await recv(conn)
        assert isinstance(listing, ChatList) and listing.next_chat == 3
    finally:
        await conn.close()


async def test_a_failing_command_leaves_portico_s_counter(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    srv = await start_server(state_dir, factory, presentation="single", sessions={"next_number": "exit 2"})
    servers.append(srv)
    assert (await first_list(srv)).next_chat == 1
    conn = await attach(srv)
    try:
        assert await new_chat(conn, folder) == 1
    finally:
        await conn.close()


async def test_no_command_is_run_at_start_while_a_session_is_live(
    state_dir: StateDir, factory: EngineFactory, folder: Path, tmp_path: Path, servers: list[GatewayServer]
) -> None:
    ran = tmp_path / "ran"
    srv = await start_server(state_dir, factory, presentation="single")
    conn = await attach(srv)
    await new_chat(conn, folder)
    await conn.close()
    await srv.shutdown()
    srv = await start_server(
        state_dir, factory, presentation="single", sessions={"next_number": f"touch {ran}; echo 9"}
    )
    servers.append(srv)
    assert not ran.exists(), "the welcome continues the live session: nothing to number"
    assert (await first_list(srv)).next_chat == 2


async def test_a_number_below_the_counter_or_already_shown_is_shown(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    """PORT-172: the counter is at 199, the deployment's logs say 191, and chats 191 to 198 exist."""
    state_dir.save_index(Index(next_chat=199))
    srv = await start_server(state_dir, factory, presentation="single", sessions={"next_number": "echo 191"})
    servers.append(srv)
    first = await first_list(srv)
    assert (first.next_chat, first.next_session) == (199, 191)
    conn = await attach(srv)
    try:
        assert await new_chat(conn, folder) == 199
        chat = srv.registry.get(199)
        assert chat.shown == 191
        assert factory.engines[-1].chat == 199 and factory.engines[-1].chat_shown == 191
        await conn.send(dump(SessionRenew(ts=TS, id="r1", chat=199, log=False)))
        renewed = (await recv_until(conn, SessionRenewed))[-1]
        assert isinstance(renewed, SessionRenewed)
        assert (renewed.next.chat, renewed.next.session_number) == (200, 191), "the same number again: two chats"
        assert {c.chat for c in srv.chat_list().chats} == {199, 200}
    finally:
        await conn.close()


async def test_the_log_steps_plug_in_is_told_the_number_the_session_shows(
    state_dir: StateDir, factory: EngineFactory, folder: Path, servers: list[GatewayServer]
) -> None:
    """Round 2: ``ctx.chat`` is what the agent and the person have, not Portico's counter."""
    from portico_gateway.plugins import Plugins

    told: list[tuple[int, int, int | None]] = []

    async def on_renew(ctx, chat) -> bool:  # type: ignore[no-untyped-def]
        told.append((ctx.chat, chat.chat, chat.session_number))
        return True

    plugins = Plugins.none()
    plugins.renew = on_renew
    state_dir.save_index(Index(next_chat=199))
    srv = await start_server(state_dir, factory, plugins=plugins, presentation="single", sessions={"next_number": "echo 191"})
    servers.append(srv)
    conn = await attach(srv)
    try:
        assert await new_chat(conn, folder) == 199
        await conn.send(dump(SessionRenew(ts=TS, id="r1", chat=199, log=True)))
        await recv_until(conn, SessionRenewed)
        assert told == [(191, 199, 191)]
    finally:
        await conn.close()
