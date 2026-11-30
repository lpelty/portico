"""v0.30: the spend ledger, its pricing and the month's summary (``spend.py``)."""

from __future__ import annotations

from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

import pytest
from pydantic import ValidationError

from portico_gateway.spend import Entry, Ledger, Pricing, Rate, model_label

CHICAGO = ZoneInfo("America/Chicago")
TOKYO = ZoneInfo("Asia/Tokyo")


def at(text: str) -> datetime:
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def usage(
    input: int = 0, output: int = 0, read: int = 0, write: int = 0, cost: float = 0.0, **more: object
) -> dict[str, object]:
    return {
        "inputTokens": input, "outputTokens": output, "cacheReadInputTokens": read,
        "cacheCreationInputTokens": write, "costUSD": cost, "provider": "firstParty", **more,
    }


NOV = at("2026-11-15T18:00:00Z")


def ledger(tmp_path: Path) -> Ledger:
    return Ledger(tmp_path / "spend.jsonl")


def test_a_turn_is_recorded_per_model(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    written = book.record(
        3, "s1",
        {
            "claude-opus-5-5": usage(10, 20, 30, 40, 0.5, canonicalModel="claude-opus-5-5", costBasis="list"),
            "claude-haiku-5-5": usage(1, 2, 3, 4, 0.01),
        },
        NOV,
    )
    assert [(e.model, e.input, e.output, e.cache_read, e.cache_write, e.cost) for e in written] == [
        ("claude-opus-5-5", 10, 20, 30, 40, 0.5),
        ("claude-haiku-5-5", 1, 2, 3, 4, 0.01),
    ]
    assert written[0].ts == "2026-11-15T18:00:00Z" and written[0].chat == 3 and written[0].session == "s1"
    assert written[0].canonical == "claude-opus-5-5" and written[0].basis == "list" and written[0].provider == "firstParty"
    assert len((tmp_path / "spend.jsonl").read_text().splitlines()) == 2


def test_running_totals_record_only_the_difference(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, 10, cost=1.0)}, NOV)
    second = book.record(1, "s1", {"m": usage(250, 15, cost=1.75)}, NOV)
    assert [(e.input, e.output, e.cost) for e in second] == [(150, 5, 0.75)]
    assert book.record(1, "s1", {"m": usage(250, 15, cost=1.75)}, NOV) == []  # the same totals again: nothing spent


def test_a_resumed_session_is_not_counted_twice(tmp_path: Path) -> None:
    ledger(tmp_path).record(1, "s1", {"m": usage(250, cost=2.5)}, NOV)
    again = ledger(tmp_path)  # the gateway restarted; the engine resumed s1 with its totals
    written = again.record(1, "s1", {"m": usage(300, cost=3.0)}, NOV)
    assert [(e.input, e.cost) for e in written] == [(50, 0.5)]
    assert sum(e.input for e in again.entries) == 300


def test_totals_that_restart_are_counted_in_full(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(250, cost=2.5)}, NOV)
    written = book.record(1, "s1", {"m": usage(40, cost=0.4)}, NOV)
    assert [(e.input, e.cost) for e in written] == [(40, 0.4)]


