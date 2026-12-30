"""v0.37 (``mcp.signin.v1``): the card in the conversation when a server needs a sign-in.

Which cards exist, what each row says, and when a server gets one. No I/O:
the gateway reads the engine's own MCP status, hands it here, and emits what
comes back as stamped events in the chat each card belongs to.

The rules (the design's 14 to 22):

* once per server per session, where a session is Main and its threads;
* several servers at the session's first look share one card, at most
  ``ROWS`` rows and a count of the rest; a server found later has its own;
* a tool call that failed for want of a sign-in puts the card under that
  call, and brings a dismissed card back, once;
* a card's rows follow the sign-in (signing in, signed in, failed) wherever
  it was started; a row that is signed in ends there;
* a server that is turned off is never ``needs_auth`` in what is observed,
  so it never has a card.
"""

from __future__ import annotations

from collections.abc import Callable, Sequence
from dataclasses import dataclass, field

from .messages import McpSignin, McpSigninServer

# How many servers one card names; the rest are a count ("2 more in Settings").
ROWS = 3

NEEDS_AUTH = "needs_auth"
SIGNING_IN = "signing_in"
SIGNED_IN = "signed_in"
FAILED = "failed"

# One server as observed: its name, the title to show, and its status word as Settings has it.
Observed = tuple[str, str, str]


@dataclass
class _Card:
    id: str
    session: int
    chat: int
    names: list[str]
    titles: dict[str, str]
    states: dict[str, str]
    more: int = 0
    after_tool: str | None = None
    # The servers counted in ``more``: never shown, but this card's.
    hidden: list[str] = field(default_factory=list)


def _follow(current: str, status: str | None) -> str:
    """A row's state once the engine says ``status`` for its server."""
    if current == SIGNED_IN:
        return current
    if status == "connected":
        return SIGNED_IN
    if status == SIGNING_IN:
        return SIGNING_IN
    if status == NEEDS_AUTH and current == SIGNING_IN:
        return NEEDS_AUTH
    return current


