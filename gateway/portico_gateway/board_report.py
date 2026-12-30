"""What ``portico-gateway board`` does (v0.38): a deployment's script tells the running gateway about its work.

The gateway takes a deployment's scheduled work and its runs outside a
conversation over HTTP (``PROTOCOL.md``, "Work outside a conversation").
This is that interface as a command, for a scheduler written in shell: put
the schedule, report a run's start, what it is doing and how it is about to
end, and ask the person something and wait for the answer.

The gateway is found the way any producer finds it: ``ledger.json`` in the
state folder has the host and port, ``token`` the per-launch token. Nothing
is written there, and the folder is not made when it is missing.

A scheduled job must not fail because Portico is closed. So every form but
``ask`` exits 0, with one line on standard error, when no gateway is running
or the deployment has the Board off. ``ask`` cannot do that: with nobody to
answer it exits ``EXIT_NO_GATEWAY``. The same holds for a run the gateway
has never heard of (``404`` with the code ``board.unknown_run``): its
``start`` was sent while no gateway ran, and Portico was opened during the
run. A report the gateway refuses (a run that has ended, a body that does
not fit) is exit ``EXIT_REFUSED`` with the gateway's own sentence. When all went well nothing is printed, except by
``ask``, which prints the answer: a script's output stays its own.
"""

from __future__ import annotations

import json
import secrets
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

EXIT_OK = 0
# The gateway answered and refused the report; its sentence is on standard error.
EXIT_REFUSED = 1
# The command could not be read, or the schedule file could not.
EXIT_USAGE = 2
# ``ask``: the person pressed Stop on the run.
EXIT_STOPPED = 3
# ``ask``: ``--timeout`` ran out with no answer. The question is still open.
EXIT_TIMEOUT = 4
# ``ask``: the question is gone (the run asked something else, or the gateway forgot it over a restart).
EXIT_GONE = 5
# ``ask``: no gateway is running, or the Board is off: nobody can answer.
EXIT_NO_GATEWAY = 6

HTTP_TIMEOUT_SECONDS = 5.0
# How often ``ask`` looks for its answer.
ASK_POLL_SECONDS = 2.0
# How long ``ask`` goes on looking while the gateway cannot be reached (it may be restarting;
# the question outlives that) before it gives up.
ASK_GATEWAY_GONE_SECONDS = 60.0

SCHEDULE_PATH = "/v1/board/schedule"
RUN_PATH = "/v1/board/run"
ANSWER_PATH = "/v1/board/run/answer"


class NoGateway(Exception):
    """No gateway could be asked: the state folder names none, or the one it names does not answer."""


@dataclass
class Reply:
    """The gateway's answer to one call: the HTTP status and the JSON body (``{"error": …}`` for a refusal)."""

    status: int
    body: dict[str, Any]

    @property
    def error(self) -> str:
        return str(self.body.get("error") or f"HTTP {self.status}")


