"""v0.30.2 (PORT-95): ``claude_settings``, the deployment's own Claude settings file.

The file is looked at when it is needed (``usable_claude_settings``), never
kept: a session gets ``settings=<the path>`` only when the file is a JSON
object at that moment. Files live in the test's temporary folder; the SDK
client is a fake, so no engine starts.
"""

from __future__ import annotations

import json
import logging
import os
from pathlib import Path

import pytest

from portico_gateway.config import usable_claude_settings
from portico_gateway.engine import SDKEngine, build_options
from portico_gateway.state import StateDir
from tests.conftest import RecordingCallbacks
from tests.test_models import RAW, ProbingFactory, live_index
from tests.test_sdk_seam import BareCallbacks
from tests.test_server import attach
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory, new_chat

SETTINGS = {"env": {"ANTHROPIC_DEFAULT_OPUS_MODEL": "provider/opus"}, "autoCompactWindow": 400000}


def usable(tmp_path: Path, content: object = SETTINGS) -> str:
    path = tmp_path / "claude-settings.json"
    path.write_text(json.dumps(content), encoding="utf-8")
    return str(path)


def warnings(caplog: pytest.LogCaptureFixture) -> list[str]:
    return [r.getMessage() for r in caplog.records if r.levelno >= logging.WARNING]


# --- the one check ----------------------------------------------------------------


def test_a_json_object_is_usable_and_read_each_time(tmp_path: Path, caplog: pytest.LogCaptureFixture) -> None:
    path = usable(tmp_path)
    assert usable_claude_settings(path) == SETTINGS
    Path(path).write_text('{"model": "sonnet"}', encoding="utf-8")
    assert usable_claude_settings(path) == {"model": "sonnet"}, "nothing is kept between calls"
    assert warnings(caplog) == []


def test_unset_and_missing_say_nothing(tmp_path: Path, caplog: pytest.LogCaptureFixture) -> None:
    caplog.set_level(logging.INFO)
    assert usable_claude_settings(None) is None
    assert usable_claude_settings(str(tmp_path / "absent.json")) is None
    assert caplog.records == []


@pytest.mark.parametrize("text", ["{not json", '["a", "list"]', '"text"', "3", "null", ""])
def test_not_a_json_object_warns_naming_the_path(tmp_path: Path, caplog: pytest.LogCaptureFixture, text: str) -> None:
    path = tmp_path / "claude-settings.json"
    path.write_text(text, encoding="utf-8")
    assert usable_claude_settings(str(path)) is None
    (message,) = warnings(caplog)
    assert str(path) in message


def test_unreadable_warns_naming_the_path(tmp_path: Path, caplog: pytest.LogCaptureFixture) -> None:
    path = Path(usable(tmp_path))
    path.chmod(0)
    try:
        if os.access(path, os.R_OK):  # pragma: no cover - a superuser reads anything
            pytest.skip("this user can read a file with no permissions")
        assert usable_claude_settings(str(path)) is None
    finally:
        path.chmod(0o600)
    (message,) = warnings(caplog)
    assert str(path) in message
    caplog.clear()
    # A folder where the file should be cannot be read either.
    assert usable_claude_settings(str(tmp_path)) is None
    assert len(warnings(caplog)) == 1


# --- build_options ----------------------------------------------------------------


def test_build_options_passes_the_path_when_the_file_is_usable(tmp_path: Path) -> None:
    path = usable(tmp_path)
    options = build_options(tmp_path, None, ["project"], RecordingCallbacks(), claude_settings=path)
    assert options.settings == path, "the path itself, not the file's JSON"
    assert options.setting_sources == ["project"]


def test_build_options_checks_the_file_each_time(tmp_path: Path) -> None:
    path = str(tmp_path / "claude-settings.json")
    cb = RecordingCallbacks()
    assert build_options(tmp_path, None, [], cb, claude_settings=path).settings is None
    usable(tmp_path)  # the deployment writes it while the gateway runs
    assert build_options(tmp_path, None, [], cb, claude_settings=path).settings == path
    Path(path).write_text("{broken", encoding="utf-8")
    assert build_options(tmp_path, None, [], cb, claude_settings=path).settings is None


