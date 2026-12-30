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


async def test_the_sdk_engine_tells_the_agent_the_number_its_session_shows(
    tmp_path: Path, client: type[CapturingClient]
) -> None:
    """v0.37 (PORT-172): ``PORTICO_CHAT`` is the number shown, which the deployment's log takes; the chat's own otherwise."""
    for shown, expected in ((191, "191"), (None, "199")):
        client.seen = []
        engine = SDKEngine(chat=199, init_timeout=0.01)
        engine.chat_shown = shown
        await engine.start(tmp_path, "sess-1", ["project"], RecordingCallbacks())
        try:
            (options,) = client.seen
            assert options.env["PORTICO_CHAT"] == expected  # type: ignore[attr-defined]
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


# --- titles, the prompt capture and the model's name ------------------------------


def test_settings_env_reads_the_file_last(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from portico_gateway.titles import settings_env

    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "home"))
    folder = tmp_path / "folder"
    (folder / ".claude").mkdir(parents=True)
    (folder / ".claude" / "settings.json").write_text('{"env": {"MODEL": "project", "ONLY_PROJECT": "1"}}')
    path = usable(tmp_path, {"env": {"MODEL": "deployment", "N": 3}})

    assert settings_env(["project"], folder, path) == {"MODEL": "deployment", "ONLY_PROJECT": "1"}, "text values only"
    assert settings_env([], None, path) == {"MODEL": "deployment"}
    for content in ({"env": ["a"]}, {"model": "x"}, ["not", "an", "object"]):
        usable(tmp_path, content)
        assert settings_env(["project"], folder, path) == settings_env(["project"], folder)
    assert settings_env(["project"], folder, str(tmp_path / "absent.json")) == settings_env(["project"], folder)


async def test_the_title_call_carries_the_files_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from portico_gateway.titles import sdk_titler
    from tests.test_titles import FakeQuery, result

    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "home"))
    path = str(tmp_path / "claude-settings.json")
    fake = FakeQuery(result(text="A title"))
    titler = sdk_titler(tmp_path / "state", ["project"], query=fake, claude_settings=path)
    await titler("prompt", "haiku", None)
    assert fake.options.env == {}  # type: ignore[attr-defined]
    usable(tmp_path, {"env": {"ANTHROPIC_DEFAULT_HAIKU_MODEL": "small-x"}})  # written after the gateway started
    await titler("prompt", "haiku", None)
    assert fake.options.env == {"ANTHROPIC_DEFAULT_HAIKU_MODEL": "small-x"}  # type: ignore[attr-defined]
    assert fake.options.settings is None, "the title call still loads no settings file itself"  # type: ignore[attr-defined]


async def test_the_gateway_makes_its_titler_with_the_key(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import asyncio

    from portico_gateway.__main__ import _run_server
    from tests.conftest import make_config

    made: list[tuple[tuple[object, ...], dict[str, object]]] = []

    class Stopped:
        """A server that has already been asked to stop."""

        def __init__(self, **_: object) -> None:
            self.stopping = asyncio.Event()
            self.stopping.set()

        def request_stop(self) -> None: ...

        async def serve(self, port: int) -> None: ...

        async def shutdown(self) -> None: ...

    monkeypatch.setattr("portico_gateway.titles.sdk_titler", lambda *a, **k: made.append((a, k)))
    monkeypatch.setattr("portico_gateway.server.GatewayServer", Stopped)
    monkeypatch.setattr("portico_gateway.lifecycle.install_stop_signals", lambda *_: None)
    path = usable(tmp_path)
    state = StateDir(tmp_path / "state")
    assert await _run_server(make_config(claude_settings=path), state, 0, engine_factory=EngineFactory()) == 0
    ((args, kwargs),) = made
    assert args == (state.path, ["project"]) and kwargs == {"claude_settings": path}


def test_capture_prompt_carries_the_files_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import portico_gateway.prompt_capture as pc
    from portico_gateway.__main__ import main
    from tests.test_prompt_capture import fake_query, seen

    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "home"))
    monkeypatch.setattr(pc, "DEFAULT_QUERY", fake_query())
    monkeypatch.setattr(pc, "DEFAULT_VERSION", lambda: "9.9.1")
    path = usable(tmp_path, {"env": {"ANTHROPIC_BASE_URL": "https://provider.example"}})
    config = tmp_path / "config.toml"
    config.write_text(f'claude_settings = "{path}"\n', encoding="utf-8")
    args = ["capture-prompt", "--state", str(tmp_path / "state"), "--config", str(config), "--out", str(tmp_path / "x.md")]
    assert main(args) == 0
    assert seen["options"].env["ANTHROPIC_BASE_URL"] == "https://provider.example"


async def test_the_model_name_reads_the_files_env_over_the_gateways(
    state_dir: StateDir, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from portico_gateway.messages import ContextUsage, MessageSend, dump
    from tests.test_turns import recv_until

    monkeypatch.setenv("ANTHROPIC_DEFAULT_OPUS_MODEL", "provider/opus")
    monkeypatch.setenv("ANTHROPIC_DEFAULT_OPUS_MODEL_NAME", "The gateway's name")
    monkeypatch.setenv("ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME", "Only in the gateway's environment")
    path = str(tmp_path / "claude-settings.json")
    folder = tmp_path / "demo"
    folder.mkdir()
    factory = EngineFactory()
    srv = await start_server(state_dir, factory, claude_settings=path)
    try:
        conn = await attach(srv)
        try:
            number = await new_chat(conn, folder)

            async def name_of(model: str) -> str | None:
                factory.last.context = (10.0, model)
                await conn.send(dump(MessageSend(ts="2026-11-30T12:00:00Z", chat=number, text="go")))
                return (await recv_until(conn, ContextUsage))[-1].model_name  # type: ignore[union-attr]

            assert await name_of("provider/opus") == "The gateway's name", "no file yet: the environment alone"
            usable(tmp_path, {"env": {"ANTHROPIC_DEFAULT_OPUS_MODEL_NAME": "The file's name"}})
            assert await name_of("provider/opus") == "The file's name", "the file wins, read at the lookup"
            assert await name_of("haiku") == "Only in the gateway's environment", "laid over, not in place of"
        finally:
            await conn.close()
    finally:
        await srv.shutdown()
