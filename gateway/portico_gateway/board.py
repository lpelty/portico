"""The Board (v0.36): one list of tasks and the agents on them, across every conversation.

v0.38 adds work no conversation owns, a deployment's **run**; see "Runs" below.

A **task** is a piece of work a conversation hands off. Three things make one:

- the subagents and background commands a conversation starts in one turn
  (named by the first one's brief);
- a workflow (named by the workflow), with its agents;
- anything those start later: a command a subagent started joins its
  subagent's task, and a subagent that is resumed stays in the task it began in.

A conversation that only talks has no task, and a subagent has no task of its
own: it is a row on the task it belongs to.

**States are observed, words are labels.** Nothing here is told what state a
task is in. ``Board`` is fed what the gateway itself saw (an agent started, it
took a step, it ended, a card was asked and answered, an engine went away) and
works the state out:

- a task **needs you** while any agent on it has a card open;
- else it is **working** while any agent on it, or its workflow, has not ended;
- else it is **finished**, with one outcome: ``failed`` if any agent failed,
  else ``stopped`` if the person stopped any, else ``ended`` if any ended
  without the person (its engine closed, crashed, or the gateway restarted;
  or the engine stopped it by itself), else ``done``.

``stopped`` always means the person: a ``stopped`` end is theirs only when
they asked for it (``stop_requested``, for that agent or the one that owns
it) or when they closed its conversation (``closing(chat, "stopped")``).
Every other ``stopped`` end is ``ended``.

A name and the line of what is happening come from the agent or the engine
and are shown as given; they never decide a state.

Finished tasks stay until ``clear_finished`` (the person's new Main session).
The list is kept in one JSON file so it outlives the gateway; ``load`` after a
restart ends whatever was still open, because the engines that ran it are gone.

**Runs (v0.38).** A run is work a deployment starts outside any conversation
(a scheduled job, say). It is a task with no ``chat`` and one agent of kind
``run``, so the rules above hold for it unchanged. What moves it is still only
what the gateway saw: the deployment's words (``run_started``'s labels,
``run_line``, ``run_reported``) are kept and shown and move nothing; the card
finishes when the gateway finds the run's process gone (``run_gone``), and
what the run reported before that is only the name of that end. A run is the
deployment's process, not an engine's, so ``load`` leaves an open one open:
the gateway looks at its process again.

``Board`` does no input or output but that file, holds no clock, and knows
nothing of the protocol. ``BoardFeed`` is the one place that does: it reads the
events the gateway already sends an app (``agent.*``, ``workflow.*``,
``tool.started``, ``card.*``) and tells the board what they show, and ``row``
turns a task into its wire form.
"""

from __future__ import annotations

import json
import logging
import os
from dataclasses import asdict, dataclass, field
from pathlib import Path
from collections.abc import Callable
from typing import Any, Literal, Protocol

from .runs import ProcessRef
from .messages import (
    AgentFinished,
    AgentProgress,
    AgentStarted,
    BoardAgentRow,
    BoardTaskRow,
    CardAnswered,
    CardAsk,
    CardCancel,
    ServerMessage,
    ToolStarted,
    WorkflowFinished,
    WorkflowStarted,
)

log = logging.getLogger(__name__)

# ``run`` (v0.38): a deployment's run outside a conversation, the one agent on its task.
AgentKind = Literal["agent", "shell", "monitor", "workflow", "run"]
# How an agent stands: open (``working``, ``needs_you``) or ended one of four ways.
AgentState = Literal["needs_you", "working", "done", "failed", "stopped", "ended"]
TaskState = Literal["needs_you", "working", "finished"]
Outcome = Literal["done", "failed", "stopped", "ended"]
# Why a conversation's engine is being closed: the person's doing, or not.
CloseCause = Literal["stopped", "ended"]
# v0.37: why work ``ended`` without the person, where the gateway saw why: it was stopping or
# had restarted (``restart``), or the conversation's engine went away by itself (``engine``).
EndedWhy = Literal["restart", "engine"]

OPEN: frozenset[str] = frozenset({"working", "needs_you"})
# A failed agent's reason and an ask's title, in a few words.
LINE_LIMIT = 120
# 2 (v0.38): a task may be a run. A version 1 file has none and loads as it is.
FILE_VERSION = 2
READABLE_VERSIONS = (1, 2)
# What a run that went away without reporting an outcome is said to have failed with.
RUN_SILENT_END = "ended without saying why"


class RunUnknown(Exception):
    """A report named a run the board does not have."""


class RunEnded(Exception):
    """A report named a run that has already finished: nothing a deployment says changes an end."""


def _clip(text: str | None) -> str | None:
    """The first line of ``text``, shortened; ``None`` when there is nothing to say."""
    line = next((part.strip() for part in (text or "").splitlines() if part.strip()), "")
    if not line:
        return None
    return line if len(line) <= LINE_LIMIT else line[: LINE_LIMIT - 1].rstrip() + "…"


@dataclass
class BoardAgent:
    id: str
    kind: AgentKind
    description: str
    started: str
    state: AgentState = "working"
    ended: str | None = None
    # The engine's name for the agent type (``general-purpose``, ``Explore``); none for a command.
    agent_type: str | None = None
    step: str | None = None
    model: str | None = None
    # The agent that started this one (a subagent's own command), and its workflow.
    parent: str | None = None
    workflow_id: str | None = None
    # A failed agent's reason, in a few words.
    reason: str | None = None
    # v0.37: why it ``ended``, where that was seen (``EndedWhy``); none for every other end.
    ended_why: str | None = None

    @property
    def open(self) -> bool:
        return self.state in OPEN


