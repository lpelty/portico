"""Task 4: engine abstraction, SDK adapter, event translation (no model)."""

from __future__ import annotations

import asyncio
import dataclasses
from pathlib import Path
from typing import Any

import pytest
from claude_agent_sdk import (
    AssistantMessage,
    PermissionResultAllow,
    PermissionResultDeny,
    PermissionUpdate,
    ResultMessage,
    StreamEvent,
    SystemMessage,
    TextBlock,
    ToolPermissionContext,
    ToolResultBlock,
    ToolUseBlock,
    UserMessage,
)

from portico_gateway import engine as engine_mod
from portico_gateway.cards import DECLINES
from portico_gateway.engine import (
    Engine,
    EngineCallbacks,
    QuestionDeclined,
    SDKEngine,
    build_can_use_tool,
    build_options,
    read_history,
    summarize_tool,
    to_permission_result,
    translate,
)
from portico_gateway.messages import (
    AgentFinished,
    TextDelta,
    ToolFinished,
    ToolStarted,
    TurnFinished,
    TurnStarted,
    WorkflowFinished,
    dump,
    parse_server,
)

from .conftest import AskPermission, AskQuestion, Block, FakeEngine, RecordingCallbacks, fake_result

FOLDER = "/Users/someone/projects/demo"


def _text_delta(text: str) -> StreamEvent:
    return StreamEvent(
        uuid="u1",
        session_id="s1",
        event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}},
    )


def _result(is_error: bool = False) -> ResultMessage:
    return ResultMessage(
        subtype="error_during_execution" if is_error else "success",
        duration_ms=10,
        duration_api_ms=8,
        is_error=is_error,
        num_turns=1,
        session_id="s1",
    )


# --- translate ----------------------------------------------------------------


def test_text_delta_translates() -> None:
    out = translate(_text_delta("Hello"), chat=3, turn=2)
    assert len(out) == 1
    delta = out[0]
    assert isinstance(delta, TextDelta)
    assert delta.chat == 3 and delta.turn == 2 and delta.text == "Hello"
    assert delta.seq is None  # the chat stamps seq, not the engine
    assert delta.ts
    assert parse_server(dump(delta)) == delta


