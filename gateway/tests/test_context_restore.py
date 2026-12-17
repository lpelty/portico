"""v0.35.4 (PORT-143): a resumed session opens with its context reading, with no message sent."""

from __future__ import annotations

import asyncio
import json
from pathlib import Path
from typing import Any

import pytest

from portico_gateway.engine import ContextWindow, SDKEngine, context_reading, transcript_tokens
from portico_gateway.state import ChatRecord, Index, StateDir
from tests.test_sessions import start_server
from tests.test_turns import EngineFactory

TS = "2026-12-16T09:00:00Z"


def said(tokens: int, **more: Any) -> dict[str, Any]:
    usage = {"input_tokens": 2, "cache_creation_input_tokens": 8, "cache_read_input_tokens": tokens - 20, "output_tokens": 10}
    return {"type": "assistant", "message": {"model": "claude-fable-5-2", "usage": usage}, **more}


def summarized(tokens: int) -> dict[str, Any]:
    return {"type": "system", "subtype": "compact_boundary", "compactMetadata": {"trigger": "auto", "postTokens": tokens}}


def transcript(path: Path, *entries: dict[str, Any]) -> Path:
    path.write_text("".join(json.dumps(e) + "\n" for e in entries) + "not json \"usage\"\n")
    return path


@pytest.mark.parametrize(
    ("entries", "tokens"),
    [
        ([said(100), said(285_000), {"type": "user", "message": {"content": "hi"}}], 285_000),
        ([said(285_000), said(900, isSidechain=True)], 285_000),
        ([said(285_000), {"type": "assistant", "message": {"model": "<synthetic>", "usage": {"input_tokens": 0}}}], 285_000),
        ([said(968_000), summarized(32_499)], 32_499),
        ([said(968_000), summarized(32_499), said(40_000)], 40_000),
        ([said(968_000), {"type": "system", "subtype": "compact_boundary", "compactMetadata": {"trigger": "auto"}}], None),
        ([{"type": "user", "message": {"content": "hi"}}], None),
    ],
)
def test_the_tokens_a_transcript_ended_on(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, entries: list[dict[str, Any]], tokens: int | None
) -> None:
    path = transcript(tmp_path / "s.jsonl", *entries)
    monkeypatch.setattr("portico_gateway.engine._session_file", lambda *_: path)
    assert transcript_tokens("s", tmp_path) == tokens