@dataclass
class BoardTask:
    id: str
    # The conversation that owns it; none for a run (v0.38), which no conversation owns.
    chat: int | None
    turn: int
    name: str
    started: str
    # The owning conversation's thread number when it is a thread (kept: a closed thread's number is used again).
    thread: int | None = None
    agents: dict[str, BoardAgent] = field(default_factory=dict)
    # Open cards on this task: card id -> (agent id, what is asked).
    asks: dict[str, tuple[str, str]] = field(default_factory=dict)
    # A workflow's task: the workflow's id, whether it is still open, and how it ended.
    workflow_id: str | None = None
    workflow_open: bool = False
    workflow_outcome: Outcome | None = None
    ended: str | None = None
    # The agent whose step was reported last.
    last_stepped: str | None = None
    # v0.37: why the workflow ``ended``, as on an agent.
    workflow_why: str | None = None
    # v0.38, a run only. The deployment's id for the run, the scheduled job it is a run of, and
    # the name of the agent it runs as, each as given.
    run: str | None = None
    job: str | None = None
    owner: str | None = None
    # The run's process: its id and the start time the gateway read for it (``runs.ProcessRef``).
    process: tuple[int, str] | None = None
    # What the run said of its own end before it went away. A label: it names the end, it never makes one.
    reported: Outcome | None = None
    reported_reason: str | None = None
    # The open question's longer text, and the conversation it is being answered in (none: in no conversation yet).
    detail: str | None = None
    asked_in: int | None = None
    # The answers the open question offers, as the run gave them (the person may always type another).
    options: list[str] = field(default_factory=list)
    # When the person asked to stop the run; none while they have not. Kept in the file: a run
    # stopped just before the gateway restarts still ends as theirs, and the wait before the
    # process is killed is counted from here.
    stop_requested: str | None = None

    @property
    def state(self) -> TaskState:
        if self.asks:
            return "needs_you"
        if self.workflow_open or any(a.open for a in self.agents.values()):
            return "working"
        return "finished"

    @property
    def outcome(self) -> Outcome | None:
        """How a finished task ended; ``None`` while it is not finished."""
        if self.state != "finished":
            return None
        ends = {a.state for a in self.agents.values()} | ({self.workflow_outcome} if self.workflow_outcome else set())
        for outcome in ("failed", "stopped", "ended"):
            if outcome in ends:
                return outcome  # type: ignore[return-value]
        return "done"

    @property
    def ended_why(self) -> str | None:
        """Why a task whose outcome is ``ended`` ended, where that was seen: a restart before a lost engine."""
        if self.outcome != "ended":
            return None
        seen = {a.ended_why for a in self.agents.values() if a.state == "ended"}
        if self.workflow_outcome == "ended":
            seen.add(self.workflow_why)
        for why in ("restart", "engine"):
            if why in seen:
                return why
        return None

    @property
    def line(self) -> str | None:
        """One line of what is happening: what is asked, the latest step, or why it failed."""
        if self.asks:
            return next(iter(self.asks.values()))[1]
        if self.state == "working":
            last = self.agents.get(self.last_stepped or "")
            if last is not None and last.open and last.step:
                return last.step
            stepped = [a for a in self.agents.values() if a.open and a.step]
            if stepped:
                return stepped[-1].step
            first = next((a for a in self.agents.values() if a.open), None)
            return first.description if first is not None else None
        return next((a.reason for a in self.agents.values() if a.state == "failed" and a.reason), None)

    def counts(self) -> dict[str, int]:
        """How many agents stand in each state; states with none are left out."""
        out: dict[str, int] = {}
        for agent in self.agents.values():
            out[agent.state] = out.get(agent.state, 0) + 1
        return out

    def models(self) -> list[str]:
        return sorted({a.model for a in self.agents.values() if a.model})


def _write(path: Path, body: str, what: str) -> None:
    """Put ``body`` in ``path`` whole (a temporary file, then a rename); a failure is logged, never raised."""
    try:
        tmp = path.with_suffix(".tmp")
        tmp.write_text(body, encoding="utf-8")
        os.replace(tmp, path)
    except OSError:
        log.exception("%s: %s could not be written", what, path)


@dataclass
class ScheduledJob:
    """One piece of scheduled work, as a deployment described it (v0.38). Every field is a label.

    ``next_run`` is an ISO instant; ``when`` is the deployment's own words
    for the schedule ("Weekdays 7:00 AM"). A job has at least one of the two.
    """

    id: str
    name: str
    owner: str
    next_run: str | None = None
    when: str | None = None

    def __post_init__(self) -> None:
        if not self.next_run and not self.when:
            raise ValueError(f"scheduled job {self.id!r} needs a time or words: next_run or when")


