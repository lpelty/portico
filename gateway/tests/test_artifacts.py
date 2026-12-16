"""Task 9: artifacts — media kinds, detection from tool events and text, the per-turn collector,
auto-open at ``turn.finished``, the producer endpoint, persistence in the index.

The detection functions and the collector are tested on their own; the
turn-level behaviour and the producer run against the server with the
scripted ``FakeEngine``. Nothing here touches a model.
"""

from __future__ import annotations

import asyncio
import json
import os
import time
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from websockets.asyncio.client import ClientConnection

from portico_gateway import __version__
from portico_gateway.artifacts import TurnCollector, from_tool, is_viewable, media_for, paths_in, urls_in
from portico_gateway.chats import Chat, ChatRegistry
from portico_gateway.config import Config
from portico_gateway.messages import (
    ChatNotice,
    ArtifactCreated,
    ArtifactOpened,
    ChatState,
    MessageSend,
    ToolFinished,
    ToolStarted,
    TurnFinished,
    TurnStarted,
    dump,
)
from portico_gateway.server import GatewayServer
from portico_gateway.state import StateDir
from tests.conftest import fake_result, make_config
from tests.test_server import attach
from tests.test_turns import EngineFactory, new_chat, recv, recv_until, text_delta, tool_result, tool_use

TS = "2026-10-27T12:00:00Z"


# --- fixtures -----------------------------------------------------------------


@pytest.fixture
def factory() -> EngineFactory:
    return EngineFactory()


@pytest.fixture
async def server(state_dir: StateDir, factory: EngineFactory) -> AsyncIterator[GatewayServer]:
    config: Config = make_config(setting_sources=["project"])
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


def touch(path: Path, text: str = "x") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def write_tool(path: Path, tool_use_id: str):
    return tool_use(tool_use_id, "Write", {"file_path": str(path), "content": "x"})


async def http_post(
    port: int, path: str, body: dict, token: str | None
) -> tuple[int, dict]:
    """One plain HTTP/1.1 POST over a raw socket; returns status and the JSON body."""
    payload = json.dumps(body).encode()
    auth = f"Authorization: Bearer {token}\r\n" if token else ""
    head = (
        f"POST {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n{auth}Content-Type: application/json\r\n"
        f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n"
    )
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    writer.write(head.encode() + payload)
    await writer.drain()
    raw = await asyncio.wait_for(reader.read(), 5)
    writer.close()
    header, _, raw_body = raw.partition(b"\r\n\r\n")
    status = int(header.decode().split("\r\n")[0].split(" ")[1])
    return status, (json.loads(raw_body) if raw_body else {})


async def run_turn(conn: ClientConnection, number: int, engine, *items) -> list:
    """Send a message with ``items`` as the engine's script; frames through ``chat.state idle``."""
    engine.script(*items, fake_result())
    await conn.send(dump(MessageSend(ts=TS, chat=number, text="go")))
    frames = await recv_until(conn, TurnFinished)
    idle = await recv(conn)
    assert isinstance(idle, ChatState) and idle.state == "idle"
    return frames


# --- media and detection ------------------------------------------------------


def test_media_mapping() -> None:
    assert media_for(Path("/a/report.md")) == "markdown"
    assert media_for(Path("/a/notes.MARKDOWN")) == "markdown"
    for ext in ("png", "jpg", "jpeg", "gif", "webp", "svg"):
        assert media_for(Path(f"/a/pic.{ext}")) == "image", ext
    assert media_for(Path("/a/index.html")) == "html"
    assert media_for(Path("/a/index.htm")) == "html"
    assert media_for(Path("/a/paper.pdf")) == "pdf"
    assert media_for(Path("/a/log.txt")) == "text"
    # Text and code are `text` too (the app draws them monospaced, CSV/TSV
    # as a table), never a new media word an older app could not decode.
    for name in ("main.py", "Package.swift", "config.toml", "data.csv", "q3.TSV", "app.log", "s.yml", "q.sql"):
        assert media_for(Path(f"/a/{name}")) == "text", name
    for name in ("Makefile", "archive.tar.gz", "proposal.docx", "book.xlsx", ".env"):
        assert media_for(Path(f"/a/{name}")) == "other", name

    assert [m for m in ("markdown", "image", "html", "pdf", "url") if not is_viewable(m)] == []
    assert not is_viewable("text")  # text and code never auto-open
    assert not is_viewable("other")


