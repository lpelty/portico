"""A process the gateway did not start (v0.38): say which one it is, whether it still lives, and signal it.

A deployment's run is a process of its own. The gateway is told its process
id and nothing more; it reads the time that process started itself
(``ps -o lstart=``) and keeps the two together as a ``ProcessRef``. A process
id is used again once its process has ended, so the id alone never says "the
run": a later process with the same id has another start time and is not it.

Looking at a process has three answers: it is the run, it is gone (or is
another process now), or the look failed (``LookFailed``: ``ps`` could not be
run, timed out, or failed for another reason than finding no such process).
A look that failed says nothing about the process, and is never a death.

A run's first report is refused for one kind of process (``identify_run``,
``TerminalShell``): a terminal's own shell. ``--pid $$`` typed at a prompt
names it, and Stop would end the person's terminal. It is known by two
things read in the same look: it has a controlling terminal, and it either
leads that terminal's session or is a login shell (its name begins with
``-``). A shell somebody started by hand inside a terminal is neither, and
is not recognised.

Nothing here knows the Board. The functions block for as long as ``ps`` takes
(at most ``PS_TIMEOUT_SECONDS``), so a caller on the event loop runs them in a
thread.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
from dataclasses import dataclass

PS_TIMEOUT_SECONDS = 2.0


@dataclass(frozen=True)
class ProcessRef:
    """One process: its id and the start time ``ps -o lstart=`` printed for it, stripped."""

    pid: int
    started: str


class LookFailed(Exception):
    """``ps`` could not be asked about a process: nothing is known of it, alive or gone."""


class TerminalShell(Exception):
    """The process is a terminal's own shell, which is never a run: Stop would end the person's terminal."""


@dataclass(frozen=True)
class _Seen:
    """What one ``ps`` said of a running process."""

    state: str  # ``ps -o stat=``: the state's letter, then flags (``s``: it leads its session)
    terminal: str | None  # its controlling terminal, ``None`` when it has none
    started: str
    name: str  # ``ps -o comm=``: a login shell's begins with ``-``

    @property
    def terminal_shell(self) -> bool:
        return self.terminal is not None and ("s" in self.state or self.name.startswith("-"))


# One line of ``ps -o stat= -o tty= -o lstart= -o comm=``. The start time is five words
# (kept with the spaces ps put between them); the name comes last because it may hold spaces.
_PS_LINE = re.compile(r"(\S+)\s+(\S+)\s+(\S+\s+\S+\s+\S+\s+\S+\s+\S+)(?:\s+(.*))?")
_NO_TERMINAL = {"??", "?", "-"}


def _look(pid: int) -> _Seen | None:
    """What ``ps`` says of ``pid``; ``None`` when no such process is running. ``LookFailed`` when ``ps`` did not say.

    ``ps -p`` on an id no process has exits 1 and prints nothing: only that
    is "no such process". Any other failure is a look that failed, and so is
    a line that cannot be read.

    A process that has exited and waits for its parent to collect it (state
    ``Z``) still has its id and its start time, and is not running: it is
    gone, the same as one whose id is free.
    """
    if pid <= 1:
        return None
    try:
        done = subprocess.run(
            [shutil.which("ps") or "/bin/ps", "-o", "stat=", "-o", "tty=", "-o", "lstart=", "-o", "comm=", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=PS_TIMEOUT_SECONDS,
            # The C locale: the same process must read the same in every launch of the gateway.
            env={**os.environ, "LC_ALL": "C"},
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise LookFailed(f"ps could not be asked about process {pid}: {e}") from None
    if done.returncode != 0:
        if done.returncode == 1 and not done.stdout.strip():
            return None
        raise LookFailed(f"ps could not be asked about process {pid}: it exited {done.returncode}")
    line = done.stdout.strip()
    if line.startswith("Z"):
        return None
    read = _PS_LINE.fullmatch(line)
    if read is None:
        raise LookFailed(f"ps could not be asked about process {pid}: its answer could not be read")
    state, terminal, started, name = read.groups()
    return _Seen(state, None if terminal in _NO_TERMINAL else terminal, started, name or "")


def _started(pid: int) -> str | None:
    """The start time ``ps`` prints for ``pid``; ``None`` when no such process is running. ``LookFailed`` when ``ps`` did not say."""
    seen = _look(pid)
    return seen.started if seen is not None else None


def identify(pid: int) -> ProcessRef | None:
    """The process running as ``pid`` now; ``None`` when there is none (or only an exited one), or ``pid`` is 1 or less.

    ``LookFailed`` when the look failed.
    """
    started = _started(pid)
    return ProcessRef(pid, started) if started is not None else None


def identify_run(pid: int) -> ProcessRef | None:
    """``identify`` for a run's first report: the same one look, and ``TerminalShell`` when the process is a terminal's own shell.

    That is a process with a controlling terminal that leads the terminal's
    session, or is a login shell. A process with no terminal (a scheduler's
    job) is never refused, nor is a script started at a prompt.
    """
    seen = _look(pid)
    if seen is None:
        return None
    if seen.terminal_shell:
        raise TerminalShell(f"process {pid} is a terminal's own shell")
    return ProcessRef(pid, seen.started)


def alive(ref: ProcessRef) -> bool:
    """Whether ``ref``'s process is still running: the id exists, started when ``ref`` says, and has not exited.

    ``LookFailed`` when the look failed: that is neither answer.
    """
    return _started(ref.pid) == ref.started


def group_is_safe(ref: ProcessRef, own_pid: int | None = None) -> bool:
    """Whether signalling ``ref``'s whole process group reaches the run and what it started, and nothing else.

    True only when the process leads its group (the group's id is its own
    id) and that group is not the caller's. A process that is one member of
    somebody else's group (a job a shell started beside others, say) shares
    it with processes that are not the run. False as well when the process
    is the caller (``own_pid``, this process when not given) and when its
    group cannot be read.
    """
    own = os.getpid() if own_pid is None else own_pid
    if ref.pid <= 1 or ref.pid == own:
        return False
    try:
        group = os.getpgid(ref.pid)
        return group == ref.pid and group != os.getpgid(own)
    except OSError:
        return False


def signal_run(ref: ProcessRef, sig: int) -> bool:
    """Send ``sig`` to ``ref``'s process group when the run leads it (``group_is_safe``), else to the one process.

    The process is checked again first, so a later process that took the id is
    never signalled. False when it was already gone, or could not be signalled.
    ``LookFailed``, and no signal, when that check could not be made.
    """
    if not alive(ref):
        return False
    try:
        if group_is_safe(ref):
            os.killpg(ref.pid, sig)
        else:
            os.kill(ref.pid, sig)
    except (ProcessLookupError, PermissionError):
        return False
    return True
