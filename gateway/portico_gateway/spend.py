"""v0.30: what ran through this gateway, in dollars (``spend.summary``).

The ledger is one append-only file in the state directory, ``spend.jsonl``:
one line per model per turn, the instant in UTC. The engine reports running
totals for a session, and a resumed session picks its totals up again
(checked live 2026-11-30, SDK 0.2.174), so a line holds the *difference*
since the last totals seen for that session and model, and beside it the
running totals themselves (``t``), which is where a restarted gateway picks
the session up again. A session the engine resumed that the ledger has never
seen (a chat from before the ledger existed) gets a baseline line: its
totals so far, and no spend. A ``/clear`` starts a new session id with
totals at zero (checked live the same day).

Dollars are worked out when the ledger is read, from the token counts and
``[spend] rates``, so a rate entered later reprices everything; a model with
no rate uses the engine's own dollar figure. The month and the day are the
machine's local ones, binned at read time: a line stored at
``2026-12-01T05:30:00Z`` is still November in Chicago.

Nothing here raises into a turn: a ledger that cannot be written or read is
logged and the turn goes on.
"""

from __future__ import annotations

import json
import logging
import os
import re
from collections.abc import Mapping
from datetime import datetime, timezone, tzinfo
from pathlib import Path
from typing import Any

from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator

from .messages import SpendChat, SpendModelRow, SpendSummary

log = logging.getLogger(__name__)

LEDGER_NAME = "spend.jsonl"

# The SDK's ``ModelUsage`` keys, and the ledger's names for them.
_COUNTS: tuple[tuple[str, str], ...] = (
    ("input", "inputTokens"),
    ("output", "outputTokens"),
    ("cache_read", "cacheReadInputTokens"),
    ("cache_write", "cacheCreationInputTokens"),
    ("cache_write_5m", "cacheCreationEphemeral5mInputTokens"),
    ("cache_write_1h", "cacheCreationEphemeral1hInputTokens"),
)
_FIRST_PARTY = "firstParty"
_KEY_ENV = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")


class Rate(BaseModel):
    """One model's prices, in dollars per million tokens."""

    model_config = ConfigDict(extra="forbid")

    input: float = Field(ge=0)
    output: float = Field(ge=0)
    # Unset: a tenth of ``input``.
    cache_read: float | None = Field(default=None, ge=0)
    # A cache write kept five minutes. Unset: ``input`` times 1.25.
    cache_write: float | None = Field(default=None, ge=0)
    # A cache write kept an hour. Unset: ``cache_write`` times 1.6.
    cache_write_1h: float | None = Field(default=None, ge=0)

    def dollars(self, entry: Entry) -> float:
        read = self.cache_read if self.cache_read is not None else self.input * 0.1
        write = self.cache_write if self.cache_write is not None else self.input * 1.25
        write_1h = self.cache_write_1h if self.cache_write_1h is not None else write * 1.6
        if entry.cache_write_5m is None and entry.cache_write_1h is None:
            writes = entry.cache_write * write
        else:
            hour = entry.cache_write_1h or 0
            # Whatever the split does not account for is priced as a five-minute write.
            writes = max(entry.cache_write - hour, 0) * write + hour * write_1h
        return (entry.input * self.input + entry.output * self.output + entry.cache_read * read + writes) / 1_000_000


