"""v0.36 (PORT-144): the Board's task list. Every rule that moves a card, with no engine and no socket."""

from __future__ import annotations

from pathlib import Path

from portico_gateway.board import Board, row


def test_a_task_keeps_its_threads_number_after_the_thread_is_gone_and_across_a_restart(tmp_path: Path) -> None:
    b = board(tmp_path)
    threads = {4: 1}
    b.thread_of = threads.get
    b.started(4, 1, "a1", "Draft the email", "agent", ts=T0)
    b.started(2, 1, "a2", "Read the notes", "agent", ts=T0)
    b.workflow_started(4, 2, "w1", "Review", ts=T0)
    threads.clear()  # the thread closed; its number is free again
    b.finished(4, "a1", "done", ts=T1)
    assert {t.id: t.thread for t in b.tasks()} == {"4:t:1": 1, "2:t:1": None, "4:w:w1": 1}
    again = board(tmp_path)
    again.load(now=T2)
    assert {t.id: row(t).thread for t in again.tasks()} == {"4:t:1": 1, "2:t:1": None, "4:w:w1": 1}


T0 = "2026-12-23T10:00:00Z"
T1 = "2026-12-23T10:05:00Z"
T2 = "2026-12-23T10:09:00Z"


def board(tmp_path: Path | None = None) -> Board:
    return Board(tmp_path / "board.json" if tmp_path else None)


def only(b: Board):
    tasks = b.tasks()
    assert len(tasks) == 1, [t.id for t in tasks]
    return tasks[0]


# --- what a task is (rule 8) ---------------------------------------------------


def test_subagents_of_one_turn_are_one_task_named_by_the_first_brief() -> None:
    b = board()
    b.started(1, 3, "a1", "Compare pricing pages", "agent", ts=T0, agent_type="general-purpose")
    b.started(1, 3, "a2", "Read the changelog", "agent", ts=T0)
    b.started(1, 3, "s1", "npm run build", "shell", ts=T0)
    task = only(b)
    assert task.name == "Compare pricing pages"
    assert task.chat == 1 and task.state == "working"
    assert [a.id for a in task.agents.values()] == ["a1", "a2", "s1"]
    assert task.counts() == {"working": 3}


def test_another_turn_and_another_conversation_are_other_tasks() -> None:
    b = board()
    b.started(1, 3, "a1", "First", "agent", ts=T0)
    b.started(1, 4, "a2", "Second", "agent", ts=T0)
    b.started(2, 3, "a3", "Third", "agent", ts=T0)
    assert sorted(t.name for t in b.tasks()) == ["First", "Second", "Third"]


def test_a_workflow_is_one_task_named_for_it_and_holds_its_agents() -> None:
    b = board()
    b.workflow_started(1, 2, "w1", "review-changes", ts=T0)
    b.started(1, 2, "w1.0", "review:bugs", "workflow", ts=T0, workflow_id="w1")
    b.started(1, 2, "a9", "Unrelated helper", "agent", ts=T0)
    names = {t.name: t for t in b.tasks()}
    assert set(names) == {"review-changes", "Unrelated helper"}
    assert list(names["review-changes"].agents) == ["w1.0"]


def test_a_workflow_is_working_until_it_ends_and_its_end_ends_its_agents() -> None:
    b = board()
    b.workflow_started(1, 2, "w1", "review-changes", ts=T0)
    assert only(b).state == "working"  # before any agent of it is heard of
    b.started(1, 2, "w1.0", "review:bugs", "workflow", ts=T0, workflow_id="w1")
    b.finished(1, "w1.0", "done", ts=T1)
    assert only(b).state == "working"  # the workflow itself is still open
    b.started(1, 2, "w1.1", "verify:bugs", "workflow", ts=T1, workflow_id="w1")
    b.workflow_finished(1, "w1", "failed", ts=T2)
    task = only(b)
    assert (task.state, task.outcome, task.ended) == ("finished", "failed", T2)
    assert task.agents["w1.1"].state == "failed" and task.agents["w1.0"].state == "done"