def test_from_tool_reads_the_file_writing_tools_only() -> None:
    assert from_tool("Write", {"file_path": "/a/b.md", "content": ""}) == Path("/a/b.md")
    assert from_tool("Edit", {"file_path": "/a/b.md", "old_string": "x", "new_string": "y"}) == Path("/a/b.md")
    assert from_tool("MultiEdit", {"file_path": "/a/b.md", "edits": []}) == Path("/a/b.md")
    assert from_tool("NotebookEdit", {"notebook_path": "/a/n.ipynb", "new_source": ""}) == Path("/a/n.ipynb")
    assert from_tool("Read", {"file_path": "/a/b.md"}) is None
    assert from_tool("Bash", {"command": "echo hi > /a/b.md"}) is None
    assert from_tool("Write", {"content": "no path"}) is None
    assert from_tool("Write", {"file_path": ""}) is None


def test_urls_in_finds_local_addresses_only() -> None:
    text = (
        "Dev server at http://localhost:5173/ and the API on http://127.0.0.1:8000/docs.\n"
        "Docs: https://example.com/guide and http://localhost (no port), again http://localhost:5173/."
    )
    assert urls_in(text) == ["http://localhost:5173/", "http://127.0.0.1:8000/docs", "http://localhost"]
    assert urls_in("nothing here") == []


@pytest.mark.parametrize(
    "url",
    [
        "http://localhost:8000/oauth2callback",
        "http://localhost:8000/oauth2callback?state=s&code=c",
        "http://localhost:53682/callback",
        "http://127.0.0.1:3000/oauth/callback/",
        "http://localhost:3000/api/auth/callback/google",
        "http://localhost:8085/?state=s&code=c",
    ],
)
def test_where_a_sign_in_comes_back_to_is_not_a_page(url: str) -> None:
    """v0.35.1: opened in the viewer it shows an error, or uses up the code the browser was sent with."""
    assert urls_in(f"Google sends you back to {url}, then http://localhost:5173/ shows it.") == ["http://localhost:5173/"]


def test_pages_that_only_look_like_one_still_count() -> None:
    for url in ("http://localhost:3000/docs/callbacks", "http://localhost:3000/?code=c", "http://localhost:3000/login"):
        assert urls_in(url) == [url]


def test_urls_in_prose() -> None:
    assert urls_in("(see http://localhost:3000/app)") == ["http://localhost:3000/app"]