def test_no_transcript_is_no_reading(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    assert transcript_tokens(None, tmp_path) is None
    monkeypatch.setattr("portico_gateway.engine._session_file", lambda *_: None)
    assert transcript_tokens("s", tmp_path) is None


def test_a_window_no_result_named_is_the_engines_own() -> None:
    answer = {"model": "m", "totalTokens": 160_000, "rawMaxTokens": 400_000, "autoCompactThreshold": 367_000, "isAutoCompactEnabled": True}
    assert context_reading(answer, {"other": 1_000_000})[:3] == (40.0, "m", 91.8)
    assert context_reading(answer, {"m": 1_000_000})[:3] == (16.0, "m", 36.7)


# --- the window, from an engine nothing is sent to ----------------------------------------


def fake_client(monkeypatch: pytest.MonkeyPatch, source: str, window: int) -> list[str]:
    seen: list[str] = []

    class Client:
        def __init__(self, options: Any) -> None:
            self.settings = json.loads(options.settings)
            assert self.settings["disableAllHooks"] is True
            assert options.model == "opus"

        async def connect(self) -> None:
            seen.append("connect")

        async def get_context_usage(self) -> dict[str, Any]:
            if self.settings.get("autoCompactEnabled") is False:
                seen.append("off")
                return {"model": "m", "rawMaxTokens": 1_000_000, "isAutoCompactEnabled": False, "autocompactSource": "auto"}
            return {
                "model": "m", "rawMaxTokens": window, "isAutoCompactEnabled": True,
                "autoCompactThreshold": window - 33_000, "autocompactSource": source,
            }

        async def query(self, *_: object) -> None:  # pragma: no cover - must not be called
            raise AssertionError("a message was sent")

        async def disconnect(self) -> None:
            seen.append("disconnect")

    monkeypatch.setattr("portico_gateway.engine.ClaudeSDKClient", Client)
    return seen


@pytest.mark.parametrize("source", ["settings", "model-default"])
async def test_a_summarizing_limit_is_seen_past(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, source: str) -> None:
    seen = fake_client(monkeypatch, source, 400_000)
    assert await SDKEngine.probe_context(tmp_path, [], model="opus") == ContextWindow("m", 1_000_000, 367_000)
    assert seen == ["connect", "disconnect", "connect", "off", "disconnect"]


# --- the gateway's start --------------------------------------------------------------------


class RestoringFactory(EngineFactory):
    def __init__(self, answer: ContextWindow | None = ContextWindow("m", 1_000_000, 367_000), error: Exception | None = None) -> None:
        super().__init__()
        self.answer, self.error = answer, error
        self.asked: list[Path] = []

    async def probe_context(self, folder: Path, setting_sources: list[str], **_: Any) -> ContextWindow | None:
        self.asked.append(folder)
        if self.error is not None:
            raise self.error
        return self.answer


def index(state_dir: StateDir, folder: Path, **two: Any) -> None:
    base: dict[str, Any] = {"folder": str(folder), "state": "idle", "created": TS}
    state_dir.save_index(Index(chats=[
        ChatRecord(chat=1, **base, session_id="one", context_percent=88.0),
        ChatRecord(chat=2, **{**base, "session_id": "two", "context_percent": 12.0, "context_whole": True, **two}),
        ChatRecord(chat=3, **base),
        ChatRecord(chat=4, **base, session_id="four", ended=TS),
        ChatRecord(chat=5, **base, session_id="five"),
    ], next_chat=6))


async def settled(srv: Any) -> None:
    if srv._restore_task is not None:
        await asyncio.wait_for(asyncio.gather(srv._restore_task, return_exceptions=True), 5)


async def test_a_session_without_a_reading_gets_one_at_start(
    state_dir: StateDir, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("portico_gateway.server.transcript_tokens", lambda sid, _: {"one": 285_000, "four": 1, "five": 50_000}.get(sid))
    index(state_dir, tmp_path)
    factory = RestoringFactory()
    srv = await start_server(state_dir, factory)
    try:
        await settled(srv)
        got = {c.chat: (c.context_percent, c.context_compact_percent) for c in srv.registry.summaries()}
        assert got[1] == (28.5, 36.7) and got[5] == (5.0, 36.7)
        assert got[2] == (12.0, None), "a reading it has is kept"
        assert got[3] == (None, None) and got.get(4, (None, None)) == (None, None)
        assert factory.asked == [tmp_path], "one read for the folder"
        saved = {c.chat: c for c in state_dir.load_index().chats}
        assert saved[1].context_percent == 28.5 and saved[1].context_whole
    finally:
        await srv.shutdown()


@pytest.mark.parametrize(("error", "said_why"), [(RuntimeError("broken"), "broken"), (TimeoutError(), "TimeoutError")])
async def test_a_failure_leaves_the_session_as_it_was(
    state_dir: StateDir, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture,
    error: Exception, said_why: str,
) -> None:
    monkeypatch.setattr("portico_gateway.server.transcript_tokens", lambda sid, _: 285_000 if sid else None)
    index(state_dir, tmp_path)
    factory = RestoringFactory(error=error)
    srv = await start_server(state_dir, factory)
    try:
        await settled(srv)
        assert factory.asked and srv.registry.get(1).context_percent is None
        assert any("context window" in r.message and r.message.endswith(said_why) for r in caplog.records)
    finally:
        await srv.shutdown()


@pytest.mark.parametrize("model_changed", [False, True])
async def test_what_changed_meanwhile_wins(
    state_dir: StateDir, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, model_changed: bool
) -> None:
    monkeypatch.setattr("portico_gateway.server.transcript_tokens", lambda sid, _: 285_000 if sid else None)
    index(state_dir, tmp_path)
    factory = RestoringFactory()
    started, gate = asyncio.Event(), asyncio.Event()
    answer = factory.probe_context

    async def held(*args: Any, **kwargs: Any) -> ContextWindow | None:
        started.set()
        await gate.wait()
        return await answer(*args, **kwargs)

    factory.probe_context = held  # type: ignore[method-assign]
    srv = await start_server(state_dir, factory)
    try:
        await asyncio.wait_for(started.wait(), 5)
        sent: list[Any] = []

        async def broadcast(frame: Any) -> None:
            sent.append(frame)

        monkeypatch.setattr(srv, "broadcast", broadcast)
        srv.registry.get(1).context_percent = 30.0
        if model_changed:
            srv.registry.record_model("other")
        gate.set()
        await settled(srv)
        assert factory.asked and srv.registry.get(1).context_percent == 30.0
        assert srv.registry.get(5).context_percent == (None if model_changed else 28.5)
        assert [(f.type, f.chat) for f in sent if f.type == "context.usage"] == ([] if model_changed else [("context.usage", 5)])
    finally:
        await srv.shutdown()


async def test_nothing_to_restore_starts_no_engine(state_dir: StateDir, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr("portico_gateway.server.transcript_tokens", lambda *_: None)
    index(state_dir, tmp_path)
    factory = RestoringFactory()
    srv = await start_server(state_dir, factory)
    try:
        await settled(srv)
        assert factory.asked == []
    finally:
        await srv.shutdown()