class Schedule:
    """The scheduled work a deployment last sent (v0.38), whole, kept in one file so it outlives the gateway.

    The gateway runs none of it and works nothing out from it: the list is
    shown as sent, less the jobs that have a run on the board now.
    """

    VERSION = 1

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self._jobs: list[ScheduledJob] = []
        # A deployment has reported a schedule: one was put in this launch, or an earlier
        # launch kept one. Until then there is no schedule to show, which is not an empty one.
        self.reported = False

    def jobs(self) -> list[ScheduledJob]:
        """Every job, in the order the deployment sent them."""
        return list(self._jobs)

    def waiting(self, running: set[str]) -> list[ScheduledJob]:
        """The jobs with no run on the board (their id is not in ``running``): soonest first, then those with no time, by name."""
        left = [job for job in self._jobs if job.id not in running]
        return sorted(left, key=lambda job: (job.next_run is None, job.next_run or "", job.name))

    def replace(self, jobs: list[ScheduledJob]) -> bool:
        """The deployment sent its schedule. True, and saved, when it is the first or differs from the one kept."""
        if self.reported and jobs == self._jobs:
            return False
        self.reported = True
        self._jobs = list(jobs)
        self.save()
        return True

    def load(self) -> None:
        if self.path is None or not self.path.exists():
            return
        self.reported = True
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
            self._jobs = [ScheduledJob(**entry) for entry in raw["jobs"]] if raw.get("version") == self.VERSION else []
        except Exception:
            log.exception("board: %s could not be read; starting with an empty schedule", self.path)
            self._jobs = []

    def save(self) -> None:
        if self.path is not None:
            _write(self.path, json.dumps({"version": self.VERSION, "jobs": [asdict(job) for job in self._jobs]}), "board")


class Earlier:
    """Finished runs that have left the Board (v0.38), the newest ``keep`` of them, newest first.

    A run enters when ``Board.clear_finished`` clears it. Conversation work
    never does: that is in the conversations' own history. Each entry is a
    plain dict with ``id``, ``name``, ``owner``, ``job``, ``outcome``,
    ``reason``, ``started`` and ``ended``.

    The order is by ``ended``, then by ``id`` where two ended in the same
    second, so every entry has one place and a page can end between two
    that ended together. ``cursor`` names an entry's place; ``page`` gives
    what comes after one.
    """

    VERSION = 1

    def __init__(self, path: Path | None, keep: int = 500) -> None:
        self.path = path
        self.keep = keep
        self._runs: list[dict[str, Any]] = []

    def add(self, entry: dict[str, Any]) -> None:
        """Keep ``entry``. One end is kept once: the same ``id`` and ``ended`` again replaces what was kept."""
        same = (entry["id"], entry["ended"])
        self._runs = [kept for kept in self._runs if (kept["id"], kept["ended"]) != same]
        self._runs.append(dict(entry))
        self._runs.sort(key=_place, reverse=True)
        del self._runs[self.keep :]
        self.save()

    @staticmethod
    def cursor(entry: dict[str, Any]) -> str:
        """The place of ``entry`` in the list, for ``page``: the next page starts after it."""
        return f"{entry['ended']} {entry['id']}"

    def page(self, after: str | None, limit: int) -> list[dict[str, Any]]:
        """Up to ``limit`` entries, newest first: those past the place ``after`` (a ``cursor``), or the newest with none.

        The place holds whatever was added or dropped since the cursor was
        made. A cursor that is only a time gives what ended before it.
        """
        if after is None:
            older = self._runs
        else:
            ended, _, entry_id = after.partition(" ")
            older = [kept for kept in self._runs if _place(kept) < (ended, entry_id)]
        return [dict(kept) for kept in older[: max(limit, 0)]]

    def load(self) -> None:
        if self.path is None or not self.path.exists():
            return
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
            runs = [dict(entry) for entry in raw["runs"]] if raw.get("version") == self.VERSION else []
            runs.sort(key=_place, reverse=True)
        except Exception:
            log.exception("board: %s could not be read; starting with nothing earlier", self.path)
            return
        self._runs = runs[: self.keep]

    def save(self) -> None:
        if self.path is not None:
            _write(self.path, json.dumps({"version": self.VERSION, "runs": self._runs}), "board")


def _place(entry: dict[str, Any]) -> tuple[str, str]:
    """Where an earlier run stands: by its end, then by its id among those that ended in the same second."""
    return (str(entry["ended"]), str(entry["id"]))


