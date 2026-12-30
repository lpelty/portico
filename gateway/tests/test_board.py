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


# --- v0.38 (PORT-150): a run outside a conversation is a task no conversation owns ---

import pytest  # noqa: E402

from portico_gateway.board import RunEnded, RunUnknown  # noqa: E402
from portico_gateway.runs import ProcessRef  # noqa: E402

REF = ProcessRef(4242, "Wed Dec 23 10:00:00 2026")
T3 = "2026-12-23T10:20:00Z"


def run_board(tmp_path: Path | None = None, **labels: str | None) -> Board:
    """A board with run ``r1`` started on it."""
    b = board(tmp_path)
    given = {"name": "Inbox triage", "owner": "Main", "job": "inbox", "line": "Reading 40 messages", **labels}
    b.run_started("r1", process=REF, ts=T0, **given)  # type: ignore[arg-type]
    return b


def test_a_runs_line_is_kept_in_the_file(tmp_path: Path) -> None:
    b = run_board(tmp_path)
    b.run_line("r1", "Filing 12 of 40")
    again = board(tmp_path)  # the gateway restarted under a run that is still alive
    again.load(now=T3)
    assert only(again).line == "Filing 12 of 40"


def test_a_run_is_a_task_no_conversation_owns() -> None:
    b = board()
    t = b.run_started("r1", name="Inbox triage", owner="Main", process=REF, job="inbox", line="Reading 40 messages", ts=T0)
    assert t.chat is None and t.state == "working" and t.line == "Reading 40 messages" and len(t.agents) == 1
    assert (t.run, t.job, t.owner, t.name, t.started) == ("r1", "inbox", "Main", "Inbox triage", T0)
    assert t.process == (REF.pid, REF.started)
    assert [a.kind for a in t.agents.values()] == ["run"]
    assert b.open_runs() == [t] and b.task(t.id) is t
    assert [d.id for d in b.take_dirty()] == [t.id]


def test_a_runs_line_is_its_latest_and_is_a_label() -> None:
    b = run_board(line=None)
    assert only(b).line == "Inbox triage"  # nothing said yet: what the run is
    b.take_dirty()
    b.run_line("r1", "Filing 12 of 40")
    assert only(b).line == "Filing 12 of 40" and only(b).state == "working"
    assert [d.id for d in b.take_dirty()] == [only(b).id]
    b.run_line("r1", "x" * 500)
    assert len(only(b).line or "") == 120


def test_a_reported_outcome_does_not_move_the_card() -> None:
    b = run_board()
    b.run_reported("r1", "done", None)
    assert only(b).state == "working" and only(b).outcome is None


def test_gone_with_done_reported_is_done() -> None:
    b = run_board()
    b.run_reported("r1", "done", None)
    b.run_gone("r1", ts=T1)
    task = only(b)
    assert task.state == "finished" and task.outcome == "done" and task.ended == T1
    assert b.open_runs() == []


def test_gone_with_failed_reported_keeps_the_words() -> None:
    b = run_board()
    b.run_reported("r1", "failed", "the source site was down")
    b.run_gone("r1", ts=T1)
    task = only(b)
    assert task.outcome == "failed" and task.line == "the source site was down"


def test_gone_with_nothing_reported_is_failed() -> None:
    b = run_board()
    b.run_gone("r1", ts=T1)
    task = only(b)
    assert task.outcome == "failed" and task.line == "ended without saying why"


def test_gone_after_the_persons_stop_is_stopped() -> None:
    b = run_board()
    b.run_reported("r1", "done", None)  # what it said does not outrank what the person did
    (agent_id,) = only(b).agents
    assert b.stop_requested(None, [agent_id]) == [agent_id]
    b.run_gone("r1", ts=T1)
    assert only(b).outcome == "stopped"


