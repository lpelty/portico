"""v0.26.4: the diagnostics switch — the deployment's maintainer agent looks at the conversation view's behaviour.

Everything lives under ``<state>/diagnostics/``: the ``on`` file is the switch, ``README`` says what
the folder is, and the recordings, traces and captures other parts write sit beside them. Nothing is
ever written at the state directory's root. Paths in, effects out; the callers are
``portico-gateway diagnostics`` (``__main__.cmd_diagnostics``) and, from v0.37, the app's Settings
through the gateway (``diagnostics.*`` frames).

v0.37 (PORT-169): turning the switch off keeps what was recorded; ``clear`` is the delete, and with
the switch on it leaves the switch on and an empty record. ``LIMIT_BYTES`` is the size the app keeps
the folder under; the gateway only reports it.
"""

from __future__ import annotations

import os
import shutil
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path

from portico_gateway.state import StateDir

DIRNAME = "diagnostics"
SWITCH = "on"
CAPTURES = "captures"
# v0.37: past this the app drops the oldest recordings, then the oldest captures.
LIMIT_BYTES = 200_000_000
README_TEXT = (
    "Diagnostics for the deployment's maintainer agent to look at the conversation view's behaviour. "
    "Off unless turned on here. Recordings hold sizes, counts and ids, never text, and stay on this machine."
)


def diagnostics_dir(state: StateDir) -> Path:
    return state.path / DIRNAME


def turn_on(state: StateDir) -> Path:
    """Create ``<state>/diagnostics/`` (0700) with the ``on`` switch (0600) and the README; safe to repeat."""
    d = diagnostics_dir(state)
    d.mkdir(mode=0o700, exist_ok=True)
    d.chmod(0o700)
    readme = d / "README"
    fd = os.open(readme, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(README_TEXT + "\n")
    readme.chmod(0o600)
    switch = d / SWITCH
    fd = os.open(switch, os.O_WRONLY | os.O_CREAT, 0o600)
    os.close(fd)
    switch.chmod(0o600)
    return d


class DiagnosticsError(OSError):
    """``turn_off`` could not delete everything; the message names what remains."""


def turn_off(state: StateDir) -> None:
    """Remove the switch and nothing else (v0.37): what was recorded stays until ``clear``.

    A ``diagnostics`` symlink is left alone: nothing is reached through it.
    """
    d = diagnostics_dir(state)
    if d.is_symlink() or not d.is_dir():
        return
    (d / SWITCH).unlink(missing_ok=True)


def clear(state: StateDir) -> int:
    """Delete everything recorded; return the files removed (0 when absent). With the switch on, it stays on.

    The whole directory goes, and nothing else; when recording was on, the directory, the README
    and the switch are made again, so a new record starts. A ``diagnostics`` symlink is unlinked,
    never followed. Raises ``DiagnosticsError`` naming what remains when the directory is still
    there afterwards.
    """
    d = diagnostics_dir(state)
    if d.is_symlink():
        d.unlink()
        return 0
    if not d.is_dir():
        return 0
    was_on = (d / SWITCH).is_file()
    removed = sum(1 for p in d.rglob("*") if p.is_file() or p.is_symlink())
    errors: list[str] = []
    # The switch first: the app polls it and stops writing, so it cannot make ``trace.log`` again mid-delete.
    try:
        (d / SWITCH).unlink(missing_ok=True)
    except OSError as e:
        errors.append(f"{d / SWITCH}: {e.strerror or e}")
    shutil.rmtree(d, onexc=lambda _fn, path, exc: errors.append(f"{path}: {getattr(exc, 'strerror', None) or exc}"))
    if d.exists() or d.is_symlink():
        left = sorted(p.relative_to(d).as_posix() for p in d.rglob("*")) if d.is_dir() else []
        detail = "; ".join(errors[:3]) or "unknown error"
        if was_on and d.is_dir() and not d.is_symlink():
            try:  # recording stays as it was, also when the delete did not finish
                turn_on(state)
            except OSError:
                pass
        raise DiagnosticsError(f"could not delete {d} ({detail}); remains: {', '.join(left[:10]) or 'the directory'}")
    if was_on:
        turn_on(state)
    return removed


def status(state: StateDir) -> dict:
    """``{"on": bool, "files": [{"name": relative path, "bytes": size}]}``, files sorted by name."""
    d = diagnostics_dir(state)
    files = sorted(
        ({"name": p.relative_to(d).as_posix(), "bytes": p.stat().st_size} for p in d.rglob("*") if p.is_file()),
        key=lambda f: f["name"],
    ) if d.is_dir() else []
    return {"on": (d / SWITCH).is_file(), "files": files}


@dataclass(frozen=True)
class Summary:
    """What Settings shows (v0.37): whether recording is on, since when, and how much is kept.

    ``bytes`` counts what was recorded (not the switch or the README). ``first`` and ``last`` are
    when the oldest kept file was made and when the newest was last written; ``last_capture`` is
    when the newest capture was taken. Times are UTC instants; each is ``None`` when there is nothing.
    """

    on: bool
    since: str | None
    bytes: int
    first: str | None
    last: str | None
    last_capture: str | None


def _instant(seconds: float) -> str:
    return datetime.fromtimestamp(seconds, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def summary(state: StateDir) -> Summary:
    """Read the folder once; a file that goes away while it is read is skipped. Never follows a symlink."""
    d = diagnostics_dir(state)
    if d.is_symlink() or not d.is_dir():
        return Summary(False, None, 0, None, None, None)
    since: str | None = None
    try:
        since = _instant((d / SWITCH).stat().st_mtime) if (d / SWITCH).is_file() else None
    except OSError:
        pass
    total = 0
    made: list[float] = []
    written: list[float] = []
    for path in d.rglob("*"):
        try:
            if path.is_symlink() or not path.is_file() or path.parent == d and path.name in (SWITCH, "README"):
                continue
            st = path.stat()
        except OSError:
            continue
        total += st.st_size
        made.append(getattr(st, "st_birthtime", st.st_mtime))
        written.append(st.st_mtime)
    captured: list[float] = []
    captures = d / CAPTURES
    if captures.is_dir() and not captures.is_symlink():
        for path in captures.iterdir():
            try:
                if path.is_dir() and not path.is_symlink():
                    captured.append(path.stat().st_mtime)
            except OSError:
                continue
    return Summary(
        on=since is not None,
        since=since,
        bytes=total,
        first=_instant(min(made)) if made else None,
        last=_instant(max(written)) if written else None,
        last_capture=_instant(max(captured)) if captured else None,
    )


def capture_dir(state: StateDir, name: str) -> Path | None:
    """The folder of the capture called ``name``, when it is a real folder directly inside ``captures/``; else ``None``."""
    if not name or name in (".", "..") or "/" in name or "\\" in name or name.startswith("."):
        return None
    d = diagnostics_dir(state)
    captures = d / CAPTURES
    path = captures / name
    for part in (d, captures, path):
        if part.is_symlink() or not part.is_dir():
            return None
    return path
