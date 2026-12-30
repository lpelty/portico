"""v0.37 (PORT-169): Settings turns diagnostics on and off, deletes the record and adds to a capture.

The switch is the same ``<state>/diagnostics/on`` file the command line writes, so the two agree.
Turning it off keeps what was recorded; deleting is its own request. Real ``websockets`` client,
``FakeEngine`` behind every chat: no model.
"""

from __future__ import annotations

import asyncio
import os
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from websockets.asyncio.client import ClientConnection, connect

from portico_gateway import diagnostics
from portico_gateway.__main__ import main
from portico_gateway.config import ConfigError, load_config
from portico_gateway.messages import (
    DIAGNOSTICS_CAPABILITY,
    ChatList,
    DiagnosticsCapture,
    DiagnosticsDelete,
    DiagnosticsGet,
    DiagnosticsSet,
    DiagnosticsState,
    Error,
    HelloClient,
    HelloServer,
    ServicesStatus,
    dump,
    parse_server,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.test_server import TS, ws_url
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory, recv


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
async def servers() -> AsyncIterator[list[GatewayServer]]:
    started: list[GatewayServer] = []
    yield started
    for srv in started:
        await srv.shutdown()


async def attach(srv: GatewayServer, capabilities: list[str] | None = None) -> ClientConnection:
    conn = await connect(ws_url(srv, srv.token))
    declared = [DIAGNOSTICS_CAPABILITY] if capabilities is None else capabilities
    await conn.send(dump(HelloClient(ts=TS, app_version="0.37.0", capabilities=declared)))
    hello = parse_server(await conn.recv())
    assert isinstance(hello, HelloServer) and DIAGNOSTICS_CAPABILITY in hello.capabilities
    assert isinstance(parse_server(await conn.recv()), ChatList)
    assert isinstance(parse_server(await conn.recv()), ServicesStatus)
    return conn


async def ask(conn: ClientConnection, msg: object) -> DiagnosticsState:
    await conn.send(dump(msg))  # type: ignore[arg-type]
    answer = await recv(conn)
    assert isinstance(answer, DiagnosticsState), answer
    return answer


def record(state: StateDir, name: str, size: int) -> Path:
    path = state.path / "diagnostics" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"x" * size)
    return path


# --- the folder ---------------------------------------------------------------------


def test_off_keeps_what_was_recorded_and_clear_deletes_it(state_dir: StateDir) -> None:
    diagnostics.turn_on(state_dir)
    record(state_dir, "trace.log", 40)
    record(state_dir, "recordings/3-x.jsonl", 60)
    on = diagnostics.summary(state_dir)
    assert on.on and on.since is not None and on.bytes == 100, "the switch and the README are not the record"
    assert on.first is not None and on.last is not None and on.last_capture is None

    diagnostics.turn_off(state_dir)
    off = diagnostics.summary(state_dir)
    assert not off.on and off.since is None and off.bytes == 100
    assert (state_dir.path / "diagnostics" / "trace.log").exists()
    diagnostics.turn_off(state_dir)  # again, and with no folder at all, is fine

    assert diagnostics.clear(state_dir) >= 2
    assert not (state_dir.path / "diagnostics").exists(), "off and cleared: nothing is left"
    assert diagnostics.summary(state_dir) == diagnostics.Summary(False, None, 0, None, None, None)
    assert diagnostics.clear(state_dir) == 0


def test_clear_while_recording_leaves_it_on_with_an_empty_record(state_dir: StateDir) -> None:
    diagnostics.turn_on(state_dir)
    record(state_dir, "trace.log", 40)
    record(state_dir, "captures/2026-12-29T19-14-05Z/state.json", 10)
    assert diagnostics.summary(state_dir).last_capture is not None
    diagnostics.clear(state_dir)
    after = diagnostics.summary(state_dir)
    assert after.on and after.bytes == 0 and after.first is None and after.last_capture is None
    d = state_dir.path / "diagnostics"
    assert sorted(p.name for p in d.iterdir()) == ["README", "on"]
    assert oct(d.stat().st_mode & 0o777) == "0o700"


