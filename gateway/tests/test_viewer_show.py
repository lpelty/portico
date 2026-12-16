"""v0.10 decision 6: the agent shows its work in the viewer.

``show_in_viewer`` (an in-process tool), a caught ``open <file>`` (a
``PreToolUse`` hook on ``Bash``), the line appended to the system prompt,
and the server side both reach (``show_files``). Model-free: the tool and
the hook are called directly, the server runs with the scripted
``FakeEngine``.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import pytest

from portico_gateway import __version__
from portico_gateway.chats import ChatRegistry
from portico_gateway.config import Config
from portico_gateway.engine import (
    OPEN_SHOWN_REASON,
    READ_ONLY_TOOLS,
    SHOW_SERVER,
    SHOW_TOOL,
    SHOW_TOOL_NAME,
    SHOWN_TEXT,
    STILL_LOADING_TEXT,
    VIEWER_PROMPT,
    Shown,
    build_open_hook,
    build_options,
    build_show_tool,
    open_command_paths,
    summarize_tool,
    with_viewer_prompt,
)
from portico_gateway import viewer as viewer_mod
from portico_gateway.messages import (
    ArtifactCreated,
    HelloClient,
    HelloServer,
    Root,
    ChatState,
    MessageSend,
    ServicesStatus,
    TurnFinished,
    TurnStop,
    ViewerResult,
    ViewerSettings,
    dump,
    parse_server,
)
from portico_gateway.viewer import QUEUE_NOTE, STOPPED, build_viewer_tools
from portico_gateway.server import ChatCallbacks, GatewayServer
from portico_gateway.state import StateDir
from tests.conftest import Block, RecordingCallbacks, Show, make_config
from tests.test_artifacts import run_turn, touch, write_tool
from tests.test_server import TS, attach, connect, ws_url
from tests.test_turns import EngineFactory, new_chat, recv, recv_until, text_delta, tool_result

MODES = ("default", "acceptEdits", "plan", "auto")


class PlainCallbacks:
    """An owner from before v0.10: no ``on_show``."""

    async def on_event(self, event: Any) -> None: ...

    async def on_permission(self, tool: str, input: dict, suggestions: list, tool_use_id: str) -> Any:
        return "allow"

    async def on_question(self, questions: list, tool_use_id: str = "") -> dict:
        return {}

    async def on_compacted(self, trigger: str) -> None: ...


def bash(command: str, cwd: str | None = "/tmp/demo") -> dict[str, Any]:
    """The hook input the engine sends; ``cwd`` is the Bash tool's working directory then (``None``: left out)."""
    input: dict[str, Any] = {"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": command}, "tool_use_id": "t1"}
    if cwd is not None:
        input["cwd"] = cwd
    return input


# --- the options -----------------------------------------------------------------


@pytest.mark.parametrize("mode", MODES)
def test_every_mode_gets_the_tool_allowed_the_hook_and_the_line(tmp_path: Path, mode: str) -> None:
    options = build_options(tmp_path, None, ["project"], RecordingCallbacks(), permission_mode=mode)  # type: ignore[arg-type]
    server = (options.mcp_servers or {})[SHOW_SERVER]  # type: ignore[index]
    assert server["type"] == "sdk" and server["name"] == SHOW_SERVER
    # Allowed outright: no permission card, whatever the mode.
    assert options.allowed_tools == [SHOW_TOOL_NAME]
    assert SHOW_TOOL_NAME == f"mcp__portico__{SHOW_TOOL}"
    assert SHOW_TOOL_NAME in READ_ONLY_TOOLS  # its row carries no permission outcome
    # Hooks run before the permission decision, so auto mode catches `open` too.
    matchers = (options.hooks or {})["PreToolUse"]
    assert [m.matcher for m in matchers] == ["AskUserQuestion", "Bash"]
    # Appended to the SDK's default (an empty prompt), not replacing anything.
    assert options.system_prompt == VIEWER_PROMPT


def test_an_owner_without_on_show_gets_none_of_it(tmp_path: Path) -> None:
    options = build_options(tmp_path, None, ["project"], PlainCallbacks())  # type: ignore[arg-type]
    assert options.mcp_servers == {} and options.allowed_tools == [] and options.system_prompt is None
    assert [m.matcher for m in (options.hooks or {})["PreToolUse"]] == ["AskUserQuestion"]