def test_paths_in_names_viewable_files_that_exist(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    report = touch(folder / "out" / "report.md")
    chart = touch(folder / "chart.png")
    touch(folder / "main.py")
    elsewhere = touch(tmp_path / "scratch" / "notes.md")
    text = (
        f"Wrote the report to out/report.md and `chart.png`; the code is in main.py.\n"
        f"Scratch notes: {elsewhere}. Missing: out/nope.md and /nowhere/x.pdf. See (out/report.md)."
    )
    assert paths_in(text, folder) == [report, chart, elsewhere]
    assert paths_in("plain prose, no paths", folder) == []


def test_paths_in_finds_markdown_link_targets(tmp_path: Path) -> None:
    # A report written through the shell and named as a markdown link is
    # the common case for a Bash-produced artifact.
    folder = tmp_path / "proj"
    report = touch(folder / "reports" / "summary.md")
    assert paths_in("See [the report](reports/summary.md) for details.", folder) == [report]
    assert paths_in(f"See [the report]({report}) for details.", folder) == [report]
    assert paths_in('[the report](reports/summary.md "Summary") and [again](reports/summary.md)', folder) == [report]
    # A link to a URL is a URL, and a missing target is nothing.
    assert paths_in("Open [the app](http://localhost:3000/app).", folder) == []
    assert paths_in("See [the report](reports/nope.md).", folder) == []


# --- the collector ------------------------------------------------------------


def make_chat(folder: Path, number: int = 1) -> Chat:
    return Chat(number, folder, history_buffer=100)


def test_write_tool_path_is_collected(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    report = touch(folder / "report.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(report), "content": "# R"})
    collector.note_tool("Read", {"file_path": str(folder / "other.md")})
    artifacts = collector.finish(folder)
    assert len(artifacts) == 1
    art = artifacts[0]
    assert art.kind == "file" and art.location == str(report)
    assert art.media == "markdown" and art.title == "report.md"
    assert art.source == "tool" and art.open is True
    assert art.id


def test_denied_or_failed_write_leaves_no_artifact(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(folder / "never-written.md"), "content": ""})
    assert collector.finish(folder) == []


def test_source_files_listed_but_not_opened(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    files = [touch(folder / "src" / name) for name in ("App.swift", "Model.swift", "Package.swift")]
    collector = TurnCollector(make_chat(folder))
    for path in files:
        collector.note_tool("Write", {"file_path": str(path), "content": ""})
    artifacts = collector.finish(folder)
    assert [a.title for a in artifacts] == ["App.swift", "Model.swift", "Package.swift"]
    assert all(a.media == "text" and a.open is False and a.kind == "file" for a in artifacts)


def test_newest_viewable_opens_and_dedup_by_location(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    a = touch(folder / "a.md")
    b = touch(folder / "b.png")
    code = touch(folder / "main.py")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(a), "content": ""})
    collector.note_tool("Write", {"file_path": str(b), "content": ""})
    collector.note_tool("Write", {"file_path": str(code), "content": ""})  # newest, but not viewable
    collector.note_tool("Edit", {"file_path": str(a), "old_string": "", "new_string": ""})  # a again
    artifacts = collector.finish(folder)
    assert [a_.location for a_ in artifacts] == [str(b), str(code), str(a)]
    assert [a_.open for a_ in artifacts] == [False, False, True]
    assert {a_.source for a_ in artifacts} == {"tool"}


def test_localhost_url_in_text_opens(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    collector.note_text("The dev server is up at ")
    collector.note_text("http://localhost:5173/ — open it.")
    artifacts = collector.finish(folder)
    assert len(artifacts) == 1
    art = artifacts[0]
    assert art.kind == "url" and art.location == "http://localhost:5173/" and art.media == "url"
    assert art.title == "http://localhost:5173/" and art.source == "text" and art.open is True


def test_named_existing_markdown_path_in_text_is_collected(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    report = touch(folder / "reports" / "summary.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Bash", {"command": "python make_report.py"})
    collector.note_text("Done — the report is at reports/summary.md, and reports/missing.md was skipped.")
    artifacts = collector.finish(folder)
    assert [(a.location, a.media, a.source, a.open) for a in artifacts] == [(str(report), "markdown", "text", True)]


def test_markdown_link_in_text_is_collected_and_opens(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    report = touch(folder / "reports" / "summary.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Bash", {"command": "python make_report.py"})
    collector.note_text("Done — see [the report](reports/summary.md) and the [app](http://localhost:3000/app).")
    artifacts = collector.finish(folder)
    assert [(a.location, a.media, a.source, a.open) for a in artifacts] == [
        (str(report), "markdown", "text", False),
        ("http://localhost:3000/app", "url", "text", True),
    ]


def test_text_mention_of_a_tool_written_file_keeps_tool_source(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    report = touch(folder / "summary.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(report), "content": ""})
    collector.note_text("I wrote summary.md for you.")
    artifacts = collector.finish(folder)
    assert len(artifacts) == 1
    assert artifacts[0].source == "tool" and artifacts[0].open is True


def test_artifact_outside_folder_is_still_reported(tmp_path: Path) -> None:
    # Review Focus 1: a file written outside the chat's folder is reported
    # like any other. Without ``open_within`` it opens; v0.11 (67) the
    # server always passes the session's folders, so it does not.
    folder = tmp_path / "proj"
    folder.mkdir()
    outside = touch(tmp_path / "scratch" / "draft.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(outside), "content": ""})
    artifacts = collector.finish(folder)
    assert [(a.location, a.media, a.open) for a in artifacts] == [(str(outside), "markdown", True)]
    assert not (folder / "draft.md").exists()  # the chat folder is untouched
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(outside), "content": ""})
    artifacts = collector.finish(folder, open_within=[folder.resolve()])
    assert [(a.location, a.open) for a in artifacts] == [(str(outside), False)]


def _aged(path: Path, seconds: float = 3600) -> Path:
    """``path`` last changed ``seconds`` ago: a file from before the turn."""
    when = time.time() - seconds
    os.utime(path, (when, when))
    return path


def test_written_page_opens_over_an_earlier_page_the_reply_names(tmp_path: Path) -> None:
    # v0.10 decision 6, the report: the agent wrote login.html, ran `open login.html`, and its reply named
    # mobile-ui.html (an earlier page) last. The earlier page took `open` and the viewer showed it.
    folder = tmp_path / "proj"
    folder.mkdir()
    earlier = _aged(touch(folder / "mobile-ui.html"))
    login = touch(folder / "login.html")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(login), "content": "<html>"})
    collector.note_tool("Bash", {"command": "open login.html"})
    collector.note_text("Created login.html and opened it; it follows the style of mobile-ui.html.")
    artifacts = collector.finish(folder)
    assert [(Path(a.location).name, a.source, a.open) for a in artifacts] == [
        ("login.html", "tool", True),
        (earlier.name, "text", False),
    ]


def test_a_named_file_from_before_the_turn_is_listed_but_never_opens(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    old = _aged(touch(folder / "notes.md"))
    collector = TurnCollector(make_chat(folder))
    collector.note_text("As notes.md says, nothing changed.")
    assert [(a.location, a.open) for a in collector.finish(folder)] == [(str(old), False)]


def test_a_named_file_the_turn_changed_still_opens(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder), started=time.time())
    report = touch(folder / "report.md")  # a script the shell ran wrote it
    collector.note_text("The report is at report.md.")
    assert [(a.location, a.source, a.open) for a in collector.finish(folder)] == [(str(report), "text", True)]


def test_a_file_shown_during_the_turn_is_not_reported_again(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    page = touch(folder / "page.html")
    notes = touch(folder / "notes.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(notes), "content": ""})
    collector.note_tool("Write", {"file_path": str(page), "content": ""})
    collector.note_shown(page.resolve())
    collector.note_text("Shown page.html in the viewer.")
    # page.html went out when it was shown; notes.md is older and does not open over it.
    assert [(a.location, a.open) for a in collector.finish(folder)] == [(str(notes), False)]


def test_a_file_written_after_one_shown_opens(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    page = touch(folder / "page.html")
    later = touch(folder / "later.md")
    collector = TurnCollector(make_chat(folder))
    collector.note_shown(page)
    collector.note_tool("Write", {"file_path": str(later), "content": ""})
    assert [(a.location, a.open) for a in collector.finish(folder)] == [(str(later), True)]


def test_empty_turn_yields_nothing(tmp_path: Path) -> None:
    collector = TurnCollector(make_chat(tmp_path))
    collector.note_text("Just a reply, nothing produced.")
    assert collector.finish(tmp_path) == []


def _turn(chat: Chat, folder: Path, *, text: str | None = None, write: Path | None = None) -> list:
    """One turn's artifacts, stored on the chat as the server stores them."""
    collector = TurnCollector(chat)
    if write is not None:
        collector.note_tool("Write", {"file_path": str(write), "content": ""})
    if text is not None:
        collector.note_text(text)
    artifacts = collector.finish(folder)
    chat.artifacts.extend(artifacts)
    return artifacts


def test_a_listed_file_named_again_unchanged_makes_no_new_entry(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    chat = make_chat(folder)
    log = touch(folder / "session-log.md")
    summary = touch(folder / "summary.md")
    first = _turn(chat, folder, write=summary, text="Wrote summary.md; see session-log.md.")
    assert sorted(a.title for a in first) == ["session-log.md", "summary.md"]
    # Follow-up turns (as the CLI's own after background agents finish) name them again.
    for _ in range(5):
        assert _turn(chat, folder, text="Done: summary.md and session-log.md are unchanged.") == []
        assert _turn(chat, folder, text="See [the summary](summary.md).") == []
    assert len(chat.artifacts) == 2
    del log


def test_a_listed_file_written_again_makes_a_new_entry(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    chat = make_chat(folder)
    summary = touch(folder / "summary.md")
    _turn(chat, folder, write=summary)
    touch(summary, "longer content now")
    again = _turn(chat, folder, write=summary)
    assert [(a.title, a.open) for a in again] == [("summary.md", True)]
    assert again[0].id != chat.artifacts[0].id
    assert _turn(chat, folder, text="summary.md is final.") == []


def test_a_stored_artifact_without_a_stamp_is_not_repeated_when_unchanged(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    chat = make_chat(folder)
    notes = _aged(touch(folder / "notes.md"))
    _turn(chat, folder, text="See notes.md.")
    chat.artifact_stamps.clear()  # as after a restart: stored artifacts, no stamps
    assert _turn(chat, folder, text="notes.md again.") == []
    del notes


# --- through the server -------------------------------------------------------


async def test_newest_viewable_opens_at_finish_only(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        a = touch(folder / "a.md")
        b = touch(folder / "b.png")
        frames = await run_turn(
            conn,
            number,
            engine,
            text_delta("Writing"),
            write_tool(a, "toolu_1"),
            tool_result("toolu_1", "ok"),
            write_tool(b, "toolu_2"),
            tool_result("toolu_2", "ok"),
            text_delta(" done."),
        )
        kinds = [type(m) for m in frames]
        # Nothing opens mid-turn: both artifacts come after the last tool event, before turn.finished.
        assert kinds.index(ArtifactCreated) > max(i for i, k in enumerate(kinds) if k in (ToolStarted, ToolFinished))
        assert kinds[-1] is TurnFinished
        created = [m for m in frames if isinstance(m, ArtifactCreated)]
        assert [(m.artifact.location, m.artifact.open) for m in created] == [(str(a), False), (str(b), True)]
        assert all(m.chat == number and m.seq is not None for m in created)

        chat = server.registry.get(number)
        assert [m.seq for m in chat.ring] == list(range(1, chat.seq + 1))
        assert [x.location for x in chat.artifacts] == [str(a), str(b)]
    finally:
        await conn.close()


async def test_the_documents_a_turn_made_are_named_in_one_notice_before_it_finishes(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir, monkeypatch: pytest.MonkeyPatch
) -> None:
    """v0.31 (PORT-98): one ``chat.notice`` ``files.created`` with each document, stamped, so it replays."""
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        critique, page, code = folder / "critique.md", folder / "summary.html", folder / "main.py"
        # The gateway hears of a Write when the tool starts, before the file is there; the tool then writes it.
        heard = TurnCollector.note_tool

        def hear_then_write(self: TurnCollector, tool: str, input: dict) -> None:
            heard(self, tool, input)
            if tool == "Write":
                touch(Path(input["file_path"]))

        monkeypatch.setattr(TurnCollector, "note_tool", hear_then_write)
        frames = await run_turn(
            conn,
            number,
            engine,
            write_tool(critique, "toolu_1"),
            tool_result("toolu_1", "ok"),
            write_tool(code, "toolu_2"),
            tool_result("toolu_2", "ok"),
            write_tool(page, "toolu_3"),
            tool_result("toolu_3", "ok"),
        )
        notices = [m for m in frames if isinstance(m, ChatNotice)]
        assert len(notices) == 1
        notice = notices[0]
        assert notice.kind == "files.created" and notice.text == "Created critique.md, summary.html"
        assert [(f.title, f.location) for f in notice.files or []] == [
            ("critique.md", str(critique)),
            ("summary.html", str(page)),
        ]
        kinds = [type(m) for m in frames]
        assert max(i for i, k in enumerate(kinds) if k is ArtifactCreated) < kinds.index(ChatNotice) < kinds.index(TurnFinished)
        assert notice.seq is not None and notice in server.registry.get(number).ring
    finally:
        await conn.close()


async def test_url_and_named_path_in_streamed_text_are_reported(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        report = touch(folder / "report.md")
        frames = await run_turn(
            conn,
            number,
            engine,
            text_delta("Report at report.md; preview on http://localhost:"),
            text_delta("4000/preview."),
        )
        created = [m.artifact for m in frames if isinstance(m, ArtifactCreated)]
        assert [(a.kind, a.location, a.open) for a in created] == [
            ("file", str(report), False),
            ("url", "http://localhost:4000/preview", True),
        ]
    finally:
        await conn.close()


async def test_producer_endpoint_opens_immediately_and_needs_token(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        page = touch(folder / "build" / "index.html")

        status, body = await http_post(server.port, "/v1/artifact", {"chat": number, "location": str(page)}, None)
        assert status == 401
        status, body = await http_post(server.port, "/v1/artifact", {"chat": number, "location": str(page)}, "wrong")
        assert status == 401
        status, body = await http_post(server.port, "/v1/artifact", {"chat": 99, "location": str(page)}, server.token)
        assert status == 404
        status, body = await http_post(server.port, "/v1/artifact", {"chat": number}, server.token)
        assert status == 400
        status, body = await http_post(server.port, "/v1/artifact", {"location": str(page)}, server.token)
        assert status == 400
        # Nothing reached the app for any of those.
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.2)

        status, body = await http_post(
            server.port, "/v1/artifact", {"chat": number, "location": str(page), "title": "Build preview"}, server.token
        )
        assert status == 201, body
        event = await recv(conn)
        assert isinstance(event, ArtifactCreated)
        assert event.chat == number and event.seq is not None
        art = event.artifact
        assert art.kind == "file" and art.location == str(page) and art.media == "html"
        assert art.title == "Build preview" and art.source == "producer" and art.open is True
        assert body["artifact"]["id"] == art.id

        # A URL, and a relative path resolved against the chat's folder; title defaults to the name/URL.
        status, body = await http_post(
            server.port, "/v1/artifact", {"chat": number, "location": "http://127.0.0.1:8080/"}, server.token
        )
        assert status == 201
        url_event = await recv(conn)
        assert isinstance(url_event, ArtifactCreated)
        assert url_event.artifact.kind == "url" and url_event.artifact.media == "url"
        assert url_event.artifact.title == "http://127.0.0.1:8080/" and url_event.artifact.open is True

        status, body = await http_post(
            server.port, "/v1/artifact", {"chat": number, "location": "build/index.html"}, server.token
        )
        assert status == 201
        rel_event = await recv(conn)
        assert isinstance(rel_event, ArtifactCreated)
        assert rel_event.artifact.location == str(page) and rel_event.artifact.title == "index.html"

        chat = server.registry.get(number)
        assert [a.source for a in chat.artifacts] == ["producer", "producer", "producer"]
        assert [a.id for a in state_dir.load_index().chats[0].artifacts] == [a.id for a in chat.artifacts]
    finally:
        await conn.close()


async def test_producer_works_while_no_app_is_attached(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    number = await new_chat(conn, folder)
    await conn.close()
    await asyncio.sleep(0.05)
    assert not server.attached

    page = touch(folder / "out.md")
    status, body = await http_post(server.port, "/v1/artifact", {"chat": number, "location": str(page)}, server.token)
    assert status == 201
    chat = server.registry.get(number)
    assert [a.location for a in chat.artifacts] == [str(page)]
    # It is in the ring, so a reattaching app catches up through chat.open.
    assert any(isinstance(m, ArtifactCreated) for m in chat.ring)


async def test_artifact_opened_is_acknowledged_silently(
    server: GatewayServer, factory: EngineFactory, folder: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        await conn.send(dump(ArtifactOpened(ts=TS, chat=number, artifact_id="art-whatever")))
        with pytest.raises(TimeoutError):
            await recv(conn, timeout=0.2)
    finally:
        await conn.close()


async def test_artifacts_persist_in_index(
    server: GatewayServer, factory: EngineFactory, folder: Path, state_dir: StateDir
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        report = touch(folder / "report.md")
        await run_turn(conn, number, engine, write_tool(report, "toolu_1"), tool_result("toolu_1", "ok"))
        record = state_dir.load_index().chats[0]
        assert [(a.location, a.media, a.source) for a in record.artifacts] == [(str(report), "markdown", "tool")]

        # A fresh registry from the index carries the artifacts back into the chat.
        registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=10)
        assert [a.location for a in registry.get(number).artifacts] == [str(report)]
    finally:
        await conn.close()


# --- v0.11 decision 6 (item 67): a written file opens only where show_in_viewer may show ---


async def test_a_file_written_outside_the_session_folders_is_listed_but_never_opens(
    server: GatewayServer, factory: EngineFactory, folder: Path, tmp_path: Path
) -> None:
    # v0.11 (67): the hypothesis was that the write path skipped the folder
    # check ``show_in_viewer`` makes; it did, so a scratch file opened.
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        outside = touch(tmp_path / "scratch" / "draft.md")
        frames = await run_turn(conn, number, engine, write_tool(outside, "toolu_1"), tool_result("toolu_1", "ok"))
        created = [m for m in frames if isinstance(m, ArtifactCreated)]
        assert [(m.artifact.location, m.artifact.open) for m in created] == [(str(outside), False)]
    finally:
        await conn.close()


async def test_an_inside_file_opens_over_a_newer_outside_one(
    server: GatewayServer, factory: EngineFactory, folder: Path, tmp_path: Path
) -> None:
    conn = await attach(server)
    try:
        number = await new_chat(conn, folder)
        engine = factory.last
        inside = touch(folder / "report.md")
        outside = touch(tmp_path / "scratch" / "draft.md")
        frames = await run_turn(
            conn, number, engine,
            write_tool(inside, "toolu_1"), tool_result("toolu_1", "ok"),
            write_tool(outside, "toolu_2"), tool_result("toolu_2", "ok"),
        )
        created = [m for m in frames if isinstance(m, ArtifactCreated)]
        assert [(m.artifact.location, m.artifact.open) for m in created] == [(str(inside), True), (str(outside), False)]
    finally:
        await conn.close()


async def test_a_file_written_under_a_deployment_root_opens(
    state_dir: StateDir, factory: EngineFactory, folder: Path, tmp_path: Path
) -> None:
    root = tmp_path / "vault"
    root.mkdir()
    config: Config = make_config(roots=[{"name": "vault", "path": str(root)}])
    registry = ChatRegistry(index=state_dir.load_index(), state=state_dir, history_buffer=config.history_buffer)
    srv = GatewayServer(config=config, state=state_dir, registry=registry, engine_factory=factory, version=__version__)
    await srv.serve(0)
    conn = await attach(srv)
    try:
        number = await new_chat(conn, folder)
        written = touch(root / "notes" / "page.md")
        frames = await run_turn(conn, number, factory.last, write_tool(written, "toolu_1"), tool_result("toolu_1", "ok"))
        created = [m for m in frames if isinstance(m, ArtifactCreated)]
        assert [(m.artifact.location, m.artifact.open) for m in created] == [(str(written), True)]
    finally:
        await conn.close()
        await srv.shutdown()