class Board:
    """Every task the gateway has observed and not yet cleared. See the module's docstring for the rules."""

    def __init__(self, path: Path | None = None, earlier: Earlier | None = None) -> None:
        self.path = path
        # v0.38: where a finished run goes when it is cleared; with none, it is only dropped.
        self.earlier = earlier
        # The thread number of a conversation, ``None`` when it is not a thread (the gateway's to say).
        self.thread_of: Callable[[int], int | None] = lambda chat: None
        self._tasks: dict[str, BoardTask] = {}
        self._where: dict[tuple[int, str], str] = {}  # (chat, agent id) -> task id
        self._workflows: dict[tuple[int, str], str] = {}  # (chat, workflow id) -> task id
        # (chat, turn) -> task id, for this launch only: the gateway's turn count starts again with each
        # launch, so a kept task is never found by its turn's number.
        self._turns: dict[tuple[int, int], str] = {}
        self._person_stops: set[tuple[int, str]] = set()  # (chat, agent or workflow id) the person asked to stop
        self._closing: dict[int, CloseCause] = {}
        # v0.37: why each closing engine is closing, when the gateway knows (``EndedWhy``).
        self._closing_why: dict[int, str | None] = {}
        self._dirty: dict[str, None] = {}
        self._gone: list[str] = []

    # --- reading --------------------------------------------------------------------

    def tasks(self) -> list[BoardTask]:
        return list(self._tasks.values())

    def task(self, task_id: str) -> BoardTask | None:
        return self._tasks.get(task_id)

    def task_of(self, chat: int, agent_id: str) -> BoardTask | None:
        return self._tasks.get(self._where.get((chat, agent_id), ""))

    def take_dirty(self) -> list[BoardTask]:
        """The tasks changed since the last call, each once, oldest change first."""
        out = [self._tasks[i] for i in self._dirty if i in self._tasks]
        self._dirty.clear()
        return out

    def run_task(self, run: str) -> BoardTask | None:
        """The task of the run a deployment calls ``run``, finished or not; none when the board has no such run."""
        task = self._tasks.get(_run_id(run))
        return task if task is not None and task.run is not None else None

    def open_runs(self) -> list[BoardTask]:
        """The runs that have not finished: the ones whose process the gateway still watches."""
        return [t for t in self._tasks.values() if t.run is not None and t.state != "finished"]

    def touch(self, chat: int) -> None:
        """``chat``'s tasks are to be sent again (its conversation ended: their owner now reads as closed)."""
        for task in self._tasks.values():
            if task.chat == chat:
                self._dirty[task.id] = None

    def has_changes(self) -> bool:
        return bool(self._dirty or self._gone)

    def open_ids(self, chat: int, turn: int) -> list[str]:
        """The agents and workflows ``chat`` started in ``turn`` that have not ended (what stopping that turn stops)."""
        out: list[str] = []
        for task in self._tasks.values():
            if task.chat == chat and task.turn == turn:
                if task.workflow_id and task.workflow_open:
                    out.append(task.workflow_id)
                out.extend(a.id for a in task.agents.values() if a.open)
        return out

    def take_gone(self) -> list[str]:
        """The ids of tasks cleared since the last call."""
        out, self._gone = self._gone, []
        return out

    # --- what the gateway saw -------------------------------------------------------

    def workflow_started(self, chat: int, turn: int, workflow_id: str, name: str, *, ts: str) -> None:
        if (chat, workflow_id) in self._workflows:
            return
        task = BoardTask(
            id=self._new_id(f"{chat}:w:{workflow_id}"), chat=chat, turn=turn, name=name, started=ts,
            workflow_id=workflow_id, workflow_open=True, thread=self.thread_of(chat),
        )
        self._tasks[task.id] = task
        self._workflows[(chat, workflow_id)] = task.id
        self._changed(task, save=True)

    def workflow_finished(self, chat: int, workflow_id: str, outcome: str, *, ts: str, why: str | None = None) -> None:
        task = self._tasks.get(self._workflows.get((chat, workflow_id), ""))
        if task is None or not task.workflow_open:
            return
        final = self._outcome(chat, outcome, workflow_id, None)
        said = self._why(chat, final, why)
        for agent in task.agents.values():
            if agent.open and agent.workflow_id == workflow_id:
                self._end(task, agent, final, None, ts, said)
        task.workflow_open = False
        task.workflow_outcome = final
        task.workflow_why = said
        self._settle(task, ts)
        self._changed(task, save=True)

    def started(
        self,
        chat: int,
        turn: int,
        agent_id: str,
        description: str,
        kind: AgentKind,
        *,
        ts: str,
        agent_type: str | None = None,
        workflow_id: str | None = None,
        parent: str | None = None,
    ) -> None:
        """An agent, a background command or a Monitor started; or one already known began a new run."""
        known = self.task_of(chat, agent_id)
        if known is not None:
            agent = known.agents[agent_id]
            if not agent.open:  # resumed: the same row, open again, in the task it began in
                self._person_stops.discard((chat, agent_id))  # an earlier stop does not mark this run
                agent.state, agent.ended, agent.reason, agent.step = "working", None, None, None
                known.ended = None
                self._changed(known, save=True)
            return
        task = (
            self._tasks.get(self._workflows.get((chat, workflow_id or ""), ""))
            or (self.task_of(chat, parent) if parent else None)
            or self._tasks.get(self._turns.get((chat, turn), ""))
        )
        if task is None:
            task = BoardTask(
                id=self._new_id(f"{chat}:t:{turn}"), chat=chat, turn=turn, name=description, started=ts,
                thread=self.thread_of(chat),
            )
            self._tasks[task.id] = task
            self._turns[(chat, turn)] = task.id
        task.agents[agent_id] = BoardAgent(
            id=agent_id, kind=kind, description=description, started=ts, agent_type=agent_type,
            parent=parent if parent and parent in task.agents else None, workflow_id=workflow_id,
        )
        task.ended = None
        self._where[(chat, agent_id)] = task.id
        self._changed(task, save=True)

    def progress(self, chat: int, agent_id: str, step: str | None) -> None:
        task = self.task_of(chat, agent_id)
        if task is None or not step:
            return
        agent = task.agents[agent_id]
        if not agent.open or (agent.step == step and task.last_stepped == agent_id):
            return
        agent.step = step
        task.last_stepped = agent_id
        self._changed(task, save=False)

    def model(self, chat: int, agent_id: str, model: str | None) -> None:
        task = self.task_of(chat, agent_id)
        if task is None or not model or task.agents[agent_id].model == model:
            return
        task.agents[agent_id].model = model
        self._changed(task, save=False)

    def finished(
        self, chat: int, agent_id: str, outcome: str, *, ts: str, summary: str | None = None, why: str | None = None
    ) -> None:
        """An agent ended. ``why``: what the caller saw of an end without the person (``EndedWhy``)."""
        task = self.task_of(chat, agent_id)
        if task is None:
            return
        agent = task.agents[agent_id]
        if not agent.open:
            return  # the first end stands
        final = self._outcome(chat, outcome, agent_id, agent)
        self._end(task, agent, final, summary, ts, self._why(chat, final, why))
        self._settle(task, ts)
        self._changed(task, save=True)

    def asked(self, chat: int, card_id: str, title: str, agent_id: str | None, *, ts: str) -> bool:
        """A card was asked. True when it belongs to an open agent on the board (else it is the conversation's own)."""
        task = self.task_of(chat, agent_id) if agent_id else None
        if task is None or not task.agents[agent_id or ""].open:
            return False
        task.asks[card_id] = (agent_id or "", _clip(title) or "")
        task.agents[agent_id or ""].state = "needs_you"
        self._changed(task, save=True)
        return True

    def answered(self, chat: int, card_id: str) -> None:
        """A card was answered, cancelled or withdrawn."""
        for task in self._tasks.values():
            if task.chat == chat and card_id in task.asks:
                agent_id, _ = task.asks.pop(card_id)
                agent = task.agents.get(agent_id)
                if agent is not None and agent.state == "needs_you" and not any(a == agent_id for a, _ in task.asks.values()):
                    agent.state = "working"
                self._changed(task, save=True)
                return

    # --- runs: what a deployment said, and what the gateway saw of its process (v0.38) ---

    def run_started(
        self, run: str, *, name: str, owner: str, process: ProcessRef, job: str | None, line: str | None, ts: str
    ) -> BoardTask:
        """A run was reported, with the process the gateway identified for it.

        A second report of a run that is still open changes its labels only
        (``name``, ``owner``, and ``line`` when one is given): the process,
        the job and the start stand. ``RunEnded`` for a run that has finished.
        """
        task = self._tasks.get(_run_id(run))
        if task is not None:
            agent = self._run_agent(run)
            task.name, task.owner, agent.description = name, owner, name
            if line is not None:
                agent.step, task.last_stepped = _clip(line), agent.id
            self._changed(task, save=True)
            return task
        task_id = _run_id(run)
        task = BoardTask(
            id=task_id, chat=None, turn=0, name=name, started=ts, run=run, job=job, owner=owner,
            process=(process.pid, process.started),
        )
        task.agents[task_id] = BoardAgent(id=task_id, kind="run", description=name, started=ts, step=_clip(line))
        task.last_stepped = task_id
        self._tasks[task_id] = task
        self._changed(task, save=True)
        return task

    def run_line(self, run: str, line: str | None) -> None:
        """The run says what it is doing now; none takes the line back. A label."""
        agent = self._run_agent(run)
        task = self._tasks[agent.id]
        step = _clip(line)
        if agent.step == step:
            return
        agent.step, task.last_stepped = step, agent.id
        # Saved: a run outlives the gateway, and comes back showing the line it last reported.
        self._changed(task, save=True)

    def run_reported(self, run: str, outcome: Literal["done", "failed"], reason: str | None) -> None:
        """The run says how it is about to end. Kept for ``run_gone``; no state moves while its process lives."""
        task = self._tasks[self._run_agent(run).id]
        task.reported, task.reported_reason = outcome, _clip(reason) if outcome == "failed" else None
        self.save()

    def run_gone(self, run: str, *, ts: str) -> None:
        """The gateway found the run's process gone: the run has ended.

        ``stopped`` when the person asked to stop it, else what it reported,
        else ``failed`` with ``RUN_SILENT_END``. Its open question goes with
        it. A run that already ended, or that the board does not have, is left
        alone: the first end stands.
        """
        task = self._tasks.get(_run_id(run))
        agent = task.agents.get(task.id) if task is not None and task.run is not None else None
        if task is None or agent is None or not agent.open:
            return
        if task.stop_requested is not None or (None, agent.id) in self._person_stops:
            outcome, reason = "stopped", None
        elif task.reported is not None:
            outcome, reason = task.reported, task.reported_reason
        else:
            outcome, reason = "failed", RUN_SILENT_END
        self._person_stops.discard((None, agent.id))  # a later run with this id starts unmarked
        self._end(task, agent, outcome, reason, ts)  # type: ignore[arg-type]
        task.detail, task.asked_in, task.options = None, None, []
        self._settle(task, ts)
        self._changed(task, save=True)

    def run_stop_requested(self, run: str, *, ts: str) -> None:
        """The person asked to stop the run, at ``ts``: when its process is gone, the end is theirs.

        Kept in the file, unlike a stop of a conversation's work: the run's
        process may outlive this gateway. The first request's time stands.
        ``RunUnknown`` and ``RunEnded`` as for a report.
        """
        task = self._tasks[self._run_agent(run).id]
        if task.stop_requested is None:
            task.stop_requested = ts
            self.save()

    def run_stop_withdrawn(self, run: str) -> None:
        """The run could not be signalled: whatever ends it later was not the person."""
        task = self._tasks.get(_run_id(run))
        if task is not None and task.run is not None and task.stop_requested is not None:
            task.stop_requested = None
            self._person_stops.discard((None, task.id))
            self.save()

    def run_stop_requested_at(self, run: str) -> str | None:
        """When the person asked to stop ``run``; none when they have not, or the board has no such run."""
        task = self._tasks.get(_run_id(run))
        return task.stop_requested if task is not None and task.run is not None else None

    def run_asked(
        self, run: str, ask: str, title: str, detail: str | None, *, ts: str, options: list[str] | None = None
    ) -> None:
        """The run asks the person something. One question is open per run: a second replaces the first.

        ``options`` are the answers it offers; they are kept with the question, to be shown when
        the person says where they will answer it.
        """
        agent = self._run_agent(run)
        task = self._tasks[agent.id]
        task.asks.clear()
        task.asks[ask] = (agent.id, _clip(title) or "")
        agent.state = "needs_you"
        task.detail, task.asked_in, task.options = detail, None, list(options or [])
        self._changed(task, save=True)

    def run_question(self, run: str) -> tuple[str, str] | None:
        """The run's open question as (its id, what is asked); none when it has none open."""
        task = self._tasks.get(_run_id(run))
        if task is None or task.run is None or not task.asks:
            return None
        ask, (_, title) = next(iter(task.asks.items()))
        return ask, title

    def run_placed(self, run: str, chat: int | None) -> None:
        """The run's open question is being answered in ``chat``; none puts it back in no conversation."""
        task = self._tasks.get(_run_id(run))
        if task is None or task.run is None or not task.asks or task.asked_in == chat:
            return
        task.asked_in = chat
        self._changed(task, save=True)

    def run_answered(self, run: str, ask: str) -> None:
        """The person answered the run's question ``ask``. An answer to a question no longer open changes nothing."""
        task = self._tasks.get(_run_id(run))
        if task is None or task.run is None or ask not in task.asks:
            return
        agent_id, _ = task.asks.pop(ask)
        agent = task.agents.get(agent_id)
        if agent is not None and agent.state == "needs_you":
            agent.state = "working"
        task.detail, task.asked_in, task.options = None, None, []
        self._changed(task, save=True)

    # --- the person's acts ----------------------------------------------------------

    def stop_requested(self, chat: int | None, ids: list[str]) -> list[str]:
        """The person asked to stop these agents (or workflows): their ``stopped`` ends are the person's.

        ``chat`` is none for a run (v0.38), whose one agent has the task's id.
        Returns the ids this request marked; one an earlier stop already marked is not among them,
        so withdrawing this request never undoes that one.
        """
        new = [i for i in ids if (chat, i) not in self._person_stops]
        self._person_stops.update((chat, i) for i in new)
        return new

    def stop_withdrawn(self, chat: int | None, ids: list[str]) -> None:
        """The engine refused to stop these: whatever ends them later was not the person."""
        self._person_stops.difference_update((chat, i) for i in ids)

    def closing(self, chat: int, cause: CloseCause, why: str | None = None) -> None:
        """``chat``'s engine is about to be closed; until ``closed``, its ``stopped`` ends are ``cause``.

        ``why`` (v0.37): with ``ended``, why the gateway is closing it, when that is a restart.
        """
        self._closing[chat] = cause
        self._closing_why[chat] = why

    def closed(self, chat: int) -> None:
        self._closing.pop(chat, None)
        self._closing_why.pop(chat, None)
        self._person_stops = {key for key in self._person_stops if key[0] != chat}

    def clear_finished(self, chat: int | None = None, *, runs: bool = False) -> list[str]:
        """Remove every finished task (the person's new Main session), or only ``chat``'s; the ids removed.

        Every finished task takes finished runs with it (v0.38). One
        conversation's does not, since no conversation owns a run, unless
        ``runs`` says so: where there is no Main, a session's renewal is
        the person's new start, and the finished runs go with that
        session's own finished work.
        """
        gone = [
            t.id for t in self._tasks.values()
            if t.state == "finished" and (chat is None or t.chat == chat or (runs and t.chat is None))
        ]
        for task_id in gone:
            task = self._tasks.pop(task_id)
            self._dirty.pop(task_id, None)
            if task.chat is None:  # a run: found by its id alone, so there is nothing more to forget
                if self.earlier is not None and task.run is not None:
                    self.earlier.add(_earlier_entry(task))
                continue
            for agent_id in task.agents:
                self._where.pop((task.chat, agent_id), None)
            if task.workflow_id and self._workflows.get((task.chat, task.workflow_id)) == task_id:
                del self._workflows[(task.chat, task.workflow_id)]
            if self._turns.get((task.chat, task.turn)) == task_id:
                del self._turns[(task.chat, task.turn)]
        if gone:
            self._gone.extend(gone)
            self.save()
        return gone

    # --- the file -------------------------------------------------------------------

    def load(self, *, now: str) -> None:
        """Read the kept list after a start. Whatever was open has ended: the engines that ran it are gone.

        A run (v0.38) is the exception: no engine ran it, so it is left as it
        was, open question and all, for the gateway to look at its process
        again. Only where it was being answered is forgotten: that
        conversation's card did not outlive the gateway.
        """
        if self.path is None or not self.path.exists():
            return
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
            tasks = [_task_from(entry) for entry in raw["tasks"]] if raw.get("version") in READABLE_VERSIONS else []
        except Exception:
            log.exception("board: %s could not be read; starting with an empty board", self.path)
            return
        changed = False
        for task in tasks:
            if task.chat is None:
                if task.asked_in is not None:
                    task.asked_in, changed = None, True
                self._tasks[task.id] = task
                continue
            task.asks.clear()
            for agent in task.agents.values():
                if agent.open:
                    agent.state, agent.ended, agent.ended_why, changed = "ended", now, "restart", True
            if task.workflow_open:
                task.workflow_open, task.workflow_outcome, task.workflow_why, changed = False, "ended", "restart", True
            if task.ended is None:
                task.ended, changed = now, True
            self._tasks[task.id] = task
            for agent_id in task.agents:
                self._where[(task.chat, agent_id)] = task.id
        if changed:
            self.save()

    def save(self) -> None:
        if self.path is None:
            return
        body = json.dumps({"version": FILE_VERSION, "tasks": [asdict(task) for task in self._tasks.values()]})
        _write(self.path, body, "board")

    # --- inside ---------------------------------------------------------------------

    def _outcome(self, chat: int, outcome: str, subject: str, agent: BoardAgent | None) -> Outcome:
        """``outcome`` as the board says it: a ``stopped`` end is the person's only when they caused it."""
        if outcome in ("done", "failed"):
            return outcome  # type: ignore[return-value]
        if chat in self._closing:
            return self._closing[chat]
        owners = {subject}
        task = self.task_of(chat, subject)
        seen = agent
        while seen is not None:  # the agent that owns it, and that one's owner
            if seen.workflow_id:
                owners.add(seen.workflow_id)
            if not seen.parent or seen.parent in owners or task is None:
                break
            owners.add(seen.parent)
            seen = task.agents.get(seen.parent)
        return "stopped" if any((chat, owner) in self._person_stops for owner in owners) else "ended"

    def _why(self, chat: int, final: str, seen: str | None) -> str | None:
        """Why an end that came out ``ended`` happened: the closing gateway's reason, else what the caller saw."""
        if final != "ended":
            return None
        if chat in self._closing:
            return self._closing_why.get(chat)
        return seen

    def _run_agent(self, run: str) -> BoardAgent:
        """The one agent of ``run``, still open. ``RunUnknown`` when there is no such run, ``RunEnded`` when it finished."""
        task = self._tasks.get(_run_id(run))
        agent = task.agents.get(task.id) if task is not None and task.run is not None else None
        if agent is None:
            raise RunUnknown(run)
        if not agent.open:
            raise RunEnded(run)
        return agent

    def _new_id(self, base: str) -> str:
        """``base``, or ``base.2``, ``base.3``… when a task kept from an earlier launch already has it."""
        task_id, n = base, 1
        while task_id in self._tasks:
            n += 1
            task_id = f"{base}.{n}"
        return task_id

    def _end(
        self, task: BoardTask, agent: BoardAgent, outcome: Outcome, summary: str | None, ts: str, why: str | None = None
    ) -> None:
        agent.state, agent.ended = outcome, ts
        agent.ended_why = why if outcome == "ended" else None
        agent.reason = _clip(summary) if outcome == "failed" else None
        for card_id in [c for c, (asker, _) in task.asks.items() if asker == agent.id]:
            del task.asks[card_id]

    def _settle(self, task: BoardTask, ts: str) -> None:
        task.ended = ts if task.state == "finished" else None

    def _changed(self, task: BoardTask, *, save: bool) -> None:
        self._dirty[task.id] = None
        if save:
            self.save()