def test_a_call_with_no_session_is_taken_whole(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(None, None, {"m": usage(40, cost=0.4)}, NOV)
    written = book.record(None, None, {"m": usage(30, cost=0.3)}, NOV)
    assert [(e.input, e.chat) for e in written] == [(30, None)]


def test_a_broken_line_is_skipped(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, NOV)
    with (tmp_path / "spend.jsonl").open("a") as f:
        f.write('{"ts":"2026-11-15T18:00:01Z","model":"m","inp\n')
    book.record(1, "s2", {"m": usage(7, cost=0.07)}, NOV)
    assert [e.input for e in ledger(tmp_path).entries] == [100, 7]


def test_usage_that_is_not_a_mapping_records_nothing(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    assert book.record(1, "s1", None, NOV) == []
    assert book.record(1, "s1", {"m": "nonsense", "": usage(5)}, NOV) == []
    assert not (tmp_path / "spend.jsonl").exists()


def test_a_write_failure_does_not_raise(tmp_path: Path) -> None:
    (tmp_path / "blocker").write_text("a file where the folder should be")
    book = Ledger(tmp_path / "blocker" / "spend.jsonl")
    written = book.record(1, "s1", {"m": usage(100, cost=1.0)}, NOV)
    assert len(written) == 1  # still counted for this run
    assert book.summary(Pricing(), NOV, CHICAGO).total == 1.0


def test_the_month_resets_at_local_midnight(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, at("2026-12-01T05:30:00Z"))  # Nov 30, 23:30 in Chicago
    late_november = book.summary(Pricing(), at("2026-12-01T05:45:00Z"), CHICAGO)
    assert (late_november.month, late_november.total, late_november.today) == ("2026-11", 1.0, 1.0)
    book.record(1, "s1", {"m": usage(300, cost=3.0)}, at("2026-12-01T06:30:00Z"))  # Dec 1, 00:30 in Chicago
    december = book.summary(Pricing(), at("2026-12-01T07:00:00Z"), CHICAGO)
    assert (december.month, december.total, december.today) == ("2026-12", 2.0, 2.0)
    assert [(r.input, r.dollars) for r in december.models] == [(200, 2.0)]


def test_a_zone_ahead_of_utc(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, at("2026-11-30T14:30:00Z"))  # Nov 30, 23:30 in Tokyo
    book.record(1, "s1", {"m": usage(300, cost=3.0)}, at("2026-11-30T15:30:00Z"))  # Dec 1, 00:30 in Tokyo
    found = book.summary(Pricing(), at("2026-11-30T16:00:00Z"), TOKYO)
    assert (found.month, found.total) == ("2026-12", 2.0)


def test_the_month_begins_at_its_own_midnight_across_a_clock_change(tmp_path: Path) -> None:
    # Chicago left daylight time on 2026-11-01 at 02:00: the month began at 05:00Z, not 06:00Z.
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, at("2026-11-01T04:30:00Z"))  # Oct 31, 23:30 CDT
    book.record(1, "s1", {"m": usage(300, cost=3.0)}, at("2026-11-01T05:30:00Z"))  # Nov 1, 00:30 CDT
    assert book.summary(Pricing(), NOV, CHICAGO).total == 2.0


def test_today_is_the_local_day(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, at("2026-11-15T05:30:00Z"))  # Nov 14, 23:30 in Chicago
    book.record(1, "s1", {"m": usage(300, cost=3.0)}, at("2026-11-15T06:30:00Z"))  # Nov 15, 00:30
    found = book.summary(Pricing(), NOV, CHICAGO)
    assert (found.total, found.today) == (3.0, 2.0)


def test_rates_reprice_the_month(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"claude-opus-5-5": usage(1_000_000, 100_000, 2_000_000, 400_000, cost=9.99)}, NOV)
    listed = book.summary(Pricing(), NOV, CHICAGO)
    assert (listed.total, listed.rates) == (9.99, "list")
    rate = Rate(input=3.0, output=15.0, cache_read=0.25, cache_write=4.0)
    priced = book.summary(Pricing(rates={"claude-opus-5-5": rate}), NOV, CHICAGO)
    assert priced.total == pytest.approx(3.0 + 1.5 + 0.5 + 1.6) and priced.rates == "configured"


def test_a_rates_defaults_follow_its_input_price() -> None:
    entry = Entry(ts="2026-11-15T18:00:00Z", model="m", cache_read=1_000_000, cache_write=1_000_000)
    assert Rate(input=4.0, output=20.0).dollars(entry) == pytest.approx(0.4 + 5.0)


def test_cache_writes_split_by_lifetime(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(
        1, "s1",
        {"m": usage(write=3_000_000, cacheCreationEphemeral5mInputTokens=1_000_000, cacheCreationEphemeral1hInputTokens=2_000_000)},
        NOV,
    )
    rate = Rate(input=4.0, output=20.0, cache_write=5.0, cache_write_1h=8.0)
    assert book.summary(Pricing(rates={"m": rate}), NOV, CHICAGO).total == pytest.approx(5.0 + 16.0)
    assert book.summary(Pricing(rates={"m": Rate(input=4.0, output=20.0)}), NOV, CHICAGO).total == pytest.approx(5.0 + 16.0)


def test_a_bedrock_key_finds_its_rate(tmp_path: Path) -> None:
    pricing = Pricing(rates={"claude-opus-5-5": Rate(input=3, output=15), "claude-opus": Rate(input=9, output=9)})
    assert pricing.rate_for("us.anthropic.claude-opus-5-5-v1:0", None) is pricing.rates["claude-opus-5-5"]
    assert pricing.rate_for("anything", "claude-opus-5-5") is pricing.rates["claude-opus-5-5"]
    assert pricing.rate_for("us.anthropic.claude-sonnet-5-5-v1:0", None) is None


def test_no_rate_uses_the_engines_figure_times_the_multiplier(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"a": usage(100, cost=10.0), "b": usage(100, cost=1.0)}, NOV)
    found = book.summary(Pricing(multiplier=0.9, rates={"b": Rate(input=0, output=0)}), NOV, CHICAGO)
    assert found.total == pytest.approx(9.0) and found.rates == "mixed"
    assert [(r.model, r.dollars) for r in found.models] == [("a", 9.0), ("b", 0.0)]