class Pricing(BaseModel):
    """``[spend]``: how the ledger's tokens become dollars, and the monthly thresholds.

    ``rates`` is keyed by model: the engine's canonical name
    (``claude-opus-5-5``) or any part of the key the provider sends (a
    Bedrock id such as ``us.anthropic.claude-opus-5-5-v1:0`` is found by
    ``claude-opus-5-5``). A model with no rate uses the engine's own dollar
    figure. ``multiplier`` scales every dollar figure (0.9 for ten percent
    off). ``thresholds``: up to two monthly dollar amounts, ascending; the
    figure in the app changes colour past each.
    """

    model_config = ConfigDict(extra="forbid")

    multiplier: float = Field(default=1.0, gt=0)
    thresholds: list[float] = []
    rates: dict[str, Rate] = {}

    @field_validator("thresholds")
    @classmethod
    def _two_ascending(cls, value: list[float]) -> list[float]:
        if len(value) > 2:
            raise ValueError("at most two thresholds")
        if any(v <= 0 for v in value):
            raise ValueError("a threshold is a dollar amount above 0")
        if sorted(value) != value or len(set(value)) != len(value):
            raise ValueError("thresholds go from the lower to the higher")
        return value

    def rate_for(self, model: str, canonical: str | None) -> Rate | None:
        """The rate for a ledger line: exact on the canonical name, exact on the key, else the longest key inside either."""
        for name in (canonical, model):
            if name and name in self.rates:
                return self.rates[name]
        names = [n.lower() for n in (canonical, model) if n]
        found = [key for key in self.rates if key and any(key.lower() in n for n in names)]
        return self.rates[max(found, key=len)] if found else None


class Entry(BaseModel):
    """One ledger line: what one model used in one turn."""

    model_config = ConfigDict(extra="ignore")

    ts: str
    chat: int | None = None
    session: str | None = None
    model: str
    canonical: str | None = None
    provider: str | None = None
    input: int = 0
    output: int = 0
    cache_read: int = 0
    cache_write: int = 0
    cache_write_5m: int | None = None
    cache_write_1h: int | None = None
    # The engine's own dollars for this line, and what it priced them on.
    cost: float | None = None
    basis: str | None = None
    # The engine's running totals for this session and model after this line (the ledger's
    # names, ``cost`` too): what the next result's totals are compared with.
    t: dict[str, float] | None = None
    # True on a line that only notes where a session's totals stood when the ledger first
    # saw it: it carries no spend.
    baseline: bool | None = None
    # On a baseline line (its ``model`` is ``*``): each model's running totals, all in this
    # one line, so a write cut short leaves either the whole starting point or none of it.
    models: dict[str, dict[str, float]] | None = None

    def when(self) -> datetime | None:
        try:
            at = datetime.fromisoformat(self.ts.replace("Z", "+00:00"))
        except ValueError:
            return None
        return at if at.tzinfo is not None else at.replace(tzinfo=timezone.utc)

    def tokens(self) -> int:
        return self.input + self.output + self.cache_read + self.cache_write


_NAMED = re.compile(r"claude-(?:(\d+(?:-\d+)?)-)?(opus|sonnet|haiku|fable|mythos)(?:-(\d{1,2}(?:-\d{1,2})?))?(?![\d])", re.I)


def model_label(model: str, canonical: str | None = None) -> str:
    """A short name for a row: ``Opus 5.5`` from ``claude-opus-5-5`` (also inside a Bedrock id); else the key itself."""
    for name in (canonical, model):
        match = _NAMED.search(name or "")
        if match is None:
            continue
        version = match.group(3) or match.group(1)
        family = match.group(2).capitalize()
        return f"{family} {version.replace('-', '.')}" if version else family
    return canonical or model


def _number(value: Any) -> float | None:
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _totals(usage: Mapping[str, Any]) -> dict[str, float]:
    """One model's running totals from the SDK's ``ModelUsage``, by the ledger's names (``cost`` too)."""
    out: dict[str, float] = {}
    for name, key in _COUNTS:
        found = _number(usage.get(key))
        if found is not None:
            out[name] = found
    cost = _number(usage.get("costUSD"))
    if cost is not None:
        out["cost"] = cost
    return out


def _utc(now: datetime | None) -> datetime:
    at = now if now is not None else datetime.now(timezone.utc)
    return at.astimezone(timezone.utc) if at.tzinfo is not None else at.replace(tzinfo=timezone.utc)


def _local_midnight(year: int, month: int, day: int, tz: tzinfo | None) -> datetime:
    """Midnight on that local date, with the offset in force *on that date* (not today's: a
    month that began in daylight time still begins at its own midnight once the clocks change)."""
    if tz is None:
        return datetime(year, month, day).astimezone()
    return datetime(year, month, day, tzinfo=tz)


