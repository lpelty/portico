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
    deck = old_file(folder / "deck.html")
    collector = TurnCollector(make_chat(folder), started=time.time() + 5)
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


def test_a_document_made_in_the_shell_and_named_in_the_reply_is_created(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    collector = TurnCollector(make_chat(folder))
    report = folder / "report.md"
    report.write_text("# R")
    collector.note_text(f"I wrote {report} for you.")
    collector.finish(folder, open_within=[folder.resolve()])
    assert [a.title for a in collector.created] == ["report.md"]


def test_an_old_document_the_reply_only_names_is_not_created(tmp_path: Path) -> None:
    folder = tmp_path / "proj"
    folder.mkdir()
    earlier = old_file(folder / "earlier.md")
    # The file's birth is the file system's; make the turn start after it.
    collector = TurnCollector(make_chat(folder), started=time.time() + 5)
    collector.note_text(f"See {earlier}.")
    collector.finish(folder, open_within=[folder.resolve()])
    assert collector.created == []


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
