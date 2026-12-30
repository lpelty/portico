"""A process the gateway did not start (v0.38): say which one it is, whether it still lives, and signal it.

A deployment's run is a process of its own. The gateway is told its process
id and nothing more; it reads the time that process started itself
(``ps -o lstart=``) and keeps the two together as a ``ProcessRef``. A process
id is used again once its process has ended, so the id alone never says "the
run": a later process with the same id has another start time and is not it.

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


def _started(pid: int) -> str | None:
    """The start time ``ps`` prints for ``pid``; ``None`` when there is no such process or ``ps`` did not say."""
    if pid <= 1:
        return None
    try:
        done = subprocess.run(
            [shutil.which("ps") or "/bin/ps", "-o", "lstart=", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=PS_TIMEOUT_SECONDS,
            # The C locale: the same process must read the same in every launch of the gateway.
            env={**os.environ, "LC_ALL": "C"},
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if done.returncode != 0:
        return None
    return done.stdout.strip() or None


def identify(pid: int) -> ProcessRef | None:
    """The process that has ``pid`` now; ``None`` when there is none, or ``pid`` is 1 or less."""
    started = _started(pid)
    return ProcessRef(pid, started) if started is not None else None


def alive(ref: ProcessRef) -> bool:
    """Whether ``ref``'s process is still there: the id exists and started when ``ref`` says."""
    return _started(ref.pid) == ref.started


def group_is_safe(ref: ProcessRef, own_pid: int | None = None) -> bool:
    """Whether signalling ``ref``'s whole process group would leave the caller alone.

    False when the process is the caller (``own_pid``, this process when not
    given), when its group is the caller's own, and when its group cannot be
    read.
    """
    own = os.getpid() if own_pid is None else own_pid
    if ref.pid <= 1 or ref.pid == own:
        return False
    try:
        return os.getpgid(ref.pid) != os.getpgid(own)
    except OSError:
        return False


def signal_run(ref: ProcessRef, sig: int) -> bool:
    """Send ``sig`` to ``ref``'s process group, or to the one process when its group is not safe to signal.

    The process is checked again first, so a later process that took the id is
    never signalled. False when it was already gone, or could not be signalled.
    """
    if not alive(ref):
        return False
    try:
        if group_is_safe(ref):
            os.killpg(os.getpgid(ref.pid), sig)
        else:
            os.kill(ref.pid, sig)
    except (ProcessLookupError, PermissionError):
        return False
    return True