def test_stopping_a_workflow_is_the_persons_stop_for_its_agents() -> None:
    b = board()
    b.workflow_started(1, 2, "w1", "review-changes", ts=T0)
    b.started(1, 2, "w1.0", "review:bugs", "workflow", ts=T0, workflow_id="w1")
    b.stop_requested(1, ["w1"])
    b.finished(1, "w1.0", "stopped", ts=T1)
    b.workflow_finished(1, "w1", "stopped", ts=T1)
    task = only(b)
    assert task.agents["w1.0"].state == "stopped" and task.outcome == "stopped"


def test_a_command_a_subagent_started_joins_that_subagents_task_even_in_a_later_turn() -> None:
    b = board()
    b.started(1, 3, "a1", "sleeper", "agent", ts=T0)
    b.started(1, 5, "s1", "sleep 90", "shell", ts=T1, parent="a1")
    task = only(b)
    assert task.agents["s1"].parent == "a1"


# --- states are observed (rules 35 to 39) -------------------------------------


def test_a_task_is_finished_only_when_its_last_agent_returns() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.started(1, 3, "a2", "Two", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    assert only(b).state == "working"
    b.finished(1, "a2", "done", ts=T2)
    task = only(b)
    assert (task.state, task.outcome, task.ended) == ("finished", "done", T2)


def test_an_agent_that_returns_while_its_own_command_runs_leaves_the_task_working() -> None:
    # Seen on a real engine 2026-12-23: the subagent reports completed, its command still runs, then it resumes.
    b = board()
    b.started(1, 3, "a1", "sleeper B", "agent", ts=T0)
    b.started(1, 3, "s1", "sleep 45", "shell", ts=T0, parent="a1")
    b.finished(1, "a1", "done", ts=T1)
    assert only(b).state == "working"
    b.finished(1, "s1", "done", ts=T1)
    assert only(b).state == "finished"
    b.started(1, 4, "a1", "sleeper B", "agent", ts=T2)  # resumed: the same agent, a new run
    task = only(b)
    assert task.state == "working" and task.ended is None
    assert len(task.agents) == 2


def test_failed_wins_and_carries_a_few_words() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.started(1, 3, "a2", "Two", "agent", ts=T0)
    b.finished(1, "a1", "failed", ts=T1, summary="Ran out of turns\nmore detail")
    b.finished(1, "a2", "done", ts=T2)
    task = only(b)
    assert task.outcome == "failed" and task.line == "Ran out of turns"
    assert task.agents["a1"].state == "failed"


def test_stopped_by_the_person_is_not_ended_and_covers_what_the_stopped_agent_owned() -> None:
    b = board()
    b.started(1, 3, "a1", "sleeper A", "agent", ts=T0)
    b.started(1, 3, "s1", "sleep 90", "shell", ts=T0, parent="a1")
    b.started(1, 3, "a2", "sleeper B", "agent", ts=T0)
    b.stop_requested(1, ["a1"])
    b.finished(1, "a1", "stopped", ts=T1)
    b.finished(1, "s1", "stopped", ts=T1)
    task = only(b)
    assert task.agents["a1"].state == "stopped" and task.agents["s1"].state == "stopped"
    assert task.state == "working"  # B goes on
    b.finished(1, "a2", "stopped", ts=T2)  # nobody asked for this one: the engine's own doing
    task = only(b)
    assert task.agents["a2"].state == "ended"
    assert task.outcome == "stopped"  # the person's stop is the task's mark; ended is on its row


def test_an_engine_that_goes_away_ends_its_work_and_never_says_stopped_by_you() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.started(2, 1, "a2", "Other conversation", "agent", ts=T0)
    b.closing(1, "ended")
    b.finished(1, "a1", "stopped", ts=T1)
    b.closed(1)
    by = {t.chat: t for t in b.tasks()}
    assert (by[1].state, by[1].outcome) == ("finished", "ended")
    assert by[2].state == "working"


def test_closing_a_thread_shows_its_work_as_stopped_by_the_person() -> None:
    b = board()
    b.started(2, 1, "a1", "Thread work", "agent", ts=T0)
    b.closing(2, "stopped")
    b.finished(2, "a1", "stopped", ts=T1)
    b.closed(2)
    assert only(b).outcome == "stopped"


def test_a_late_or_unknown_frame_changes_nothing() -> None:
    b = board()
    b.finished(1, "nobody", "done", ts=T1)
    b.progress(1, "nobody", "Reading")
    assert b.tasks() == []
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    b.finished(1, "a1", "failed", ts=T2)  # the first end stands
    assert only(b).outcome == "done"


# --- needs you (rule 37) ------------------------------------------------------


def test_any_agent_that_asks_puts_the_whole_task_in_needs_you_and_the_answer_returns_it() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.started(1, 3, "a2", "Two", "agent", ts=T0)
    assert b.asked(1, "card-1", "Wants your OK to send", "a2", ts=T1)
    task = only(b)
    assert task.state == "needs_you" and task.line == "Wants your OK to send"
    assert task.agents["a2"].state == "needs_you" and task.agents["a1"].state == "working"
    assert task.counts() == {"needs_you": 1, "working": 1}
    b.answered(1, "card-1")
    task = only(b)
    assert task.state == "working" and task.agents["a2"].state == "working"


def test_a_question_from_the_conversation_itself_is_not_the_boards() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    assert not b.asked(1, "card-1", "Allow Bash?", None, ts=T1)
    assert not b.asked(1, "card-2", "Allow Bash?", "not-on-the-board", ts=T1)
    assert only(b).state == "working"


def test_an_ask_goes_with_its_agent_when_the_agent_ends() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.asked(1, "card-1", "Allow?", "a1", ts=T1)
    b.finished(1, "a1", "stopped", ts=T2)
    assert only(b).state == "finished"


# --- words are labels ---------------------------------------------------------


def test_the_line_is_the_latest_step_and_the_models_are_those_named() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.started(1, 3, "a2", "Two", "agent", ts=T0)
    assert only(b).line == "One"
    b.progress(1, "a1", "Reading alpha.md")
    b.progress(1, "a2", "Grep TODO")
    b.model(1, "a1", "claude-haiku-5-5")
    b.model(1, "a2", "claude-haiku-5-5")
    task = only(b)
    assert task.line == "Grep TODO"
    assert task.agents["a1"].model == "claude-haiku-5-5" and task.models() == ["claude-haiku-5-5"]
    b.finished(1, "a2", "done", ts=T1)
    assert only(b).line == "Reading alpha.md"


# --- finished stays until Main closes; a restart (rules 38, 40) ----------------


def test_finished_clears_all_at_once_and_running_work_stays() -> None:
    b = board()
    b.started(1, 3, "a1", "Done one", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    b.started(2, 1, "a2", "Thread's, finished", "agent", ts=T0)
    b.finished(2, "a2", "failed", ts=T1)
    b.started(2, 2, "a3", "Thread's, running", "agent", ts=T0)
    gone = b.clear_finished()
    assert len(gone) == 2 and b.take_gone() == gone and b.take_gone() == []
    assert [t.name for t in b.tasks()] == ["Thread's, running"]


def test_after_a_restart_nothing_is_working_and_finished_is_kept(tmp_path: Path) -> None:
    b = board(tmp_path)
    b.started(1, 3, "a1", "Was running", "agent", ts=T0)
    b.asked(1, "card-1", "Allow?", "a1", ts=T0)
    b.started(1, 4, "a2", "Was done", "agent", ts=T0)
    b.finished(1, "a2", "done", ts=T1)
    again = board(tmp_path)
    again.load(now=T2)
    by = {t.name: t for t in again.tasks()}
    assert (by["Was running"].state, by["Was running"].outcome, by["Was running"].ended) == ("finished", "ended", T2)
    assert (by["Was done"].outcome, by["Was done"].ended) == ("done", T1)
    third = board(tmp_path)  # the restart's ends were written back: a later start does not move them
    third.load(now="2026-12-24T00:00:00Z")
    assert {t.name: t.ended for t in third.tasks()}["Was running"] == T2


def test_a_cleared_task_is_gone_after_a_restart_too(tmp_path: Path) -> None:
    b = board(tmp_path)
    b.started(1, 3, "a1", "Done", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    b.clear_finished()
    again = board(tmp_path)
    again.load(now=T2)
    assert again.tasks() == []


def test_a_file_that_cannot_be_read_is_an_empty_board(tmp_path: Path) -> None:
    (tmp_path / "board.json").write_text("{not json")
    b = board(tmp_path)
    b.load(now=T0)
    assert b.tasks() == []


# --- changes as they happen ---------------------------------------------------


def test_dirty_names_each_changed_task_once_and_empties() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.progress(1, "a1", "Reading")
    b.started(2, 1, "a2", "Two", "agent", ts=T0)
    assert sorted(t.name for t in b.take_dirty()) == ["One", "Two"]
    assert b.take_dirty() == []
    b.progress(1, "a1", "Reading")  # the same words: nothing to send
    assert b.take_dirty() == []


def test_three_hundred_agents_across_twenty_tasks() -> None:
    b = board()
    for n in range(300):
        b.started(1 + n % 2, n // 2 % 10, f"a{n}", f"Agent {n}", "agent", ts=T0)
    tasks = b.tasks()
    assert len(tasks) == 20 and sum(len(t.agents) for t in tasks) == 300
    for n in range(300):
        b.finished(1 + n % 2, f"a{n}", "done", ts=T1)
    assert all(t.state == "finished" for t in b.tasks())


# --- BoardFeed: the gateway's own events are the only source --------------------

from portico_gateway.board import BoardFeed, row, stop_targets  # noqa: E402
from portico_gateway.messages import (  # noqa: E402
    AgentFinished, AgentProgress, AgentStarted, CardAnswered, CardAsk, CardCancel, Permission, ToolStarted,
    WorkflowFinished, WorkflowStarted,
)


class Details:
    def __init__(self, **known: tuple[str | None, str | None]) -> None:
        self.known = known

    def detail(self, agent_id: str) -> tuple[str | None, str | None]:
        return self.known.get(agent_id, (None, None))


def card(id: str, call: str) -> CardAsk:
    return CardAsk(ts=T1, chat=1, id=id, kind="permission", title="Allow Bash: curl", tool_use_id=call,
                   permission=Permission(tool="Bash", summary="curl", input={}))


def call(agent: str, call_id: str) -> ToolStarted:
    return ToolStarted(ts=T1, chat=1, turn=3, tool_use_id=call_id, tool="Bash", summary="curl", agent_id=agent)


def test_the_feed_builds_a_task_from_agent_frames_with_model_and_parent() -> None:
    feed = BoardFeed(Board())
    details = Details(a1=("claude-haiku-5-5", None), s1=(None, "a1"))
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=3, id="a1", tool_use_id="t1", description="Pricing", kind="Explore"), details)
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=4, id="s1", tool_use_id="t2", description="curl", kind="agent", task="shell", background=True), details)
    feed.observe(1, AgentProgress(ts=T0, chat=1, id="a1", step="Bash curl", steps=1), details)
    task = only(feed.board)
    wire = row(task)
    assert [(a.id, a.kind, a.agent_type, a.model, a.parent, a.can_stop) for a in wire.agents] == [
        ("a1", "agent", "Explore", "claude-haiku-5-5", None, True),
        ("s1", "shell", None, None, "a1", True),
    ]
    assert (wire.state, wire.line, wire.counts) == ("working", "Bash curl", {"working": 2})
    feed.observe(1, AgentFinished(ts=T1, chat=1, id="s1", outcome="done"), details)
    feed.observe(1, AgentFinished(ts=T2, chat=1, id="a1", outcome="failed", summary="Ran out of turns"), details)
    wire = row(only(feed.board), owner_closed=True)
    assert (wire.state, wire.outcome, wire.line, wire.ended, wire.owner_closed) == ("finished", "failed", "Ran out of turns", T2, True)
    assert not any(a.can_stop for a in wire.agents)