def test_other_stream_events_are_ignored() -> None:
    start = StreamEvent(uuid="u", session_id="s", event={"type": "content_block_start", "index": 0})
    thinking = StreamEvent(
        uuid="u",
        session_id="s",
        event={"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "hm"}},
    )
    assert translate(start, chat=1, turn=1) == []
    assert translate(thinking, chat=1, turn=1) == []
    # A subagent's text never reaches the conversation.
    sub = _text_delta("inner")
    sub.parent_tool_use_id = "toolu_parent"
    assert translate(sub, chat=1, turn=1) == []


def test_tool_use_and_result_pair_translates_with_summary() -> None:
    use = AssistantMessage(
        content=[
            TextBlock(text="Reading the notes."),
            ToolUseBlock(id="toolu_01", name="Read", input={"file_path": f"{FOLDER}/notes.md"}),
        ],
        model="m",
    )
    started = translate(use, chat=1, turn=2)
    assert len(started) == 1  # TextBlock is already streamed as deltas
    s = started[0]
    assert isinstance(s, ToolStarted)
    assert s.chat == 1 and s.turn == 2
    assert s.tool_use_id == "toolu_01" and s.tool == "Read"
    assert s.summary == f"{FOLDER}/notes.md"
    assert s.input == {"file_path": f"{FOLDER}/notes.md"}

    result = UserMessage(
        content=[ToolResultBlock(tool_use_id="toolu_01", content="line one\nline two", is_error=None)]
    )
    finished = translate(result, chat=1, turn=2)
    assert len(finished) == 1
    f = finished[0]
    assert isinstance(f, ToolFinished)
    assert f.tool_use_id == "toolu_01" and f.ok is True
    assert f.summary == "line one"

    failed = UserMessage(content=[ToolResultBlock(tool_use_id="toolu_02", content="boom", is_error=True)])
    (f2,) = translate(failed, chat=1, turn=2)
    assert isinstance(f2, ToolFinished) and f2.ok is False and f2.summary == "boom"

    # A plain user prompt is not an event.
    assert translate(UserMessage(content="hi"), chat=1, turn=2) == []


def test_tool_result_list_content_summarises_first_text() -> None:
    msg = UserMessage(
        content=[
            ToolResultBlock(
                tool_use_id="toolu_03",
                content=[{"type": "text", "text": "x" * 200}, {"type": "text", "text": "ignored"}],
            )
        ]
    )
    (f,) = translate(msg, chat=1, turn=1)
    assert isinstance(f, ToolFinished)
    assert len(f.summary) <= 80


def test_result_message_translates_outcome() -> None:
    (done,) = translate(_result(False), chat=1, turn=4)
    assert isinstance(done, TurnFinished)
    assert done.chat == 1 and done.turn == 4 and done.outcome == "done"
    (err,) = translate(_result(True), chat=1, turn=4)
    assert isinstance(err, TurnFinished) and err.outcome == "error"


def test_system_messages_produce_nothing() -> None:
    assert translate(SystemMessage(subtype="init", data={"session_id": "s1"}), chat=1, turn=1) == []


def test_summarize_tool_rules() -> None:
    assert summarize_tool("Write", {"file_path": "/a/b.md", "content": "x"}) == "/a/b.md"
    assert summarize_tool("Edit", {"file_path": "/a/c.py"}) == "/a/c.py"
    assert summarize_tool("Read", {"file_path": "/a/d.txt"}) == "/a/d.txt"
    assert summarize_tool("Bash", {"command": "ls -la"}) == "ls -la"
    assert summarize_tool("Bash", {"command": "x" * 200}) == "x" * 80
    assert summarize_tool("Bash", {"command": "echo hi\nmore"}) == "echo hi"
    assert summarize_tool("WebSearch", {"query": "q"}) == "WebSearch"
    assert summarize_tool("Write", {}) == "Write"
    # v0.10: an agent's row names its work; a tool search names what it looks for.
    assert summarize_tool("Agent", {"description": "Summarize app.py", "prompt": "…"}) == "Summarize app.py"
    assert summarize_tool("Task", {"description": "Check quotes"}) == "Check quotes"
    assert summarize_tool("ToolSearch", {"query": "select:show_in_viewer"}) == "select:show_in_viewer"
    assert summarize_tool("Agent", {}) == "Agent"
    assert summarize_tool("Skill", {"skill": "session-close"}) == "session-close"


# --- permissions and questions -----------------------------------------------


def _ctx(suggestions: list[PermissionUpdate] | None = None, tool_use_id: str = "toolu_9") -> ToolPermissionContext:
    return ToolPermissionContext(suggestions=suggestions or [], tool_use_id=tool_use_id)


async def test_question_routes_to_on_question_and_returns_updated_input() -> None:
    cb = RecordingCallbacks(question_answers={"Which colour?": "Blue"})
    can_use_tool = build_can_use_tool(cb)
    questions = [
        {
            "question": "Which colour?",
            "header": "Colour",
            "options": [{"label": "Blue", "description": "b"}, {"label": "Red", "description": "r"}],
            "multiSelect": False,
        }
    ]
    result = await can_use_tool("AskUserQuestion", {"questions": questions}, _ctx())
    assert isinstance(result, PermissionResultAllow)
    assert result.updated_input == {"questions": questions, "answers": {"Which colour?": "Blue"}}
    assert result.updated_permissions is None
    assert cb.questions == [questions]
    assert cb.question_ids == ["toolu_9"]  # v0.16: the outcome is recorded by the tool row's id
    assert cb.permissions == []  # never treated as a permission


async def test_a_declined_question_denies_with_the_decline_message() -> None:
    class Declining(RecordingCallbacks):
        async def on_question(self, questions: list[dict[str, Any]], tool_use_id: str = "") -> dict[str, str | list[str]]:
            raise QuestionDeclined(DECLINES["replied"], declined="replied")

    result = await build_can_use_tool(Declining())("AskUserQuestion", {"questions": []}, _ctx())
    assert isinstance(result, PermissionResultDeny)
    assert result.message == "The person replied in the conversation instead."


async def test_permission_routes_to_on_permission_with_suggestions_as_dicts() -> None:
    cb = RecordingCallbacks(permission_decision="allow")
    can_use_tool = build_can_use_tool(cb)
    suggestion = PermissionUpdate(type="addRules", behavior="allow", destination="localSettings", rules=[])
    result = await can_use_tool("Bash", {"command": "ls"}, _ctx([suggestion], tool_use_id="toolu_42"))
    assert isinstance(result, PermissionResultAllow)
    assert result.updated_permissions is None and result.updated_input is None
    assert len(cb.permissions) == 1
    tool, inp, suggestions, tool_use_id = cb.permissions[0]
    assert tool == "Bash" and inp == {"command": "ls"} and tool_use_id == "toolu_42"
    assert suggestions == [suggestion.to_dict()]
    assert all(isinstance(s, dict) for s in suggestions)


async def test_always_returns_only_local_settings_suggestions() -> None:
    local = PermissionUpdate(type="addRules", behavior="allow", destination="localSettings", rules=[])
    user = PermissionUpdate(type="addRules", behavior="allow", destination="userSettings", rules=[])
    session = PermissionUpdate(type="addRules", behavior="allow", destination="session", rules=[])

    result = to_permission_result(("allow", "always"), [user, local, session])
    assert isinstance(result, PermissionResultAllow)
    assert result.updated_permissions == [local]

    # Through the closure too.
    cb = RecordingCallbacks(permission_decision=("allow", "always"))
    result2 = await build_can_use_tool(cb)("Edit", {"file_path": "/x"}, _ctx([user, local, session]))
    assert isinstance(result2, PermissionResultAllow) and result2.updated_permissions == [local]

    # No local suggestion: "always" still allows, with nothing to persist.
    result3 = to_permission_result(("allow", "always"), [user])
    assert isinstance(result3, PermissionResultAllow) and result3.updated_permissions == []


async def test_deny_carries_note() -> None:
    plain = to_permission_result("deny", [])
    assert isinstance(plain, PermissionResultDeny)
    assert plain.message == "denied by the user" and plain.interrupt is False

    noted = to_permission_result(("deny", "not that file"), [])
    assert isinstance(noted, PermissionResultDeny) and noted.message == "not that file"

    empty_note = to_permission_result(("deny", ""), [])
    assert empty_note.message == "denied by the user"

    cb = RecordingCallbacks(permission_decision=("deny", "ask first"))
    result = await build_can_use_tool(cb)("Bash", {"command": "rm -rf /"}, _ctx())
    assert isinstance(result, PermissionResultDeny) and result.message == "ask first"


def test_unknown_decision_is_refused() -> None:
    with pytest.raises(ValueError):
        to_permission_result("maybe", [])  # type: ignore[arg-type]


# --- options ------------------------------------------------------------------


def test_options_pin_the_sdk_facts(tmp_path: Path) -> None:
    cb = RecordingCallbacks()
    options = build_options(folder=tmp_path, resume="sess-1", setting_sources=["project"], callbacks=cb)
    assert str(options.cwd) == str(tmp_path)
    assert options.resume == "sess-1"
    assert options.setting_sources == ["project"]
    assert options.include_partial_messages is True
    assert options.verbatim_prompts is False  # slash text must keep dispatching
    assert options.can_use_tool is not None
    assert options.permission_mode == "default"  # asks unless the session's mode says otherwise
    auto = build_options(folder=tmp_path, resume=None, setting_sources=["project"], callbacks=cb, permission_mode="auto")
    assert auto.permission_mode == "auto" and auto.can_use_tool is not None  # escalations still ask
    hooks = options.hooks or {}
    matchers = hooks.get("PreToolUse") or []
    assert any(m.matcher == "AskUserQuestion" and m.hooks for m in matchers)


async def test_noop_hook_continues() -> None:
    out = await engine_mod.noop_hook({"hook_event_name": "PreToolUse"}, "toolu_1", {"signal": None})  # type: ignore[arg-type]
    assert out == {"continue_": True}


def test_sdk_engine_satisfies_the_protocol() -> None:
    eng = SDKEngine(chat=7)
    assert isinstance(eng, Engine)
    assert eng.session_id is None and eng.chat == 7 and eng.turn == 0
    assert isinstance(FakeEngine(), Engine)
    assert isinstance(RecordingCallbacks(), EngineCallbacks)


# --- the pump dying mid-turn --------------------------------------------------

_END = object()  # the stream ends, as it does when the CLI process exits


class _FakeSDKClient:
    """Stands in for ``ClaudeSDKClient``: ``query`` feeds ``script`` to ``receive_messages``.

    An item that is an exception is raised from the stream; ``_END`` ends it.
    """

    instances: list[_FakeSDKClient] = []
    next_server_info: dict[str, Any] | None = None

    def __init__(self, options: Any) -> None:
        self.options = options
        self.disconnected = False
        self.script: list[Any] = []
        self.modes: list[str] = []
        self.server_info: dict[str, Any] | None = _FakeSDKClient.next_server_info
        self._queue: asyncio.Queue[Any] = asyncio.Queue()
        _FakeSDKClient.instances.append(self)

    async def connect(self) -> None:
        self._queue.put_nowait(SystemMessage(subtype="init", data={"session_id": "sess-live"}))

    async def query(self, text: str) -> None:
        for item in self.script:
            self._queue.put_nowait(item)

    async def interrupt(self) -> None:
        pass

    async def set_permission_mode(self, mode: str) -> None:
        self.modes.append(mode)

    async def get_server_info(self) -> dict[str, Any] | None:
        return self.server_info

    async def disconnect(self) -> None:
        self.disconnected = True
        self._queue.put_nowait(_END)

    async def receive_messages(self) -> Any:
        while True:
            item = await self._queue.get()
            if item is _END:
                return
            if isinstance(item, BaseException):
                raise item
            yield item

    def push(self, item: Any) -> None:
        self._queue.put_nowait(item)


@pytest.fixture
def sdk_client(monkeypatch: pytest.MonkeyPatch) -> type[_FakeSDKClient]:
    _FakeSDKClient.instances.clear()
    monkeypatch.setattr(engine_mod, "ClaudeSDKClient", _FakeSDKClient)
    return _FakeSDKClient


async def _until(predicate: Any, timeout: float = 2.0) -> None:
    async with asyncio.timeout(timeout):
        while not predicate():
            await asyncio.sleep(0.01)


def _finished(cb: RecordingCallbacks) -> list[TurnFinished]:
    return [e for e in cb.events if isinstance(e, TurnFinished)]


async def _started_engine(tmp_path: Path, cb: RecordingCallbacks) -> tuple[SDKEngine, _FakeSDKClient]:
    eng = SDKEngine(chat=3)
    sid = await eng.start(tmp_path, None, ["project"], cb)
    assert sid == "sess-live"
    (client,) = _FakeSDKClient.instances
    return eng, client


async def test_permission_mode_goes_into_the_options_and_changes_live(tmp_path: Path, sdk_client: Any) -> None:
    cb = RecordingCallbacks()
    eng = SDKEngine(chat=3)
    eng.permission_mode = "auto"
    await eng.start(tmp_path, None, ["project"], cb)
    (client,) = _FakeSDKClient.instances
    assert client.options.permission_mode == "auto"
    await eng.set_permission_mode("default")
    assert client.modes == ["default"] and eng.permission_mode == "default"
    await eng.close()
    # Not running: remembered for the next start, nothing sent.
    await eng.set_permission_mode("acceptEdits")
    assert client.modes == ["default"] and eng.permission_mode == "acceptEdits"


async def test_pump_failure_mid_turn_reports_the_turn_as_error(tmp_path: Path, sdk_client: Any) -> None:
    # The CLI dies (the stream raises) after some text: the owner must hear the
    # turn end in error, or the chat sits at ``working`` forever.
    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    client.script = [_text_delta("partial "), RuntimeError("the CLI process exited")]
    await eng.send("go")
    await _until(lambda: _finished(cb))
    assert [type(e).__name__ for e in cb.events] == ["TextDelta", "TurnFinished"]
    (end,) = _finished(cb)
    assert end.chat == 3 and end.turn == 1 and end.outcome == "error"
    assert end.seq is None  # the chat stamps it, as with every engine event
    await eng.close()


async def test_pump_ending_mid_turn_reports_the_turn_as_error(tmp_path: Path, sdk_client: Any) -> None:
    # The stream ends without a result (the process went away quietly): same.
    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    client.script = [_text_delta("partial "), _END]
    await eng.send("go")
    await _until(lambda: _finished(cb))
    (end,) = _finished(cb)
    assert end.turn == 1 and end.outcome == "error"
    await eng.close()


async def test_pump_failure_after_the_turn_finished_adds_nothing(tmp_path: Path, sdk_client: Any) -> None:
    # The result already closed the turn; a failure after it is not a second finish.
    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    client.script = [_result(), RuntimeError("gone after the result")]
    await eng.send("go")
    await _until(lambda: eng._pump is not None and eng._pump.done())
    assert [e.outcome for e in _finished(cb)] == ["done"]
    await eng.close()


async def test_pump_failure_before_any_turn_adds_nothing(tmp_path: Path, sdk_client: Any) -> None:
    # No turn in flight: nothing to report, and the chat stays as it was.
    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    client.push(RuntimeError("died idle"))
    await _until(lambda: eng._pump is not None and eng._pump.done())
    assert cb.events == []
    await eng.close()


async def test_close_mid_turn_is_not_an_error(tmp_path: Path, sdk_client: Any) -> None:
    # The owner closing the engine (chat.stop) ended the turn itself; the
    # pump must not answer with an error finish on the way out.
    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    client.script = [_text_delta("working")]
    await eng.send("go")
    await _until(lambda: cb.events)
    await eng.close()
    assert client.disconnected
    assert _finished(cb) == []


# --- history ------------------------------------------------------------------


def test_read_history_wraps_the_sdk_reader(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    from claude_agent_sdk import SessionMessage

    calls: list[tuple[str, str | None]] = []

    def fake_reader(session_id: str, directory: str | None = None, **_: Any) -> list[SessionMessage]:
        calls.append((session_id, directory))
        return [
            SessionMessage(type="user", uuid="u1", session_id=session_id, message={"role": "user", "content": "hi"}),
            SessionMessage(
                type="assistant",
                uuid="u2",
                session_id=session_id,
                message={"role": "assistant", "content": [{"type": "text", "text": "hello"}]},
            ),
        ]

    monkeypatch.setattr(engine_mod, "get_session_messages", fake_reader)
    out = read_history("sess-1", tmp_path)
    assert calls == [("sess-1", str(tmp_path))]
    assert [m["type"] for m in out] == ["user", "assistant"]
    assert out[1]["message"]["content"][0]["text"] == "hello"
    assert all(isinstance(m, dict) for m in out)


def test_read_history_of_unknown_session_is_empty(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # Point the SDK at an empty config dir so nothing on this machine leaks in.
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "cfg"))
    assert read_history("00000000-0000-0000-0000-000000000000", tmp_path / "folder") == []


# --- FakeEngine ---------------------------------------------------------------


async def test_fake_engine_scripts_a_turn(tmp_path: Path) -> None:
    fake = FakeEngine(chat=2)
    cb = RecordingCallbacks()
    sid = await fake.start(tmp_path, None, ["project"], cb)
    assert sid == fake.session_id and sid
    fake.script(_text_delta("Hi "), _text_delta("there"), _result())
    await fake.send("hello")
    await fake.wait_idle()
    assert fake.turn == 1
    assert [type(e).__name__ for e in cb.events] == ["TextDelta", "TextDelta", "TurnFinished"]
    assert all(e.chat == 2 and e.turn == 1 for e in cb.events)
    assert fake.calls[:2] == [("start", (tmp_path, None, ["project"])), ("send", "hello")]


async def test_fake_engine_asks_permission_and_question_mid_turn(tmp_path: Path) -> None:
    fake = FakeEngine()
    cb = RecordingCallbacks(permission_decision="deny", question_answers={"Q?": ["A", "B"]})
    await fake.start(tmp_path, None, ["project"], cb)
    fake.script(
        AskPermission("Bash", {"command": "ls"}, suggestions=[{"type": "addRules", "destination": "localSettings"}]),
        AskQuestion([{"question": "Q?", "header": "H", "options": [], "multiSelect": True}]),
        _result(),
    )
    await fake.send("go")
    await fake.wait_idle()
    assert cb.permissions[0][0] == "Bash"
    assert fake.decisions == ["deny"]
    assert fake.answers == [{"Q?": ["A", "B"]}]
    assert [type(e).__name__ for e in cb.events] == ["TurnFinished"]


async def test_fake_engine_blocks_until_interrupted(tmp_path: Path) -> None:
    fake = FakeEngine()
    cb = RecordingCallbacks()
    await fake.start(tmp_path, None, ["project"], cb)
    fake.script(_text_delta("working"), Block())
    await fake.send("go")
    await fake.wait_blocked()
    assert [type(e).__name__ for e in cb.events] == ["TextDelta"]
    await fake.interrupt()
    await fake.wait_idle()
    assert ("interrupt", None) in fake.calls
    assert [type(e).__name__ for e in cb.events] == ["TextDelta", "TurnFinished"]
    await fake.close()
    assert fake.closed


# --- v0.2: compaction hook and context usage -------------------------------------


def test_build_options_registers_a_pre_compact_hook(tmp_path: Path) -> None:
    cb = RecordingCallbacks()
    options = build_options(folder=tmp_path, resume=None, setting_sources=["project"], callbacks=cb)
    matchers = (options.hooks or {}).get("PreCompact") or []
    assert matchers and matchers[0].hooks


async def test_pre_compact_hook_reports_the_trigger_and_continues(tmp_path: Path) -> None:
    cb = RecordingCallbacks()
    options = build_options(folder=tmp_path, resume=None, setting_sources=["project"], callbacks=cb)
    hook = (options.hooks or {})["PreCompact"][0].hooks[0]
    out = await hook({"hook_event_name": "PreCompact", "trigger": "manual", "custom_instructions": None}, None, {"signal": None})  # type: ignore[arg-type]
    assert out == {"continue_": True}
    out = await hook({"hook_event_name": "PreCompact", "trigger": "auto", "custom_instructions": None}, None, {"signal": None})  # type: ignore[arg-type]
    assert cb.compactions == ["manual", "auto"]


async def test_pre_compact_hook_never_blocks_compaction_when_reporting_fails(tmp_path: Path) -> None:
    class Failing(RecordingCallbacks):
        async def on_compacted(self, trigger: str) -> None:
            raise RuntimeError("app gone")

    options = build_options(folder=tmp_path, resume=None, setting_sources=["project"], callbacks=Failing())
    hook = (options.hooks or {})["PreCompact"][0].hooks[0]
    out = await hook({"hook_event_name": "PreCompact", "trigger": "auto", "custom_instructions": None}, None, {"signal": None})  # type: ignore[arg-type]
    assert out == {"continue_": True}


def a_result(model_usage: dict | None = None, usage: dict | None = None) -> ResultMessage:
    return dataclasses.replace(fake_result(), model_usage=model_usage, usage=usage)


async def test_sdk_engine_context_usage_is_of_the_models_whole_window() -> None:
    """v0.35: as measured on Claude Code 2.1.310 with ``autoCompactWindow`` 400000: the engine's own
    percentage and ``maxTokens`` are of that setting; the window is in the turn's result."""
    answer = {
        "percentage": 88, "model": "claude-opus-5-5[1m]", "totalTokens": 352_000, "maxTokens": 400_000,
        "rawMaxTokens": 400_000, "autoCompactThreshold": 367_000, "isAutoCompactEnabled": True,
    }

    class Client:
        async def get_context_usage(self) -> dict:
            return answer

    engine = SDKEngine()
    assert await engine.context_usage() is None, "no client yet: unavailable"
    engine._client = Client()  # type: ignore[assignment]
    unknown = await engine.context_usage()
    assert unknown == (88.0, "claude-opus-5-5[1m]", 91.8, 352_000, True), "no result yet: the engine's own window"

    engine._note_result(a_result({
        "claude-haiku-5-5": {"contextWindow": 200_000},
        "claude-opus-5-5[1m]": {"contextWindow": 1_000_000, "canonicalModel": "claude-opus-5-5"},
        "claude-opus-5-5": {"contextWindow": 200_000, "canonicalModel": "claude-opus-5-5"},
    }))
    assert await engine.context_usage() == (35.2, "claude-opus-5-5[1m]", 36.7, 352_000, True)
    answer.update(isAutoCompactEnabled=False, autoCompactThreshold=None)
    assert await engine.context_usage() == (35.2, "claude-opus-5-5[1m]", None, 352_000, False), "off: no mark"
    answer.update(totalTokens=1_200_000)
    assert (await engine.context_usage()).percent == 100.0  # type: ignore[union-attr]
    answer.update(model="another-model")
    answer.update(totalTokens=100_000)
    assert (await engine.context_usage()).percent == 25.0, "never another model's window"  # type: ignore[union-attr]


def test_the_cache_lifetime_is_the_last_one_written() -> None:
    engine = SDKEngine()
    assert engine.one_hour_cache is False
    engine._note_result(a_result(usage={"cache_creation": {"ephemeral_1h_input_tokens": 900, "ephemeral_5m_input_tokens": 0}}))
    assert engine.one_hour_cache is True
    engine._note_result(a_result(usage={"cache_creation": {"ephemeral_1h_input_tokens": 0, "ephemeral_5m_input_tokens": 0}}))
    assert engine.one_hour_cache is True, "a turn that wrote nothing says nothing"
    engine._note_result(a_result(usage=None))
    assert engine.one_hour_cache is True
    engine._note_result(a_result(usage={"cache_creation": {"ephemeral_1h_input_tokens": 0, "ephemeral_5m_input_tokens": 5}}))
    assert engine.one_hour_cache is False


def test_a_result_auto_mode_blocked_is_labelled_blocked() -> None:
    text = "Permission for this action was denied by the Claude Code auto mode classifier. Reason: [no]"
    blocked = UserMessage(
        content=[ToolResultBlock(tool_use_id="t1", content=[{"type": "text", "text": text}], is_error=True)]
    )
    (event,) = translate(blocked, chat=1, turn=1)
    assert isinstance(event, ToolFinished) and event.permission == "blocked" and not event.ok
    # Any other failure, or the same words in a successful result, is not a block.
    failed = UserMessage(content=[ToolResultBlock(tool_use_id="t2", content="exit 1", is_error=True)])
    quoted = UserMessage(content=[ToolResultBlock(tool_use_id="t3", content=text, is_error=False)])
    assert [e.permission for e in translate(failed, 1, 1) + translate(quoted, 1, 1)] == [None, None]  # type: ignore[union-attr]


async def test_slash_commands_come_from_initialize_and_the_init_message(tmp_path: Path, sdk_client: Any) -> None:
    _FakeSDKClient.next_server_info = {"commands": [{"name": "review", "description": ""}, {"name": "/compact"}]}
    try:
        cb = RecordingCallbacks()
        eng = SDKEngine(chat=3)
        assert eng.slash_commands() is None
        await eng.start(tmp_path, None, ["project"], cb)
        assert eng.slash_commands() == {"review", "compact"}
        (client,) = _FakeSDKClient.instances
        client.push(SystemMessage(subtype="init", data={"session_id": "sess-live", "slash_commands": ["context", "plug:do"]}))
        await _until(lambda: "plug:do" in (eng.slash_commands() or set()))
        assert eng.slash_commands() == {"review", "compact", "context", "plug:do"}
        await eng.close()
    finally:
        _FakeSDKClient.next_server_info = None


# --- a turn nobody sent (v0.10) -------------------------------------------------------


async def test_the_engine_speaking_after_its_turn_begins_a_turn_of_its_own(tmp_path: Path, sdk_client: Any) -> None:
    # The recorded workflow: its turn ends, the workflow finishes in the
    # background, and the CLI answers with a fresh init, text and a second result.
    from .test_agents import recorded

    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    assert eng.turn == 0 and not [e for e in cb.events if isinstance(e, TurnStarted)], "the init at connect begins nothing"
    messages = recorded("workflow")
    client.script = [*messages[:-1], _text_delta("Done."), messages[-1]]
    await eng.send("run it")
    await _until(lambda: len(_finished(cb)) == 2)
    starts = [e for e in cb.events if isinstance(e, TurnStarted)]
    assert [s.turn for s in starts] == [2]
    assert [(f.turn, f.outcome) for f in _finished(cb)] == [(1, "done"), (2, "done")]
    began = cb.events.index(starts[0])
    assert cb.events.index(next(e for e in cb.events if isinstance(e, WorkflowFinished))) < began
    assert [(d.turn, d.text) for d in cb.events[began:] if isinstance(d, TextDelta)] == [(2, "Done.")]
    assert eng.turn == 2
    await eng.close()


async def test_the_owner_may_renumber_a_turn_nobody_sent(tmp_path: Path, sdk_client: Any) -> None:
    class Renumbering(RecordingCallbacks):
        async def on_event(self, event: Any) -> None:
            if isinstance(event, TurnStarted):
                eng.turn = 5
            await super().on_event(event)

    cb = Renumbering()
    eng, client = await _started_engine(tmp_path, cb)
    client.script = [_result()]
    await eng.send("go")
    await _until(lambda: len(_finished(cb)) == 1)
    client.push(_text_delta("Later."))
    client.push(_result())
    await _until(lambda: len(_finished(cb)) == 2)
    assert [(d.turn, d.text) for d in cb.events if isinstance(d, TextDelta)] == [(5, "Later.")]
    assert [f.turn for f in _finished(cb)] == [1, 5]
    await eng.close()


async def test_pump_ending_ends_the_open_background_work_before_the_turn(tmp_path: Path, sdk_client: Any) -> None:
    from .test_agents import recorded

    cb = RecordingCallbacks()
    eng, client = await _started_engine(tmp_path, cb)
    messages = recorded("workflow")
    first_result = next(i for i, m in enumerate(messages) if isinstance(m, ResultMessage))
    client.script = [*messages[: first_result + 1], _END]
    await eng.send("run it")
    await _until(lambda: eng._pump is not None and eng._pump.done())
    ended = [e for e in cb.events if isinstance(e, (WorkflowFinished, AgentFinished))]
    assert [w.outcome for w in ended if isinstance(w, WorkflowFinished)] == ["stopped"]
    assert ended and all(e.outcome == "stopped" for e in ended)
    assert [f.outcome for f in _finished(cb)] == ["done"], "the turn had ended: nothing more for it"
    await eng.close()
    assert [e for e in cb.events if isinstance(e, (WorkflowFinished, AgentFinished))] == ended, "closing adds nothing"


async def test_work_lost_with_the_engine_is_marked_as_the_engine_going_away(tmp_path: Path, sdk_client: Any) -> None:
    """v0.37 (PORT-176): while the lost work's ends are reported the tracker says the engine went away; a close does not."""
    from .test_agents import recorded

    class Marking(RecordingCallbacks):
        engine: Any = None
        lost: list[bool] = []

        async def on_event(self, event: Any) -> None:
            await super().on_event(event)
            if isinstance(event, (WorkflowFinished, AgentFinished)) and event.outcome == "stopped":
                self.lost.append(self.engine.agents.engine_lost)

    cb = Marking()
    cb.lost = []
    eng, client = await _started_engine(tmp_path, cb)
    cb.engine = eng
    messages = recorded("workflow")
    first_result = next(i for i, m in enumerate(messages) if isinstance(m, ResultMessage))
    client.script = [*messages[: first_result + 1], _END]
    await eng.send("run it")
    await _until(lambda: eng._pump is not None and eng._pump.done())
    assert cb.lost and all(cb.lost), "every end reported for the lost engine carries the mark"
    assert eng.agents.engine_lost is False, "and the mark is taken off again"
    await eng.close()


def test_build_options_lifts_the_cli_buffer_for_image_results(tmp_path: Path) -> None:
    cb = RecordingCallbacks()
    options = build_options(folder=tmp_path, resume=None, setting_sources=["project"], callbacks=cb)
    assert options.max_buffer_size is not None
    assert options.max_buffer_size >= 32 * 2**20


# --- v0.25: the error detail rides on turn.finished, privately -----------------------


async def test_turn_finished_keeps_the_detail_privately() -> None:
    from claude_agent_sdk import AssistantMessage

    from .conftest import fake_result

    engine = FakeEngine(chat=1)
    callbacks = RecordingCallbacks()
    await engine.start(Path("/tmp"), None, ["project"], callbacks)
    engine.script(
        AssistantMessage(content=[], model="m", error="authentication_failed"),
        fake_result(is_error=True, errors=["cloud_credential_error"]),
    )
    await engine.send("hi")
    await engine.wait_idle()
    finished = [e for e in callbacks.events if isinstance(e, TurnFinished)][-1]
    assert finished.outcome == "error"
    assert finished.error_detail == ["authentication_failed", "cloud_credential_error"]
    assert "error_detail" not in finished.model_dump(mode="json")
    assert "_error_detail" not in finished.model_dump_json()
    # A copy (as the server stamps one) keeps it.
    assert finished.model_copy(update={"seq": 4}).error_detail == ["authentication_failed", "cloud_credential_error"]


def test_turn_errors_start_afresh_after_a_turn() -> None:
    from portico_gateway.engine import TurnErrors

    from .conftest import fake_result

    errors = TurnErrors()
    errors.note(fake_result(is_error=True, errors=["cloud_credential_error"]))
    first = errors.attach(TurnFinished(ts="t", chat=1, turn=1, outcome="error"))
    second = errors.attach(TurnFinished(ts="t", chat=1, turn=2, outcome="error"))
    assert first.error_detail == ["cloud_credential_error"] and second.error_detail == []


# --- v0.36.2 (PORT-164): a message a hook blocked is a turn that failed ---------

BLOCKED_WORDS = "This session was not logged: the sign-in has expired."


def _blocked_by_hook(reason: str = BLOCKED_WORDS) -> SystemMessage:
    """What the engine sends when a UserPromptSubmit hook blocks the message (probed 2026-12-28)."""
    return SystemMessage(
        subtype="informational",
        data={
            "type": "system",
            "subtype": "informational",
            "content": f"UserPromptSubmit operation blocked by hook:\n{reason}\n\nOriginal prompt: /log",
            "level": "warning",
            "prevent_continuation": True,
            "prompt_submit_outcome": {"kind": "blocked_by_hook", "prompt_kept": False, "reason": reason},
        },
    )


def test_a_message_a_hook_blocked_finishes_as_an_error_with_the_hooks_words() -> None:
    from portico_gateway.engine import TurnErrors

    from .conftest import fake_result

    errors = TurnErrors()
    errors.note(_blocked_by_hook())
    errors.note(fake_result())  # the engine calls a blocked message a success
    finished = errors.attach(TurnFinished(ts="t", chat=1, turn=1, outcome="done"))
    assert isinstance(finished, TurnFinished)
    assert finished.outcome == "error" and finished.blocked == BLOCKED_WORDS
    assert finished.model_copy(update={"seq": 4}).blocked == BLOCKED_WORDS, "kept through the server's copy"
    assert "blocked" not in finished.model_dump(), "never sent as a field"
    after = errors.attach(TurnFinished(ts="t", chat=1, turn=2, outcome="done"))
    assert after.outcome == "done" and after.blocked is None, "the next turn starts afresh"


def test_an_ordinary_system_message_blocks_nothing() -> None:
    from portico_gateway.engine import TurnErrors

    errors = TurnErrors()
    errors.note(SystemMessage(subtype="informational", data={"content": "a note", "level": "info"}))
    errors.note(SystemMessage(subtype="informational", data={"prompt_submit_outcome": {"kind": "submitted"}}))
    finished = errors.attach(TurnFinished(ts="t", chat=1, turn=1, outcome="done"))
    assert finished.outcome == "done" and finished.blocked is None


def test_a_hook_that_blocks_without_words_still_fails_the_turn() -> None:
    from portico_gateway.engine import TurnErrors

    errors = TurnErrors()
    errors.note(SystemMessage(subtype="informational", data={"prompt_submit_outcome": {"kind": "blocked_by_hook"}}))
    finished = errors.attach(TurnFinished(ts="t", chat=1, turn=1, outcome="done"))
    assert finished.outcome == "error" and finished.blocked == ""
