"""v0.37 (PORT-168): the card in the conversation when a server needs a sign-in.

The rules are ``SigninCards``'s, tested without a gateway; the rest runs a
gateway with ``FakeEngine``s whose ``mcp_status`` is scripted, a scripted
CLI for the sign-in, and a real ``websockets`` client that lists
``mcp.signin.v1``.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway import __version__
from portico_gateway.chats import ChatRegistry
from portico_gateway.config import McpConfig
from portico_gateway.mcp_inventory import CliResult
from portico_gateway.mcp_signin import SigninCards
from portico_gateway.messages import (
    MCP_SIGNIN_CAPABILITY,
    ChatHistory,
    ChatList,
    ChatNew,
    ChatState,
    HelloClient,
    HelloServer,
    McpServers,
    McpSignin,
    McpSignIn,
    McpSignInCancel,
    McpSigninDismiss,
    McpSigninServer,
    MessageSend,
    ServerMessage,
    ServicesStatus,
    TurnFinished,
    dump,
    parse_server,
)
from portico_gateway.server import GatewayServer, for_app
from portico_gateway.state import StateDir
from tests.conftest import FakeEngine, fake_result, make_config
from tests.test_mcp_settings import ScriptedCli, seed
from tests.test_server import attach, ws_url
from tests.test_turns import TS, recv, tool_result, tool_use

NOW = "2026-12-29T19:00:00Z"


def cards() -> SigninCards:
    return SigninCards(lambda: NOW)


def need(*names: str) -> list[tuple[str, str, str]]:
    return [(name, name.title(), "needs_auth") for name in names]


def rows(frame: McpSignin) -> list[tuple[str, str]]:
    return [(s.name, s.state) for s in frame.servers]


# --- the rules ------------------------------------------------------------------------


def test_one_server_at_the_start_has_one_card_and_no_second_one() -> None:
    c = cards()
    (frame,) = c.observe(1, 1, need("calendar") + [("tracker", "Tracker", "connected"), ("old", "Old", "off")])
    assert (frame.chat, frame.card, frame.more, frame.after_tool, frame.dismissed) == (1, "signin-1", 0, None, False)
    assert [(s.name, s.title, s.state) for s in frame.servers] == [("calendar", "Calendar", "needs_auth")]
    assert c.observe(1, 1, need("calendar")) == [], "not again on the next turn"
    assert c.observe(1, 7, need("calendar")) == [], "nor in a thread of the same session"
    (other,) = c.observe(2, 2, need("calendar"))
    assert other.card == "signin-2", "the next session has its own"


def test_several_at_the_start_share_one_card_of_three_rows() -> None:
    c = cards()
    (frame,) = c.observe(1, 1, need("a", "b", "c", "d", "e"))
    assert rows(frame) == [("a", "needs_auth"), ("b", "needs_auth"), ("c", "needs_auth")]
    assert frame.more == 2
    assert c.observe(1, 1, need("a", "b", "c", "d", "e")) == [], "the two counted in 'more' get no card of their own"


def test_a_server_that_comes_to_need_one_later_has_its_own_card() -> None:
    c = cards()
    assert c.observe(1, 1, [("a", "A", "connected"), ("b", "B", "connected")]) == []
    first, second = c.observe(1, 1, need("a", "b"))
    assert (rows(first), rows(second)) == ([("a", "needs_auth")], [("b", "needs_auth")])
    assert first.card != second.card


def test_a_failed_call_puts_the_card_under_it_and_only_for_a_server_that_needs_a_sign_in() -> None:
    c = cards()
    assert c.observe(1, 1, [("a", "A", "connected")]) == []
    assert c.observe(1, 1, [("a", "A", "connected")], after_tool="toolu_1", failed_server="a") == []
    (frame,) = c.observe(1, 1, need("a"), after_tool="toolu_2", failed_server="a")
    assert (rows(frame), frame.after_tool) == ([("a", "needs_auth")], "toolu_2")
    assert c.observe(1, 1, need("a"), after_tool="toolu_3", failed_server="a") == [], "it is already showing"


def test_a_dismissed_card_comes_back_once_when_a_call_needs_it() -> None:
    c = cards()
    (frame,) = c.observe(1, 1, need("a"))
    (gone,) = c.dismissed(frame.card)
    assert gone.dismissed and gone.card == frame.card
    assert c.dismissed(frame.card) == [], "a card that is gone is not dismissed twice"
    assert c.observe(1, 1, need("a")) == [], "dismissed for the session"
    (back,) = c.observe(1, 1, need("a"), after_tool="toolu_1", failed_server="a")
    assert back.card != frame.card and back.after_tool == "toolu_1"
    c.dismissed(back.card)
    assert c.observe(1, 1, need("a"), after_tool="toolu_2", failed_server="a") == [], "once"
    (next_session,) = c.observe(2, 2, need("a"))
    assert rows(next_session) == [("a", "needs_auth")], "it returns in the next session"


def test_a_card_follows_the_sign_in_wherever_it_was_started() -> None:
    c = cards()
    (frame,) = c.observe(1, 1, need("a", "b"))
    (signing,) = c.changed("a", "signing_in")
    assert signing.card == frame.card and rows(signing) == [("a", "signing_in"), ("b", "needs_auth")]
    (failed,) = c.changed("a", "failed")
    assert rows(failed) == [("a", "failed"), ("b", "needs_auth")]
    assert c.observe(1, 1, need("a", "b")) == [], "the engine still saying it needs one does not undo 'failed'"
    c.changed("a", "signing_in")
    (cancelled,) = c.changed("a", "needs_auth")
    assert rows(cancelled) == [("a", "needs_auth"), ("b", "needs_auth")]
    (signed,) = c.changed("a", "signed_in")
    assert rows(signed) == [("a", "signed_in"), ("b", "needs_auth")]
    assert c.changed("a", "failed") == [], "a row that is signed in ends there"
    assert c.changed("nobody", "signed_in") == []
    # The other one signed in somewhere the gateway did not see: the engine's status says so.
    (done,) = c.observe(1, 1, [("a", "A", "connected"), ("b", "B", "connected")])
    assert rows(done) == [("a", "signed_in"), ("b", "signed_in")]
    assert c.dismissed(frame.card) == [], "every row signed in: the line is a record and changes no more"
    (again,) = c.observe(1, 1, need("a"))
    assert again.card != frame.card, "needing a sign-in again later in the session is a new card"


def test_a_session_that_ended_is_forgotten() -> None:
    c = cards()
    (frame,) = c.observe(1, 1, need("a"))
    c.session_ended(1)
    assert c.changed("a", "signed_in") == [] and c.chat_of(frame.card) is None


def test_an_app_that_did_not_list_it_is_sent_no_card_live_or_in_a_history() -> None:
    (frame,) = cards().observe(1, 1, need("a"))
    stamped = frame.model_copy(update={"seq": 3})
    assert for_app(stamped, frozenset()) is None
    assert for_app(stamped, frozenset({MCP_SIGNIN_CAPABILITY})) is stamped
    history = ChatHistory(ts=NOW, chat=1, events=[stamped])
    assert for_app(history, frozenset()).events == []
    assert for_app(history, frozenset({MCP_SIGNIN_CAPABILITY})).events == [stamped]


# --- through the gateway --------------------------------------------------------------

CALENDAR = {"name": "acme-calendar", "status": "needs-auth", "config": {"type": "http", "url": "https://cal.acme.example/"}}
TRACKER = {
    "name": "acme-tracker",
    "status": "connected",
    "serverInfo": {"name": "acme-tracker", "version": "1.0", "title": "Acme Tracker"},
    "config": {"type": "http", "url": "https://mcp.acme.example/"},
    "tools": [{"name": "list", "description": "Lists"}],
}
# Turned off in the folder's settings (``seed``): never a card, whatever the engine says.
SALES_OFF = {"name": "sales-data", "status": "needs-auth", "config": {"type": "stdio", "command": "sales"}}


def with_status(server: dict[str, Any], status: str) -> dict[str, Any]:
    return {**server, "status": status}


class StatusFactory:
    """``FakeEngine``s whose ``mcp_status`` answers ``status`` from the start."""

    def __init__(self, status: list[dict[str, Any]]) -> None:
        self.status = status
        self.engines: list[FakeEngine] = []

    def __call__(self) -> FakeEngine:
        engine = FakeEngine()
        engine.mcp_status_value = [dict(s) for s in self.status]
        self.engines.append(engine)
        return engine

    @property
    def last(self) -> FakeEngine:
        return self.engines[-1]


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = (tmp_path / "agent").resolve()
    path.mkdir()
    seed(path)
    return path


@pytest.fixture
def cli() -> ScriptedCli:
    return ScriptedCli()


@pytest.fixture
def factory() -> StatusFactory:
    return StatusFactory([CALENDAR, TRACKER, SALES_OFF])


@pytest.fixture
async def server(state_dir: StateDir, factory: StatusFactory, folder: Path, cli: ScriptedCli) -> AsyncIterator[GatewayServer]:
    cfg = make_config(setting_sources=["project"], default_folder=str(folder), mcp=McpConfig(core=["team-knowledge"]))
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=cfg.history_buffer)
    srv = GatewayServer(config=cfg, state=state_dir, registry=registry, engine_factory=factory, version=__version__, cli=cli)
    srv.signin_settle = 0.2
    await srv.serve(0)
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach_new(server: GatewayServer) -> ClientConnection:
    """An app that lists ``mcp.signin.v1``."""
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.37.0", capabilities=[MCP_SIGNIN_CAPABILITY])))
    hello = parse_server(await conn.recv())
    assert isinstance(hello, HelloServer) and MCP_SIGNIN_CAPABILITY in hello.capabilities
    assert isinstance(parse_server(await conn.recv()), ChatList)
    assert isinstance(parse_server(await conn.recv()), ServicesStatus)
    return conn


async def until(conn: ClientConnection, kind: type, timeout: float = 5.0) -> tuple[Any, list[ServerMessage]]:
    """The first frame of ``kind``, and every frame before it."""
    before: list[ServerMessage] = []
    while True:
        msg = await recv(conn, timeout)
        if isinstance(msg, kind):
            return msg, before
        before.append(msg)


async def quiet(conn: ClientConnection, seconds: float = 0.5) -> list[ServerMessage]:
    """Every frame that arrives in ``seconds``."""
    got: list[ServerMessage] = []
    while True:
        try:
            got.append(await recv(conn, seconds))
        except TimeoutError:
            return got


async def start_chat(conn: ClientConnection, folder: Path) -> tuple[int, list[ServerMessage]]:
    await conn.send(dump(ChatNew(ts=TS, id="new", folder=str(folder))))
    state, _ = await until(conn, ChatState)
    return state.chat, await quiet(conn)


async def turn(conn: ClientConnection, engine: FakeEngine, chat: int, *items: Any) -> list[ServerMessage]:
    """One turn with ``items`` scripted; every frame through its end and the quiet after it."""
    engine.script(*items, fake_result())
    await conn.send(dump(MessageSend(ts=TS, chat=chat, id="send", text="go")))
    finished, before = await until(conn, TurnFinished)
    return [*before, finished, *await quiet(conn)]


def signins(frames: list[ServerMessage]) -> list[McpSignin]:
    return [f for f in frames if isinstance(f, McpSignin)]


async def test_a_session_that_starts_with_a_server_needing_a_sign_in_shows_its_card_once(
    server: GatewayServer, factory: StatusFactory, folder: Path
) -> None:
    conn = await attach_new(server)
    try:
        chat, frames = await start_chat(conn, folder)
        (card,) = signins(frames)
        assert card.chat == chat and card.seq is not None, "a stamped event of the conversation"
        assert rows(card) == [("acme-calendar", "needs_auth")], "the one turned off has no card"
        assert card.servers[0].title == "acme-calendar"
        assert signins(await turn(conn, factory.last, chat)) == [], "not again after a turn"
        # A server that was connected comes to need one during the session: its own card.
        factory.last.mcp_status_value = [dict(CALENDAR), with_status(TRACKER, "needs-auth")]
        (second,) = signins(await turn(conn, factory.last, chat))
        assert [(s.name, s.title, s.state) for s in second.servers] == [("acme-tracker", "Acme Tracker", "needs_auth")]
        assert second.card != card.card
    finally:
        await conn.close()


async def test_servers_still_connecting_at_the_start_are_waited_for_and_share_one_card(
    server: GatewayServer, factory: StatusFactory, folder: Path
) -> None:
    factory.status = [with_status(CALENDAR, "pending"), with_status(TRACKER, "pending")]
    conn = await attach_new(server)
    try:
        await conn.send(dump(ChatNew(ts=TS, id="new", folder=str(folder))))
        await until(conn, ChatState)
        factory.last.mcp_status_value = [dict(CALENDAR), with_status(TRACKER, "needs-auth")]
        (card,) = signins(await quiet(conn, 1.5))
        assert sorted(rows(card)) == [("acme-calendar", "needs_auth"), ("acme-tracker", "needs_auth")]
    finally:
        await conn.close()


async def test_an_older_app_is_sent_no_card(server: GatewayServer, factory: StatusFactory, folder: Path) -> None:
    conn = await attach(server)
    try:
        chat, frames = await start_chat(conn, folder)
        assert signins(frames) == []
        assert signins(await turn(conn, factory.last, chat)) == []
    finally:
        await conn.close()


async def test_dismissed_it_returns_under_a_call_that_failed_for_want_of_it_once(
    server: GatewayServer, factory: StatusFactory, folder: Path
) -> None:
    conn = await attach_new(server)
    try:
        chat, frames = await start_chat(conn, folder)
        (card,) = signins(frames)
        await conn.send(dump(McpSigninDismiss(ts=TS, id="d1", card=card.card)))
        gone, _ = await until(conn, McpSignin)
        assert gone.card == card.card and gone.dismissed and gone.seq is not None

        def failing(tool_use_id: str, tool: str) -> list[Any]:
            return [tool_use(tool_use_id, tool, {}), tool_result(tool_use_id, "needs authentication", is_error=True)]

        # A connected server's tool failing is not a sign-in matter.
        assert signins(await turn(conn, factory.last, chat, *failing("toolu_1", "mcp__acme-tracker__list"))) == []
        (back,) = signins(await turn(conn, factory.last, chat, *failing("toolu_2", "mcp__acme-calendar__list")))
        assert rows(back) == [("acme-calendar", "needs_auth")] and back.after_tool == "toolu_2"
        await conn.send(dump(McpSigninDismiss(ts=TS, id="d2", card=back.card)))
        await until(conn, McpSignin)
        assert signins(await turn(conn, factory.last, chat, *failing("toolu_3", "mcp__acme-calendar__list"))) == []
    finally:
        await conn.close()


async def test_the_card_follows_a_sign_in_that_finishes(
    server: GatewayServer, factory: StatusFactory, folder: Path, cli: ScriptedCli
) -> None:
    gate = asyncio.Event()
    cli.gates[("mcp", "login")] = gate
    conn = await attach_new(server)
    try:
        _, frames = await start_chat(conn, folder)
        (card,) = signins(frames)
        await conn.send(dump(McpSignIn(ts=TS, id="s1", name="acme-calendar")))
        signing, _ = await until(conn, McpSignin)
        assert signing.card == card.card and rows(signing) == [("acme-calendar", "signing_in")]
        factory.last.mcp_status_value = [with_status(CALENDAR, "connected"), dict(TRACKER)]
        gate.set()
        signed, _ = await until(conn, McpSignin)
        assert rows(signed) == [("acme-calendar", "signed_in")]
        assert factory.last.reconnects == ["acme-calendar"]
    finally:
        await conn.close()


async def test_the_card_says_when_a_sign_in_did_not_finish_and_takes_a_cancel(
    server: GatewayServer, factory: StatusFactory, folder: Path, cli: ScriptedCli
) -> None:
    cli.results[("mcp", "login")] = CliResult(-1, "", "claude mcp timed out after 300s", timed_out=True)
    conn = await attach_new(server)
    try:
        _, frames = await start_chat(conn, folder)
        (card,) = signins(frames)
        await conn.send(dump(McpSignIn(ts=TS, id="s1", name="acme-calendar")))
        seen = signins([(await until(conn, McpSignin))[0], (await until(conn, McpSignin))[0]])
        assert [rows(f) for f in seen] == [[("acme-calendar", "signing_in")], [("acme-calendar", "failed")]]
        await quiet(conn)

        # Try again, then Cancel while the browser is awaited.
        del cli.results[("mcp", "login")]
        gate = asyncio.Event()
        cli.gates[("mcp", "login")] = gate
        cli.reached.pop(("mcp", "login"), None)
        await conn.send(dump(McpSignIn(ts=TS, id="s2", name="acme-calendar")))
        again, _ = await until(conn, McpSignin)
        assert rows(again) == [("acme-calendar", "signing_in")]
        await asyncio.wait_for(cli.reached.setdefault(("mcp", "login"), asyncio.Event()).wait(), 5)
        await conn.send(dump(McpSignInCancel(ts=TS, id="c1", name="acme-calendar")))
        frames = await quiet(conn, 1.0)
        (cancelled,) = signins(frames)
        assert cancelled.card == card.card and rows(cancelled) == [("acme-calendar", "needs_auth")]
        (reply,) = [f for f in frames if isinstance(f, McpServers) and f.id == "c1"]
        assert next(r for r in reply.servers if r.name == "acme-calendar").status == "needs_auth"
        assert factory.last.reconnects == [], "a cancelled sign-in reconnects nothing"
        # Cancelling with nothing in flight changes nothing and still answers.
        await conn.send(dump(McpSignInCancel(ts=TS, id="c2", name="acme-calendar")))
        frames = await quiet(conn)
        assert signins(frames) == [] and any(isinstance(f, McpServers) and f.id == "c2" for f in frames)
    finally:
        await conn.close()


# --- round 2: a need that returns is a new card, whatever became of the first ---------


def test_a_dismissed_card_signed_in_from_settings_then_needed_again_is_a_new_card() -> None:
    c = cards()
    (first,) = c.observe(1, 1, need("a"))
    c.dismissed(first.card)
    assert c.changed("a", "signed_in") == [], "no card is left to follow it"
    assert c.observe(1, 1, [("a", "A", "connected")]) == []
    (again,) = c.observe(1, 1, need("a"))
    assert again.card != first.card and rows(again) == [("a", "needs_auth")]


def test_a_dismissed_card_seen_connected_then_needed_again_is_a_new_card() -> None:
    c = cards()
    (first,) = c.observe(1, 1, need("a"))
    c.dismissed(first.card)
    assert c.observe(1, 1, need("a")) == [], "dismissed: the same need brings nothing"
    assert c.observe(1, 1, [("a", "A", "connected")]) == []
    (again,) = c.observe(1, 1, need("a"))
    assert rows(again) == [("a", "needs_auth")]


def test_a_server_counted_in_more_that_signs_in_and_needs_it_again_gets_a_card() -> None:
    c = cards()
    (first,) = c.observe(1, 1, need("a", "b", "c", "d"))
    assert first.more == 1
    c.observe(1, 1, need("a", "b", "c") + [("d", "D", "connected")])
    frames = c.observe(1, 1, need("a", "b", "c", "d"))
    assert [rows(f) for f in frames] == [[("d", "needs_auth")]]


def test_a_threads_card_goes_with_the_thread_and_main_gets_its_own() -> None:
    c = cards()
    (in_thread,) = c.observe(1, 7, need("a"))  # Main is 1, the thread is chat 7
    assert in_thread.chat == 7
    (closed,) = c.session_ended(7)  # the thread closes; the session goes on
    assert closed.dismissed and closed.chat == 7
    assert c.chat_of(in_thread.card) is None
    assert c.changed("a", "signing_in") == [], "nothing more is sent into the closed thread"
    (in_main,) = c.observe(1, 1, need("a"))
    assert in_main.chat == 1 and in_main.card != in_thread.card


def test_a_card_made_after_a_restart_never_has_an_earlier_cards_id() -> None:
    before = SigninCards(lambda: NOW, prefix="signin-aaa111")
    after = SigninCards(lambda: NOW, prefix="signin-bbb222")
    (one,) = before.observe(1, 1, need("a"))
    (two,) = after.observe(1, 1, need("b"))
    assert one.card != two.card


def test_each_start_of_the_gateway_names_its_cards_apart(tmp_path: Path) -> None:
    from portico_gateway.chats import ChatRegistry

    def gateway(name: str) -> GatewayServer:
        state, cfg = StateDir(tmp_path / name), make_config()
        registry = ChatRegistry(index=state.load_index(), state=state, history_buffer=cfg.history_buffer)
        return GatewayServer(config=cfg, state=state, registry=registry, engine_factory=lambda *a, **k: None, version="t")

    (one,) = gateway("a").signin_cards.observe(1, 1, need("a"))
    (two,) = gateway("b").signin_cards.observe(1, 1, need("a"))
    assert one.card != two.card and one.card.startswith("signin-")


# --- round 3: a card from before a gateway restart ------------------------------------


async def test_a_card_from_before_a_restart_is_not_in_the_conversation_the_new_gateway_replays(
    state_dir: StateDir, factory: StatusFactory, folder: Path, cli: ScriptedCli
) -> None:
    """The card is the gateway's own event, kept in the ring only: a restarted gateway replays the
    conversation from the engine's transcript, which never held it. So no card from an earlier
    start is left to dismiss or to follow a sign-in; a need still there gets a card of this start."""
    from portico_gateway.messages import ChatOpen

    async def start() -> GatewayServer:
        cfg = make_config(setting_sources=["project"], default_folder=str(folder), mcp=McpConfig(core=["team-knowledge"]))
        registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=cfg.history_buffer)
        srv = GatewayServer(config=cfg, state=state_dir, registry=registry, engine_factory=factory, version=__version__, cli=cli)
        srv.signin_settle = 0.2
        await srv.serve(0)
        return srv

    first = await start()
    conn = await attach_new(first)
    try:
        chat, frames = await start_chat(conn, folder)
        (old,) = signins(frames)
    finally:
        await conn.close()
        await first.shutdown()

    second = await start()
    conn = await attach_new(second)
    try:
        await conn.send(dump(ChatOpen(ts=TS, id="open", chat=chat)))
        history, _ = await until(conn, ChatHistory)
        assert signins(list(history.events)) == [], "the replay holds no card from the earlier start"
        # The cross on a card an app might still show: nothing to answer, and no error.
        await conn.send(dump(McpSigninDismiss(ts=TS, id="x", card=old.card)))
        assert [f for f in await quiet(conn) if getattr(f, "type", "") == "error"] == []
        # The need is still there: the session's next engine start shows a card of this start.
        (fresh,) = signins(await turn(conn, factory.last, chat))
        assert fresh.card != old.card and rows(fresh) == [("acme-calendar", "needs_auth")]
        # This chat is from before the restart, so opening it from the beginning replays the
        # engine's transcript. The card of this start is put back into it, once, as it stands.
        second.history_reader = lambda session_id, folder: TRANSCRIPT  # type: ignore[method-assign]
        await conn.send(dump(ChatOpen(ts=TS, id="again", chat=chat)))
        history, _ = await until(conn, ChatHistory)
        assert [e.type for e in history.events if e.type in ("turn.started", "turn.finished")], "the transcript was replayed"
        (kept,) = signins(list(history.events))
        assert kept.card == fresh.card and rows(kept) == [("acme-calendar", "needs_auth")] and kept.seq is None
        # And that one can be dismissed for good: the next replay is without it,
        await conn.send(dump(McpSigninDismiss(ts=TS, id="y", card=fresh.card)))
        gone, _ = await until(conn, McpSignin)
        assert gone.card == fresh.card and gone.dismissed
        await conn.send(dump(ChatOpen(ts=TS, id="third", chat=chat)))
        history, _ = await until(conn, ChatHistory)
        assert signins(list(history.events)) == []
        # and a later turn brings no new one.
        assert signins(await turn(conn, factory.last, chat)) == []
    finally:
        await conn.close()
        await second.shutdown()


async def test_a_session_that_ends_closes_its_card_and_no_replay_brings_it_back(
    state_dir: StateDir, factory: StatusFactory, folder: Path, cli: ScriptedCli
) -> None:
    """Renewing ends the session and its card: the app is told, and the ended conversation,
    replayed from the ring or from the transcript, is without it."""
    from portico_gateway.messages import ChatOpen, SessionRenew

    cfg = make_config(setting_sources=["project"], default_folder=str(folder), mcp=McpConfig(core=["team-knowledge"]))
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=cfg.history_buffer)
    srv = GatewayServer(config=cfg, state=state_dir, registry=registry, engine_factory=factory, version=__version__, cli=cli)
    srv.signin_settle = 0.2
    await srv.serve(0)
    conn = await attach_new(srv)
    try:
        chat, frames = await start_chat(conn, folder)
        (card,) = signins(frames)
        await conn.send(dump(SessionRenew(ts=TS, id="renew", chat=chat, log=False)))
        gone, _ = await until(conn, McpSignin)
        assert gone.card == card.card and gone.chat == chat and gone.dismissed
        await quiet(conn)
        assert srv.signin_cards.frames_for(chat) == []
        # From the ring: the card's last frame is the closed one, so the app ends without it.
        await conn.send(dump(ChatOpen(ts=TS, id="ring", chat=chat)))
        history, _ = await until(conn, ChatHistory)
        assert signins(list(history.events))[-1].dismissed
        # From the transcript (what a chat from before a restart gets): the card is left out.
        ring = srv.registry.get(chat).events_since(None)[0]
        assert signins(GatewayServer._with_notices([], ring, srv.signin_cards.frames_for(chat))) == []
    finally:
        await conn.close()
        await srv.shutdown()


TRANSCRIPT = [
    {"type": "user", "message": {"role": "user", "content": "go"}},
    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "done"}]}},
]


def card_frame(card: str, state: str = "needs_auth", *, seq: int | None = None, dismissed: bool = False) -> McpSignin:
    return McpSignin(
        ts=TS, seq=seq, chat=1, card=card, dismissed=dismissed,
        servers=[McpSigninServer(name="acme-calendar", title="Acme Calendar", state=state)],  # type: ignore[arg-type]
    )


def test_a_replayed_transcript_gets_each_card_once_as_it_last_stood() -> None:
    """Two frames of one card in the ring are one card in the replay, with the later rows."""
    ring: list[ServerMessage] = [card_frame("a", seq=1), card_frame("a", "signing_in", seq=2)]
    out = GatewayServer._with_notices([], ring)
    assert [(f.card, rows(f), f.seq) for f in signins(out)] == [("a", [("acme-calendar", "signing_in")], None)]


def test_a_replayed_transcript_leaves_out_a_card_the_person_closed() -> None:
    ring: list[ServerMessage] = [card_frame("a", seq=1), card_frame("a", seq=2, dismissed=True)]
    assert GatewayServer._with_notices([], ring) == []


def test_a_card_the_ring_no_longer_holds_is_still_in_the_replay() -> None:
    """A long conversation's ring drops its oldest events: an open card comes from the cards themselves."""
    cards = SigninCards(lambda: TS)
    (made,) = cards.observe(1, 1, [("acme-calendar", "Acme Calendar", "needs_auth")])
    assert [f.card for f in cards.frames_for(1)] == [made.card] and cards.frames_for(2) == []
    out = GatewayServer._with_notices([], [], cards.frames_for(1))
    assert [(f.card, rows(f)) for f in signins(out)] == [(made.card, [("acme-calendar", "needs_auth")])]
    # In the ring too: once, not twice.
    out = GatewayServer._with_notices([], [made], cards.frames_for(1))
    assert [f.card for f in signins(out)] == [made.card]
    cards.dismissed(made.card)
    assert cards.frames_for(1) == []
