"""v0.3: the command line beyond ``run`` — ``config-value``, ``stop``, ``status``, ``update``.

``config-value`` and the ``update`` commands are driven through ``main``
in-process; ``stop`` and ``status`` against a real gateway process on a
throwaway state directory (no model: no chat is ever opened).
"""

from __future__ import annotations

import asyncio
import contextlib
import io
import json
import os
import sys
from pathlib import Path

import pytest

from portico_gateway import REPO_ROOT
from portico_gateway.__main__ import main


def write_config(home: Path, text: str) -> Path:
    home.mkdir(parents=True, exist_ok=True)
    path = home / "config.toml"
    path.write_text(text, encoding="utf-8")
    return path


# --- config-value ----------------------------------------------------------------


def test_config_value_prints_the_value_or_nothing(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    write_config(home, '[brand]\nname = "Front Door"\nagent_name = "Helper"\napp_icon = "/icons/front-door.png"\n')
    assert main(["config-value", "brand.name", "--state", str(home)]) == 0
    assert capsys.readouterr().out == "Front Door\n"
    assert main(["config-value", "brand.app_icon", "--state", str(home)]) == 0
    assert capsys.readouterr().out == "/icons/front-door.png\n"
    assert main(["config-value", "brand.accent", "--state", str(home)]) == 0
    assert capsys.readouterr().out == ""
    assert main(["config-value", "nothing.here", "--state", str(home)]) == 0
    assert capsys.readouterr().out == ""


def test_config_value_prints_the_asset_catalog_keys(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    write_config(
        home,
        '[brand]\nname = "Front Door"\nagent_name = "Helper"\n'
        'app_icon_assets = "~/icons/Assets.car"\napp_icon_name = "FrontDoor"\n',
    )
    assert main(["config-value", "brand.app_icon_assets", "--state", str(home)]) == 0
    assert capsys.readouterr().out == str(Path("~/icons/Assets.car").expanduser()) + "\n"
    assert main(["config-value", "brand.app_icon_name", "--state", str(home)]) == 0
    assert capsys.readouterr().out == "FrontDoor\n"


def test_config_value_with_a_brand_missing_agent_name_says_so_and_exits_1(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    home = tmp_path / "home"
    write_config(home, '[brand]\nname = "Front Door"\n')
    assert main(["config-value", "brand.name", "--state", str(home)]) == 1
    captured = capsys.readouterr()
    assert captured.out == "" and "brand.agent_name" in captured.err


def test_config_value_without_a_config_file_prints_defaults(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    home.mkdir()
    assert main(["config-value", "brand.name", "--state", str(home)]) == 0
    assert capsys.readouterr().out == "Portico\n"
    assert main(["config-value", "permission_mode", "--state", str(home)]) == 0
    assert capsys.readouterr().out == "auto\n"


def test_config_value_with_a_broken_config_says_why_and_exits_1(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    write_config(home, "presentation = [\n")
    assert main(["config-value", "brand.name", "--state", str(home)]) == 1
    captured = capsys.readouterr()
    assert captured.out == "" and "not valid TOML" in captured.err


# --- stop and status against a real gateway ---------------------------------------


async def _spawn_gateway(home: Path) -> asyncio.subprocess.Process:
    env = {**os.environ, "PORTICO_HOME": str(home)}
    proc = await asyncio.create_subprocess_exec(
        sys.executable, "-m", "portico_gateway", "run",
        cwd=str(REPO_ROOT / "gateway"), env=env,
        stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
    )
    assert proc.stdout is not None
    ready = await asyncio.wait_for(proc.stdout.readline(), 30)
    assert ready.startswith(b"PORTICO_READY port="), ready
    return proc


async def cli(*argv: str) -> tuple[int, str]:
    """``main(argv)`` in a thread (it blocks), with its stdout."""
    buf = io.StringIO()

    def run() -> int:
        with contextlib.redirect_stdout(buf):
            return main(list(argv))

    code = await asyncio.to_thread(run)
    return code, buf.getvalue()


async def test_status_and_stop_with_and_without_a_gateway(tmp_path: Path) -> None:
    home = tmp_path / "home"
    marker = tmp_path / "stopped.txt"
    config = write_config(home, f'on_stop = "echo stopped > {marker}"\n')

    code, out = await cli("status", "--json", "--state", str(home))
    assert code == 3 and json.loads(out) == {"version": 1, "running": False}
    code, out = await cli("stop", "--state", str(home))
    assert code == 3 and "no gateway running" in out

    proc = await _spawn_gateway(home)
    try:
        code, out = await cli("status", "--json", "--state", str(home))
        status = json.loads(out)
        assert code == 0
        assert status["version"] == 1 and status["running"] is True
        assert status["pid"] == proc.pid and isinstance(status["port"], int)
        assert status["config_stale"] is False and status["started_at"].endswith("Z")
        assert "session" not in status and "folder" not in status  # no session yet: left out, not guessed
        code, out = await cli("status", "--state", str(home))
        assert code == 0 and out.startswith(f"gateway running: pid {proc.pid}")

        # The config changes after the start: status and the doctor say so.
        later = config.stat().st_mtime + 5
        os.utime(config, (later, later))
        code, out = await cli("status", "--json", "--state", str(home))
        assert json.loads(out)["config_stale"] is True
        code, out = await cli("status", "--state", str(home))
        assert "restart the gateway to apply" in out
        from portico_gateway.doctor import check_gateway_config
        from portico_gateway.state import StateDir

        check = check_gateway_config(StateDir(home))
        assert check.ok and check.warn and "restart the gateway to apply" in check.line

        code, out = await cli("stop", "--state", str(home))
        assert code == 0 and f"pid {proc.pid}" in out
        await asyncio.wait_for(proc.wait(), 30)
        assert proc.returncode == 0
        assert marker.read_text().strip() == "stopped", "the gateway's own stop path ran (on_stop)"
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()

    code, out = await cli("status", "--json", "--state", str(home))
    assert code == 3 and json.loads(out)["running"] is False
    code, _ = await cli("stop", "--state", str(home))
    assert code == 3


# --- update -------------------------------------------------------------------------


def test_update_check_exit_codes(tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    write_config(home, "")
    assert main(["update", "--check", "--state", str(home)]) == 2
    assert "no update check configured" in capfd.readouterr().err

    write_config(home, '[update]\ncheck = "echo checking >&2; echo; echo 0.3.1"\n')
    assert main(["update", "--check", "--state", str(home)]) == 0
    assert capfd.readouterr().out == "0.3.1\n"

    write_config(home, '[update]\ncheck = "exit 1"\n')
    assert main(["update", "--check", "--state", str(home)]) == 1
    assert capfd.readouterr().out == ""

    write_config(home, '[update]\ncheck = "true"\n')  # exit 0 but no version: none
    assert main(["update", "--check", "--state", str(home)]) == 1


def test_update_check_that_fails_exits_4_with_the_reason(tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    write_config(home, '[update]\ncheck = "echo the server is down >&2; exit 3"\n')
    assert main(["update", "--check", "--state", str(home)]) == 4
    captured = capfd.readouterr()
    assert captured.out == "" and "exited 3: the server is down" in captured.err

    write_config(home, 'command_timeout_seconds = 1\n[update]\ncheck = "sleep 10"\n')
    assert main(["update", "--check", "--state", str(home)]) == 4
    assert "did not finish within 1s" in capfd.readouterr().err


async def test_update_stops_the_gateway_then_streams_the_run_and_exits_with_its_code(
    tmp_path: Path, capfd: pytest.CaptureFixture[str]
) -> None:
    home = tmp_path / "home"
    write_config(home, "")
    assert await asyncio.to_thread(main, ["update", "--state", str(home)]) == 2
    assert "no update command configured" in capfd.readouterr().err

    write_config(home, '[update]\nrun = "echo updating; echo to stderr >&2; exit 7"\n')
    proc = await _spawn_gateway(home)
    try:
        code = await asyncio.to_thread(main, ["update", "--state", str(home)])
        assert code == 7
        out = capfd.readouterr().out
        assert f"stopped the gateway (pid {proc.pid})" in out
        assert "updating" in out and "to stderr" in out
        await asyncio.wait_for(proc.wait(), 30)
        assert proc.returncode == 0
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()

    # No gateway running: the update just runs.
    write_config(home, '[update]\nrun = "echo done"\n')
    assert await asyncio.to_thread(main, ["update", "--state", str(home)]) == 0
    assert "done" in capfd.readouterr().out


# --- sessions clear -----------------------------------------------------------------


def _state_with_sessions(home: Path) -> None:
    """Two ended sessions and one live one, written to the index the way a gateway would."""
    from portico_gateway.chats import ChatRegistry
    from portico_gateway.state import StateDir

    state = StateDir(home)
    registry = ChatRegistry(index=state.load_index(), state=state, history_buffer=3)
    for n in (1, 2, 3):
        registry.create(home)
    registry.get(1).ended = "2026-10-01T00:00:00Z"
    registry.get(2).ended = "2026-10-02T00:00:00Z"
    registry.persist()


def _chat_numbers(home: Path) -> list[int]:
    from portico_gateway.state import StateDir

    return [c.chat for c in StateDir(home).load_index().chats]


def test_sessions_clear_yes(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    _state_with_sessions(home)
    assert main(["sessions", "clear", "--yes", "--state", str(home)]) == 0
    assert _chat_numbers(home) == [3]  # the live session stays
    assert "2" in capsys.readouterr().out


def test_sessions_clear_refuses_while_running(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    home = tmp_path / "home"
    _state_with_sessions(home)
    monkeypatch.setattr("portico_gateway.status.running_pid", lambda state: 4242)
    assert main(["sessions", "clear", "--yes", "--state", str(home)]) == 1
    assert "Stop the gateway first." in capsys.readouterr().err
    assert _chat_numbers(home) == [1, 2, 3]


def test_sessions_clear_declined(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
    home = tmp_path / "home"
    _state_with_sessions(home)
    prompts: list[str] = []

    def fake_input(prompt: str = "") -> str:
        prompts.append(prompt)
        return "n"

    monkeypatch.setattr("builtins.input", fake_input)
    assert main(["sessions", "clear", "--state", str(home)]) == 0
    assert prompts == ["Clear earlier sessions? The transcripts on disk stay. [y/N] "]
    assert _chat_numbers(home) == [1, 2, 3]


# --- v0.17 §5: where the folder comes from ----------------------------------------


def test_every_state_option_names_the_home_order() -> None:
    import argparse

    from portico_gateway.__main__ import build_parser

    wanted = "state directory (default: $PORTICO_HOME, the checkout's .portico-home, or ~/.portico)"
    found: list[str] = []

    def walk(parser: argparse.ArgumentParser) -> None:
        for action in parser._actions:
            if "--state" in action.option_strings:
                found.append(action.help or "")
            if isinstance(action, argparse._SubParsersAction):
                for sub in action.choices.values():
                    walk(sub)

    walk(build_parser())
    assert len(found) >= 7
    assert set(found) == {wanted}


def test_doctor_is_told_whether_state_was_given(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import portico_gateway.doctor as doctor_module

    seen: list[bool] = []

    def fake_doctor(state, config_path, *, state_given: bool = False):  # noqa: ANN001, ANN202
        seen.append(state_given)
        return []

    monkeypatch.setattr(doctor_module, "doctor", fake_doctor)
    monkeypatch.setenv("PORTICO_HOME", str(tmp_path / "env-home"))
    with contextlib.redirect_stdout(io.StringIO()):
        assert main(["doctor", "--state", str(tmp_path / "given")]) == 0
        assert main(["doctor"]) == 0
    assert seen == [True, False]


def test_run_exports_its_folder_to_what_it_starts(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Fix round 1: plug-ins, service checks and lifecycle commands that call portico-gateway find the same folder."""
    folder = tmp_path / "acme-root" / "app"
    folder.mkdir(parents=True)
    (folder / "config.toml").write_text("this is [not toml\n")  # stops the run right after the folder is known
    monkeypatch.setenv("PORTICO_HOME", str(tmp_path / "elsewhere"))
    monkeypatch.setenv("PORTICO_HOME_SOURCE", "")  # unset for the run; restored after the test
    with contextlib.redirect_stderr(io.StringIO()):
        assert main(["run", "--state", str(folder)]) == 1
    assert os.environ["PORTICO_HOME"] == str(folder)
    assert os.environ["PORTICO_HOME_SOURCE"] == "--state"


def test_run_keeps_the_apps_source_hint(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    folder = tmp_path / "app"
    folder.mkdir()
    (folder / "config.toml").write_text("this is [not toml\n")
    monkeypatch.setenv("PORTICO_HOME_SOURCE", "Info.plist")
    with contextlib.redirect_stderr(io.StringIO()):
        assert main(["run", "--state", str(folder)]) == 1
    assert os.environ["PORTICO_HOME_SOURCE"] == "Info.plist"


def test_a_log_line_begins_with_the_utc_time_to_the_millisecond():
    """v0.36.4: the same form as the app's trace states its start in, whatever this machine's zone."""
    import logging

    from portico_gateway.__main__ import log_formatter

    record = logging.LogRecord("portico_gateway.server", logging.INFO, __file__, 1, "chat %d: ready", (200,), None)
    record.created = 0.75
    record.msecs = 750.0
    assert log_formatter().format(record) == "1970-01-01T00:00:00.750Z INFO portico_gateway.server: chat 200: ready"