def test_the_line_is_appended_never_replacing() -> None:
    assert with_viewer_prompt(None) == VIEWER_PROMPT
    assert with_viewer_prompt("") == VIEWER_PROMPT
    assert with_viewer_prompt("Be brief.") == f"Be brief.\n\n{VIEWER_PROMPT}"
    preset = {"type": "preset", "preset": "claude_code"}
    assert with_viewer_prompt(preset) == {**preset, "append": VIEWER_PROMPT}
    assert with_viewer_prompt({**preset, "append": "House rules."}) == {**preset, "append": f"House rules.\n\n{VIEWER_PROMPT}"}
    assert with_viewer_prompt({"type": "custom", "prompt": "Mine."}) == {"type": "custom", "prompt": f"Mine.\n\n{VIEWER_PROMPT}"}
    as_file = {"type": "file", "path": "/x/prompt.md"}
    assert with_viewer_prompt(as_file) == as_file
    assert "show_in_viewer" in VIEWER_PROMPT and "`open`" in VIEWER_PROMPT


# --- show_in_viewer -------------------------------------------------------------------


async def test_the_tool_shows_and_says_so() -> None:
    cb = RecordingCallbacks()
    tool = build_show_tool(cb)
    assert tool.name == SHOW_TOOL and tool.input_schema == {"path": str}
    out = await tool.handler({"path": " site/login.html "})
    assert out == {"content": [{"type": "text", "text": SHOWN_TEXT}]}
    assert cb.shown == [["site/login.html"]]


def test_the_tool_row_names_the_file() -> None:
    assert summarize_tool(SHOW_TOOL_NAME, {"path": "site/login.html"}) == "site/login.html"


async def test_the_tool_passes_a_refusal_back_as_an_error() -> None:
    cb = RecordingCallbacks()
    cb.show_refusal = "Not shown: /etc/hosts is outside this session's folders."
    out = await build_show_tool(cb).handler({"path": "/etc/hosts"})
    assert out["is_error"] is True and out["content"][0]["text"] == cb.show_refusal
    blank = await build_show_tool(cb).handler({"path": "  "})
    assert blank["is_error"] is True and cb.shown == [["/etc/hosts"]]


async def test_the_tool_says_still_loading() -> None:
    class Loading(RecordingCallbacks):
        async def on_show(self, paths: list[str]) -> Any:
            self.shown.append(list(paths))
            return Shown(STILL_LOADING_TEXT)

    cb = Loading()
    out = await build_show_tool(cb).handler({"path": "https://acme.example/pricing"})
    assert out == {"content": [{"type": "text", "text": "Shown; still loading."}]}
    assert cb.shown == [["https://acme.example/pricing"]]


async def test_a_still_loading_open_is_still_caught() -> None:
    class Loading(RecordingCallbacks):
        async def on_show(self, paths: list[str]) -> Any:
            return Shown(STILL_LOADING_TEXT)

    out = await build_open_hook(Loading())(bash("open login.html"), "t1", {"signal": None})
    assert out["hookSpecificOutput"]["permissionDecision"] == "deny"


async def test_an_open_stopped_in_the_queue_is_not_run() -> None:
    cb = RecordingCallbacks()
    cb.show_refusal = STOPPED
    out = await build_open_hook(cb)(bash("open login.html"), "t1", {"signal": None})
    assert out == {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": "Stopped.",
        }
    }


def test_the_tool_says_it_shows_files_and_web_pages_in_order() -> None:
    description = build_show_tool(RecordingCallbacks()).description
    assert description == (
        "Show a file or a web page in the viewer beside this conversation, where the person sees it. "
        "path is a file's path (relative to the session's folder, or absolute) or an http:// or https:// "
        "address. Answers once the page has loaded." + QUEUE_NOTE
    )


# --- catching `open` ----------------------------------------------------------------------


