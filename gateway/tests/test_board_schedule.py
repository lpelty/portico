"""v0.38 (PORT-150, PORT-151): the schedule a deployment last sent, and the finished runs kept as "earlier"."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest

from portico_gateway.board import Board, Earlier, Schedule, ScheduledJob
from portico_gateway.runs import ProcessRef

T0 = "2026-12-23T10:00:00Z"
T1 = "2026-12-23T10:05:00Z"
REF = ProcessRef(4242, "Wed Dec 23 10:00:00 2026")

JOBS = [
    ScheduledJob(id="inbox", name="Inbox triage", owner="Main", next_run="2026-12-24T15:00:00Z"),
    ScheduledJob(id="metrics", name="Weekly metrics", owner="Metrics agent", when="Mondays 8:00 AM"),
]


def entry(i: int) -> dict[str, Any]:
    """An earlier run that ended ``i`` seconds into the day: a larger ``i`` is newer."""
    ended = f"2026-12-23T{i // 3600:02d}:{i // 60 % 60:02d}:{i % 60:02d}Z"
    return {
        "id": f"run-r{i}", "name": f"Run {i}", "owner": "Main", "job": None, "outcome": "done", "reason": None,
        "started": T0, "ended": ended,
    }


# --- the schedule ---------------------------------------------------------------


def test_replace_keeps_the_list_and_says_whether_it_changed(tmp_path: Path) -> None:
    s = Schedule(tmp_path / "schedule.json")
    assert s.replace(JOBS) is True and s.replace(list(JOBS)) is False
    assert s.jobs() == JOBS
    assert s.replace(JOBS[:1]) is True and s.jobs() == JOBS[:1]
    assert s.replace([]) is True and s.jobs() == []


def test_a_schedule_is_reported_once_one_was_sent_or_kept(tmp_path: Path) -> None:
    path = tmp_path / "schedule.json"
    s = Schedule(path)
    s.load()
    assert s.reported is False and not path.exists()
    assert s.replace([]) is True  # the first report, though it is empty
    assert s.reported is True and path.exists()
    assert s.replace([]) is False
    again = Schedule(path)
    assert again.reported is False
    again.load()
    assert again.reported is True and again.jobs() == []


def test_the_schedule_outlives_the_gateway(tmp_path: Path) -> None:
    path = tmp_path / "schedule.json"
    s = Schedule(path)
    s.replace(JOBS)
    again = Schedule(path)
    again.load()
    assert again.jobs() == JOBS
    assert again.replace(JOBS) is False


def test_a_schedule_file_that_cannot_be_read_is_an_empty_schedule(tmp_path: Path) -> None:
    path = tmp_path / "schedule.json"
    for body in ("{not json", '{"version": 1, "jobs": [{"id": "x", "name": "X", "owner": "Main"}]}', '{"version": 99, "jobs": []}'):
        path.write_text(body)
        s = Schedule(path)
        s.load()
        assert s.jobs() == []


def test_a_job_with_a_live_run_is_not_waiting() -> None:
    s = Schedule(None)
    s.replace(JOBS)
    assert [j.id for j in s.waiting({"inbox"})] == ["metrics"]
    assert [j.id for j in s.waiting(set())] == ["inbox", "metrics"]


def test_waiting_is_in_order_of_next_run_with_unknown_last() -> None:
    s = Schedule(None)
    s.replace([
        ScheduledJob(id="w2", name="Zebra count", owner="Main", when="Some day"),
        ScheduledJob(id="late", name="Late", owner="Main", next_run="2026-12-25T09:00:00Z"),
        ScheduledJob(id="w1", name="Aardvark count", owner="Main", when="Some day"),
        ScheduledJob(id="soon-b", name="Beta", owner="Main", next_run="2026-12-24T09:00:00Z"),
        ScheduledJob(id="soon-a", name="Alpha", owner="Main", next_run="2026-12-24T09:00:00Z", when="Daily 9:00 AM"),
    ])
    assert [j.id for j in s.waiting(set())] == ["soon-a", "soon-b", "late", "w1", "w2"]
    assert [j.id for j in s.jobs()] == ["w2", "late", "w1", "soon-b", "soon-a"]  # as sent


def test_a_job_needs_a_time_or_words() -> None:
    with pytest.raises(ValueError):
        ScheduledJob(id="x", name="X", owner="Main")


# --- earlier --------------------------------------------------------------------


def test_earlier_keeps_the_newest_500(tmp_path: Path) -> None:
    e = Earlier(tmp_path / "board-earlier.json")
    for i in range(520):
        e.add(entry(i))
    kept = e.page(None, 1000)
    assert len(kept) == 500
    assert kept[0] == entry(519) and kept[-1] == entry(20)
    again = Earlier(tmp_path / "board-earlier.json")
    again.load()
    assert again.page(None, 1000) == kept


def test_earlier_keeps_as_many_as_it_is_told() -> None:
    e = Earlier(None, keep=3)
    for i in (5, 1, 4, 2, 3):  # whatever order they are added in
        e.add(entry(i))
    assert [x["id"] for x in e.page(None, 10)] == ["run-r5", "run-r4", "run-r3"]


def test_earlier_pages_backwards() -> None:
    e = Earlier(None)
    for i in range(50):
        e.add(entry(i))
    first = e.page(None, 20)
    nxt = e.page(Earlier.cursor(first[-1]), 20)
    last = e.page(Earlier.cursor(nxt[-1]), 20)
    assert len(first) == 20 and len(nxt) == 20 and len(last) == 10
    assert nxt[0]["ended"] < first[-1]["ended"]
    assert [x["id"] for x in first + nxt + last] == [f"run-r{i}" for i in reversed(range(50))]
    assert e.page(Earlier.cursor(last[-1]), 20) == []


def test_a_page_that_ends_among_runs_that_ended_together_skips_none() -> None:
    e = Earlier(None)
    same = entry(7)["ended"]
    for i in range(5):  # five that ended in one second, and one on each side
        e.add({**entry(7), "id": f"run-tie{i}"})
    e.add(entry(9))
    e.add(entry(3))
    seen: list[str] = []
    cursor: str | None = None
    while True:
        got = e.page(cursor, 2)
        if not got:
            break
        seen += [x["id"] for x in got]
        cursor = Earlier.cursor(got[-1])
    assert seen == ["run-r9", "run-tie4", "run-tie3", "run-tie2", "run-tie1", "run-tie0", "run-r3"]
    assert [x["ended"] for x in e.page(None, 10)][1:6] == [same] * 5


def test_a_cursor_holds_its_place_while_the_list_changes() -> None:
    e = Earlier(None)
    for i in range(6):
        e.add(entry(i))
    first = e.page(None, 2)
    e.add(entry(50))  # a run cleared since the first page was read
    assert [x["id"] for x in e.page(Earlier.cursor(first[-1]), 2)] == ["run-r3", "run-r2"]


def test_a_cursor_that_is_only_a_time_gives_what_ended_before_it() -> None:
    e = Earlier(None)
    for i in range(4):
        e.add(entry(i))
    assert [x["id"] for x in e.page(entry(2)["ended"], 10)] == ["run-r1", "run-r0"]
    e.page("not a cursor at all", 10)  # never an error


def test_the_same_end_added_twice_is_kept_once() -> None:
    e = Earlier(None)
    e.add(entry(1))
    e.add(entry(1))  # cleared again after a start that had not written the board yet
    assert len(e.page(None, 10)) == 1


def test_an_earlier_file_that_cannot_be_read_is_an_empty_list(tmp_path: Path) -> None:
    path = tmp_path / "board-earlier.json"
    path.write_text("{not json")
    e = Earlier(path)
    e.load()
    assert e.page(None, 10) == []
    e.add(entry(1))
    assert len(e.page(None, 10)) == 1


def test_a_cleared_run_is_in_earlier_and_cleared_conversation_work_is_not(tmp_path: Path) -> None:
    earlier = Earlier(tmp_path / "board-earlier.json")
    b = Board(tmp_path / "board.json", earlier=earlier)
    b.run_started("r1", name="Inbox triage", owner="Mail agent", process=REF, job="inbox", line=None, ts=T0)
    b.run_reported("r1", "failed", "the source site was down")
    b.run_gone("r1", ts=T1)
    b.run_started("r2", name="Weekly metrics", owner="Metrics agent", process=REF, job=None, line=None, ts=T0)
    b.started(1, 3, "a1", "A conversation's work", "agent", ts=T0)
    b.finished(1, "a1", "done", ts=T1)
    assert earlier.page(None, 10) == []  # nothing is earlier while it is still on the board
    gone = b.clear_finished()
    assert sorted(gone) == ["1:t:3", "run-r1"]
    assert earlier.page(None, 10) == [{
        "id": "run-r1", "name": "Inbox triage", "owner": "Mail agent", "job": "inbox", "outcome": "failed",
        "reason": "the source site was down", "started": T0, "ended": T1,
    }]
    again = Earlier(tmp_path / "board-earlier.json")
    again.load()
    assert [x["id"] for x in again.page(None, 10)] == ["run-r1"]


def test_a_board_with_no_earlier_list_still_clears_runs() -> None:
    b = Board(None)
    b.run_started("r1", name="Inbox triage", owner="Main", process=REF, job=None, line=None, ts=T0)
    b.run_gone("r1", ts=T1)
    assert b.clear_finished() == ["run-r1"] and b.tasks() == []


def test_no_path_writes_nothing(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.chdir(tmp_path)
    s, e = Schedule(None), Earlier(None)
    assert s.replace(JOBS) is True
    e.add(entry(1))
    s.load()
    e.load()
    assert s.jobs() == JOBS and len(e.page(None, 10)) == 1
    assert list(tmp_path.iterdir()) == []
