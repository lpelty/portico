"""v0.30: each turn's usage goes to the spend ledger, and an app with ``spend.v1`` hears the month's summary."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway.messages import (
    SPEND_CAPABILITY, ChatList, HelloClient, HelloServer, MessageSend, ServicesStatus, SpendSummary, TurnFinished, dump, parse_server,
)
from portico_gateway.server import GatewayServer
from portico_gateway.spend import LEDGER_NAME, Pricing, Rate
from portico_gateway.state import StateDir
from tests.conftest import fake_result
from tests.test_server import attach, ws_url
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory, new_chat, recv, recv_until

TS = "2026-11-30T12:00:00Z"


def usage(input: int, cost: float) -> dict[str, Any]:
    return {"claude-opus-5-5": {"inputTokens": input, "outputTokens": 0, "costUSD": cost, "provider": "firstParty"}}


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
    srv = await start_server(state_dir, factory, spend=Pricing(thresholds=[2200, 5000]))
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach_spend(server: GatewayServer) -> tuple[ClientConnection, SpendSummary]:
    """Attach as an app that lists ``spend.v1``; returns the connection and the summary sent after ``chat.list``."""
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.30.0", capabilities=[SPEND_CAPABILITY])))
    hello = parse_server(await conn.recv())
    assert isinstance(hello, HelloServer) and SPEND_CAPABILITY in hello.capabilities
    assert isinstance(parse_server(await conn.recv()), ChatList)
    summary = parse_server(await conn.recv())
    assert isinstance(summary, SpendSummary)
    assert isinstance(parse_server(await conn.recv()), ServicesStatus)
    return conn, summary


def lines(state_dir: StateDir) -> list[dict[str, Any]]:
    path = state_dir.path / LEDGER_NAME
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


async def test_an_app_with_spend_v1_hears_an_empty_month_on_connect(server: GatewayServer) -> None:
    conn, summary = await attach_spend(server)
    try:
        assert (summary.has_ledger, summary.total, summary.thresholds, summary.seq) == (False, 0.0, [2200, 5000], None)
    finally:
        await conn.close()


async def test_a_turns_usage_is_recorded_and_the_app_hears_the_new_total(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn, _ = await attach_spend(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(fake_result(session_id="s1", model_usage=usage(100, 1.25)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        got = await recv_until(conn, SpendSummary)
        summary = got[-1]
        assert isinstance(summary, SpendSummary)
        assert (summary.has_ledger, summary.total, summary.today) == (True, 1.25, 1.25)
        assert [(r.model, r.name, r.input, r.dollars) for r in summary.models] == [("claude-opus-5-5", "Opus 5.5", 100, 1.25)]
        assert [(c.chat, c.dollars) for c in summary.chats] == [(number, 1.25)]
        (line,) = lines(state_dir)
        assert (line["chat"], line["session"], line["model"], line["input"], line["cost"]) == (number, "s1", "claude-opus-5-5", 100, 1.25)
        assert line["ts"].endswith("Z")

        # The next turn's totals run on: only the difference is added.
        factory.last.script(fake_result(session_id="s1", model_usage=usage(160, 2.0)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="again")))
        got = await recv_until(conn, SpendSummary)
        assert got[-1].total == 2.0  # type: ignore[union-attr]
        assert [line["input"] for line in lines(state_dir)] == [100, 60]
    finally:
        await conn.close()


async def test_the_rates_in_the_config_price_the_summary(state_dir: StateDir, factory: EngineFactory, folder: Path) -> None:
    srv = await start_server(
        state_dir, factory, spend=Pricing(multiplier=0.5, rates={"claude-opus-5-5": Rate(input=10.0, output=0.0)})
    )
    try:
        conn, _ = await attach_spend(srv)
        number = await new_chat(conn, folder)
        factory.last.script(fake_result(session_id="s1", model_usage=usage(1_000_000, 99.0)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        summary = (await recv_until(conn, SpendSummary))[-1]
        assert (summary.total, summary.rates) == (5.0, "configured")  # type: ignore[union-attr]
        await conn.close()
    finally:
        await srv.shutdown()


async def test_an_app_without_spend_v1_is_sent_no_summary(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)  # hello, chat.list, services.status: no spend.summary between them
    try:
        number = await new_chat(conn, folder)
        factory.last.script(fake_result(session_id="s1", model_usage=usage(100, 1.25)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        got = await recv_until(conn, TurnFinished)
        assert not any(isinstance(m, SpendSummary) for m in got)
        await asyncio.sleep(0.1)
        assert len(lines(state_dir)) == 1  # recorded all the same
        with pytest.raises(TimeoutError):
            while True:
                assert not isinstance(await recv(conn, 0.3), SpendSummary)
    finally:
        await conn.close()


async def test_an_app_that_connects_later_hears_what_was_spent(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    number = await new_chat(conn, folder)
    factory.last.script(fake_result(session_id="s1", model_usage=usage(100, 1.25)))
    await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
    await recv_until(conn, TurnFinished)
    await conn.close()
    later, summary = await attach_spend(server)
    try:
        assert (summary.has_ledger, summary.total) == (True, 1.25)
    finally:
        await later.close()


async def test_a_title_calls_usage_is_recorded_outside_any_chat(server: GatewayServer, state_dir: StateDir) -> None:
    conn, _ = await attach_spend(server)
    try:
        server.note_usage(None, None, {"claude-haiku-5-5": {"inputTokens": 50, "outputTokens": 5, "costUSD": 0.001}})
        summary = (await recv_until(conn, SpendSummary))[-1]
        assert summary.total == 0.001 and summary.chats == []  # type: ignore[union-attr]
        (line,) = lines(state_dir)
        assert "chat" not in line and "session" not in line
    finally:
        await conn.close()


async def test_usage_that_cannot_be_recorded_never_breaks_the_turn(
    server: GatewayServer, factory: EngineFactory, folder: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    def boom(*args: Any, **kwargs: Any) -> None:
        raise RuntimeError("no ledger today")

    monkeypatch.setattr(server.spend, "record", boom)
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        factory.last.script(fake_result(session_id="s1", model_usage=usage(100, 1.25)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        end = (await recv_until(conn, TurnFinished))[-1]
        assert end.outcome == "done"  # type: ignore[union-attr]
    finally:
        await conn.close()


async def test_the_summary_is_sent_again_when_the_local_day_changes(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    from datetime import date, timedelta

    conn, _ = await attach_spend(server)
    try:
        today = date.today()
        assert await server.spend_day_check(today) is False  # the same day: nothing to send
        with pytest.raises(TimeoutError):
            await recv(conn, 0.2)
        assert await server.spend_day_check(today + timedelta(days=1)) is True  # midnight has passed
        again = await recv(conn)
        assert isinstance(again, SpendSummary)
        assert await server.spend_day_check(today + timedelta(days=1)) is False
    finally:
        await conn.close()


async def test_the_day_watch_runs_with_the_gateway(server: GatewayServer) -> None:
    assert any(task.get_name() == "portico-spend-day" for task in server._tasks)


async def test_a_chat_from_before_the_ledger_does_not_bring_its_history(
    state_dir: StateDir, factory: EngineFactory, folder: Path
) -> None:
    """A session the gateway resumes that the ledger never saw: its first result sets where it stood."""
    srv = await start_server(state_dir, factory)
    try:
        conn, _ = await attach_spend(srv)
        number = await new_chat(conn, folder)
        factory.last.script(fake_result(session_id="fake-session", model_usage=usage(100, 1.0)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, SpendSummary)
        await conn.close()
    finally:
        await srv.shutdown()
    (state_dir.path / LEDGER_NAME).unlink()  # as if this release were installed now: the chat exists, the ledger does not

    class Scripted(EngineFactory):
        """Its engine's first turn ends with a result carrying the chat's whole history."""

        def __call__(self) -> Any:
            engine = super().__call__()
            engine.script(fake_result(session_id="fake-session", model_usage=usage(5_000_100, 80.0)))
            return engine

    factory = Scripted()
    srv = await start_server(state_dir, factory)
    try:
        conn, first = await attach_spend(srv)
        assert first.has_ledger is False
        # The first message resumes the session on a fresh engine; its result carries the chat's whole history.
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="carry on")))
        got = await recv_until(conn, TurnFinished)
        assert not any(isinstance(m, SpendSummary) for m in got)
        assert json.loads((state_dir.path / LEDGER_NAME).read_text().splitlines()[0])["baseline"] is True
        factory.last.script(fake_result(session_id="fake-session", model_usage=usage(5_000_160, 80.5)))
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="and again")))
        summary = (await recv_until(conn, SpendSummary))[-1]
        assert (summary.total, [r.input for r in summary.models]) == (0.5, [60])  # type: ignore[union-attr]
        await conn.close()
    finally:
        await srv.shutdown()