@pytest.mark.parametrize(
    ("command", "paths"),
    [
        ("open login.html", ["login.html"]),
        ("open site/a.html notes.md", ["site/a.html", "notes.md"]),
        ("/usr/bin/open /tmp/demo/a.png", ["/tmp/demo/a.png"]),
        ("  open   login.html  ", ["login.html"]),
        ("open", None),
        ("open -a Safari login.html", None),
        ("open -R login.html", None),
        ("open http://localhost:3000/", None),
        ("open https://example.com", None),
        ("open file:///tmp/a.html", None),
        ("open *.html", None),
        ("open login.html && echo done", None),
        ("open login.html; ls", None),
        ("open login.html | cat", None),
        ("open $PWD/login.html", None),
        ("open ~/login.html", None),
        ("open 'my page.html'", None),
        ("open login.html\nrm x", None),
        ("xdg-open login.html", None),
        ("cat login.html", None),
        (None, None),
    ],
)
def test_only_a_plain_open_of_paths_is_caught(command: Any, paths: list[str] | None) -> None:
    assert open_command_paths(command) == paths


async def test_a_caught_open_is_denied_with_the_reason_after_showing() -> None:
    cb = RecordingCallbacks()
    out = await build_open_hook(cb)(bash("open login.html"), "t1", {"signal": None})
    assert out == {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": OPEN_SHOWN_REASON,
        }
    }
    assert OPEN_SHOWN_REASON == "Shown in Portico's viewer instead of opening it."
    # A relative path is the shell's working directory's, from the hook input.
    assert cb.shown == [["/tmp/demo/login.html"]]


async def test_a_relative_open_follows_the_shells_directory_and_without_one_runs_as_before() -> None:
    cb = RecordingCallbacks()
    hook = build_open_hook(cb)
    out = await hook(bash("open report.html ../notes.md /tmp/x/a.png", cwd="/tmp/demo/build"), "t1", {"signal": None})
    assert out["hookSpecificOutput"]["permissionDecision"] == "deny"
    assert cb.shown == [["/tmp/demo/build/report.html", "/tmp/demo/build/../notes.md", "/tmp/x/a.png"]]
    # No working directory said: only absolute paths are caught.
    assert await hook(bash("open report.html", cwd=None), "t1", {"signal": None}) == {"continue_": True}
    assert await hook(bash("open /tmp/demo/a.html report.html", cwd=None), "t1", {"signal": None}) == {"continue_": True}
    assert cb.shown == [["/tmp/demo/build/report.html", "/tmp/demo/build/../notes.md", "/tmp/x/a.png"]]
    out = await hook(bash("open /tmp/demo/a.html", cwd=None), "t1", {"signal": None})
    assert out["hookSpecificOutput"]["permissionDecision"] == "deny"
    assert cb.shown[-1] == ["/tmp/demo/a.html"]


async def test_an_open_the_owner_refuses_runs_as_before() -> None:
    cb = RecordingCallbacks()
    cb.show_refusal = "Not shown: outside."
    hook = build_open_hook(cb)
    assert await hook(bash("open /etc/hosts.html"), "t1", {"signal": None}) == {"continue_": True}
    # Not an `open` at all: the owner is never asked.
    assert await hook(bash("open -a Safari x.html"), "t1", {"signal": None}) == {"continue_": True}
    assert await hook(bash("ls"), "t1", {"signal": None}) == {"continue_": True}
    assert await hook({"tool_name": "Bash"}, "t1", {"signal": None}) == {"continue_": True}
    assert cb.shown == [["/etc/hosts.html"]]


async def test_a_failing_owner_never_blocks_the_command() -> None:
    class Failing(RecordingCallbacks):
        async def on_show(self, paths: list[str]) -> str | None:
            raise RuntimeError("app gone")

    assert await build_open_hook(Failing())(bash("open a.html"), "t1", {"signal": None}) == {"continue_": True}


# --- the server: show_files ------------------------------------------------------------


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
def shared(tmp_path: Path) -> Path:
    path = tmp_path / "shared"
    path.mkdir()
    return path


@pytest.fixture
async def server(state_dir: StateDir, factory: EngineFactory, shared: Path) -> AsyncIterator[GatewayServer]:
    config: Config = make_config(setting_sources=["project"], roots=[Root(name="shared", path=str(shared))])
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=config.history_buffer)
    srv = GatewayServer(config=config, state=state_dir, registry=registry, engine_factory=factory, version=__version__)
    await srv.serve(0)
    try:
        yield srv
    finally:
        await srv.shutdown()


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    path = tmp_path / "demo"
    path.mkdir()
    return path