RUN_ID_PREFIX = "run-"


def _run_id(run: str) -> str:
    """The id of ``run``'s task, and of the one agent on it. No conversation's task has this form."""
    return RUN_ID_PREFIX + run


def is_run_id(task_id: str) -> bool:
    """Whether ``task_id`` is a run's task (a conversation's begins with its conversation's number)."""
    return task_id.startswith(RUN_ID_PREFIX)


def _earlier_entry(task: BoardTask) -> dict[str, Any]:
    """A finished run as ``Earlier`` keeps it."""
    return {
        "id": task.id,
        "name": task.name,
        "owner": task.owner,
        "job": task.job,
        "outcome": task.outcome,
        "reason": next((a.reason for a in task.agents.values() if a.state == "failed" and a.reason), None),
        "started": task.started,
        "ended": task.ended,
    }


def _task_from(entry: dict[str, Any]) -> BoardTask:
    agents = {key: BoardAgent(**value) for key, value in entry.pop("agents").items()}
    asks = {key: (value[0], value[1]) for key, value in entry.pop("asks", {}).items()}
    process = entry.pop("process", None)
    return BoardTask(**entry, agents=agents, asks=asks, process=(int(process[0]), str(process[1])) if process else None)


# --- from the gateway's events to the board, and from the board to the wire --------


