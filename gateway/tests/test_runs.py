"""v0.38 (PORT-150): a process the gateway did not start. Every process here is one this file starts and ends."""

from __future__ import annotations

import os
import signal
import subprocess
import time
from collections.abc import Iterator
from contextlib import contextmanager
from typing import Any

import pytest

from portico_gateway import runs
from portico_gateway.runs import ProcessRef


@contextmanager
def started(argv: list[str], *, new_session: bool = True) -> Iterator[subprocess.Popen[bytes]]:
    """A process of this test's own, ended when the block is left."""
    p = subprocess.Popen(argv, start_new_session=new_session)
    try:
        yield p
    finally:
        if new_session:
            try:
                os.killpg(p.pid, signal.SIGKILL)  # its own group: whatever it started goes with it
            except (ProcessLookupError, PermissionError):
                pass
        if p.poll() is None:
            p.kill()
        p.wait()


def _unused_pid() -> int:
    """The id of a process this test started and saw end (reaped, so nothing has it now)."""
    p = subprocess.Popen(["true"])
    p.wait()
    return p.pid


def _any_left_in_group(pgid: int) -> bool:
    """Whether any process is still in the group, given a moment to go."""
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        time.sleep(0.05)
    return True


def test_identify_reads_a_start_time() -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref and ref.pid == p.pid and ref.started


def test_identify_refuses_init_and_missing() -> None:
    assert runs.identify(1) is None and runs.identify(0) is None and runs.identify(-5) is None
    assert runs.identify(_unused_pid()) is None


def test_alive_until_it_exits() -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None and runs.alive(ref)
        p.kill()
        p.wait()
        assert not runs.alive(ref)


def test_a_reused_id_is_not_the_run() -> None:
    with started(["sleep", "30"]) as p:
        assert not runs.alive(ProcessRef(p.pid, "Mon Jan  1 00:00:00 2001"))


def test_signal_ends_the_whole_group() -> None:
    with started(["sh", "-c", "sleep 30 & sleep 30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        pgid = os.getpgid(p.pid)
        assert pgid == p.pid and runs.group_is_safe(ref)
        assert runs.signal_run(ref, signal.SIGTERM)
        p.wait(timeout=5)
        assert not _any_left_in_group(pgid)


def test_signal_never_reaches_the_callers_own_group() -> None:
    with started(["sleep", "30"], new_session=False) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        assert os.getpgid(p.pid) == os.getpgid(0)
        assert not runs.group_is_safe(ref)
        assert runs.signal_run(ref, signal.SIGTERM)
        assert p.wait(timeout=5) == -signal.SIGTERM
    # This test process was in that group and is still here to say so.


def test_the_callers_own_process_is_never_a_safe_group() -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        assert runs.group_is_safe(ref) and not runs.group_is_safe(ref, own_pid=p.pid)


def test_signal_on_a_gone_process_is_false() -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        p.kill()
        p.wait()
        assert runs.signal_run(ref, signal.SIGTERM) is False


def test_an_exited_process_nobody_collected_is_gone() -> None:
    # A child this test starts and does not wait on: it has exited, and its id and start time
    # are still in the process table until the block's end collects it.
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None and runs.alive(ref)
        os.kill(p.pid, signal.SIGKILL)
        deadline = time.monotonic() + 5
        while runs.alive(ref) and time.monotonic() < deadline:
            time.sleep(0.02)
        assert p.returncode is None  # never collected: the process table still has it
        assert not runs.alive(ref)
        assert runs.identify(p.pid) is None
        assert runs.signal_run(ref, signal.SIGTERM) is False


def test_a_process_that_does_not_lead_its_group_is_signalled_alone() -> None:
    # The shell leads the group; the sleep it started in the background is only a member of it.
    with subprocess.Popen(
        ["sh", "-c", "sleep 30 & echo $!; sleep 30"], start_new_session=True, stdout=subprocess.PIPE
    ) as p:
        try:
            assert p.stdout is not None
            member = int(p.stdout.readline())
            ref = runs.identify(member)
            assert ref is not None
            assert os.getpgid(member) == p.pid != member
            assert not runs.group_is_safe(ref)
            assert runs.signal_run(ref, signal.SIGTERM)
            deadline = time.monotonic() + 5
            while runs.alive(ref) and time.monotonic() < deadline:
                time.sleep(0.02)
            assert not runs.alive(ref)
            leader = runs.identify(p.pid)
            assert leader is not None and runs.alive(leader)  # the rest of the group was left alone
        finally:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            p.wait()


# --- a look that failed is not a death ---------------------------------------------------


def _ps_answers(monkeypatch: pytest.MonkeyPatch, answer: Any) -> list[int]:
    """The next ``ps`` is not run: it raises ``answer``, or returns it. Later ones are real. The list fills when it was used."""
    real, used = subprocess.run, []

    def run(*args: Any, **kwargs: Any) -> Any:
        if used:
            return real(*args, **kwargs)
        used.append(1)
        if isinstance(answer, BaseException):
            raise answer
        return answer

    monkeypatch.setattr(runs.subprocess, "run", run)
    return used


def test_a_ps_that_timed_out_says_nothing_about_the_process(monkeypatch: pytest.MonkeyPatch) -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        for look in (lambda: runs.alive(ref), lambda: runs.identify(p.pid), lambda: runs.signal_run(ref, signal.SIGTERM)):
            used = _ps_answers(monkeypatch, subprocess.TimeoutExpired("ps", runs.PS_TIMEOUT_SECONDS))
            with pytest.raises(runs.LookFailed):
                look()
            assert used and p.poll() is None  # and nothing was signalled
            assert runs.alive(ref)  # the next look is a real one


def test_a_ps_that_could_not_be_run_or_failed_says_nothing_about_the_process(monkeypatch: pytest.MonkeyPatch) -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        failed_with_words = subprocess.CompletedProcess(["ps"], 1, stdout="ps: something went wrong\n", stderr="")
        for answer in (OSError("fork: Resource temporarily unavailable"), subprocess.CompletedProcess(["ps"], 2, "", ""), failed_with_words):
            _ps_answers(monkeypatch, answer)
            with pytest.raises(runs.LookFailed):
                runs.alive(ref)


def test_only_ps_finding_no_such_process_is_gone(monkeypatch: pytest.MonkeyPatch) -> None:
    with started(["sleep", "30"]) as p:
        ref = runs.identify(p.pid)
        assert ref is not None
        _ps_answers(monkeypatch, subprocess.CompletedProcess(["ps"], 1, stdout="", stderr=""))  # what ps says of a free id
        assert runs.alive(ref) is False