def test_a_stop_of_one_run_is_not_a_stop_of_the_next_with_its_id() -> None:
    b = run_board()
    (agent_id,) = only(b).agents
    b.stop_requested(None, [agent_id])
    b.run_gone("r1", ts=T1)
    b.clear_finished()
    b.run_started("r1", name="Inbox triage", owner="Main", process=REF, job="inbox", line=None, ts=T2)
    b.run_gone("r1", ts=T3)
    assert only(b).outcome == "failed"


def test_asking_puts_the_run_in_needs_you_and_answering_returns_it() -> None:
    b = run_board()
    b.run_asked("r1", "a1", "Needs you to sign in to the survey tool", "Open the tool and sign in, then say done.", ts=T1)
    task = only(b)
    assert task.state == "needs_you" and task.line == "Needs you to sign in to the survey tool" and task.detail
    b.run_placed("r1", 3)
    assert task.asked_in == 3 and task.state == "needs_you"
    b.run_answered("r1", "a1")
    assert task.state == "working" and task.detail is None and task.asked_in is None
    assert task.line == "Reading 40 messages"


def test_a_second_question_replaces_the_first() -> None:
    b = run_board()
    b.run_asked("r1", "a1", "First?", "one", ts=T1)
    b.run_placed("r1", 3)
    b.run_asked("r1", "a2", "Second?", None, ts=T2)
    task = only(b)
    assert list(task.asks) == ["a2"] and task.line == "Second?" and task.detail is None and task.asked_in is None
    b.run_answered("r1", "a1")  # an answer to the one that was replaced answers nothing
    assert task.state == "needs_you"
    b.run_answered("r1", "a2")
    assert task.state == "working"


def test_a_question_put_back_is_answerable_again() -> None:
    b = run_board()
    b.run_asked("r1", "a1", "Sign in?", None, ts=T1)
    b.run_placed("r1", 3)
    b.run_placed("r1", None)  # its conversation closed before the answer
    task = only(b)
    assert task.state == "needs_you" and task.asked_in is None


def test_a_run_that_dies_while_asking_is_finished_not_stranded() -> None:
    b = run_board()
    b.run_asked("r1", "a1", "Sign in?", "Then say done.", ts=T1)
    b.run_placed("r1", 3)
    b.run_gone("r1", ts=T2)
    task = only(b)
    assert task.state == "finished" and task.asks == {} and task.detail is None and task.asked_in is None


def test_a_second_start_changes_labels_only() -> None:
    b = run_board()
    again = b.run_started(
        "r1", name="Inbox triage (retry)", owner="Mail agent", process=ProcessRef(9, "another"), job="other",
        line="Reading 12 messages", ts=T1,
    )
    task = only(b)
    assert again is task and len(b.tasks()) == 1 and task.started == T0
    assert (task.name, task.owner, task.line) == ("Inbox triage (retry)", "Mail agent", "Reading 12 messages")
    assert task.process == (REF.pid, REF.started) and task.job == "inbox"
    b.run_started("r1", name="Inbox triage", owner="Main", process=REF, job="inbox", line=None, ts=T1)
    assert task.line == "Reading 12 messages"  # no line given: the last one stands


def test_reports_for_an_ended_run_are_refused() -> None:
    b = run_board()
    b.run_gone("r1", ts=T1)
    b.take_dirty()
    with pytest.raises(RunEnded):
        b.run_started("r1", name="Inbox triage", owner="Main", process=REF, job="inbox", line=None, ts=T2)
    with pytest.raises(RunEnded):
        b.run_line("r1", "still here")
    with pytest.raises(RunEnded):
        b.run_reported("r1", "done", None)
    with pytest.raises(RunEnded):
        b.run_asked("r1", "a1", "Sign in?", None, ts=T2)
    task = only(b)
    assert (task.outcome, task.ended, task.line) == ("failed", T1, "ended without saying why")
    assert b.take_dirty() == []
    b.run_gone("r1", ts=T3)  # the first end stands
    assert task.ended == T1


