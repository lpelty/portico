"""Threads' copy and pure helpers (v0.16).

A thread is another conversation with the same agent, opened from Main.
Main's agent proposes one with the in-process ``open_thread`` tool; the
person starts it (or not) from the card the app draws. The words the agent
reads (its system-prompt line, the tool's description and answers) live
here, fixed by the spec and the plan's rulings.
"""

from __future__ import annotations

import re
from collections.abc import Iterable


# Appended to Main's system prompt when threads are on.
MAIN_PROMPT = (
    "When the person wants work done separately, alongside this conversation, call open_thread with a brief "
    "of one or two sentences and any files it should start with. It proposes a thread; the person decides "
    "whether to start it, and you won't see what it does."
)

# Appended to a thread's system prompt; ``{n}`` is its slot (``thread_prompt``).
THREAD_PROMPT = (
    "This is Thread {n}, opened from the person's main conversation for the brief below. "
    "Work on it here; the person answers here."
)

# v0.28: a thread the person opened themselves has no brief.
THREAD_PROMPT_PLAIN = (
    "This is Thread {n}, a conversation the person opened beside their main one. It starts fresh: nothing "
    "from the main conversation is here. The person says what it is for and answers here."
)

TOOL_DESCRIPTION = (
    "Propose a thread: another conversation with the person, alongside this one, for work they want done "
    "separately. Give a brief of one or two sentences and the files it should start with. Returns at once; "
    "the person starts it or not."
)

# Every refusal the tool answers starts with this; the tool marks it ``is_error``.
REFUSAL_PREFIX = "Not proposed: "
EMPTY_BRIEF = f"{REFUSAL_PREFIX}give a brief of one or two sentences."

# The close routine's lines in the thread's conversation (plan ruling 13).
CLOSE_LOGGING = "Close — logging, then closing this thread"
CLOSE_PLAIN = "Close — closing this thread"
CLOSED = "Thread closed"
# A thread whose brief could not be sent (a file gone since the proposal) says so, then why.
BRIEF_NOT_SENT = "The brief wasn't sent"

# Refusals (``error.message``) whose words the plan fixes.


# A count in words, for the sentences below; a number past these is written in digits.
_COUNT_WORDS = {2: "two", 3: "three"}


def _open_count(open: int) -> str:
    """How many threads are open, in words: "a thread is", "two threads are", "three threads are"."""
    return "a thread is" if open == 1 else f"{_COUNT_WORDS.get(open, str(open))} threads are"


def limit_message(open: int) -> str:
    """``thread.limit``'s message with ``open`` threads open (the limit, or more where it was lowered)."""
    return f"{_open_count(open)} open; close {'it' if open == 1 else 'one'} to start another"
# v0.28: what ``share_with_team`` answers (the tool marks a refusal ``is_error``).
SHARE_REFUSAL_PREFIX = "Not offered: "
SHARE_OFFERED = (
    "Offered as a card in the conversation. Nothing is shared unless the person presses Share on it; "
    "you won't be told which they chose."
)
USED_MESSAGE = "something was sent to this thread; close it with thread.close"
NO_NAME_MESSAGE = "a name could not be written just now"
RENEW_MESSAGE = "a thread closes rather than renews; close it with thread.close"


def use_key(brief: object, files: object) -> tuple[str, tuple[str, ...]]:
    """An ``open_thread`` call's input as both the hook and the tool see it (brief and files, trimmed).

    The hook hears the call's ``tool_use_id`` with its raw input; the tool's
    handler hears the input without the id. This key ties the two together.
    """
    text = brief.strip() if isinstance(brief, str) else ""
    paths = tuple(f.strip() for f in files if isinstance(f, str) and f.strip()) if isinstance(files, list) else ()
    return text, paths


def thread_label(slot: int) -> str:
    """"Thread 1", "Thread 2", "Thread 3"."""
    return f"Thread {slot}"


def thread_prompt(slot: int, brief: str = "brief") -> str:
    """``THREAD_PROMPT`` for the thread in ``slot``; ``THREAD_PROMPT_PLAIN`` for one opened without a brief."""
    return (THREAD_PROMPT if brief.strip() else THREAD_PROMPT_PLAIN).format(n=slot)