def test_a_card_is_the_agents_whose_tool_call_it_is_whichever_comes_first() -> None:
    for order in ("call first", "card first"):
        feed = BoardFeed(Board())
        feed.observe(1, AgentStarted(ts=T0, chat=1, turn=3, id="a1", tool_use_id="t1", description="Pricing", kind="agent"))
        events = [call("a1", "toolu_9"), card("card-1", "toolu_9")]
        for event in events if order == "call first" else reversed(events):
            feed.observe(1, event)
        task = only(feed.board)
        assert task.state == "needs_you" and row(task).asks == ["card-1"], order
        feed.observe(1, CardAnswered(ts=T2, chat=1, id="card-1"))
        assert only(feed.board).state == "working", order


def test_the_conversations_own_card_never_reaches_the_board_even_if_its_call_shows_up_cancelled() -> None:
    feed = BoardFeed(Board())
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=3, id="a1", tool_use_id="t1", description="Pricing", kind="agent"))
    feed.observe(1, card("card-1", "toolu_main"))
    assert only(feed.board).state == "working"
    feed.observe(1, CardCancel(ts=T1, chat=1, id="card-1", reason="turn stopped"))
    feed.observe(1, call("a1", "toolu_main"))  # late: the card is gone, nothing is asked
    assert only(feed.board).state == "working"