def test_reports_for_a_run_nobody_started_are_refused() -> None:
    b = board()
    for report in (
        lambda: b.run_line("nope", "x"),
        lambda: b.run_reported("nope", "done", None),
        lambda: b.run_asked("nope", "a1", "Sign in?", None, ts=T0),
    ):
        with pytest.raises(RunUnknown):
            report()
    b.run_gone("nope", ts=T0)  # the gateway's own late look changes nothing
    b.run_placed("nope", 1)
    b.run_answered("nope", "a1")
    assert b.tasks() == []


def test_a_run_does_not_touch_a_conversations_work() -> None:
    b = run_board()
    b.started(1, 3, "run-r1", "A conversation's agent with the run's id", "agent", ts=T0)
    assert len(b.tasks()) == 2
    b.finished(1, "run-r1", "done", ts=T1)
    assert b.task("run-r1").state == "working"  # type: ignore[union-attr]
    b.closing(1, "stopped")
    b.closed(1)
    b.touch(1)
    assert b.open_ids(1, 0) == [] and b.task("run-r1").state == "working"  # type: ignore[union-attr]


def test_load_leaves_an_open_run_open_and_ends_conversation_work(tmp_path: Path) -> None:
    b = run_board(tmp_path)
    b.run_reported("r1", "failed", "the source site was down")
    b.started(1, 3, "a1", "Was running", "agent", ts=T0)
    reloaded = board(tmp_path)
    reloaded.load(now=T3)
    run_task = reloaded.task("run-r1")
    assert run_task is not None and run_task.state == "working" and run_task.ended is None
    assert run_task.process == (REF.pid, REF.started) and reloaded.open_runs() == [run_task]
    assert (reloaded.task("1:t:3").outcome, reloaded.task("1:t:3").ended_why) == ("ended", "restart")  # type: ignore[union-attr]
    reloaded.run_gone("r1", ts=T3)  # what it said before the restart is still its outcome
    assert (run_task.outcome, run_task.line) == ("failed", "the source site was down")


def test_load_leaves_a_run_that_was_asking_in_needs_you_and_answerable(tmp_path: Path) -> None:
    b = run_board(tmp_path)
    b.run_asked("r1", "a1", "Sign in?", "Then say done.", ts=T1)
    b.run_placed("r1", 3)
    reloaded = board(tmp_path)
    reloaded.load(now=T3)
    task = only(reloaded)
    assert task.state == "needs_you" and task.line == "Sign in?" and task.detail == "Then say done."
    assert task.asked_in is None  # the conversation's card did not outlive the gateway
    reloaded.run_answered("r1", "a1")
    assert task.state == "working"


def test_a_finished_run_is_kept_across_a_restart_as_it_ended(tmp_path: Path) -> None:
    b = run_board(tmp_path)
    b.run_gone("r1", ts=T1)
    reloaded = board(tmp_path)
    reloaded.load(now=T3)
    task = only(reloaded)
    assert (task.outcome, task.ended, task.line) == ("failed", T1, "ended without saying why")


