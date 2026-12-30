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

Nothing here knows the Board. The functions block for as long as ``ps`` takes
(at most ``PS_TIMEOUT_SECONDS``), so a caller on the event loop runs them in a
thread.
"""

from __future__ import annotations

import os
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


def _started(pid: int) -> str | None:
    """The start time ``ps`` prints for ``pid``; ``None`` when no such process is running. ``LookFailed`` when ``ps`` did not say.

    ``ps -p`` on an id no process has exits 1 and prints nothing: only that
    is "no such process". Any other failure is a look that failed.

    A process that has exited and waits for its parent to collect it (state
    ``Z``) still has its id and its start time, and is not running: it is
    gone, the same as one whose id is free.
    """
    if pid <= 1:
        return None
    try:
        done = subprocess.run(
            [shutil.which("ps") or "/bin/ps", "-o", "stat=", "-o", "lstart=", "-p", str(pid)],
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
    state, _, started = done.stdout.strip().partition(" ")
    if state.startswith("Z"):
        return None
    return started.strip() or None


def identify(pid: int) -> ProcessRef | None:
    """The process running as ``pid`` now; ``None`` when there is none (or only an exited one), or ``pid`` is 1 or less.

    ``LookFailed`` when the look failed.
    """
    started = _started(pid)
    return ProcessRef(pid, started) if started is not None else None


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
