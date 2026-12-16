"""v0.35: summarizing a long conversation the person has stepped away from, as Claude Code does in a terminal.

Claude Code compacts an idle conversation in its own interactive sessions
only; one that runs through the SDK is left alone. So the gateway does it,
on the same conditions (read in Claude Code 2.1.310): the conversation is
long, it has been idle for about 54 minutes, automatic compaction is on,
and it is on the one-hour prompt cache, which is about to expire.

The switch is Claude Code's own setting, ``idleCompaction``, so the app and
the terminal agree. It is written to one file: the deployment's Claude
settings file when ``claude_settings`` names one (it wins over the person's
and the project's settings), else the person's own Claude settings file.
"""

from __future__ import annotations

import json
import logging
import os
import stat
import tempfile
from collections.abc import Iterable, Mapping
from pathlib import Path
from typing import Any

log = logging.getLogger(__name__)

SETTING = "idleCompaction"
MIN_TOKENS_ENV = "CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS"
MIN_TOKENS = 200_000
# Idle this long, the conversation is summarized; after an hour the cache is gone
# (the Mac slept through it, say) and a summary would only cost a full read.
IDLE_SECONDS = 54 * 60.0
CACHE_SECONDS = 60 * 60.0
# How often the gateway looks.
CHECK_SECONDS = 60.0
# A summary that has not finished by then is stopped, so a waiting message goes.
RUN_SECONDS = 10 * 60.0


class NotSaved(Exception):
    """The switch could not be written; the message is one line for the person."""


def person_settings(environ: Mapping[str, str]) -> Path:
    """The person's own Claude settings file (``$CLAUDE_CONFIG_DIR`` or ``~/.claude``)."""
    return Path(environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude").expanduser() / "settings.json"


def switch_file(claude_settings: str | None, environ: Mapping[str, str]) -> Path:
    """The one file the switch is written to."""
    return Path(claude_settings) if claude_settings is not None else person_settings(environ)


def _object(path: Path) -> dict[str, Any] | None:
    """The file's JSON object, or ``None`` when there is none to read."""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def is_on(files: Iterable[Path]) -> bool:
    """The setting as Claude Code resolves it: the first file that has it says; on when none does."""
    for path in files:
        value = (_object(path) or {}).get(SETTING)
        if isinstance(value, bool):
            return value
    return True


def setting_files(claude_settings: str | None, environ: Mapping[str, str], folder: Path | None = None) -> list[Path]:
    """The files that may hold the setting, strongest first; ``folder`` adds that conversation's project."""
    files = [Path(claude_settings)] if claude_settings is not None else []
    if folder is not None:
        files += [folder / ".claude" / "settings.local.json", folder / ".claude" / "settings.json"]
    return [*files, person_settings(environ)]


def write_switch(path: Path, enabled: bool) -> None:
    """Set the one key in ``path``, leaving the rest as it is; by atomic rename, through a symlink.

    A missing file is made when its folder exists. A file that is not a JSON
    object is never written over: ``NotSaved``.
    """
    target = path.resolve()
    try:
        raw = target.read_text(encoding="utf-8")
        mode = stat.S_IMODE(target.stat().st_mode)
    except FileNotFoundError:
        raw, mode = "{}", 0o600
    except (OSError, ValueError) as e:
        raise NotSaved(f"{path} could not be read") from e
    try:
        data = json.loads(raw)
    except ValueError as e:
        raise NotSaved(f"{path} is not valid JSON, so it was left as it is") from e
    if not isinstance(data, dict):
        raise NotSaved(f"{path} is not a JSON object, so it was left as it is")
    data[SETTING] = enabled
    tmp: str | None = None
    try:
        fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=f".{target.name}.")
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            out.write(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
            out.flush()
            os.fsync(out.fileno())  # the contents are on disk before the name points at them
        os.chmod(tmp, mode)
        os.replace(tmp, target)
    except OSError as e:
        if tmp is not None:
            Path(tmp).unlink(missing_ok=True)
        raise NotSaved(f"{path} could not be written") from e


def min_tokens(environ: Mapping[str, str]) -> int:
    """How long a conversation must be, in tokens: Claude Code's own variable, else its default."""
    try:
        value = int(environ.get(MIN_TOKENS_ENV, ""))
    except ValueError:
        return MIN_TOKENS
    return value if value > 0 else MIN_TOKENS


def is_due(now: float, idle_since: float | None) -> bool:
    """Idle for about 54 minutes, and not so long that the cache has gone. Wall-clock seconds, so a sleep counts."""
    return idle_since is not None and IDLE_SECONDS <= now - idle_since < CACHE_SECONDS