class SigninCards:
    def __init__(self, now: Callable[[], str], prefix: str = "signin") -> None:
        self._now = now
        # A card's id begins with this: the gateway gives each start its own, so a card made
        # after a restart never takes the id of one an app still holds from before it.
        self._prefix = prefix
        self._cards: dict[str, _Card] = {}
        self._count = 0
        # Per session: the servers that have had their card, the sessions looked at once,
        # the servers whose card was dismissed, and those a failed call already brought back.
        self._seen: dict[int, set[str]] = {}
        self._looked: set[int] = set()
        self._dismissed: dict[int, set[str]] = {}
        self._returned: dict[int, set[str]] = {}

    # --- what the engine says -------------------------------------------------------

    def observe(
        self,
        session: int,
        chat: int,
        servers: Sequence[Observed],
        *,
        after_tool: str | None = None,
        failed_server: str | None = None,
    ) -> list[McpSignin]:
        """The events to emit now that ``chat``'s engine says ``servers``.

        ``failed_server`` (with ``after_tool``, the call's id): a tool of that
        server has just failed.
        """
        out: list[McpSignin] = []
        status = {name: word for name, _, word in servers}
        titles = {name: title for name, title, _ in servers}
        seen = self._seen.setdefault(session, set())
        # A server seen connected has no need any more, card or none (dismissed, or counted
        # in "more"): needing a sign-in again later is a new card.
        for name, word in status.items():
            if word == "connected":
                self._forget(session, name)

        for card in [c for c in self._cards.values() if c.session == session]:
            changed = False
            for name in card.names:
                state = _follow(card.states[name], status.get(name))
                if state != card.states[name]:
                    card.states[name] = state
                    changed = True
                    if state == SIGNED_IN:
                        seen.discard(name)  # needing a sign-in again later is a new card
            if changed:
                out.append(self._frame(card))
                self._retire_if_done(card)

        first = session not in self._looked
        self._looked.add(session)
        fresh = [name for name, _, word in servers if word == NEEDS_AUTH and name not in seen]

        if failed_server is not None and status.get(failed_server) == NEEDS_AUTH:
            dismissed = self._dismissed.setdefault(session, set())
            returned = self._returned.setdefault(session, set())
            back = failed_server in dismissed and failed_server not in returned
            if failed_server not in seen or back:
                if back:
                    returned.add(failed_server)
                    dismissed.discard(failed_server)
                seen.add(failed_server)
                out.append(self._new(session, chat, [failed_server], titles, after_tool=after_tool))
                fresh = [name for name in fresh if name != failed_server]

        if not fresh:
            return out
        seen.update(fresh)
        if first and len(fresh) > 1:
            out.append(self._new(session, chat, fresh[:ROWS], titles, hidden=fresh[ROWS:]))
        else:
            out.extend(self._new(session, chat, [name], titles) for name in fresh)
        return out

    # --- what the sign-in says ------------------------------------------------------

    def changed(self, name: str, state: str) -> list[McpSignin]:
        """A sign-in to ``name`` started, finished, failed or was cancelled (``needs_auth``), anywhere."""
        out: list[McpSignin] = []
        if state == SIGNED_IN:  # wherever it was signed in, and whether or not its card is still there
            for session in list(self._seen):
                self._forget(session, name)
        for card in list(self._cards.values()):
            if name not in card.states or card.states[name] in (state, SIGNED_IN):
                continue
            card.states[name] = state
            if state == SIGNED_IN:
                self._seen.setdefault(card.session, set()).discard(name)
            out.append(self._frame(card))
            self._retire_if_done(card)
        return out

    # --- what the person does -------------------------------------------------------

    def dismissed(self, card_id: str) -> list[McpSignin]:
        """The cross: the card goes for the session. One event, so a replayed history ends without it."""
        card = self._cards.pop(card_id, None)
        if card is None:
            return []
        waiting = [name for name in card.names if card.states[name] != SIGNED_IN] + card.hidden
        self._dismissed.setdefault(card.session, set()).update(waiting)
        return [self._frame(card, dismissed=True)]

    def _forget(self, session: int, name: str) -> None:
        for table in (self._seen, self._dismissed, self._returned):
            table.get(session, set()).discard(name)

    def session_ended(self, session: int) -> list[McpSignin]:
        """``session`` ended: a Main session with its cards, or a thread.

        A thread's cards are its Main session's (``_Card.session``) and sit in
        the thread (``_Card.chat``): they go with the thread, and their
        servers are forgotten, so Main gets a card of its own for a need that
        is still there.

        The events to emit: each card that ended, closed, so the app drops
        it and a replay of its conversation ends without it.
        """
        out: list[McpSignin] = []
        for card in [c for c in self._cards.values() if c.chat == session and c.session != session]:
            del self._cards[card.id]
            out.append(self._frame(card, dismissed=True))
            for name in [*card.names, *card.hidden]:
                self._forget(card.session, name)
        for card in [c for c in self._cards.values() if c.session == session]:
            del self._cards[card.id]
            out.append(self._frame(card, dismissed=True))
        for table in (self._seen, self._dismissed, self._returned):
            table.pop(session, None)
        self._looked.discard(session)
        return out

    def frames_for(self, chat: int) -> list[McpSignin]:
        """The cards still open in ``chat``, as they stand now: what a replay of it puts back."""
        return [self._frame(card) for card in self._cards.values() if card.chat == chat]

    def chat_of(self, card_id: str) -> int | None:
        card = self._cards.get(card_id)
        return card.chat if card is not None else None

    # --- making them ---------------------------------------------------------------

    def _new(
        self,
        session: int,
        chat: int,
        names: list[str],
        titles: dict[str, str],
        *,
        hidden: list[str] | None = None,
        after_tool: str | None = None,
    ) -> McpSignin:
        self._count += 1
        card = _Card(
            id=f"{self._prefix}-{self._count}",
            session=session,
            chat=chat,
            names=list(names),
            titles={name: titles.get(name) or name for name in names},
            states={name: NEEDS_AUTH for name in names},
            more=len(hidden or []),
            after_tool=after_tool,
            hidden=list(hidden or []),
        )
        self._cards[card.id] = card
        return self._frame(card)

    def _frame(self, card: _Card, *, dismissed: bool = False) -> McpSignin:
        return McpSignin(
            ts=self._now(),
            chat=card.chat,
            card=card.id,
            servers=[
                McpSigninServer(name=name, title=card.titles[name], state=card.states[name])  # type: ignore[arg-type]
                for name in card.names
            ],
            more=card.more,
            after_tool=card.after_tool,
            dismissed=dismissed,
        )

    def _retire_if_done(self, card: _Card) -> None:
        """Every row signed in: the card is a record now and changes no more."""
        if all(state == SIGNED_IN for state in card.states.values()):
            self._cards.pop(card.id, None)
