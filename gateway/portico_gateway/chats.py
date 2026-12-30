"""Chats: numbering, state words, the per-chat sequence ring buffer, persistence.

A ``Chat`` is one numbered conversation with one folder and (while the
gateway runs) one engine. Chats are integers from 1, handed out by the
``ChatRegistry`` from the index's ``next_chat`` and never reused — a removed
number stays gone across launches.

Every chat-scoped event the gateway sends is ``stamp``ed with the chat's
next ``seq`` and kept in a ring of the newest ``history_buffer`` events.
``events_since`` is how a reattaching app catches up: it gets the events
after the last ``seq`` it saw, and a ``truncated`` flag when the ring has
already dropped some of what it asked for (so it should refetch history).
A subagent's ``agent.progress`` (v0.10) replaces its previous one in the
ring: each says everything the one before did, so only the latest is kept,
and the ``seq`` gap it leaves is not a loss (an app skips what it never got).

The ring, ``seq``, ``turn`` and the engine belong to one gateway launch. What survives in ``index.json`` is the ``ChatRecord``:
number, folder, engine session id, alias, state word, creation time,
the artifacts the chat produced, and (v0.2) the session facts: title,
ended, logged, parent, compactions and the last context percentage, and
(v0.3) the permission mode and the session's chat-scoped allows, and
(v0.4) when it was last logged and whether a turn finished since, (v0.6)
when a turn last finished, and (v0.16) the ``thread`` record that makes it
a thread. Main is the newest live chat without one (``ChatRegistry.main``).
The index also keeps (v0.16) the thread proposals. A chat that came back from the index with
a session is ``restored``: its conversation before this launch lives in
the engine's transcript, which the server replays on ``chat.open``.
"""

from __future__ import annotations

import logging
import re
import stat
from collections import deque
from datetime import UTC, datetime
from pathlib import Path
from typing import TYPE_CHECKING, get_args

from .messages import (
    AgentProgress,
    Artifact,
    ChatState,
    ChatStateWord,
    ChatSummary,
    ModelChoice,
    PermissionMode,
    ProposalState,
    ServerMessage,
    ThreadInfo,
)
from .state import ChatRecord, Index, PromptRecord, ProposalRecord, QuestionOutcome, ShareCardRecord, StateDir, ToolPermission

if TYPE_CHECKING:
    from .signin import SigninWaitState
    from .engine import Engine

STATE_WORDS: frozenset[str] = frozenset(get_args(ChatStateWord))

# How many tool uses' permission outcomes a chat record keeps (newest).
TOOL_PERMISSIONS_KEPT = 500

# How many thread proposals the index keeps (newest), v0.16.
PROPOSALS_KEPT = 100
# How many share cards the index keeps (newest), v0.28.
SHARE_CARDS_KEPT = 100

# A session's title: the first line of its first message, at most this long.
TITLE_LIMIT = 60

# A chat recorded in one of these states comes back ``idle`` on the next
# launch: no turn can be running when the gateway has just started.
_TRANSIENT_STATES: frozenset[str] = frozenset({"working", "waiting on you"})


class UnknownChat(KeyError):
    """No chat with that number. The message is the number, for ``error.message``."""

    def __init__(self, number: int) -> None:
        super().__init__(number)
        self.number = number

    def __str__(self) -> str:
        return f"no chat {self.number}"


def _now() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def title_from(text: str) -> str | None:
    """The first non-blank line of ``text``, shortened to ``TITLE_LIMIT``; ``None`` when there is none.

    A longer line is cut back to a word boundary when one falls in its second
    half, and ends with an ellipsis.
    """
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        if len(line) <= TITLE_LIMIT:
            return line
        cut = line[:TITLE_LIMIT]
        space = cut.rfind(" ")
        if space >= TITLE_LIMIT // 2:
            cut = cut[:space]
        return cut.strip(" ,;:.-") + "…"
    return None