async def test_show_files_reports_open_artifacts_from_the_folder_and_the_roots(
    server: GatewayServer, folder: Path, shared: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        page = touch(folder / "site" / "login.html")
        chart = touch(shared / "chart.png")

        assert await server.show_files(chat, ["site/login.html"]) is None
        event = await recv(conn)
        assert isinstance(event, ArtifactCreated) and event.seq is not None
        art = event.artifact
        assert art.location == str(page.resolve()) and art.media == "html" and art.title == "login.html"
        assert art.source == "tool" and art.open is True and art.id.startswith("art-")

        assert await server.show_files(chat, [str(chart)]) is None
        assert (await recv(conn)).artifact.location == str(chart.resolve())  # type: ignore[union-attr]

        assert [a.location for a in chat.artifacts] == [str(page.resolve()), str(chart.resolve())]
        assert any(isinstance(m, ArtifactCreated) for m in chat.ring)
        assert [a.id for a in state_dir.load_index().chats[0].artifacts] == [a.id for a in chat.artifacts]
    finally:
        await conn.close()


async def test_show_files_refuses_clearly_and_shows_nothing(
    server: GatewayServer, folder: Path, tmp_path: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        outside = touch(tmp_path / "elsewhere" / "x.html")
        inside = touch(folder / "a.html")
        code = touch(folder / "main.py")
        (folder / "dir.html").mkdir()
        escape = folder / "link.html"
        escape.symlink_to(outside)

        assert await server.show_files(chat, ["missing.html"]) == "Not shown: there is no file at missing.html."
        assert await server.show_files(chat, ["dir.html"]) == "Not shown: there is no file at dir.html."
        # v0.35.1: a sign-in belongs in the person's browser, and so does where it comes back to.
        sign_in = "https://accounts.example.com/o/oauth2/auth?response_type=code&client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A8000%2Foauth2callback"
        refused = await server.show_files(chat, [sign_in])
        assert isinstance(refused, str) and "can't be finished in the viewer" in refused and "in their browser" in refused
        assert isinstance(await server.show_files(chat, ["http://localhost:8000/oauth2callback"]), str)
        assert await server.show_files(chat, [str(outside)]) == f"Not shown: {outside} is outside this session's folders."
        assert await server.show_files(chat, ["../elsewhere/x.html"]) == "Not shown: ../elsewhere/x.html is outside this session's folders."
        assert await server.show_files(chat, ["link.html"]) == "Not shown: link.html is outside this session's folders."
        assert (await server.show_files(chat, ["main.py"]) or "").startswith("Not shown: the viewer shows pages")
        # All or none: one refused path shows nothing of the rest.
        assert await server.show_files(chat, [str(inside), "missing.html"]) is not None
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.2)
        assert chat.artifacts == []
    finally:
        await conn.close()


async def test_a_caught_open_through_the_server_shows_the_file(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        page = touch(folder / "login.html")
        hook = build_open_hook(ChatCallbacks(server, chat))

        out = await hook(bash("open login.html", cwd=str(folder)), "t1", {"signal": None})
        assert out["hookSpecificOutput"]["permissionDecision"] == "deny"
        event = await recv(conn)
        assert isinstance(event, ArtifactCreated) and event.artifact.location == str(page.resolve()) and event.artifact.open

        # After `cd build`, `open report.html` is build/report.html, not the folder's own.
        touch(folder / "report.html")
        built = touch(folder / "build" / "report.html")
        out = await hook(bash("open report.html", cwd=str(folder / "build")), "t1", {"signal": None})
        assert out["hookSpecificOutput"]["permissionDecision"] == "deny"
        event = await recv(conn)
        assert isinstance(event, ArtifactCreated) and event.artifact.location == str(built.resolve())

        # Outside the folders, or a URL: runs as before, nothing shown.
        assert await hook(bash("open /etc/hosts"), "t1", {"signal": None}) == {"continue_": True}
        assert await hook(bash("open http://localhost:3000"), "t1", {"signal": None}) == {"continue_": True}
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.2)
    finally:
        await conn.close()


async def test_a_file_shown_mid_turn_is_not_reported_again_at_the_end(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        page = touch(folder / "login.html")
        frames = await run_turn(
            conn,
            number,
            engine,
            write_tool(page, "toolu_1"),
            tool_result("toolu_1", "ok"),
            Show(["login.html"]),
            text_delta("Shown login.html."),
        )
        assert engine.show_answers == [None]
        created = [m.artifact for m in frames if isinstance(m, ArtifactCreated)]
        assert [(a.location, a.open) for a in created] == [(str(page.resolve()), True)], "once, when shown"
        assert len(server.registry.get(number).artifacts) == 1
    finally:
        await conn.close()


# --- v0.17: web addresses, and the show waits for the page ------------------------------


async def test_show_files_takes_a_web_address(server: GatewayServer, folder: Path) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        out = await server.show_files(chat, ["https://acme.example/pricing"])
        assert not isinstance(out, str)
        event = await recv(conn)
        assert isinstance(event, ArtifactCreated)
        art = event.artifact
        assert (art.kind, art.media, art.location) == ("url", "url", "https://acme.example/pricing")
        assert art.open is True and art.source == "tool"
        assert [a.location for a in chat.artifacts] == ["https://acme.example/pricing"]

        assert not isinstance(await server.show_files(chat, ["HTTP://acme.example"]), str)
        assert (await recv(conn)).artifact.location == "HTTP://acme.example"  # type: ignore[union-attr]

        # Only http(s) is a web address: the rest are still paths.
        for raw in ("www.acme.example", "file:///tmp/x.html"):
            assert await server.show_files(chat, [raw]) == f"Not shown: there is no file at {raw}."
    finally:
        await conn.close()


async def attach_viewer_app(server: GatewayServer, capabilities: list[str]):
    """An app that declared ``capabilities``, past the handshake, with ``viewer.settings`` sent."""
    conn = await connect(ws_url(server, server.token))
    await conn.send(dump(HelloClient(ts=TS, app_version="0.17.0", capabilities=capabilities)))
    assert isinstance(parse_server(await conn.recv()), HelloServer)
    await recv_until(conn, ServicesStatus)
    await conn.send(dump(ViewerSettings(ts=TS, can_see=True, check_html=True)))

    async def poll() -> None:
        while server.viewer.settings is None:
            await asyncio.sleep(0.01)

    await asyncio.wait_for(poll(), 2)
    return conn


async def next_of(conn: Any, type_name: str) -> Any:
    while True:
        msg = await recv(conn, 2)
        if msg.type == type_name:
            return msg


async def test_server_show_answers_after_the_page_loads(
    server: GatewayServer, folder: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    conn = await attach_viewer_app(server, ["viewer.v1", "viewer.show.v1"])
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        touch(folder / "login.html")
        task = asyncio.create_task(server.show_files(chat, ["login.html"]))
        created = await next_of(conn, "artifact.created")
        act = await next_of(conn, "viewer.act")
        assert act.action == "show" and act.chat == number
        assert act.args == {"artifact": created.artifact.id, "location": created.artifact.location}
        await asyncio.sleep(0.05)
        assert not task.done()  # not until the page has loaded
        await conn.send(dump(ViewerResult(ts=TS, id=act.id, ok=True, text="Loaded.")))
        assert await asyncio.wait_for(task, 2) in (None, Shown(SHOWN_TEXT))

        # No answer within the show's timeout: shown, still loading; a look queued behind it then runs.
        monkeypatch.setattr(viewer_mod, "SHOW_TIMEOUT", 0.2)
        look = {t.name: t for t in build_viewer_tools(server.viewer, number)}["viewer_look"]
        show_task = asyncio.create_task(server.show_files(chat, ["https://acme.example/slow"]))
        assert (await next_of(conn, "viewer.act")).args["location"] == "https://acme.example/slow"
        look_task = asyncio.create_task(look.handler({}))
        await asyncio.sleep(0.05)
        assert not look_task.done()  # waiting behind the show
        assert await asyncio.wait_for(show_task, 2) == Shown("Shown; still loading.")
        looked = await next_of(conn, "viewer.act")
        assert looked.action == "look"
        await conn.send(dump(ViewerResult(ts=TS, id=looked.id, ok=True, text="Pricing page.")))
        assert (await asyncio.wait_for(look_task, 2))["content"][0]["text"] == "Pricing page."
    finally:
        await conn.close()


async def test_server_show_that_did_not_load_says_why(server: GatewayServer, folder: Path) -> None:
    conn = await attach_viewer_app(server, ["viewer.v1", "viewer.show.v1"])
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        task = asyncio.create_task(server.show_files(chat, ["https://acme.example/down"]))
        act = await next_of(conn, "viewer.act")
        await conn.send(dump(ViewerResult(ts=TS, id=act.id, ok=False, text="Not loaded: Could not connect to the server.")))
        assert await asyncio.wait_for(task, 2) == Shown("Not loaded: Could not connect to the server.")
    finally:
        await conn.close()


async def test_the_tool_relays_a_page_that_did_not_load() -> None:
    class NotLoaded(RecordingCallbacks):
        async def on_show(self, paths: list[str]) -> Any:
            return Shown("Not loaded: Could not connect to the server.")

    out = await build_show_tool(NotLoaded()).handler({"path": "https://acme.example/down"})
    assert out == {"content": [{"type": "text", "text": "Not loaded: Could not connect to the server."}]}
    hooked = await build_open_hook(NotLoaded())(bash("open login.html"), "t1", {"signal": None})
    assert hooked["hookSpecificOutput"]["permissionDecision"] == "deny", "the real open never runs"


async def test_server_show_to_an_app_without_the_round_trip_answers_at_once(
    server: GatewayServer, folder: Path
) -> None:
    conn = await attach_viewer_app(server, ["viewer.v1"])
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        assert await asyncio.wait_for(server.show_files(chat, ["https://acme.example/pricing"]), 1) is None
        frames: list[Any] = []
        with pytest.raises(TimeoutError):
            while True:
                frames.append(await recv(conn, 0.3))
        assert "viewer.act" not in [f.type for f in frames]
        assert "artifact.created" in [f.type for f in frames]
    finally:
        await conn.close()


@pytest.mark.parametrize("raw", ["https://", "http:// x", "https:///pricing"])
async def test_a_web_address_needs_a_host(server: GatewayServer, folder: Path, raw: str) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        assert await server.show_files(chat, [raw]) == f"Not shown: '{raw}' is not a web address."
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.2)
        assert chat.artifacts == []
    finally:
        await conn.close()


async def test_a_stop_drops_queued_viewer_calls(
    server: GatewayServer, factory: EngineFactory, folder: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(viewer_mod, "SHOW_TIMEOUT", 0.5)
    conn = await attach_viewer_app(server, ["viewer.v1", "viewer.show.v1"])
    try:
        number = await new_chat(conn, folder)
        chat = server.registry.get(number)
        engine = factory.last
        engine.script(Block())
        await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
        await recv_until(conn, ChatState)
        await engine.wait_blocked()

        tools = {t.name: t for t in build_viewer_tools(server.viewer, number)}
        show_task = asyncio.create_task(server.show_files(chat, ["https://acme.example/pricing"]))
        show_act = await next_of(conn, "viewer.act")
        assert show_act.action == "show"
        clicks = [asyncio.create_task(tools["viewer_click"].handler({"target": t})) for t in ("e1", "e2")]
        await asyncio.sleep(0.05)
        queued_show = asyncio.create_task(server.show_files(chat, ["https://acme.example/later"]))
        await asyncio.sleep(0.05)

        await conn.send(dump(TurnStop(ts=TS, chat=number)))
        frames = await recv_until(conn, TurnFinished)
        # The show already in flight finishes as before (here: times out).
        assert await asyncio.wait_for(show_task, 2) == Shown(STILL_LOADING_TEXT)
        # Nothing queued behind it reaches the app.
        rest: list[Any] = list(frames)
        with pytest.raises(TimeoutError):
            while True:
                rest.append(await recv(conn, 0.3))
        assert [f.action for f in rest if f.type == "viewer.act"] == []
        assert [f.artifact.location for f in rest if f.type == "artifact.created"] == []
        for click in clicks:
            assert await asyncio.wait_for(click, 2) == {"content": [{"type": "text", "text": "Stopped."}], "is_error": True}
        assert STOPPED == "Stopped."
        assert await asyncio.wait_for(queued_show, 2) == "Stopped."
        assert [x.location for x in chat.artifacts] == ["https://acme.example/pricing"]
    finally:
        await conn.close()