def test_nothing_is_reached_through_a_symlinked_folder(state_dir: StateDir, tmp_path: Path) -> None:
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    (elsewhere / "on").write_text("")
    (elsewhere / "keep.txt").write_text("x")
    (state_dir.path / "diagnostics").symlink_to(elsewhere)
    assert diagnostics.summary(state_dir) == diagnostics.Summary(False, None, 0, None, None, None)
    diagnostics.turn_off(state_dir)
    assert (elsewhere / "on").exists(), "off does not follow the link"
    assert diagnostics.capture_dir(state_dir, "x") is None


def test_a_capture_is_a_real_folder_directly_inside_captures(state_dir: StateDir, tmp_path: Path) -> None:
    diagnostics.turn_on(state_dir)
    record(state_dir, "captures/one/state.json", 2)
    captures = state_dir.path / "diagnostics" / "captures"
    assert diagnostics.capture_dir(state_dir, "one") == captures / "one"
    outside = tmp_path / "outside"
    outside.mkdir()
    (captures / "linked").symlink_to(outside)
    (captures / "file").write_text("x")
    for name in ("", ".", "..", "../recordings", "one/../one", "linked", "file", "missing", ".hidden"):
        assert diagnostics.capture_dir(state_dir, name) is None, name


# --- the command line ---------------------------------------------------------------