def proposed_text(slot: int | None, open: int) -> str:
    """What ``open_thread`` answers: the slot the thread would take, or (``None``) that the limit is reached with ``open`` open."""
    if slot is None:
        return f"Proposed; {_open_count(open)} open, so the person picks one to close before it starts."
    return f"Proposed as {thread_label(slot)}; it opens if the person starts it."


def not_a_file(path: str) -> str:
    """The tool's refusal for a ``files`` entry that is not a file."""
    return f"{REFUSAL_PREFIX}{path} isn't a file."


# --- v0.28 (PORT-38): Main and its threads message each other through the engine's own peer messaging ----

# The ``chat.notice`` kind of a message that arrived from another conversation.
PEER_NOTICE = "peer.message"
# A peer's message is shown as one quiet line, at most this long.
PEER_TEXT_LIMIT = 600
PEER_SLUG_LIMIT = 24

# Appended to Main's and each thread's system prompt, after its own line. ``{own}`` is this
# conversation's peer name, ``{others}`` the other conversations with theirs (``peers_prompt``).
PEERS_PROMPT = (
    "Your peer name is {own}. The person's other conversations in this app: {others}. A thread can be "
    "reached only while it is open. Message one with SendMessage only when your task overlaps its work, "
    "you changed a file it is using, you found a pitfall it will hit, or the person asked you to hand "
    "something over. Never send progress reports, and never pass a message for the person through another "
    "conversation: the person reads each one themselves. The person may be asked before a message is sent."
)


def peer_slug(folder_name: str) -> str:
    """A folder's name as the start of a peer name: lowercase letters, digits and dashes; ``portico`` when nothing is left."""
    slug = re.sub(r"[^a-z0-9]+", "-", folder_name.lower()).strip("-")[:PEER_SLUG_LIMIT].strip("-")
    return slug or "portico"


def peer_name(folder_name: str, token: str, slot: int | None) -> str:
    """The peer name of Main (``slot`` None) or the thread in ``slot``: ``<folder>-<token>-main``, ``…-thread-2``.

    ``token`` is the gateway's own for this launch, so an engine left behind
    by an earlier launch, or another gateway in the same folder, never has
    the same name (two engines may hold one name; checked 2026-11-20).
    """
    tail = "main" if slot is None else f"thread-{slot}"
    return f"{peer_slug(folder_name)}-{token}-{tail}"


_PEER_NAME = re.compile(r"-[0-9a-f]{4}-(main|thread-([1-9]))\Z")


def peer_label(name: str, folder_name: str) -> str:
    """What the person reads for a peer name: "Main", "Thread 2", or the name itself for any other session.

    The launch token is not compared: a transcript replayed after a restart
    carries an earlier launch's names.
    """
    slug = peer_slug(folder_name)
    if name.startswith(slug + "-"):
        found = _PEER_NAME.fullmatch(name[len(slug) :])
        if found:
            return "Main" if found.group(1) == "main" else thread_label(int(found.group(2)))
    return name


def peers_prompt(folder_name: str, token: str, slot: int | None, limit: int, held: Iterable[int] = ()) -> str:
    """``PEERS_PROMPT`` for Main (``slot`` None) or the thread in ``slot``, with ``limit`` thread slots.

    ``held`` is the slots open threads hold. One above ``limit`` is a thread
    opened before the limit was lowered: it stays open, so the others are told
    its name too.
    """
    others: list[str] = []
    if slot is not None:
        others.append(f"the main conversation is {peer_name(folder_name, token, None)}")
    slots = sorted(set(range(1, limit + 1)) | set(held))
    others += [f"{thread_label(n)} is {peer_name(folder_name, token, n)}" for n in slots if n != slot]
    return PEERS_PROMPT.format(own=peer_name(folder_name, token, slot), others=", ".join(others))


def peer_notice_text(label: str, body: str, sent: bool = False) -> str:
    """The quiet line for a message from ``label`` (to it, when ``sent``): its text on one line, cut at ``PEER_TEXT_LIMIT``."""
    text = " ".join(body.split())
    if len(text) > PEER_TEXT_LIMIT:
        text = text[: PEER_TEXT_LIMIT - 1].rstrip() + "…"
    lead = f"Message to {label}" if sent else f"Message from {label}"
    return f"{lead}: {text}" if text else lead
