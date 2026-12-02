"""v0.31 (PORT-98): the viewer keeps the person's place, and every document a turn makes is named.

The collector says which documents a turn made (``created``), and a turn
that marked the open page takes the viewer nowhere when it ends.
"""

from __future__ import annotations

import os
import time
from pathlib import Path

from portico_gateway.artifacts import TurnCollector
from portico_gateway.chats import Chat
from portico_gateway.messages import ChatNotice, NoticeFile, canonical_json, example_variants, parse_server, to_json_obj


def make_chat(folder: Path) -> Chat:
    return Chat(1, folder, history_buffer=100)


def write_during_turn(collector: TurnCollector, path: Path, text: str = "x") -> Path:
    """A ``Write`` as the engine reports it: the call is seen, then the file is there."""
    collector.note_tool("Write", {"file_path": str(path), "content": text})
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def old_file(path: Path, text: str = "x") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    past = time.time() - 3600
    os.utime(path, (past, past))
    return path


def test_a_document_the_turn_wrote_new_is_created(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    critique = write_during_turn(collector, folder / "critique.md")
    collector.finish(folder, open_within=[folder.resolve()])
    assert [(a.title, a.location) for a in collector.created] == [("critique.md", str(critique))]


def test_several_are_named_once_each_in_the_order_last_written(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    write_during_turn(collector, folder / "one.md")
    write_during_turn(collector, folder / "two.html")
    write_during_turn(collector, folder / "one.md", "again")
    collector.finish(folder, open_within=[folder.resolve()])
    assert [a.title for a in collector.created] == ["two.html", "one.md"], "one entry per file, by its last write"


def test_an_edit_of_a_file_that_was_there_is_not_created(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    deck = folder / "deck.html"
    deck.write_text("x")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Edit", {"file_path": str(deck), "old_string": "x", "new_string": "y"})
    deck.write_text("y")
    collector.note_tool("Write", {"file_path": str(deck), "content": "z"})
    deck.write_text("z")
    artifacts = collector.finish(folder, open_within=[folder.resolve()])
    assert [a.title for a in artifacts] == ["deck.html"], "it is still listed, and may open"
    assert collector.created == []


def test_code_and_data_files_are_not_named(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    for name in ("main.py", "data.json", "notes.txt"):
        write_during_turn(collector, folder / name)
    collector.finish(folder, open_within=[folder.resolve()])
    assert collector.created == []


def test_a_scratch_file_outside_the_chats_folders_is_not_named(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    scratch = tmp_path / "scratch"
    collector = TurnCollector(make_chat(folder))
    write_during_turn(collector, scratch / "deck-tmp.html")
    artifacts = collector.finish(folder, open_within=[folder.resolve()])
    assert collector.created == []
    assert all(a.open is False for a in artifacts), "and it never opens (v0.11)"


def test_a_temporary_copy_gone_by_the_end_of_the_turn_is_not_named(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    temp = write_during_turn(collector, folder / "deck.tmp.html")
    temp.unlink()
    assert collector.finish(folder, open_within=[folder.resolve()]) == []
    assert collector.created == []


def test_a_spaces_file_is_not_named(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    spaces = folder / "spaces"
    spaces.mkdir(parents=True)
    collector = TurnCollector(make_chat(folder))
    write_during_turn(collector, spaces / "brief.md")
    collector.finish(folder, open_within=[folder.resolve()], never_open=[spaces.resolve()])
    assert collector.created == []


def test_a_document_made_in_the_shell_is_not_named(tmp_path: Path) -> None:
    """Only a ``Write`` that named the path before it existed counts: a file's dates cannot tell a new file from a saved one."""
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    report = folder / "report.md"
    report.write_text("# R")
    collector.note_text(f"I wrote {report} for you.")
    artifacts = collector.finish(folder, open_within=[folder.resolve()])
    assert [a.title for a in artifacts] == ["report.md"], "it is listed, and may open"
    assert collector.created == []


def test_an_edit_that_saves_by_replacing_the_file_is_not_created(tmp_path: Path) -> None:
    """``sed -i``, git and many editors write a new file over the old one, which gives it a new birth time."""
    folder = tmp_path / "proj"
    folder.mkdir()
    notes = old_file(folder / "notes.md")
    collector = TurnCollector(make_chat(folder))
    replacement = folder / "notes.md.tmp"
    replacement.write_text("fixed")
    os.replace(replacement, notes)
    collector.note_tool("Edit", {"file_path": str(notes), "old_string": "x", "new_string": "fixed"})
    collector.note_text(f"Updated {notes}.")
    collector.finish(folder, open_within=[folder.resolve()])
    assert collector.created == []


def test_a_write_over_a_file_that_was_there_is_not_created(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    notes = folder / "notes.md"
    notes.write_text("just made, before the turn")
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("Write", {"file_path": str(notes), "content": "rewritten"})
    notes.write_text("rewritten")
    collector.finish(folder, open_within=[folder.resolve()])
    assert collector.created == []


def test_a_document_written_new_and_then_shown_is_still_named(tmp_path: Path) -> None:
    """The show lists it at once (``show_files``); the turn's end still names it."""
    from portico_gateway.artifacts import artifact_for_location

    folder = tmp_path / "proj"
    folder.mkdir()
    chat = make_chat(folder)
    collector = TurnCollector(chat)
    deck = write_during_turn(collector, folder / "deck.html")
    chat.artifacts.append(artifact_for_location(str(deck), source="tool", open=True))
    collector.note_shown(deck)
    assert collector.finish(folder, open_within=[folder.resolve()]) == [], "already reported by the show"
    assert [a.title for a in collector.created] == ["deck.html"]


def test_a_document_a_script_made_and_the_agent_showed_is_not_named(tmp_path: Path) -> None:
    from portico_gateway.artifacts import artifact_for_location

    folder = tmp_path / "proj"
    folder.mkdir()
    chat = make_chat(folder)
    collector = TurnCollector(chat)
    report = folder / "report.html"
    report.write_text("<p>built by a script</p>")
    chat.artifacts.append(artifact_for_location(str(report), source="tool", open=True))
    collector.note_shown(report)
    collector.finish(folder, open_within=[folder.resolve()])
    assert collector.created == [], "the person was shown it; the line is for what the Write tool made"


# --- marks: the person is looking at the marked page ---------------------------------------


def test_a_turn_that_marked_the_open_page_opens_nothing_at_its_end(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("mcp__portico__viewer_mark", {"marks": [{"target": "Header", "note": "Too tight"}]})
    write_during_turn(collector, folder / "critique.md")
    artifacts = collector.finish(folder, open_within=[folder.resolve()])
    assert [a.title for a in artifacts] == ["critique.md"], "it is listed"
    assert all(a.open is False for a in artifacts), "the viewer stays on the marked page"
    assert [a.title for a in collector.created] == ["critique.md"], "and the conversation names it"


def test_without_marks_the_newest_document_still_opens(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    collector.note_tool("mcp__portico__viewer_look", {})
    write_during_turn(collector, folder / "critique.md")
    artifacts = collector.finish(folder, open_within=[folder.resolve()])
    assert [a.open for a in artifacts] == [True]


# --- the message -----------------------------------------------------------------------------


def test_the_created_notice_has_an_example_and_round_trips() -> None:
    msg = example_variants()["server.chat.notice.files-created"]
    assert isinstance(msg, ChatNotice) and msg.kind == "files.created"
    assert msg.files == [
        NoticeFile(title="critique.md", location="/Users/sam/work/critique.md"),
        NoticeFile(title="summary.html", location="/Users/sam/work/summary.html"),
    ]
    assert msg.text == "Created critique.md, summary.html", "an older app shows the text alone"
    path = Path(__file__).resolve().parents[2] / "protocol" / "examples" / "server.chat.notice.files-created.json"
    assert path.read_text(encoding="utf-8") == canonical_json(to_json_obj(msg)), "run bin/portico-gateway export-examples"
    assert parse_server(path.read_text(encoding="utf-8")) == msg


def test_a_plain_notice_carries_no_files() -> None:
    plain = ChatNotice(ts="2026-12-01T00:00:00Z", chat=1, text="No command /foo here")
    assert "files" not in to_json_obj(plain)