def test_the_command_lines_off_keeps_and_clear_deletes(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    main(["diagnostics", "on", "--state", str(home)])
    (home / "diagnostics" / "trace.log").write_text("x" * 12)
    capsys.readouterr()
    assert main(["diagnostics", "off", "--state", str(home)]) == 0
    assert "12 bytes kept" in capsys.readouterr().out
    assert (home / "diagnostics" / "trace.log").exists()
    assert main(["diagnostics", "status", "--state", str(home)]) == 3
    assert "12 bytes kept" in capsys.readouterr().out
    assert main(["diagnostics", "clear", "--state", str(home)]) == 0
    assert not (home / "diagnostics").exists()


def test_the_config_key_loads_and_blank_is_unset(tmp_path: Path) -> None:
    path = tmp_path / "config.toml"
    path.write_text('[diagnostics]\ncapture_command = "acme capture"\n')
    assert load_config(path).diagnostics.capture_command == "acme capture"
    path.write_text('[diagnostics]\ncapture_command = " "\n')
    assert load_config(path).diagnostics.capture_command is None
    path.write_text("[diagnostics]\nlimit = 3\n")
    with pytest.raises(ConfigError):
        load_config(path)


# --- through the gateway ------------------------------------------------------------


async def test_settings_turns_it_on_and_off_and_the_command_line_agrees(
    state_dir: StateDir, factory: EngineFactory, servers: list[GatewayServer]
) -> None:
    srv = await start_server(state_dir, factory)
    servers.append(srv)
    conn = await attach(srv)
    try:
        first = await ask(conn, DiagnosticsGet(ts=TS, id="d1"))
        assert (first.id, first.on, first.bytes, first.limit_bytes) == ("d1", False, 0, 200_000_000)
        on = await ask(conn, DiagnosticsSet(ts=TS, id="d2", on=True))
        assert on.on and on.since is not None
        assert main(["diagnostics", "status", "--state", str(state_dir.path)]) == 0, "the command sees the switch"
        record(state_dir, "trace.log", 50)
        off = await ask(conn, DiagnosticsSet(ts=TS, id="d3", on=False))
        assert not off.on and off.bytes == 50, "off keeps the record"
        assert main(["diagnostics", "on", "--state", str(state_dir.path)]) == 0
        assert (await ask(conn, DiagnosticsGet(ts=TS, id="d4"))).on, "turned on in Terminal: Settings shows it on"
    finally:
        await conn.close()


async def test_delete_empties_the_record_and_recording_goes_on(
    state_dir: StateDir, factory: EngineFactory, servers: list[GatewayServer]
) -> None:
    srv = await start_server(state_dir, factory)
    servers.append(srv)
    conn = await attach(srv)
    try:
        await ask(conn, DiagnosticsSet(ts=TS, id="d1", on=True))
        record(state_dir, "recordings/3-x.jsonl", 70)
        deleted = await ask(conn, DiagnosticsDelete(ts=TS, id="d2"))
        assert deleted.on and deleted.bytes == 0
        await ask(conn, DiagnosticsSet(ts=TS, id="d3", on=False))
        record(state_dir, "trace.log", 5)
        gone = await ask(conn, DiagnosticsDelete(ts=TS, id="d4"))
        assert not gone.on and gone.bytes == 0
        assert not (state_dir.path / "diagnostics").exists()
    finally:
        await conn.close()


async def test_a_capture_runs_the_deployments_command_in_its_folder(
    state_dir: StateDir, factory: EngineFactory, servers: list[GatewayServer]
) -> None:
    srv = await start_server(
        state_dir, factory,
        diagnostics={"capture_command": 'echo noisy; echo "$PORTICO_CAPTURE_DIR" > "$PORTICO_CAPTURE_DIR/deployment.txt"'},
    )
    servers.append(srv)
    conn = await attach(srv)
    try:
        folder = record(state_dir, "captures/2026-12-29T19-14-05Z/state.json", 4).parent
        answered = await ask(conn, DiagnosticsCapture(ts=TS, id="c1", capture=folder.name))
        assert answered.id == "c1" and not answered.on, "a capture works with recording off"
        assert answered.last_capture is not None and answered.bytes == 4
        pushed = await recv(conn)
        assert isinstance(pushed, DiagnosticsState) and pushed.id is None, "pushed when the command has finished"
        assert (folder / "deployment.txt").read_text().strip() == str(folder)
        assert pushed.bytes > 4
    finally:
        await conn.close()


async def test_a_capture_that_is_not_there_is_refused_and_runs_nothing(
    state_dir: StateDir, factory: EngineFactory, tmp_path: Path, servers: list[GatewayServer]
) -> None:
    ran = tmp_path / "ran"
    srv = await start_server(state_dir, factory, diagnostics={"capture_command": f"touch {ran}"})
    servers.append(srv)
    conn = await attach(srv)
    try:
        record(state_dir, "captures/one/state.json", 1)
        outside = tmp_path / "outside"
        outside.mkdir()
        (state_dir.path / "diagnostics" / "captures" / "linked").symlink_to(outside)
        for name in ("missing", "linked"):
            await conn.send(dump(DiagnosticsCapture(ts=TS, id="c1", capture=name)))
            answer = await recv(conn)
            assert isinstance(answer, Error) and answer.code == "diagnostics.no_capture", answer
        await conn.send('{"type":"diagnostics.capture","ts":"%s","id":"c2","capture":"../recordings"}' % TS)
        assert isinstance(await recv(conn), Error), "a name with a path in it does not parse"
        await asyncio.sleep(0.2)
        assert not ran.exists()
    finally:
        await conn.close()


async def test_a_slow_capture_command_is_stopped(
    state_dir: StateDir, factory: EngineFactory, servers: list[GatewayServer]
) -> None:
    srv = await start_server(state_dir, factory, diagnostics={"capture_command": "sleep 30"})
    servers.append(srv)
    srv.capture_command_timeout = 0.3
    conn = await attach(srv)
    try:
        folder = record(state_dir, "captures/one/state.json", 1).parent
        await ask(conn, DiagnosticsCapture(ts=TS, id="c1", capture=folder.name))
        pushed = await recv(conn, timeout=5)
        assert isinstance(pushed, DiagnosticsState), "the state still follows a command that was cut off"
    finally:
        await conn.close()


async def test_an_app_without_the_capability_is_sent_no_state(
    state_dir: StateDir, factory: EngineFactory, servers: list[GatewayServer]
) -> None:
    srv = await start_server(state_dir, factory, diagnostics={"capture_command": "true"})
    servers.append(srv)
    conn = await attach(srv, capabilities=[])
    try:
        record(state_dir, "captures/one/state.json", 1)
        await conn.send(dump(DiagnosticsCapture(ts=TS, id="c1", capture="one")))
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.6)
    finally:
        await conn.close()


def test_the_limit_is_two_hundred_megabytes() -> None:
    assert diagnostics.LIMIT_BYTES == 200_000_000
    assert os.sep not in diagnostics.CAPTURES
