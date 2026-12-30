"""The number a session shows, from the deployment (v0.11 decision 5, item 55; v0.37).

A deployment that numbers its own sessions (a session log, a counter of
its own) sets ``[sessions] next_number`` to a command whose stdout is the
number the next session should have. The gateway runs it with ``/bin/sh
-c`` when a new session starts, bounded by ``NEXT_NUMBER_TIMEOUT`` seconds,
the same way it runs ``[deployment] status``.

v0.37: the number is what the session shows, not what Portico files it
under. A chat keeps an identity from Portico's own counter, which is never
reused; the deployment's number is shown beside it, also when it is below
that counter or one another chat already shows. Anything that does not give
a usable number (the command fails, times out, or prints something that is
not a whole number above zero) leaves the chat showing its own number, with
one log line saying why. Portico never knows what the number means.
"""

from __future__ import annotations

import logging

from .lifecycle import run_command

log = logging.getLogger(__name__)

# How long the command may take before Portico counts for itself.
NEXT_NUMBER_TIMEOUT = 2.0


class NoNumber(Exception):
    """The command gave no usable number; the message is why, one line."""


async def number_from_command(command: str, timeout: float = NEXT_NUMBER_TIMEOUT) -> int:
    """Run ``command``; its stdout as a whole number above zero, or ``NoNumber`` saying why."""
    out: list[str] = []
    err: list[str] = []

    async def seen(line: str) -> None:
        out.append(line)

    async def said(line: str) -> None:
        err.append(line)

    try:
        code = await run_command(command, seen, timeout, on_stderr=said)
    except TimeoutError:
        raise NoNumber(f"timed out after {timeout:g} s") from None
    except OSError as e:
        raise NoNumber(f"could not start: {e}") from None
    if code != 0:
        last = (err or out or [None])[-1]
        raise NoNumber(f"exited {code}" + (f": {last.strip()[:200]}" if last else ""))
    text = "\n".join(out).strip()
    try:
        number = int(text)
    except ValueError:
        raise NoNumber(f"printed {text[:80]!r}, not a whole number") from None
    if number < 1:
        raise NoNumber(f"printed {number}, not a number above zero")
    return number


async def shown_number(command: str | None, timeout: float = NEXT_NUMBER_TIMEOUT) -> int | None:
    """The number the next session shows: the command's; ``None`` (the chat's own number) with no command or no usable number."""
    if not command:
        return None
    try:
        return await number_from_command(command, timeout)
    except NoNumber as e:
        log.warning("sessions.next_number %s; the session shows Portico's own number", e)
        return None