class Ledger:
    """The spend ledger at ``path``. Reads it once; every ``record`` appends."""

    def __init__(self, path: Path) -> None:
        self.path = Path(path)
        self.entries: list[Entry] = []
        # Per (session, model): the engine's running totals as last seen. Filled
        # from the ledger on first sight of a session (its lines add up to them).
        self._seen: dict[tuple[str, str], dict[str, float]] = {}
        # Every session with a line.
        self._sessions: set[str] = set()
        self._load()

    def _load(self) -> None:
        try:
            text = self.path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return
        except (OSError, UnicodeDecodeError) as e:
            log.warning("spend: could not read %s: %s", self.path, e)
            return
        skipped = 0
        for line in text.splitlines():
            if not line.strip():
                continue
            try:
                entry = Entry.model_validate(json.loads(line))
                self.entries.append(entry)
                if entry.session:
                    self._sessions.add(entry.session)
            except (ValueError, ValidationError):
                skipped += 1  # a line cut short when the gateway was stopped mid-write
        if skipped:
            log.warning("spend: %d line(s) in %s could not be read and were skipped", skipped, self.path)

    def _last_totals(self, session: str, model: str) -> dict[str, float]:
        key = (session, model)
        if key not in self._seen:
            sums: dict[str, float] = {}
            for e in self.entries:
                if e.session == session and e.baseline and e.models is not None and model in e.models:
                    sums = dict(e.models[model])
                    continue
                if e.session != session or e.model != model:
                    continue
                if e.t is not None:
                    # The totals as they stood after that line: exact, whatever came before.
                    sums = dict(e.t)
                    continue
                for name, _ in _COUNTS:
                    value = getattr(e, name)
                    if value is not None:
                        sums[name] = sums.get(name, 0) + value
                if e.cost is not None:
                    sums["cost"] = sums.get("cost", 0.0) + e.cost
            self._seen[key] = sums
        return self._seen[key]

    def record(
        self,
        chat: int | None,
        session: str | None,
        model_usage: Any,
        now: datetime | None = None,
        resumed: bool = False,
    ) -> list[Entry]:
        """Note a result's ``model_usage`` (running totals for ``session``); returns the lines that carry spend.

        With no ``session`` the totals are taken whole (a one-shot call).
        Totals lower than the last ones seen have started again: taken whole.
        ``resumed``: the engine picked this session up from an earlier run. If
        the ledger has no line for it, its totals hold spend from before the
        ledger knew it: they are noted as where it stood (a baseline line) and
        nothing is counted; the turns after that are.
        """
        try:
            return self._record(chat, session, model_usage, _utc(now), resumed)
        except Exception:
            log.exception("spend: could not record a turn's usage")
            return []

    def _record(
        self, chat: int | None, session: str | None, model_usage: Any, at: datetime, resumed: bool
    ) -> list[Entry]:
        if not isinstance(model_usage, Mapping):
            return []
        ts = at.isoformat(timespec="seconds").replace("+00:00", "Z")
        written: list[Entry] = []
        starting: dict[str, dict[str, float]] = {}
        unknown = bool(session) and resumed and session not in self._sessions
        for model, usage in model_usage.items():
            if not isinstance(model, str) or not model or not isinstance(usage, Mapping):
                continue
            totals = _totals(usage)
            canonical, provider, basis = usage.get("canonicalModel"), usage.get("provider"), usage.get("costBasis")
            names = {
                "canonical": canonical if isinstance(canonical, str) and canonical else None,
                "provider": provider if isinstance(provider, str) and provider else None,
                "basis": basis if isinstance(basis, str) and basis else None,
            }
            if unknown and session:
                self._seen[(session, model)] = totals
                starting[model] = totals
                continue
            last = self._last_totals(session, model) if session else {}
            # Counters only (a float sum of ``cost`` may differ in its last digits).
            restarted = any(totals.get(name, 0) < last.get(name, 0) for name, _ in _COUNTS)
            base = {} if restarted else last
            diff = {name: totals.get(name, 0) - base.get(name, 0) for name in totals}
            if session:
                self._seen[(session, model)] = totals
            counts = {name: int(diff[name]) for name, _ in _COUNTS if name in diff}
            if not any(counts.get(name) for name in ("input", "output", "cache_read", "cache_write")):
                continue
            cost = max(diff["cost"], 0.0) if "cost" in diff else None
            written.append(
                Entry(
                    ts=ts,
                    chat=chat,
                    session=session,
                    model=model,
                    cost=round(cost, 8) if cost is not None else None,
                    t=totals if session else None,
                    **names,
                    **counts,
                )
            )
        # One line for the whole starting point, whatever the number of models.
        baselines = [Entry(ts=ts, chat=chat, session=session, model="*", baseline=True, models=starting)] if starting else []
        if session and (written or baselines):
            self._sessions.add(session)
        if written or baselines:
            self.entries.extend(baselines + written)
            self._append(baselines + written)
        return written

    def _append(self, entries: list[Entry]) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            fresh = not self.path.exists()
            with self.path.open("a+b") as tail:
                # A line cut short by a stop mid-write has no newline: end it, so the
                # next line is not written onto it and lost with it.
                tail.seek(0, os.SEEK_END)
                if tail.tell() > 0:
                    tail.seek(-1, os.SEEK_END)
                    if tail.read(1) != b"\n":
                        tail.write(b"\n")
            with self.path.open("a", encoding="utf-8") as f:
                for e in entries:
                    f.write(json.dumps(e.model_dump(exclude_none=True), separators=(",", ":")) + "\n")
            if fresh:
                os.chmod(self.path, 0o600)
        except OSError as e:
            log.warning("spend: could not write %s: %s", self.path, e)

    def summary(
        self,
        pricing: Pricing,
        now: datetime | None = None,
        tz: tzinfo | None = None,
        environ: Mapping[str, str] | None = None,
    ) -> SpendSummary:
        """The month so far, in the local zone (``tz``; the machine's when ``None``)."""
        at = _utc(now)
        local = at.astimezone(tz)
        month_start = _local_midnight(local.year, local.month, 1, tz)
        day_start = _local_midnight(local.year, local.month, local.day, tz)
        env = os.environ if environ is None else environ

        total = today = 0.0
        rows: dict[str, SpendModelRow] = {}
        chats: dict[int, float] = {}
        with_rate = without_rate = 0
        first_party = True
        for e in self.entries:
            rate = pricing.rate_for(e.model, e.canonical)
            dollars = (rate.dollars(e) if rate is not None else (e.cost or 0.0)) * pricing.multiplier
            when = e.when()
            if when is None or when < month_start:
                continue
            total += dollars
            if when >= day_start:
                today += dollars
            if e.baseline:
                continue  # where a session stood when first seen: no spend, and it says nothing about rates
            if e.chat is not None:
                chats[e.chat] = chats.get(e.chat, 0.0) + dollars
            with_rate, without_rate = with_rate + (rate is not None), without_rate + (rate is None)
            first_party = first_party and e.provider == _FIRST_PARTY
            key = e.canonical or e.model
            row = rows.get(key)
            if row is None:
                row = rows[key] = SpendModelRow(
                    model=key, name=model_label(e.model, e.canonical),
                    tokens=0, input=0, output=0, cache_read=0, cache_write=0, dollars=0.0,
                )
            row.input += e.input
            row.output += e.output
            row.cache_read += e.cache_read
            row.cache_write += e.cache_write
            row.tokens += e.tokens()
            row.dollars += dollars
        for row in rows.values():
            row.dollars = round(row.dollars, 4)
        counted = with_rate + without_rate
        return SpendSummary(
            ts=at.isoformat(timespec="seconds").replace("+00:00", "Z"),
            has_ledger=any(not e.baseline for e in self.entries),
            month=month_start.strftime("%Y-%m"),
            total=round(total, 4),
            today=round(today, 4),
            models=sorted(rows.values(), key=lambda r: (-r.dollars, r.name)),
            chats=[SpendChat(chat=c, dollars=round(chats[c], 4)) for c in sorted(chats)],
            thresholds=list(pricing.thresholds),
            rates="list" if not with_rate else ("configured" if not without_rate else "mixed"),
            plan=bool(counted) and first_party and not any(env.get(k) for k in _KEY_ENV),
        )