def test_the_feed_follows_a_workflow() -> None:
    feed = BoardFeed(Board())
    feed.observe(1, WorkflowStarted(ts=T0, chat=1, turn=2, id="w1", name="review-changes"))
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=2, id="w1.0", tool_use_id="t1", description="review:bugs", kind="workflow-agent", workflow_id="w1", background=True))
    task = only(feed.board)
    assert row(task).agents[0].kind == "workflow" and not row(task).agents[0].can_stop
    assert stop_targets(task, None) == ["w1"] and stop_targets(task, "w1.0") == []
    feed.observe(1, WorkflowFinished(ts=T1, chat=1, id="w1", outcome="done"))
    assert only(feed.board).outcome == "done"


def test_stop_all_names_only_the_outermost_open_agents() -> None:
    b = board()
    b.started(1, 3, "a1", "A", "agent", ts=T0)
    b.started(1, 3, "s1", "A's command", "shell", ts=T0, parent="a1")
    b.started(1, 3, "a2", "B", "agent", ts=T0)
    b.started(1, 3, "s2", "B's command", "shell", ts=T0, parent="a2")
    b.finished(1, "a2", "done", ts=T1)  # B returned; its command runs on
    task = only(b)
    assert stop_targets(task, None) == ["a1", "s2"]
    assert stop_targets(task, "s1") == ["s1"] and stop_targets(task, "a2") == [] and stop_targets(task, "nobody") == []