def test_a_chats_figure_is_the_months_like_the_rest(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(4, "s4", {"m": usage(100, cost=1.0)}, at("2026-10-20T12:00:00Z"))
    book.record(4, "s4", {"m": usage(300, cost=3.0)}, NOV)
    book.record(5, "s5", {"m": usage(100, cost=0.5)}, at("2026-10-20T12:00:00Z"))  # nothing this month: not listed
    found = book.summary(Pricing(), NOV, CHICAGO)
    assert found.total == 2.0
    assert [(c.chat, c.dollars) for c in found.chats] == [(4, 2.0)]


def test_totals_that_restarted_are_picked_up_exactly_after_a_gateway_restart(tmp_path: Path) -> None:
    # 250, then a drop to 40 (taken whole): the lines add up to 290, but the engine stands at 40.
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(250, cost=2.5)}, NOV)
    book.record(1, "s1", {"m": usage(40, cost=0.4)}, NOV)
    again = ledger(tmp_path)
    written = again.record(1, "s1", {"m": usage(60, cost=0.6)}, NOV)
    assert [(e.input, e.cost) for e in written] == [(20, 0.2)]


def test_a_resumed_session_the_ledger_never_saw_sets_its_starting_point_and_counts_nothing(tmp_path: Path) -> None:
    # A chat from before the ledger existed: its totals hold its whole history.
    book = ledger(tmp_path)
    assert book.record(1, "old", {"m": usage(5_000_000, cost=80.0)}, NOV, resumed=True) == []
    found = book.summary(Pricing(), NOV, CHICAGO)
    assert (found.has_ledger, found.total, found.today, found.models, found.chats) == (False, 0.0, 0.0, [], [])
    # From there on it is counted, also after a gateway restart.
    written = ledger(tmp_path).record(1, "old", {"m": usage(5_000_100, cost=80.5)}, NOV, resumed=True)
    assert [(e.input, e.cost) for e in written] == [(100, 0.5)]


def test_a_starting_point_for_several_models_is_one_line(tmp_path: Path) -> None:
    # Written whole or not at all: a write cut short cannot leave one model's history to be counted later.
    book = ledger(tmp_path)
    assert book.record(1, "old", {"a": usage(5_000_000, cost=80.0), "b": usage(3_000_000, cost=9.0)}, NOV, resumed=True) == []
    assert len((tmp_path / "spend.jsonl").read_text().splitlines()) == 1
    again = ledger(tmp_path)
    written = again.record(1, "old", {"a": usage(5_000_000, cost=80.0), "b": usage(3_000_100, cost=9.5)}, NOV, resumed=True)
    assert [(e.model, e.input, e.cost) for e in written] == [("b", 100, 0.5)]
    found = again.summary(Pricing(), NOV, CHICAGO)
    assert (found.total, [r.model for r in found.models]) == (0.5, ["b"])


def test_a_starting_point_cut_short_is_set_again_by_the_next_result(tmp_path: Path) -> None:
    path = tmp_path / "spend.jsonl"
    path.write_text('{"ts":"2026-11-15T18:00:00Z","chat":1,"session":"old","model":"*","baseline":true,"models":{"a":{"inp')
    book = ledger(tmp_path)
    assert book.record(1, "old", {"a": usage(5_000_000, cost=80.0), "b": usage(3_000_000, cost=9.0)}, NOV, resumed=True) == []
    assert book.summary(Pricing(), NOV, CHICAGO).total == 0.0


def test_a_resumed_session_the_ledger_knows_is_counted_as_ever(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, NOV)
    again = ledger(tmp_path)
    # A model it had not used before is new spend, not a starting point.
    written = again.record(1, "s1", {"m": usage(150, cost=1.5), "other": usage(30, cost=0.3)}, NOV, resumed=True)
    assert [(e.model, e.input) for e in written] == [("m", 50), ("other", 30)]


def test_a_new_session_is_counted_from_its_first_turn(tmp_path: Path) -> None:
    written = ledger(tmp_path).record(1, "fresh", {"m": usage(100, cost=1.0)}, NOV, resumed=False)
    assert [(e.input, e.cost) for e in written] == [(100, 1.0)]