class Chat:
    """One numbered conversation. Mutable; the registry owns its lifetime."""

    def __init__(
        self,
        number: int,
        folder: Path,
        history_buffer: int,
        *,
        session_id: str | None = None,
        alias: str | None = None,
        state: ChatStateWord = "idle",
        created: str | None = None,
        artifacts: list[Artifact] | None = None,
        title: str | None = None,
        ended: str | None = None,
        logged: bool | None = None,
        parent: int | None = None,
        session_number: int | None = None,
        compactions: int = 0,
        context_percent: float | None = None,
        context_compact_percent: float | None = None,
        mode: PermissionMode | None = None,
        allows: list[str] | None = None,
        permissions: dict[str, ToolPermission] | None = None,
        answers: dict[str, QuestionOutcome] | None = None,
        logged_at: str | None = None,
        work_since_log: bool = False,
        work_since: str | None = None,
        last_reply: str | None = None,
        thread: ThreadInfo | None = None,
        prompt: PromptRecord | None = None,
    ) -> None:
        if number < 1:
            raise ValueError(f"chat numbers start at 1, got {number}")
        if history_buffer < 1:
            raise ValueError(f"history_buffer must be at least 1, got {history_buffer}")
        self.number = number
        # v0.37: what the session shows when the deployment numbered it; ``number`` is its identity.
        self.session_number = session_number
        self.folder = Path(folder)
        self.session_id = session_id
        self.alias = alias
        self.state: ChatStateWord = _checked_state(state)
        self.created = created or _now()
        self.turn = 0
        self.seq = 0
        self.ring: deque[ServerMessage] = deque(maxlen=history_buffer)
        # The newest ``seq`` the ring has dropped for room; a replaced
        # ``agent.progress`` does not count (its replacement says it all).
        self._dropped_through = 0
        self.artifacts: list[Artifact] = list(artifacts or [])
        # Resolved file location -> (mtime, size) when last listed as an
        # artifact: a file named again unchanged makes no new entry. Not stored.
        self.artifact_stamps: dict[str, tuple[float, int]] = {}
        # Session facts: ``ended`` is when a renewal closed this session;
        # ``logged`` whether its log step finished cleanly (``None`` when
        # none ran); ``parent`` the session this one followed.
        self.title = title
        self.ended = ended
        self.logged = logged
        self.parent = parent
        self.compactions = compactions
        # v0.35: both on the scale of the model's whole window.
        self.context_percent = context_percent
        self.context_compact_percent = context_compact_percent
        # v0.35: the conversation's size at the last reading, and when its last turn ended
        # (epoch seconds), for summarizing while idle. Not stored: a new engine has no
        # conversation in the cache that this launch knows of.
        self.context_tokens: int | None = None
        self.auto_compact = False
        self.idle_since: float | None = None
        # The session's permission mode (v0.3); the registry fills in the
        # deployment's default for a chat that has none.
        self.mode: PermissionMode | None = mode
        # Chat-scoped allows: bare tool names, or ``Tool(rule)`` keys for a
        # command tool (``cards.CardBroker.chat_allow_keys``). Kept on the
        # record (v0.3), so they last as long as the session does.
        self.chat_allows: set[str] = set(allows or [])
        # Permission outcomes by ``tool_use_id`` (v0.3): what a card's answer,
        # a session allow, a cancel, auto mode or its classifier decided.
        # Recorded when decided, attached to ``tool.finished``, kept on the
        # record for replays from the transcript.
        self.permissions: dict[str, ToolPermission] = dict(permissions or {})
        # Question outcomes by ``tool_use_id`` (v0.16): the answers, or which
        # decline. Recorded when answered, attached to ``tool.finished``,
        # kept on the record for replays from the transcript.
        self.answers: dict[str, QuestionOutcome] = dict(answers or {})
        # The tool of every ``tool.started`` this launch and the session's
        # mode when it started, by ``tool_use_id``, until its ``tool.finished``.
        self.started_tools: dict[str, tuple[str, PermissionMode | None]] = {}
        # v0.4: the last successful log (``session.log`` or a renewal's log
        # step), and whether a turn finished after it (or, never logged,
        # at all). ``can_log`` is the deployment's: the registry sets it.
        self.logged_at = logged_at
        self.work_since_log = work_since_log
        # v0.35: when the earliest of that work happened.
        self.work_since = work_since if work_since_log else None
        # v0.6: when a turn last finished. The app's welcome says "last
        # reply 12 min ago" from it; a transcript replay cannot (its events
        # carry the time of the replay), so the record keeps it.
        self.last_reply = last_reply
        # v0.16: set when this chat is a thread opened from Main.
        self.thread = thread
        # v0.24: the prompt the session started with (never sent to the app).
        self.prompt = prompt
        self.can_log = False
        # v0.25 §4.4: the sign-in wait running for this chat (``signin.SigninWaitState``),
        # and how many waits ran since the last turn that finished ``done`` or the
        # person's last message (ruling 18: a third is not started). Not stored.
        self.signin: SigninWaitState | None = None
        self.signin_waits = 0
        # Review M1: whether this chat's engine signs in with claude.ai (set when it starts).
        self.claude_login: bool | None = None
        self.engine: Engine | None = None
        # True for a chat restored from the index with a session: the ring
        # cannot hold what happened before this launch, so a replay from
        # the beginning comes from the engine's transcript.
        self.restored = False
        # v0.8: whether a ``message.send`` has started an agent turn on this
        # chat this launch: the first one may title the session. An unknown
        # command's empty turn or a log step does not count. Not persisted: a
        # chat with a session comes back ``restored`` and is never titled.
        self.sent_turn = False
        # v0.38: the person answered a run's question here (``board.answer``). The conversation
        # holds that question and its answer, so a thread is no longer one nothing was sent to.
        # Not persisted: the record of it is a notice of this launch.
        self.answered_run = False
        # v0.28: what a name is written from on request (``chat.retitle``): the
        # first message of this launch, the newest one and the newest reply's
        # start. Not persisted: after a restart it fills with the next turn.
        self.name_basis: tuple[str, str, str] | None = None

    def __repr__(self) -> str:
        return f"Chat({self.number}, {str(self.folder)!r}, state={self.state!r}, seq={self.seq})"

    # --- sequence ring --------------------------------------------------------

    def stamp(self, msg: ServerMessage) -> ServerMessage:
        """Assign the next ``seq`` to a copy of ``msg``, keep it in the ring, return it."""
        self.seq += 1
        stamped = msg.model_copy(update={"seq": self.seq})
        if isinstance(stamped, AgentProgress):
            self._drop_progress(stamped.id)
        if self.ring.maxlen is not None and len(self.ring) == self.ring.maxlen:
            self._dropped_through = self.ring[0].seq or self._dropped_through
        self.ring.append(stamped)
        return stamped

    def _drop_progress(self, agent: str | None) -> None:
        """Remove the ring's earlier ``agent.progress`` for ``agent`` (at most one is ever kept)."""
        for i in range(len(self.ring) - 1, -1, -1):
            kept = self.ring[i]
            if isinstance(kept, AgentProgress) and kept.id == agent:
                del self.ring[i]
                return

    def events_since(self, since: int | None) -> tuple[list[ServerMessage], bool]:
        """Events with ``seq`` after ``since`` (``None`` = from the beginning).

        The flag is ``True`` when the ring no longer holds everything after
        ``since``: the replay then starts later than asked and the caller
        should refetch full history.
        """
        base = 0 if since is None else max(since, 0)
        if base >= self.seq:
            return [], False
        truncated = base < self._dropped_through
        return [m for m in self.ring if m.seq is not None and m.seq > base], truncated

    # --- state ----------------------------------------------------------------

    def set_state(self, word: ChatStateWord) -> ChatState:
        """Set the state word and emit the stamped ``chat.state`` event for it.

        The event carries ``unlogged`` as it stands now: a turn's end must
        call ``note_turn_done`` before its ``idle`` is built here.
        """
        self.state = _checked_state(word)
        return self.stamp(  # type: ignore[return-value]
            ChatState(
                chat=self.number, state=self.state, mode=self.mode, unlogged=self.unlogged,
                work_since=self.work_since, ts=_now(),
            )
        )

    # --- permission outcomes ----------------------------------------------------

    def note_permission(self, tool_use_id: str, outcome: str, note: str | None = None) -> None:
        """Record what became of ``tool_use_id``'s permission; the oldest go past ``TOOL_PERMISSIONS_KEPT``."""
        if not tool_use_id:
            return
        self.permissions.pop(tool_use_id, None)
        self.permissions[tool_use_id] = ToolPermission(outcome=outcome, note=note)  # type: ignore[arg-type]
        while len(self.permissions) > TOOL_PERMISSIONS_KEPT:
            del self.permissions[next(iter(self.permissions))]

    def note_answer(self, tool_use_id: str, outcome: QuestionOutcome) -> None:
        """Record what became of ``tool_use_id``'s question; the oldest go past ``TOOL_PERMISSIONS_KEPT``."""
        if not tool_use_id:
            return
        self.answers.pop(tool_use_id, None)
        self.answers[tool_use_id] = outcome
        while len(self.answers) > TOOL_PERMISSIONS_KEPT:
            del self.answers[next(iter(self.answers))]

    # --- logging ----------------------------------------------------------------

    def note_turn_done(self) -> None:
        """A turn finished (however it ended): the session has work its log has not seen, and a last reply now."""
        self.work_since_log = True
        self.last_reply = _now()
        self.work_since = self.work_since or self.last_reply

    def note_logged(self, when: str) -> None:
        """The log step finished cleanly at ``when``: nothing is unlogged now."""
        self.logged_at = when
        self.work_since_log = False
        self.work_since = None

    @property
    def unlogged(self) -> bool:
        """The deployment can log and a turn finished after the last log (or ever, when never logged)."""
        return self.can_log and self.work_since_log

    @property
    def shown(self) -> int:
        """The number the person sees for this session (v0.37): the deployment's, else the chat's own."""
        return self.session_number or self.number

    # --- views ----------------------------------------------------------------

    def _session_facts(self) -> dict[str, object]:
        return {
            "session_number": self.session_number,
            "title": self.title,
            "ended": self.ended,
            "logged": self.logged,
            "parent": self.parent,
            "compactions": self.compactions,
            "context_percent": self.context_percent,
            "context_compact_percent": self.context_compact_percent,
            "work_since": self.work_since,
            "mode": self.mode,
            "logged_at": self.logged_at,
            "last_reply": self.last_reply,
            "thread": self.thread,
        }

    def summary(self) -> ChatSummary:
        return ChatSummary(
            chat=self.number,
            folder=str(self.folder),
            alias=self.alias,
            state=self.state,
            created=self.created,
            unlogged=self.unlogged,
            **self._session_facts(),  # type: ignore[arg-type]
        )

    def record(self) -> ChatRecord:
        return ChatRecord(
            chat=self.number,
            folder=str(self.folder),
            session_id=self.session_id,
            alias=self.alias,
            state=self.state,
            created=self.created,
            artifacts=list(self.artifacts),
            allows=sorted(self.chat_allows),
            permissions=dict(self.permissions),
            answers=dict(self.answers),
            work_since_log=self.work_since_log,
            context_whole=self.context_percent is not None,
            prompt=self.prompt,
            **self._session_facts(),  # type: ignore[arg-type]
        )

    @classmethod
    def from_record(cls, record: ChatRecord, history_buffer: int) -> Chat:
        state = "idle" if record.state in _TRANSIENT_STATES else record.state
        # An index from before v0.4 does not say: a session the engine
        # named has had a turn, and nothing in v0.4 has logged it.
        work_since_log = (
            record.work_since_log
            if record.work_since_log is not None
            else record.session_id is not None and record.logged_at is None and not record.logged
        )
        chat = cls(
            record.chat,
            Path(record.folder),
            history_buffer,
            session_id=record.session_id,
            alias=record.alias,
            state=state,  # type: ignore[arg-type]
            created=record.created,
            artifacts=record.artifacts,
            title=record.title,
            ended=record.ended,
            logged=record.logged,
            parent=record.parent,
            session_number=record.session_number,
            compactions=record.compactions,
            # v0.35: an older index's percent was of another scale; the next turn reads a new one.
            context_percent=record.context_percent if record.context_whole else None,
            context_compact_percent=record.context_compact_percent if record.context_whole else None,
            mode=record.mode,
            allows=record.allows,
            permissions=record.permissions,
            answers=record.answers,
            logged_at=record.logged_at,
            last_reply=record.last_reply,
            thread=record.thread,
            prompt=record.prompt,
            work_since_log=work_since_log,
            work_since=record.work_since or record.last_reply or record.created,
        )
        chat.restored = record.session_id is not None
        return chat