def call(state: Path, method: str, path: str, body: Any = None) -> Reply:
    """One call to the gateway running on ``state``. ``NoGateway`` when there is none to answer.

    The ledger and the token are read on every call: a gateway that
    restarted meanwhile has another port and another token.
    """
    try:
        ledger = json.loads((state / "ledger.json").read_text(encoding="utf-8"))
        token = (state / "token").read_text(encoding="ascii").strip()
        url = f"http://{ledger.get('host', '127.0.0.1')}:{int(ledger['port'])}{path}"
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        raise NoGateway(str(e)) from None
    request = urllib.request.Request(
        url,
        data=json.dumps(body).encode("utf-8") if body is not None else None,
        method=method,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    # No proxy, whatever the environment says: the gateway is on this machine.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=HTTP_TIMEOUT_SECONDS) as response:  # noqa: S310 - loopback, our own gateway
            return Reply(response.status, _json(response.read()))
    except urllib.error.HTTPError as e:
        if e.code == 401:
            # The token is of another launch: the gateway this folder names is not the one answering.
            raise NoGateway("the gateway did not take this folder's token") from None
        return Reply(e.code, _json(e.read()))
    except (OSError, urllib.error.URLError, ValueError) as e:
        raise NoGateway(str(e)) from None


def _json(raw: bytes) -> dict[str, Any]:
    try:
        body = json.loads(raw.decode("utf-8")) if raw else {}
    except (UnicodeDecodeError, ValueError):
        return {}
    return body if isinstance(body, dict) else {}


def _say(line: str) -> None:
    print(f"portico-gateway: {line}", file=sys.stderr)


def _no_gateway(state: Path) -> None:
    _say(f"no gateway is running on {state}; nothing was reported")


def send(state: Path, method: str, path: str, body: Any) -> int:
    """Report ``body`` and say how it went, as an exit code (see the module's docstring)."""
    try:
        reply = call(state, method, path, body)
    except NoGateway:
        _no_gateway(state)
        return EXIT_OK
    if reply.status == 200:
        return EXIT_OK
    if reply.status == 404:
        # The Board is off, or the gateway never heard of this run: not this script's failure.
        _say(f"nothing was reported: {reply.error}")
        return EXIT_OK
    _say(f"the gateway refused it: {reply.error}")
    return EXIT_REFUSED


def schedule(state: Path, file: str) -> int:
    """``board schedule FILE``: put the scheduled jobs in ``FILE`` (``-`` reads standard input).

    The file holds ``{"jobs": [...]}``, or the list alone.
    """
    try:
        text = sys.stdin.read() if file == "-" else Path(file).expanduser().read_text(encoding="utf-8")
        jobs = json.loads(text)
    except (OSError, UnicodeDecodeError, ValueError) as e:
        _say(f"the schedule could not be read from {'standard input' if file == '-' else file}: {e}")
        return EXIT_USAGE
    if isinstance(jobs, list):
        jobs = {"jobs": jobs}
    return send(state, "PUT", SCHEDULE_PATH, jobs)


def run_start(state: Path, run: str, name: str, owner: str, *, pid: int | None, job: str | None, line: str | None) -> int:
    """``board run start``: the first report of a run.

    ``pid`` is the process that does the work: the one the gateway watches,
    and the one Stop ends. It is never guessed. The process that called this
    command may be a subshell that ends at once, or, typed at a terminal,
    the person's own shell. Without it: ``EXIT_USAGE``.
    """
    if pid is None:
        _say("run start needs --pid: give the process that does the work (in a script, --pid $$)")
        return EXIT_USAGE
    body: dict[str, Any] = {"run": run, "name": name, "owner": owner, "pid": pid}
    if job is not None:
        body["job"] = job
    if line is not None:
        body["line"] = line
    return send(state, "POST", RUN_PATH, body)


def run_line(state: Path, run: str, text: str) -> int:
    """``board run line``: what the run is doing now."""
    return send(state, "POST", RUN_PATH, {"run": run, "line": text})


def run_end(state: Path, run: str, outcome: str, reason: str | None) -> int:
    """``board run end``: how the run is about to end, said before it exits. The card moves when the process is gone."""
    body: dict[str, Any] = {"run": run, "outcome": outcome}
    if reason is not None and outcome == "failed":
        body["reason"] = reason
    return send(state, "POST", RUN_PATH, body)


def run_ask(
    state: Path,
    run: str,
    title: str,
    *,
    detail: str | None = None,
    options: list[str] | None = None,
    timeout: float | None = None,
    poll: float = ASK_POLL_SECONDS,
) -> int:
    """``board run ask``: ask the person something, wait, and print what they answered.

    Exit 0 with the answer on standard output; ``EXIT_STOPPED`` when the
    person pressed Stop instead; ``EXIT_TIMEOUT`` when ``timeout`` seconds
    passed (the question stays open); ``EXIT_GONE`` when the question is
    gone; ``EXIT_NO_GATEWAY`` when nobody can answer.
    """
    ask: dict[str, Any] = {"id": "q-" + secrets.token_hex(6), "title": title}
    if detail:
        ask["detail"] = detail
    if options:
        ask["options"] = list(options)
    try:
        reply = call(state, "POST", RUN_PATH, {"run": run, "ask": ask})
    except NoGateway:
        _say(f"no gateway is running on {state}; nobody can answer")
        return EXIT_NO_GATEWAY
    if reply.status == 404:
        _say(f"nobody can answer: {reply.error}")
        return EXIT_NO_GATEWAY
    if reply.status != 200:
        _say(f"the gateway refused it: {reply.error}")
        return EXIT_REFUSED
    if reply.body.get("stop_requested"):
        return EXIT_STOPPED
    began = time.monotonic()
    lost_since: float | None = None
    while True:
        now = time.monotonic()
        try:
            reply = call(state, "POST", ANSWER_PATH, {"run": run, "ask": ask["id"]})
        except NoGateway:
            lost_since = now if lost_since is None else lost_since
            if now - lost_since >= ASK_GATEWAY_GONE_SECONDS:
                _say(f"the gateway on {state} went away; nobody can answer")
                return EXIT_NO_GATEWAY
        else:
            lost_since = None
            if reply.status == 404:
                _say(f"nobody can answer: {reply.error}")
                return EXIT_NO_GATEWAY
            if reply.status != 200:
                _say(f"the gateway refused it: {reply.error}")
                return EXIT_REFUSED
            if reply.body.get("stop_requested"):
                return EXIT_STOPPED
            if reply.body.get("state") == "answered":
                print(reply.body.get("answer") or "")
                return EXIT_OK
            if reply.body.get("state") == "gone":
                _say("the question is gone: the run asked something else, or it was lost over a restart")
                return EXIT_GONE
        if timeout is not None and now - began >= timeout:
            _say(f"no answer after {timeout:g} seconds; the question is still open")
            return EXIT_TIMEOUT
        wait = max(poll, 0.01)
        if timeout is not None:
            wait = min(wait, max(timeout - (now - began), 0.01))
        time.sleep(wait)