def test_a_version_1_file_loads(tmp_path: Path) -> None:
    import json

    b = board(tmp_path)
    b.started(1, 3, "a1", "Old", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    path = tmp_path / "board.json"
    raw = json.loads(path.read_text())
    assert raw["version"] == 2
    raw["version"] = 1
    for task in raw["tasks"]:  # as v0.37 wrote it
        for key in ("run", "job", "owner", "process", "reported", "reported_reason", "detail", "asked_in"):
            task.pop(key)
    path.write_text(json.dumps(raw))
    again = board(tmp_path)
    again.load(now=T2)
    task = only(again)
    assert (task.name, task.outcome, task.chat, task.run) == ("Old", "done", 1, None)


def test_main_renewal_clears_finished_runs_and_not_working_ones() -> None:
    b = run_board()
    b.run_started("r2", name="Weekly metrics", owner="Metrics agent", process=REF, job="metrics", line=None, ts=T0)
    b.run_gone("r1", ts=T1)
    finished_run_id, working_run_id = "run-r1", "run-r2"
    gone = b.clear_finished()
    assert finished_run_id in gone and working_run_id not in gone
    assert [t.id for t in b.tasks()] == [working_run_id]
    b.run_started("r1", name="Inbox triage", owner="Main", process=REF, job="inbox", line=None, ts=T2)  # its id is free again
    assert b.task("run-r1").state == "working"  # type: ignore[union-attr]


# --- v0.38 (PORT-150): board.v2, a run and the schedule on the wire ---------------

from pydantic import ValidationError  # noqa: E402

from portico_gateway.messages import (  # noqa: E402
    BOARD2_CAPABILITY, BoardAnswer, BoardEarlier, BoardEarlierRow, BoardHistory, BoardJobRow, BoardSchedule,
    BoardTaskChanged, JobReport, RunAnswerRequest, RunAsk, RunReport, ScheduleReport, dump, parse_client, parse_server,
)


def test_a_runs_row_has_no_chat_and_names_its_owner() -> None:
    b = run_board(name="Weekly metrics", owner="Metrics agent", job="metrics")
    r = row(only(b), schedule_words="Weekdays 7:00 AM")
    assert r.chat is None and r.owner == "Metrics agent" and r.when == "Weekdays 7:00 AM" and r.agents[0].kind == "run"
    assert (r.id, r.name, r.job, r.state, r.line, r.thread) == ("run-r1", "Weekly metrics", "metrics", "working", "Reading 40 messages", None)
    assert row(only(b)).when is None
    wire = dump(BoardTaskChanged(ts=T0, task=r))
    assert '"chat"' not in wire and parse_server(wire).task == r  # type: ignore[union-attr]


def test_a_run_has_no_conversation_to_be_closed_or_without_an_engine() -> None:
    b = run_board()
    r = row(only(b), owner_closed=True, engine_alive=False)  # what the gateway finds for a chat that is not there
    assert r.owner_closed is False and r.can_stop and r.agents[0].can_stop


def test_can_answer_only_while_the_question_is_in_no_conversation() -> None:
    b = run_board()
    asking = only(b)
    assert not row(asking).can_answer and row(asking).detail is None
    b.run_asked("r1", "a1", "Needs you to sign in to the survey tool", "Open the tool and sign in, then say done.", ts=T1)
    r = row(asking)
    assert r.can_answer and r.asked_in is None and r.state == "needs_you"
    assert (r.line, r.detail) == ("Needs you to sign in to the survey tool", "Open the tool and sign in, then say done.")
    assert r.asks == []  # a run's question is no conversation's card: nothing there names it
    b.run_placed("r1", 3)
    assert not row(asking).can_answer and row(asking).asked_in == 3
    b.run_placed("r1", None)
    assert row(asking).can_answer
    b.run_answered("r1", "a1")
    assert not row(asking).can_answer and row(asking).detail is None


def test_a_working_run_can_be_stopped_and_a_finished_one_cannot() -> None:
    b = run_board()
    task = only(b)
    assert row(task).can_stop and stop_targets(task, None) == ["run-r1"]
    b.run_asked("r1", "a1", "Sign in?", None, ts=T1)
    assert row(task).can_stop  # asking, it is still running
    b.run_gone("r1", ts=T2)
    r = row(task)
    assert not r.can_stop and not r.agents[0].can_stop and not r.can_answer and stop_targets(task, None) == []
    assert (r.outcome, r.line, r.ended) == ("failed", "ended without saying why", T2)


def test_a_conversations_row_is_as_it_was() -> None:
    b = board()
    b.started(1, 3, "a1", "Compare pricing pages", "agent", ts=T0)
    b.asked(1, "card-1", "Allow?", "a1", ts=T0)
    r = row(only(b), schedule_words="never for a conversation's work")
    assert (r.chat, r.asks, r.owner, r.job, r.when, r.detail, r.asked_in) == (1, ["card-1"], None, None, None, None, None)
    assert not r.can_answer and not r.can_stop  # its agents are stopped one by one, or all, through its engine
    assert r.agents[0].can_stop and not row(only(b), engine_alive=False).agents[0].can_stop


def test_a_job_report_needs_a_time_or_words() -> None:
    with pytest.raises(ValidationError):
        JobReport(id="x", name="X", owner="Main")
    assert JobReport(id="x", name="X", owner="Main", when="Weekdays 7:00 AM").next_run is None
    job = JobReport(id="x", name="X", owner="Main", next_run="2026-12-24T07:00:00-08:00")
    assert job.next_run == "2026-12-24T15:00:00Z"  # kept as UTC, as every instant a deployment sends
    with pytest.raises(ValidationError):
        JobReport(id="x", name="X", owner="Main", next_run="tomorrow morning")
    with pytest.raises(ValidationError):
        JobReport(id="x", name="X", owner="Main", next_run="2026-12-24T07:00:00")  # no offset


def test_a_schedule_report_holds_200_jobs_each_id_once() -> None:
    def jobs(n: int) -> list[dict[str, str]]:
        return [{"id": f"j{i}", "name": f"Job {i}", "owner": "Main", "when": "Daily"} for i in range(n)]

    assert len(ScheduleReport.model_validate({"jobs": jobs(200)}).jobs) == 200
    assert ScheduleReport.model_validate({"jobs": []}).jobs == []
    with pytest.raises(ValidationError):
        ScheduleReport.model_validate({"jobs": jobs(201)})
    with pytest.raises(ValidationError):
        ScheduleReport.model_validate({"jobs": [*jobs(2), jobs(1)[0]]})
    with pytest.raises(ValidationError):
        ScheduleReport.model_validate({"jobs": jobs(1), "state": "working"})  # nothing but labels is taken


def test_a_run_id_is_plain() -> None:
    for bad in ("../x", "", "a b", "x/y", ".hidden", "x" * 101, "r1\n"):
        with pytest.raises(ValidationError):
            RunReport(run=bad)
        with pytest.raises(ValidationError):
            JobReport(id=bad, name="X", owner="Main", when="Daily")
        with pytest.raises(ValidationError):
            RunAnswerRequest(run="r1", ask=bad)
    assert RunReport(run="inbox-2026.12.23_07").run == "inbox-2026.12.23_07"
    assert RunReport(run="x" * 100).pid is None


def test_a_run_report_takes_labels_and_no_state() -> None:
    report = RunReport.model_validate({
        "run": "r1", "name": "Inbox triage", "owner": "Main", "pid": 4242, "job": "inbox", "line": "Reading",
        "outcome": "failed", "reason": "the source site was down",
        "ask": {"id": "a1", "title": "Sign in?", "detail": "Then say done.", "options": ["Done", "Skip it"]},
    })
    assert report.ask == RunAsk(id="a1", title="Sign in?", detail="Then say done.", options=["Done", "Skip it"])
    for extra in ({"state": "finished"}, {"started": "Wed Dec 23 10:00:00 2026"}, {"outcome": "stopped"}, {"pid": "4242"}, {"pid": 0}):
        with pytest.raises(ValidationError):
            RunReport.model_validate({"run": "r1", **extra})
    for ask in (
        {"id": "a1", "title": "x" * 121},
        {"id": "a1", "title": ""},
        {"id": "a1", "title": "Sign in?", "detail": "x" * 2001},
        {"id": "a1", "title": "Sign in?", "options": ["1", "2", "3", "4", "5"]},
    ):
        with pytest.raises(ValidationError):
            RunAsk.model_validate(ask)


def test_the_new_frames_parse_in_their_direction() -> None:
    assert BOARD2_CAPABILITY == "board.v2"
    answer = parse_client('{"type":"board.answer","ts":"%s","id":"req-1","task":"run-r1","where":"thread"}' % T0)
    assert isinstance(answer, BoardAnswer) and (answer.task, answer.where) == ("run-r1", "thread")
    earlier = parse_client('{"type":"board.earlier","ts":"%s"}' % T0)
    assert isinstance(earlier, BoardEarlier) and earlier.cursor is None
    schedule = BoardSchedule(ts=T0, jobs=[BoardJobRow(id="inbox", name="Inbox triage", owner="Main", when="Weekdays 7:00 AM")])
    assert parse_server(dump(schedule)) == schedule
    history = BoardHistory(ts=T0, more=False, runs=[
        BoardEarlierRow(id="run-r1", name="Inbox triage", owner="Main", outcome="done", started=T0, ended=T1),
    ])
    assert parse_server(dump(history)) == history
    with pytest.raises(ValidationError):
        BoardAnswer(ts=T0, task="run-r1", where="elsewhere")  # type: ignore[arg-type]


# --- v0.38: a stop that is kept, the answers a question offers, and a renewal where there is no Main ---


def test_a_requested_stop_is_kept_with_its_time_and_read_back(tmp_path: Path) -> None:
    b = run_board(tmp_path)
    assert b.run_stop_requested_at("r1") is None
    b.run_stop_requested("r1", ts=T1)
    b.run_stop_requested("r1", ts=T2)  # pressed again: the first time stands
    assert b.run_stop_requested_at("r1") == T1
    assert only(b).state == "working"  # asking to stop moves nothing: the process is still there
    reloaded = board(tmp_path)
    reloaded.load(now=T3)
    assert reloaded.run_stop_requested_at("r1") == T1
    reloaded.run_gone("r1", ts=T3)  # stopped just before the restart: still the person's
    assert only(reloaded).outcome == "stopped"


def test_a_withdrawn_stop_leaves_the_end_to_what_the_run_said() -> None:
    b = run_board()
    b.run_stop_requested("r1", ts=T1)
    b.run_stop_withdrawn("r1")
    assert b.run_stop_requested_at("r1") is None
    b.run_gone("r1", ts=T2)
    assert only(b).outcome == "failed"


def test_a_stop_of_a_run_that_ended_or_is_unknown_is_refused() -> None:
    b = run_board()
    with pytest.raises(RunUnknown):
        b.run_stop_requested("nope", ts=T1)
    b.run_gone("r1", ts=T1)
    with pytest.raises(RunEnded):
        b.run_stop_requested("r1", ts=T2)
    assert b.run_stop_requested_at("nope") is None


def test_a_questions_answers_are_kept_until_it_is_answered(tmp_path: Path) -> None:
    b = run_board(tmp_path)
    b.run_asked("r1", "a1", "Which list?", None, ts=T1, options=["Customers", "Leads"])
    assert only(b).options == ["Customers", "Leads"] and b.run_question("r1") == ("a1", "Which list?")
    reloaded = board(tmp_path)
    reloaded.load(now=T3)
    assert only(reloaded).options == ["Customers", "Leads"]
    b.run_asked("r1", "a2", "Sure?", None, ts=T2)  # a second question, with none
    assert only(b).options == [] and b.run_question("r1") == ("a2", "Sure?")
    b.run_answered("r1", "a2")
    assert only(b).options == [] and b.run_question("r1") is None


def test_one_conversations_renewal_takes_finished_runs_only_when_asked() -> None:
    b = run_board()
    b.run_gone("r1", ts=T1)
    b.run_started("r2", name="Still going", owner="Main", process=REF, job=None, line=None, ts=T0)
    b.started(1, 3, "a1", "Chat 1's work", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    b.started(2, 1, "a2", "Chat 2's work", "agent", ts=T0)
    b.finished(2, "a2", "done", ts=T1)
    assert b.clear_finished(7) == []  # a conversation with nothing: its renewal alone takes no run
    assert sorted(b.clear_finished(1, runs=True)) == ["1:t:3", "run-r1"]
    assert sorted(t.id for t in b.tasks()) == ["2:t:1", "run-r2"]
