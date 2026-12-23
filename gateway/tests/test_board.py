"""v0.36 (PORT-144): the Board's task list. Every rule that moves a card, with no engine and no socket."""

from __future__ import annotations

from pathlib import Path

from portico_gateway.board import Board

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