def test_a_line_cut_short_does_not_take_the_next_line_with_it(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, NOV)
    with (tmp_path / "spend.jsonl").open("a") as f:
        f.write('{"ts":"2026-11-15T18:00:01Z","model":"m","inp')  # the gateway stopped mid-write: no newline
    book.record(None, None, {"m": usage(7, cost=0.07)}, NOV)
    assert [e.input for e in ledger(tmp_path).entries] == [100, 7]


def test_an_empty_ledger_says_so(tmp_path: Path) -> None:
    found = ledger(tmp_path).summary(Pricing(thresholds=[2200, 5000]), NOV, CHICAGO)
    assert (found.has_ledger, found.total, found.models, found.thresholds) == (False, 0.0, [], [2200, 5000])
    assert found.plan is False


def test_a_new_month_with_an_old_ledger_shows_zero(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, at("2026-10-20T12:00:00Z"))
    found = book.summary(Pricing(), NOV, CHICAGO)
    assert (found.has_ledger, found.total) == (True, 0.0)


def test_plan_means_first_party_and_no_key(tmp_path: Path) -> None:
    book = ledger(tmp_path)
    book.record(1, "s1", {"m": usage(100, cost=1.0)}, NOV)
    assert book.summary(Pricing(), NOV, CHICAGO, environ={}).plan is True
    assert book.summary(Pricing(), NOV, CHICAGO, environ={"ANTHROPIC_API_KEY": "k"}).plan is False
    book.record(1, "s2", {"b": usage(100, cost=1.0, provider="bedrock")}, NOV)
    assert book.summary(Pricing(), NOV, CHICAGO, environ={}).plan is False


def test_model_labels() -> None:
    assert model_label("claude-opus-5-5") == "Opus 5.5"
    assert model_label("us.anthropic.claude-sonnet-5-5-v1:0") == "Sonnet 5.5"
    assert model_label("claude-haiku-5-5-20261001") == "Haiku 5.5"
    assert model_label("whatever", "claude-fable-5-2") == "Fable 5.2"
    assert model_label("claude-3-7-sonnet-20250219") == "Sonnet 3.7"
    assert model_label("my-proxy-model") == "my-proxy-model"


def test_thresholds_are_at_most_two_and_ascending() -> None:
    assert Pricing(thresholds=[2200, 5000]).thresholds == [2200, 5000]
    for bad in ([5000, 2200], [1, 2, 3], [0], [100, 100]):
        with pytest.raises(ValidationError):
            Pricing(thresholds=bad)


# --- [spend] in the config -------------------------------------------------------


def test_the_config_reads_spend(tmp_path: Path) -> None:
    from portico_gateway.config import load_config

    path = tmp_path / "config.toml"
    path.write_text(
        '[spend]\nmultiplier = 0.9\nthresholds = [2200, 5000]\n'
        '[spend.rates."claude-opus-5-5"]\ninput = 3.0\noutput = 15.0\n'
        '[spend.rates."claude-haiku-5-5"]\ninput = 0.1\noutput = 0.5\ncache_read = 0.01\n'
    )
    spend = load_config(path).spend
    assert (spend.multiplier, spend.thresholds) == (0.9, [2200, 5000])
    assert spend.rates["claude-opus-5-5"] == Rate(input=3.0, output=15.0)
    assert load_config(tmp_path / "absent.toml").spend == Pricing()


def test_a_persons_own_file_overrides_one_rate_and_keeps_the_others(tmp_path: Path) -> None:
    from portico_gateway.config import load_config

    path = tmp_path / "config.toml"
    path.write_text(
        '[spend]\nthresholds = [2200, 5000]\n'
        '[spend.rates."claude-opus-5-5"]\ninput = 4.0\noutput = 20.0\n'
        '[spend.rates."claude-haiku-5-5"]\ninput = 0.1\noutput = 0.5\n'
    )
    (tmp_path / "config.local.toml").write_text('[spend.rates."claude-opus-5-5"]\ninput = 3.0\n')
    spend = load_config(path).spend
    assert spend.rates["claude-opus-5-5"] == Rate(input=3.0, output=20.0)
    assert spend.rates["claude-haiku-5-5"] == Rate(input=0.1, output=0.5) and spend.thresholds == [2200, 5000]


def test_the_config_refuses_thresholds_out_of_order(tmp_path: Path) -> None:
    from portico_gateway.config import ConfigError, load_config

    path = tmp_path / "config.toml"
    path.write_text("[spend]\nthresholds = [5000, 2200]\n")
    with pytest.raises(ConfigError, match="spend"):
        load_config(path)