class AgentDetails(Protocol):
    """What ``AgentTracker`` knows of an agent beyond its frames: (its model, the agent that started it)."""

    def detail(self, agent_id: str) -> tuple[str | None, str | None]: ...


# A card's tool call is kept this many per conversation while its owner is not known yet.
CALLS_KEPT = 512


class BoardFeed:
    """Tells a ``Board`` what the gateway's own events show. One per gateway.

    Which agent a card belongs to is observed, not reported: a subagent's
    tool call goes out as ``tool.started`` with its ``agent_id``, and the card
    for that call carries the same ``tool_use_id``. Either may come first, so
    a card whose call is not known yet waits for it.
    """

    def __init__(self, board: Board) -> None:
        self.board = board
        self._call_owner: dict[int, dict[str, str]] = {}  # chat -> tool_use_id -> agent id
        self._waiting: dict[int, dict[str, CardAsk]] = {}  # chat -> tool_use_id -> a card with no owner yet

    def observe(self, chat: int, event: ServerMessage, details: AgentDetails | None = None) -> None:
        board = self.board
        if isinstance(event, AgentStarted):
            model, parent = details.detail(event.id) if details is not None else (None, None)
            kind: AgentKind = event.task or ("workflow" if event.workflow_id else "agent")
            board.started(
                chat, event.turn, event.id, event.description, kind, ts=event.ts,
                agent_type=event.kind if kind == "agent" else None, workflow_id=event.workflow_id, parent=parent,
            )
            board.model(chat, event.id, model)
        elif isinstance(event, AgentProgress):
            board.progress(chat, event.id, event.step)
            if details is not None:
                board.model(chat, event.id, details.detail(event.id)[0])
        elif isinstance(event, AgentFinished):
            board.finished(chat, event.id, event.outcome, ts=event.ts, summary=event.summary, why=self._lost(details))
        elif isinstance(event, WorkflowStarted):
            board.workflow_started(chat, event.turn, event.id, event.name, ts=event.ts)
        elif isinstance(event, WorkflowFinished):
            board.workflow_finished(chat, event.id, event.outcome, ts=event.ts, why=self._lost(details))
        elif isinstance(event, ToolStarted):
            if event.agent_id:
                owners = self._call_owner.setdefault(chat, {})
                owners[event.tool_use_id] = event.agent_id
                while len(owners) > CALLS_KEPT:
                    del owners[next(iter(owners))]
                card = self._waiting.get(chat, {}).pop(event.tool_use_id, None)
                if card is not None:
                    board.asked(chat, card.id or "", card.title, event.agent_id, ts=card.ts)
        elif isinstance(event, CardAsk):
            call = event.tool_use_id
            owner = self._call_owner.get(chat, {}).get(call or "")
            if owner is not None:
                board.asked(chat, event.id or "", event.title, owner, ts=event.ts)
            elif call:
                self._waiting.setdefault(chat, {})[call] = event
        elif isinstance(event, (CardAnswered, CardCancel)):
            waiting = self._waiting.get(chat, {})
            for call in [c for c, card in waiting.items() if card.id == event.id]:
                del waiting[call]
            board.answered(chat, event.id or "")

    @staticmethod
    def _lost(details: AgentDetails | None) -> str | None:
        """``engine`` when these ends come from an engine that went away by itself (v0.37)."""
        return "engine" if getattr(details, "engine_lost", False) else None

    def closed(self, chat: int) -> None:
        """``chat``'s engine is gone: forget what was kept for it."""
        self._call_owner.pop(chat, None)
        self._waiting.pop(chat, None)
        self.board.closed(chat)