def _checked_state(word: str) -> ChatStateWord:
    if word not in STATE_WORDS:
        raise ValueError(f"not a chat state: {word!r} (one of {', '.join(sorted(STATE_WORDS))})")
    return word  # type: ignore[return-value]


log = logging.getLogger(__name__)

# ``chat-<n>.md`` and the temporary file ``materialize_prompt`` writes it through.
_RUNNING_PROMPT = re.compile(r"chat-(\d+)\.md(?:\.tmp)?")


def _unlink_prompt_file(path: Path) -> None:
    """Delete one composed prompt file: a regular file only (never a link or a folder), never raising."""
    try:
        if not stat.S_ISREG(path.lstat().st_mode):
            if path.exists() or path.is_symlink():
                log.warning("left %s alone: not a regular file", path)
            return
        path.unlink()
    except FileNotFoundError:
        return
    except OSError as e:
        log.warning("could not delete the prompt file %s: %s", path, e)


class ChatRegistry:
    """The chats, in number order, backed by the index. Numbers come from ``index.next_chat``."""

    def __init__(
        self, index: Index, state: StateDir, history_buffer: int, default_mode: PermissionMode = "auto"
    ) -> None:
        self._index = index
        self._state = state
        self._history_buffer = history_buffer
        # The mode a new session starts with (config ``permission_mode``).
        self.default_mode: PermissionMode = default_mode
        self._chats: dict[int, Chat] = {}
        self._can_log = False
        for record in index.chats:
            chat = Chat.from_record(record, history_buffer)
            if chat.mode is None:
                chat.mode = default_mode
            self._chats[record.chat] = chat
        if self._chats:
            self._index.next_chat = max(self._index.next_chat, max(self._chats) + 1)

    @property
    def can_log(self) -> bool:
        """Whether the deployment has a log step (v0.4): ``ChatSummary.unlogged`` is false without one."""
        return self._can_log

    @can_log.setter
    def can_log(self, value: bool) -> None:
        self._can_log = value
        for chat in self._chats.values():
            chat.can_log = value

    def __len__(self) -> int:
        return len(self._chats)

    def __contains__(self, number: object) -> bool:
        return number in self._chats

    def chats(self) -> list[Chat]:
        return [self._chats[n] for n in sorted(self._chats)]

    @property
    def recorded_default_folder(self) -> str | None:
        """The deployment's ``default_folder`` the gateway last ran with (v0.11); ``None`` in an older index."""
        return self._index.default_folder

    def record_default_folder(self, folder: str | None) -> None:
        """Remember the ``default_folder`` this gateway runs with; saved to the index at once."""
        self._index.default_folder = folder
        self.persist()

    @property
    def model(self) -> str | None:
        """The stored model choice (v0.15); ``None`` is the deployment's default."""
        return self._index.model

    def record_model(self, value: str | None) -> None:
        """Keep the model choice; saved to the index at once."""
        self._index.model = value
        self.persist()

    @property
    def models(self) -> list[ModelChoice]:
        """The engine's model list as last read (v0.15); empty before any engine has said."""
        return list(self._index.models)

    def record_models(self, choices: list[ModelChoice]) -> None:
        """Keep the engine's model list; saved to the index at once."""
        self._index.models = list(choices)
        self.persist()

    @property
    def next_number(self) -> int:
        """The number Portico's own counter gives the next chat."""
        return self._index.next_chat

    def create(
        self,
        folder: Path,
        parent: int | None = None,
        thread: ThreadInfo | None = None,
        session_number: int | None = None,
    ) -> Chat:
        """A new chat on ``folder`` with the next number; saved to the index at once.

        The number is always Portico's own counter, so none is handed out
        twice. ``session_number`` (v0.37) is what the session shows instead,
        when the deployment's ``[sessions] next_number`` gave one or, for a
        thread, its parent shows one; it may repeat. ``thread`` (v0.16) makes
        it a thread.
        """
        number = self._index.next_chat
        self._index.next_chat = number + 1
        if session_number == number:
            session_number = None
        chat = Chat(
            number, Path(folder), self._history_buffer,
            parent=parent, mode=self.default_mode, thread=thread, session_number=session_number,
        )
        chat.can_log = self._can_log
        self._chats[number] = chat
        self.persist()
        return chat

    def get(self, number: int) -> Chat:
        try:
            return self._chats[number]
        except KeyError:
            raise UnknownChat(number) from None

    def list(self) -> list[ChatRecord]:
        return [chat.record() for chat in self.chats()]

    def summaries(self) -> list[ChatSummary]:
        return [chat.summary() for chat in self.chats()]

    def ended_chats(self) -> list[Chat]:
        """Every chat a renewal has closed (``sessions.clear`` and ``sessions clear`` forget exactly these)."""
        return [c for c in self.chats() if c.ended is not None]

    def remove(self, number: int) -> Chat:
        """Forget a chat and its thread proposals. Its number is never handed out again. The caller closes its engine."""
        chat = self.get(number)
        del self._chats[number]
        self._index.proposals = [p for p in self._index.proposals if p.chat != number]
        self._index.share_cards = [r for r in self._index.share_cards if r.chat != number]
        self.persist()
        # v0.24 (sweep #14): its composed custom prompt goes with it; a failure
        # here is logged and never undoes or interrupts the removal.
        if self._running_prompts_inside_state():
            _unlink_prompt_file(self._state.running_prompt_path(number))
        return chat

    def _running_prompts_inside_state(self) -> bool:
        """The prompts folder resolves inside the state directory (a link out of it is never pruned)."""
        try:
            folder = self._state.running_prompts_path.resolve()
            state = self._state.path.resolve()
        except OSError as e:
            log.warning("could not resolve the prompts folder: %s", e)
            return False
        if folder.is_relative_to(state):
            return True
        log.warning("left %s alone: it resolves outside the state directory", self._state.running_prompts_path)
        return False

    def prune_running_prompts(self) -> None:
        """Delete the composed prompt files of chats no longer in the index (v0.24, sweep #14; at gateway start)."""
        folder = self._state.running_prompts_path
        try:
            if not folder.is_dir() or not self._running_prompts_inside_state():
                return
            entries = list(folder.iterdir())
        except OSError as e:
            log.warning("could not list the prompts folder %s: %s", folder, e)
            return
        for path in entries:
            match = _RUNNING_PROMPT.fullmatch(path.name)
            if match and int(match.group(1)) not in self._chats:
                _unlink_prompt_file(path)

    # --- Main and its threads (v0.16) ---------------------------------------------

    def main(self) -> Chat | None:
        """Main: the newest live chat that is not a thread; ``None`` when there is none.

        Every place the gateway looks up the live session asks this, so a
        thread never becomes it (whatever ``[threads] max`` says).
        """
        return max(
            (c for c in self._chats.values() if c.ended is None and c.thread is None),
            key=lambda c: c.number,
            default=None,
        )

    def open_threads(self) -> list[Chat]:
        """The live threads, by slot."""
        live = [c for c in self._chats.values() if c.ended is None and c.thread is not None]
        return sorted(live, key=lambda c: (c.thread.slot, c.number))  # type: ignore[union-attr]

    def free_slot(self, limit: int) -> int | None:
        """The lowest slot no open thread holds; ``None`` with ``limit`` threads open, or more.

        The limit is on how many are open, not on which slots they hold: threads
        opened under a higher limit stay open when it is lowered, and count.
        """
        held = {c.thread.slot for c in self.open_threads() if c.thread is not None}
        if len(held) >= limit:
            return None
        return next(slot for slot in range(1, limit + 1) if slot not in held)

    # --- thread proposals (v0.16) ---------------------------------------------------

    def add_proposal(self, record: ProposalRecord) -> None:
        """Keep a new proposal (the oldest go past ``PROPOSALS_KEPT``); saved at once."""
        self._index.proposals = [*self._index.proposals, record][-PROPOSALS_KEPT:]
        self.persist()

    def proposal(self, id: str) -> ProposalRecord:
        """The proposal ``id``; raises ``KeyError`` when the index has none."""
        for record in self._index.proposals:
            if record.id == id:
                return record
        raise KeyError(id)

    def proposals_for(self, chat: int) -> list[ProposalRecord]:
        """The proposals made in ``chat``, oldest first."""
        return [p for p in self._index.proposals if p.chat == chat]

    def resolve_proposal(self, id: str, state: ProposalState, thread: int | None = None) -> ProposalRecord:
        """Set proposal ``id``'s state (and the thread it started); saved at once. ``KeyError`` when unknown."""
        record = self.proposal(id)
        record.state = state
        record.thread = thread
        self.persist()
        return record

    def dismiss_pending(self, chat: int) -> list[ProposalRecord]:
        """Every pending proposal in ``chat`` becomes ``dismissed`` (Main's session ended); returns them."""
        changed = [p for p in self._index.proposals if p.chat == chat and p.state == "pending"]
        for record in changed:
            record.state = "dismissed"
        if changed:
            self.persist()
        return changed

    # --- share cards (v0.28) -------------------------------------------------------

    def add_share_card(self, record: ShareCardRecord) -> None:
        """Keep a new share card (the oldest go past ``SHARE_CARDS_KEPT``); saved at once."""
        self._index.share_cards = [*self._index.share_cards, record][-SHARE_CARDS_KEPT:]
        self.persist()

    def share_card(self, id: str) -> ShareCardRecord | None:
        """The share card whose draft is ``id``, if the index has one."""
        return next((r for r in self._index.share_cards if r.id == id), None)

    def share_cards_for(self, chat: int) -> list[ShareCardRecord]:
        """The share cards of ``chat``, oldest first."""
        return [r for r in self._index.share_cards if r.chat == chat]

    def resolve_share_card(self, id: str, state: str, at: str | None = None) -> ShareCardRecord | None:
        """Set a draft card's state (and when it was shared); saved at once. ``None`` when unknown or already settled."""
        record = self.share_card(id)
        if record is None or record.state != "draft":
            return None
        record.state = state
        record.at = at
        self.persist()
        return record

    def cancel_draft_share_cards(self) -> list[ShareCardRecord]:
        """Every card still a draft becomes ``cancelled`` (the gateway started: its drafts are gone); returns them."""
        changed = [r for r in self._index.share_cards if r.state == "draft"]
        for record in changed:
            record.state = "cancelled"
        if changed:
            self.persist()
        return changed

    def persist(self) -> None:
        """Write every chat's record and ``next_chat`` to the index."""
        self._index.chats = self.list()
        self._state.save_index(self._index)