def test_the_tracker_knows_a_subagents_model_and_which_agent_started_a_command() -> None:
    from portico_gateway.agents import AgentTracker
    from tests.test_agents import started, sub_call

    tracker = AgentTracker()
    tracker.translate(started("a1", "tu1"), 1, 1, T0)
    tracker.translate(sub_call("tu1", "call-1", "Bash", {"command": "sleep 90"}), 1, 1, T0)
    tracker.translate(started("s1", "call-1", task_type="local_bash", is_backgrounded=True, parent_task_id="a1"), 1, 1, T0)
    assert tracker.detail("a1") == ("m", None)
    assert tracker.detail("s1") == (None, "a1")
    assert tracker.detail("nobody") == (None, None)


# --- found by the first review (run 20261223-140245-5d3387) ----------------------


def test_after_a_restart_a_turn_with_an_old_turns_number_is_a_new_task(tmp_path: Path) -> None:
    """The turn count starts again with each gateway launch; the kept tasks do not."""
    b = board(tmp_path)
    b.started(1, 1, "a1", "Before the restart", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    b.workflow_started(1, 2, "w1", "Old review", ts=T0)
    b.workflow_finished(1, "w1", "done", ts=T1)
    again = board(tmp_path)
    again.load(now=T2)
    again.started(1, 1, "b1", "After the restart", "agent", ts=T2)
    again.started(1, 1, "b2", "Its second agent", "agent", ts=T2)
    again.workflow_started(1, 2, "w1", "New review", ts=T2)
    by = {t.name: t for t in again.tasks()}
    assert len({t.id for t in again.tasks()}) == 4
    assert (by["Before the restart"].state, by["Before the restart"].outcome, list(by["Before the restart"].agents)) == ("finished", "done", ["a1"])
    assert (by["After the restart"].state, by["After the restart"].started, list(by["After the restart"].agents)) == ("working", T2, ["b1", "b2"])
    assert (by["Old review"].state, by["New review"].state) == ("finished", "working")
    third = board(tmp_path)
    third.load(now=T2)
    assert len(third.tasks()) == 4, "both are kept under their own ids"


def test_a_stop_the_engine_refused_is_not_the_persons_stop() -> None:
    b = board()
    b.started(1, 1, "a1", "One", "agent", ts=T0)
    b.stop_requested(1, ["a1"])
    b.stop_withdrawn(1, ["a1"])
    b.finished(1, "a1", "stopped", ts=T1)
    assert only(b).agents["a1"].state == "ended"


def test_a_resumed_agent_is_no_longer_marked_as_stopped_by_the_person() -> None:
    b = board()
    b.started(1, 1, "a1", "One", "agent", ts=T0)
    b.stop_requested(1, ["a1"])
    b.finished(1, "a1", "stopped", ts=T1)
    assert only(b).agents["a1"].state == "stopped"
    b.started(1, 2, "a1", "One", "agent", ts=T1)
    b.finished(1, "a1", "stopped", ts=T2)
    assert only(b).agents["a1"].state == "ended", "this end was not the person's"


def test_a_refused_second_stop_does_not_undo_the_persons_first_stop() -> None:
    """Second review (run 20261223-142859-2c585b): the engine refuses a stop of what is already going down."""
    b = board()
    b.started(1, 1, "a1", "One", "agent", ts=T0)
    assert b.stop_requested(1, ["a1"]) == ["a1"]
    again = b.stop_requested(1, ["a1"])  # Stop all, before a1's end arrived
    assert again == [], "nothing this request added"
    b.stop_withdrawn(1, again)
    b.finished(1, "a1", "stopped", ts=T1)
    assert only(b).agents["a1"].state == "stopped"


# --- v0.37 (PORT-176): work that ended without the person says why, where that was seen ---


def test_work_open_across_a_restart_ended_because_of_the_restart(tmp_path: Path) -> None:
    b = board(tmp_path)
    b.started(1, 3, "a1", "Was running", "agent", ts=T0)
    b.workflow_started(1, 4, "w1", "Survey", ts=T0)
    b.started(1, 5, "a2", "Was done", "agent", ts=T0)
    b.finished(1, "a2", "done", ts=T1)
    again = board(tmp_path)
    again.load(now=T2)
    by = {t.name: row(t) for t in again.tasks()}
    assert (by["Was running"].outcome, by["Was running"].ended_why) == ("ended", "restart")
    assert [a.ended_why for a in by["Was running"].agents] == ["restart"]
    assert (by["Survey"].outcome, by["Survey"].ended_why) == ("ended", "restart")
    assert (by["Was done"].outcome, by["Was done"].ended_why) == ("done", None)
    third = board(tmp_path)  # the reason is kept with the end
    third.load(now="2026-12-24T00:00:00Z")
    assert {t.name: t.ended_why for t in third.tasks()}["Was running"] == "restart"


def test_a_board_file_from_before_the_reason_loads_and_says_none(tmp_path: Path) -> None:
    import json

    b = board(tmp_path)
    b.started(1, 3, "a1", "Old", "agent", ts=T0)
    b.finished(1, "a1", "stopped", ts=T1)  # nobody asked: ended
    path = tmp_path / "board.json"
    raw = json.loads(path.read_text())
    for task in raw["tasks"]:  # as v0.36 wrote it
        task.pop("workflow_why")
        for agent in task["agents"].values():
            agent.pop("ended_why")
    path.write_text(json.dumps(raw))
    again = board(tmp_path)
    again.load(now=T2)
    wire = row(only(again))
    assert (wire.outcome, wire.ended_why, wire.agents[0].ended_why) == ("ended", None, None)


def test_the_gateway_stopping_is_a_restart_and_another_close_gives_no_reason() -> None:
    b = board()
    b.started(1, 3, "a1", "One", "agent", ts=T0)
    b.started(2, 3, "a2", "Two", "agent", ts=T0)
    b.started(3, 3, "a3", "Three", "agent", ts=T0)
    b.closing(1, "ended", "restart")
    b.finished(1, "a1", "stopped", ts=T1)
    b.closed(1)
    b.closing(2, "ended")
    b.finished(2, "a2", "stopped", ts=T1, why="engine")  # the close decides, not what the caller saw
    b.closed(2)
    b.closing(3, "stopped", "restart")  # the person closed it: stopped, and no reason
    b.finished(3, "a3", "stopped", ts=T1)
    b.closed(3)
    by = {t.name: row(t) for t in b.tasks()}
    assert (by["One"].outcome, by["One"].ended_why) == ("ended", "restart")
    assert (by["Two"].outcome, by["Two"].ended_why) == ("ended", None)
    assert (by["Three"].outcome, by["Three"].ended_why, by["Three"].agents[0].ended_why) == ("stopped", None, None)


def test_an_engine_that_went_away_by_itself_is_the_reason_and_a_failure_has_none() -> None:
    class Lost(Details):
        engine_lost = True

    feed = BoardFeed(Board())
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=3, id="a1", tool_use_id="t1", description="Pricing", kind="Explore"), Details())
    feed.observe(1, WorkflowStarted(ts=T0, chat=1, turn=4, id="w1", name="Survey"), Details())
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=5, id="a2", tool_use_id="t2", description="Stopped itself", kind="Explore"), Details())
    feed.observe(1, AgentStarted(ts=T0, chat=1, turn=6, id="a3", tool_use_id="t3", description="Failed", kind="Explore"), Details())
    feed.observe(1, AgentFinished(ts=T1, chat=1, id="a2", outcome="stopped"), Details())  # the engine ended it, still alive
    feed.observe(1, AgentFinished(ts=T1, chat=1, id="a3", outcome="failed", summary="boom"), Lost())
    feed.observe(1, AgentFinished(ts=T1, chat=1, id="a1", outcome="stopped"), Lost())
    feed.observe(1, WorkflowFinished(ts=T1, chat=1, id="w1", outcome="stopped"), Lost())
    by = {t.name: row(t) for t in feed.board.tasks()}
    assert (by["Pricing"].outcome, by["Pricing"].ended_why) == ("ended", "engine")
    assert (by["Survey"].outcome, by["Survey"].ended_why) == ("ended", "engine")
    assert (by["Stopped itself"].outcome, by["Stopped itself"].ended_why) == ("ended", None)
    assert (by["Failed"].outcome, by["Failed"].ended_why, by["Failed"].agents[0].ended_why) == ("failed", None, None)


def test_a_restart_is_named_before_a_lost_engine_on_one_task() -> None:
    b = board()
    b.started(1, 3, "a1", "Both", "agent", ts=T0)
    b.started(1, 3, "a2", "Second", "agent", ts=T0)
    b.finished(1, "a1", "stopped", ts=T1, why="engine")
    b.closing(1, "ended", "restart")
    b.finished(1, "a2", "stopped", ts=T2)
    wire = row(only(b))
    assert wire.ended_why == "restart"
    assert [a.ended_why for a in wire.agents] == ["engine", "restart"]
