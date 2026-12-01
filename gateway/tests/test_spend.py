"""v0.30.1: a deployment's source hands the gateway the month's spend; an app with ``spend.v1`` hears it.

The gateway meters nothing: it checks the body, keeps the last accepted one
in memory and passes it on.
"""

from __future__ import annotations

import asyncio
import importlib.util
import json
import logging
import subprocess
import sys
from collections.abc import AsyncIterator
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway.config import Config, load_config
from portico_gateway.messages import (
    SPEND_CAPABILITY, ChatList, HelloClient, HelloServer, ServicesStatus, SpendSettings, SpendSummary, dump, parse_server,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.test_artifacts import http_post
from tests.test_server import attach, ws_url
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory, recv

TS = "2026-11-30T12:00:00Z"
SAMPLE = Path(__file__).resolve().parents[2] / "examples" / "spend-sample" / "post_spend.py"

BODY: dict[str, Any] = {
    "month": "2026-11",
    "total": 350.2,
    "today": 18.4,
    "models": [{"name": "Opus 5.5", "tokens": 41_200_000, "dollars": 310.2}],
    "thresholds": [2200, 5000],
    "note": "List prices, less ten percent",
    "as_of": "2026-11-30T11:59:30Z",
}


def sample() -> Any:
    spec = importlib.util.spec_from_file_location("post_spend", SAMPLE)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.fixture
async def server(state_dir: StateDir) -> AsyncIterator[GatewayServer]:
    srv = await start_server(state_dir, EngineFactory())
    try:
        yield srv
    finally:
        await srv.shutdown()


async def attach_spend(server: GatewayServer) -> tuple[ClientConnection, SpendSummary]:
    """Attach as an app that lists ``spend.v1``; the connection and the summary sent after ``chat.list``."""
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.30.1", capabilities=[SPEND_CAPABILITY])))
    hello = parse_server(await conn.recv())
    assert isinstance(hello, HelloServer) and SPEND_CAPABILITY in hello.capabilities
    assert isinstance(parse_server(await conn.recv()), ChatList)
    summary = parse_server(await conn.recv())
    assert isinstance(summary, SpendSummary)
    assert isinstance(parse_server(await conn.recv()), ServicesStatus)
    return conn, summary


async def http_get(port: int, path: str, token: str | None) -> tuple[int, dict]:
    """One plain HTTP/1.1 GET with the token; status and the JSON body."""
    auth = f"Authorization: Bearer {token}\r\n" if token else ""
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    writer.write(f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n{auth}Connection: close\r\n\r\n".encode())
    await writer.drain()
    raw = await asyncio.wait_for(reader.read(), 5)
    writer.close()
    head, _, body = raw.partition(b"\r\n\r\n")
    return int(head.decode().split("\r\n")[0].split(" ")[1]), (json.loads(body) if body else {})


def handed(summary: SpendSummary) -> dict[str, Any]:
    """A summary's fields that came from the source."""
    return summary.model_dump(mode="json", exclude={"type", "ts", "seq", "chat", "id", "reported"})


# --- the app is told (criterion 3) ----------------------------------------------


async def test_with_no_source_an_app_hears_that_none_has_reported(server: GatewayServer) -> None:
    conn, summary = await attach_spend(server)
    try:
        assert (summary.reported, summary.month, summary.total, summary.models, summary.as_of, summary.seq) == (
            False, None, 0, [], None, None,
        )
    finally:
        await conn.close()


async def test_an_accepted_post_reaches_the_attached_app_unchanged(server: GatewayServer) -> None:
    conn, _ = await attach_spend(server)
    try:
        status, answer = await http_post(server.port, "/v1/spend", BODY, server.token)
        assert status == 200 and answer == {"enabled": False, "summary": BODY}
        summary = await recv(conn)
        assert isinstance(summary, SpendSummary) and summary.reported
        assert handed(summary) == BODY
    finally:
        await conn.close()


async def test_an_app_that_connects_later_hears_the_last_accepted_post(server: GatewayServer) -> None:
    assert (await http_post(server.port, "/v1/spend", {**BODY, "total": 1.0}, server.token))[0] == 200
    assert (await http_post(server.port, "/v1/spend", BODY, server.token))[0] == 200
    conn, summary = await attach_spend(server)
    try:
        assert summary.reported and handed(summary) == BODY
    finally:
        await conn.close()


async def test_an_app_without_spend_v1_hears_no_summary(server: GatewayServer) -> None:
    conn = await attach(server)  # the plain handshake has no ``spend.summary`` in it
    try:
        assert (await http_post(server.port, "/v1/spend", BODY, server.token))[0] == 200
        with pytest.raises(TimeoutError):
            await asyncio.wait_for(conn.recv(), 0.2)
    finally:
        await conn.close()


async def test_a_zero_month_is_a_report(server: GatewayServer) -> None:
    body = {"month": "2026-12", "total": 0, "today": 0, "as_of": "2026-12-01T00:00:05+00:00"}
    status, answer = await http_post(server.port, "/v1/spend", body, server.token)
    assert status == 200
    assert answer["summary"] == {**body, "models": [], "thresholds": [], "note": None, "as_of": "2026-12-01T00:00:05Z"}
    conn, summary = await attach_spend(server)
    try:
        assert (summary.reported, summary.total, summary.thresholds) == (True, 0, [])
    finally:
        await conn.close()


async def test_as_of_is_kept_as_utc_to_the_second(server: GatewayServer) -> None:
    body = {**BODY, "as_of": "2026-11-30T06:59:30.250-05:00"}
    _, answer = await http_post(server.port, "/v1/spend", body, server.token)
    assert answer["summary"]["as_of"] == "2026-11-30T11:59:30Z"


# --- what is refused (criterion 2) ----------------------------------------------


async def test_the_spend_calls_need_the_token(server: GatewayServer) -> None:
    assert (await http_post(server.port, "/v1/spend", BODY, None))[0] == 401
    assert (await http_post(server.port, "/v1/spend", BODY, "wrong"))[0] == 401
    assert (await http_get(server.port, "/v1/spend", None))[0] == 401
    assert (await http_get(server.port, "/v1/spend", "wrong"))[0] == 401
    assert server.spend_report is None



@pytest.mark.parametrize(
    "change",
    [
        {"total": -1},
        {"today": -0.01},
        {"total": "350"},
        {"total": True},
        {"total": None},
        {"total": 10**400},
        {"month": "2026-13"},
        {"month": "November"},
        {"as_of": "2026-11-30T11:59:30"},
        {"as_of": "yesterday"},
        {"as_of": 1764500000},
        {"thresholds": [1, 2, 3]},
        {"thresholds": [5000, 2200]},
        {"thresholds": [-1]},
        {"models": [{"name": "Opus 5.5", "tokens": -1, "dollars": 1}]},
        {"models": [{"name": "Opus 5.5", "tokens": 1.5, "dollars": 1}]},
        {"models": [{"name": "", "tokens": 1, "dollars": 1}]},
        {"models": [{"name": "Opus 5.5", "tokens": 1, "dollars": 1, "input": 1}]},
        {"note": "x" * 201},
        {"chats": []},
    ],
)
async def test_a_body_that_does_not_validate_is_refused_and_changes_nothing(server: GatewayServer, change: dict) -> None:
    assert (await http_post(server.port, "/v1/spend", BODY, server.token))[0] == 200
    conn, _ = await attach_spend(server)
    try:
        status, answer = await http_post(server.port, "/v1/spend", {**BODY, **change}, server.token)
        assert status == 400 and next(iter(change)) in answer["error"]
        with pytest.raises(TimeoutError):
            await asyncio.wait_for(conn.recv(), 0.1)
        assert (await http_get(server.port, "/v1/spend", server.token))[1]["summary"] == BODY
    finally:
        await conn.close()


@pytest.mark.parametrize("missing", ["month", "total", "today", "as_of"])
async def test_a_body_missing_a_required_part_is_refused(server: GatewayServer, missing: str) -> None:
    body = {k: v for k, v in BODY.items() if k != missing}
    status, answer = await http_post(server.port, "/v1/spend", body, server.token)
    assert status == 400 and missing in answer["error"] and server.spend_report is None


@pytest.mark.parametrize("body", [[], "spend", 3, None])
async def test_a_body_that_is_not_an_object_is_refused(server: GatewayServer, body: Any) -> None:
    status, _ = await http_post(server.port, "/v1/spend", body, server.token)
    assert status == 400 and server.spend_report is None


async def test_a_number_that_is_not_finite_is_refused(server: GatewayServer) -> None:
    for word in ("NaN", "Infinity"):
        payload = json.dumps(BODY).replace("350.2", word).encode()
        reader, writer = await asyncio.open_connection("127.0.0.1", server.port)
        writer.write(
            (
                f"POST /v1/spend HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {server.token}\r\n"
                f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n"
            ).encode()
            + payload
        )
        await writer.drain()
        raw = await asyncio.wait_for(reader.read(), 5)
        writer.close()
        assert raw.split(b" ")[1] == b"400"
    assert server.spend_report is None


# --- the switch (criterion 4) ---------------------------------------------------


async def test_a_deployment_can_read_the_apps_switch(server: GatewayServer) -> None:
    assert await http_get(server.port, "/v1/spend", server.token) == (200, {"enabled": False, "summary": None})
    conn, _ = await attach_spend(server)
    try:
        await conn.send(dump(SpendSettings(ts=TS, enabled=True)))
        for _ in range(50):
            if server.spend_enabled:
                break
            await asyncio.sleep(0.01)
        assert await http_get(server.port, "/v1/spend", server.token) == (200, {"enabled": True, "summary": None})
        with pytest.raises(TimeoutError):  # acknowledged with nothing
            await asyncio.wait_for(conn.recv(), 0.1)
        await conn.send(dump(SpendSettings(ts=TS, enabled=False)))
        for _ in range(50):
            if not server.spend_enabled:
                break
            await asyncio.sleep(0.01)
        assert (await http_get(server.port, "/v1/spend", server.token))[1]["enabled"] is False
    finally:
        await conn.close()


# --- nothing is metered or kept (criterion 1) -----------------------------------


async def test_the_gateway_writes_no_spend_file_and_leaves_an_old_one_alone(state_dir: StateDir) -> None:
    old = state_dir.path / "spend.jsonl"
    old.write_text('{"kind": "usage", "left": "from v0.30.0"}\n')
    srv = await start_server(state_dir, EngineFactory())
    try:
        assert (await http_post(srv.port, "/v1/spend", BODY, srv.token))[0] == 200
        conn, summary = await attach_spend(srv)
        await conn.close()
        assert summary.reported and summary.total == 350.2  # the post's, nothing from the old file
    finally:
        await srv.shutdown()
    assert old.read_text() == '{"kind": "usage", "left": "from v0.30.0"}\n'
    assert sorted(p.name for p in state_dir.path.iterdir() if "spend" in p.name) == ["spend.jsonl"]


async def test_a_restarted_gateway_has_no_summary_until_the_source_posts_again(state_dir: StateDir) -> None:
    first = await start_server(state_dir, EngineFactory())
    assert (await http_post(first.port, "/v1/spend", BODY, first.token))[0] == 200
    await first.shutdown()
    second = await start_server(state_dir, EngineFactory())
    try:
        assert (await http_get(second.port, "/v1/spend", second.token))[1]["summary"] is None
    finally:
        await second.shutdown()


def test_a_config_with_v0300s_spend_table_still_loads_and_says_so_once(
    tmp_path: Path, caplog: pytest.LogCaptureFixture, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("portico_gateway.config._spend_said", False)
    path = tmp_path / "config.toml"
    path.write_text(
        'titles = "first_line"\n\n[spend]\nmultiplier = 0.9\nthresholds = [2200, 5000]\n\n'
        '[spend.rates."claude-opus-5-5"]\ninput = 4.0\noutput = 20.0\n'
    )
    with caplog.at_level(logging.WARNING, logger="portico_gateway.config"):
        config = load_config(path)
        assert load_config(path) == config  # read again, as doctor does: still one line
    assert config.titles == "first_line" and not hasattr(config, "spend")
    said = [r.getMessage() for r in caplog.records if "[spend]" in r.getMessage()]
    assert len(said) == 1 and "no longer used" in said[0]


def test_spend_is_no_longer_a_config_key() -> None:
    assert "spend" not in Config.model_fields


# --- the sample source (criterion 7) --------------------------------------------


async def test_the_samples_body_is_accepted_and_reaches_the_app(server: GatewayServer) -> None:
    now = datetime(2026, 11, 30, 11, 59, 30, tzinfo=UTC)
    body = sample().body(now)
    conn, _ = await attach_spend(server)
    try:
        status, answer = await http_post(server.port, "/v1/spend", body, server.token)
        assert status == 200
        summary = await recv(conn)
        assert isinstance(summary, SpendSummary) and summary.reported
        assert (summary.month, summary.total, summary.today, summary.thresholds) == ("2026-11", 350.2, 18.4, [2200, 5000])
        assert [(m.name, m.tokens, m.dollars) for m in summary.models] == [
            ("Opus 5.5", 41_200_000, 310.2), ("Sonnet 5.5", 12_000_000, 40.0),
        ]
        assert (summary.note, summary.as_of) == ("Example figures, not real spend", "2026-11-30T11:59:30Z")
    finally:
        await conn.close()


async def test_the_sample_script_posts_to_a_running_gateway_and_reads_it_back(
    server: GatewayServer, state_dir: StateDir
) -> None:
    conn, _ = await attach_spend(server)
    try:
        env = {"PORTICO_HOME": str(state_dir.path), "PATH": "/usr/bin:/bin"}

        async def run(*args: str) -> tuple[int, dict]:
            proc = await asyncio.create_subprocess_exec(
                sys.executable, str(SAMPLE), *args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE
            )
            out, err = await asyncio.wait_for(proc.communicate(), 20)
            assert proc.returncode == 0, err.decode()
            return proc.returncode, json.loads(out)

        _, posted = await run()
        summary = await recv(conn)
        assert isinstance(summary, SpendSummary) and summary.reported and summary.total == 350.2
        _, read = await run("--read")
        assert read == posted and read["summary"]["as_of"] == summary.as_of
    finally:
        await conn.close()