def stoppable(agent: BoardAgent) -> bool:
    """Whether the person can stop this one by itself: a workflow's agents stop with their workflow."""
    return agent.open and agent.kind != "workflow"


def stop_targets(task: BoardTask, agent_id: str | None) -> list[str]:
    """The engine task ids to stop: one agent, or everything open on the task.

    Stopping an agent stops what it started, so only the outermost open ones
    are named; a workflow is stopped whole, by its own id.
    """
    if agent_id is not None:
        agent = task.agents.get(agent_id)
        return [agent_id] if agent is not None and stoppable(agent) else []
    targets = [task.workflow_id] if task.workflow_id and task.workflow_open else []
    for agent in task.agents.values():
        owner = task.agents.get(agent.parent or "")
        if stoppable(agent) and not (owner is not None and owner.open):
            targets.append(agent.id)
    return targets


def row(
    task: BoardTask, *, owner_closed: bool = False, engine_alive: bool = True, schedule_words: str | None = None
) -> BoardTaskRow:
    """``task`` in its wire form.

    ``owner_closed`` and ``engine_alive`` are about the owning conversation,
    so a run (v0.38) takes neither: it has no conversation to have ended, and
    it can be stopped for as long as it is open. ``schedule_words`` is the
    schedule of the job a run is a run of, in the deployment's words.
    """
    is_run = task.run is not None
    return BoardTaskRow(
        id=task.id,
        chat=task.chat,
        name=task.name,
        state=task.state,
        started=task.started,
        thread=task.thread,
        owner_closed=owner_closed and not is_run,
        outcome=task.outcome,
        ended=task.ended,
        ended_why=task.ended_why,  # type: ignore[arg-type]
        line=task.line,
        # A run's question is not a card of any conversation until the person says where to answer it.
        asks=[] if is_run else list(task.asks),
        counts=task.counts(),
        models=task.models(),
        owner=task.owner,
        job=task.job,
        when=schedule_words if is_run else None,
        detail=task.detail,
        can_answer=is_run and bool(task.asks) and task.asked_in is None,
        asked_in=task.asked_in,
        can_stop=is_run and task.state != "finished",
        agents=[
            BoardAgentRow(
                id=a.id, kind=a.kind, description=a.description, state=a.state, started=a.started, ended=a.ended,
                agent_type=a.agent_type, step=a.step if a.open else None, model=a.model, parent=a.parent,
                reason=a.reason, can_stop=(engine_alive or is_run) and stoppable(a),
                ended_why=a.ended_why if a.state == "ended" else None,  # type: ignore[arg-type]
            )
            for a in task.agents.values()
        ],
    )