@pytest.mark.parametrize("case", ["unset", "missing", "not json", "not an object"])
def test_build_options_is_unchanged_without_a_usable_file(tmp_path: Path, case: str) -> None:
    file = tmp_path / "claude-settings.json"
    if case == "not json":
        file.write_text("{not json", encoding="utf-8")
    elif case == "not an object":
        file.write_text("[1, 2]", encoding="utf-8")
    cb = BareCallbacks()  # no tools of Portico's own, so no server object made anew each call
    before = build_options(tmp_path, "sess-1", ["project"], cb, model="sonnet")
    after = build_options(
        tmp_path, "sess-1", ["project"], cb, model="sonnet", claude_settings=None if case == "unset" else str(file)
    )
    assert after.settings is None

    # Callables (the permission callback, the hooks) are made anew each call; everything else is equal.
    def plain(options: object) -> dict[str, object]:
        return {k: v for k, v in vars(options).items() if k not in ("can_use_tool", "hooks")}

    assert plain(after) == plain(before)
    assert set(after.hooks) == set(before.hooks)


# --- the engine, the server and the probe -----------------------------------------


class CapturingClient:
    """``ClaudeSDKClient`` for a start or a probe: keeps the options; connects to nothing."""

    seen: list[object] = []

    def __init__(self, options: object) -> None:
        type(self).seen.append(options)

    async def connect(self) -> None:
        pass

    async def get_server_info(self) -> dict[str, object]:
        return {"models": RAW}

    async def receive_messages(self):  # noqa: ANN201 - an async generator with nothing in it
        return
        yield

    async def disconnect(self) -> None:
        pass


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch) -> type[CapturingClient]:
    CapturingClient.seen = []
    monkeypatch.setattr("portico_gateway.engine.ClaudeSDKClient", CapturingClient)
    return CapturingClient


async def test_the_sdk_engine_starts_with_its_claude_settings(tmp_path: Path, client: type[CapturingClient]) -> None:
    path = usable(tmp_path)
    engine = SDKEngine(init_timeout=0.01)
    assert engine.claude_settings is None
    engine.claude_settings = path
    await engine.start(tmp_path, "sess-1", ["project"], RecordingCallbacks())
    try:
        (options,) = client.seen
        assert options.settings == path  # type: ignore[attr-defined]
    finally:
        await engine.close()


async def test_every_engine_the_server_starts_is_given_the_key(state_dir: StateDir, tmp_path: Path) -> None:
    path = usable(tmp_path)
    folder = tmp_path / "demo"
    folder.mkdir()
    for value in (path, None):
        factory = EngineFactory()
        srv = await start_server(state_dir, factory, claude_settings=value)
        try:
            conn = await attach(srv)
            try:
                await new_chat(conn, folder)
                assert factory.last.claude_settings == value
            finally:
                await conn.close()
        finally:
            await srv.shutdown()


async def test_the_probe_reads_the_file_and_still_disables_hooks(tmp_path: Path, client: type[CapturingClient]) -> None:
    path = usable(tmp_path)
    await SDKEngine.probe_models(tmp_path, ["project"], claude_settings=path)
    (options,) = client.seen
    assert json.loads(options.settings) == {**SETTINGS, "disableAllHooks": True}  # type: ignore[attr-defined]


async def test_the_server_hands_the_probe_the_key_only_when_it_is_set(state_dir: StateDir, tmp_path: Path) -> None:
    class Probe(ProbingFactory):
        def __init__(self) -> None:
            super().__init__()
            self.kwargs: list[dict[str, object]] = []

        async def probe_models(self, folder: Path, setting_sources: list[str], **kwargs: object):  # type: ignore[override]  # noqa: ANN201
            self.kwargs.append(kwargs)
            return await super().probe_models(folder, setting_sources)

    path = usable(tmp_path)
    live_index(state_dir, tmp_path)
    for value, expected in ((path, {"claude_settings": path}), (None, {})):
        factory = Probe()
        srv = await start_server(state_dir, factory, claude_settings=value)
        try:
            await srv._probe_models()
            assert factory.kwargs[-1] == expected, "a factory written before the key still gets the call it knows"
        finally:
            await srv.shutdown()
