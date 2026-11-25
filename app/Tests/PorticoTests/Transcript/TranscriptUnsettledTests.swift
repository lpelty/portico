import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: what the person does while rows are still unmeasured, straight after a cold
/// open of about 800 rows, and what must make a row be measured again.
/// - A marker's jump and a place put back land on their row, exactly, and stay there.
/// - Page Up and Page Down move what is on screen by the page.
/// - A scroll-bar drag goes where the scroll bar says, and the row it landed on keeps
///   its place while the rows above it are measured.
@MainActor
final class TranscriptUnsettledTests: TranscriptHostedTestCase {
    /// The row's top against the view's top, sampled every 50 ms until the measuring pass
    /// has finished (and for at least `atLeast` seconds): its range.
    private func watch(_ id: String, in hosted: Hosted, atLeast: Double = 1.0, limit: Double = 12) -> (min: CGFloat, max: CGFloat, missing: Int) {
        var low = CGFloat.infinity, high = -CGFloat.infinity, missing = 0
        let began = Date()
        while Date().timeIntervalSince(began) < limit {
            if let row = frame(id) { low = min(low, row.minY); high = max(high, row.minY) } else { missing += 1 }
            let elapsed = Date().timeIntervalSince(began)
            if elapsed >= atLeast, (TranscriptProbe.passLeft(hosted.scroll) ?? 0) == 0 { break }
            spin(0.05)
        }
        return (low, high, missing)
    }

    func testStraightAfterAColdOpenAMarkersJumpLandsOnItsRowAndStaysThere() throws {
        probe()
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        let target = try personMessage(turn: 120, in: model)
        model.jumpToMessage(target, chat: 3)
        spin(0.3)
        let row = try XCTUnwrap(frame(target), "the message's row is on screen")
        XCTAssertEqual(row.minY, ConversationView.topInset, accuracy: 1, "the jump lands on the message")
        let range = watch(target, in: hosted)
        print("PORT37 unsettled jump landed=\(row.minY) range=\(range)")
        XCTAssertEqual(range.missing, 0, "the row stays on screen while the rows above are measured")
        XCTAssertEqual(range.min, ConversationView.topInset, accuracy: 1, "it never moves up")
        XCTAssertEqual(range.max, ConversationView.topInset, accuracy: 1, "it never moves down")
    }

    func testStraightAfterAColdOpenAPlacePutBackLandsOnItsRowAndStaysThere() throws {
        probe()
        let model = try sample(turns: 248, chats: [5, 3])
        let saved = try reply(turn: 100, in: model)
        model.notePlace(ConversationPlace(atBottom: false, topItem: saved, topOffset: -30), chat: 3)
        let hosted = try host(model, width: 737, wait: 0.2)
        defer { hosted.window.close() }
        model.selected = 3
        spin(0.4)
        let row = try XCTUnwrap(frame(saved), "the saved row is on screen")
        XCTAssertEqual(row.minY, -30, accuracy: 1, "the place is put back on its row, at its point")
        let range = watch(saved, in: hosted)
        print("PORT37 unsettled place landed=\(row.minY) range=\(range)")
        XCTAssertEqual(range.missing, 0)
        XCTAssertEqual(range.min, -30, accuracy: 1, "it never moves up")
        XCTAssertEqual(range.max, -30, accuracy: 1, "it never moves down")
    }

    func testStraightAfterAColdOpenPageUpAndPageDownMoveWhatIsOnScreenByThePage() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        let scroll = hosted.scroll
        let visible = scroll.contentView.bounds.height
        // AppKit's page: the view's height less what it keeps in view from the last page.
        let page = visible - scroll.verticalPageScroll
        let before = Self.replies(in: scroll)
        try pageUp(hosted)
        spin(0.6)
        let up = Self.replies(in: scroll)
        let pairs = before.compactMap { old in up.first { $0.text == old.text }.map { (old, $0) } }
        let (was, now) = try XCTUnwrap(pairs.first, "a reply on screen before and after Page Up (before \(before), after \(up))")
        print("PORT37 unsettled page page=\(page) before=\(was) afterUp=\(now)")
        XCTAssertEqual(Double(now.dy - was.dy), Double(page), accuracy: 1, "Page Up moved what was on screen down by the page")
        try pageDown(hosted)
        spin(0.6)
        let down = try XCTUnwrap(Self.replies(in: hosted.scroll).first { $0.text == was.text }, "the same reply after Page Down")
        XCTAssertEqual(Double(down.dy), Double(was.dy), accuracy: 1, "Page Down moved it back by the page")
    }

    func testStraightAfterAColdOpenAScrollBarDragKeepsTheRowItLandedOn() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        let clip = hosted.scroll.contentView
        // The knob is dragged to three tenths of the way down, in a few moves.
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: hosted.scroll)
        for fraction in [0.8, 0.6, 0.45, 0.3] {
            let y = ((Self.doc(hosted) - clip.bounds.height) * fraction).rounded()
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            hosted.scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: hosted.scroll)
            spin(0.03)
        }
        let position = clip.bounds.origin.y / max(1, Self.doc(hosted) - clip.bounds.height)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: hosted.scroll)
        XCTAssertEqual(Double(position), 0.3, accuracy: 0.02, "the view is where the scroll bar was dragged to")
        spin(0.05)
        let landed = try XCTUnwrap(Self.topText(in: hosted.scroll), "a reply starts in view where the drag ended")
        var worst: CGFloat = 0, lost = 0
        let began = Date()
        while Date().timeIntervalSince(began) < 12 {
            spin(0.05)
            if let now = Self.replies(in: hosted.scroll).first(where: { $0.text == landed.text }) {
                worst = max(worst, abs(now.dy - landed.dy))
            } else {
                lost += 1
            }
            if Date().timeIntervalSince(began) >= 1, (TranscriptProbe.passLeft(hosted.scroll) ?? 0) == 0 { break }
        }
        print("PORT37 unsettled scroll-bar landed=\(landed) worstDrift=\(worst) lost=\(lost)")
        XCTAssertEqual(lost, 0, "the reply it landed on stays on screen")
        XCTAssertLessThanOrEqual(worst, 1, "and keeps its place while the rows above are measured")
    }

    // MARK: What makes a row be measured again

    /// The height of `id`'s row in a conversation hosted afresh for the check (another
    /// window, another view, nothing kept from the first), brought on screen by a jump to
    /// the person's message of `turn` just above it.
    private func freshHeight(of id: String, jumpingTo turn: Int, model: AppModel, width: CGFloat, scale: CGFloat = 1) throws -> CGFloat {
        ConversationProbe.rows = [:]
        let other = try host(model, width: width)
        defer { other.window.close(); ConversationProbe.rows = [:] }
        other.scale.value = scale
        spin(0.3)
        model.jumpToMessage(try personMessage(turn: turn, in: model), chat: 3)
        spin(0.5)
        return try XCTUnwrap(frame(id), "the row in the fresh conversation").height
    }

    /// A tool row far above the view fails: a line of why is drawn under it, and no text
    /// of the conversation changed length. Its height is measured again: a jump to the
    /// message above it lands exactly, and the row is as tall as a fresh conversation draws it.
    func testAnOffScreenRowChangingWithNoTextChangeIsMeasuredAgainAndAJumpLandsThere() throws {
        probe()
        let model = try sample(turns: 248, openTool: 60)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        settle(hosted)
        let toolItem = try XCTUnwrap((model.transcripts[3] ?? []).first { $0.id.contains(TranscriptSample.openToolID(turn: 60)) }, "the open tool row").id
        let question = try personMessage(turn: 60, in: model)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let running = try XCTUnwrap(frame(toolItem), "the tool row is on screen after the jump").height
        // Back to the end; the row is far above the view again.
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        XCTAssertNil(frame(toolItem), "the tool row is off screen")
        model.apply(.toolFinished(ToolFinished(
            chat: 3, turn: 60, toolUseId: TranscriptSample.openToolID(turn: 60), ok: false,
            summary: "The file could not be read: no such file in the folder.", seq: 300_000)))
        spin(0.3)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let landed = try XCTUnwrap(frame(question), "the message's row is on screen").minY
        let failed = try XCTUnwrap(frame(toolItem), "the tool row is on screen after the second jump").height
        let stays = watch(question, in: hosted)
        let fresh = try freshHeight(of: toolItem, jumpingTo: 60, model: model, width: 737)
        print("PORT37 offscreen-change running=\(running) failed=\(failed) fresh=\(fresh) landed=\(landed) stays=\(stays)")
        XCTAssertGreaterThan(fresh, running + 5, "the failed row is taller than the running one (the change was drawn)")
        XCTAssertEqual(failed, fresh, accuracy: 1, "the changed row is as tall as a fresh conversation draws it")
        XCTAssertEqual(landed, ConversationView.topInset, accuracy: 1, "the jump lands on the message")
        XCTAssertEqual(stays.min, ConversationView.topInset, accuracy: 1)
        XCTAssertEqual(stays.max, ConversationView.topInset, accuracy: 1)
    }

    /// The text scale goes to 130%: every row is measured again. A jump to a message far
    /// from the view lands exactly and stays, and the reply under it is as tall as a fresh
    /// conversation at that scale draws it.
    func testATextScaleChangeMeasuresTheRowsAgainAndAJumpLandsOnItsRow() throws {
        probe()
        let model = try sample(turns: 93)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        settle(hosted)
        let question = try personMessage(turn: 42, in: model)
        let answer = try reply(turn: 42, in: model)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let small = try XCTUnwrap(frame(answer), "the reply under the message is on screen").height
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        hosted.scale.value = 1.3
        spin(0.3)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let landed = try XCTUnwrap(frame(question), "the message's row is on screen").minY
        let large = try XCTUnwrap(frame(answer), "the reply at the new scale").height
        let stays = watch(question, in: hosted)
        let fresh = try freshHeight(of: answer, jumpingTo: 42, model: model, width: 737, scale: 1.3)
        print("PORT37 text-scale small=\(small) large=\(large) fresh=\(fresh) landed=\(landed) stays=\(stays)")
        XCTAssertGreaterThan(large, small + 5, "the reply is taller at 130% (the scale was drawn)")
        XCTAssertEqual(large, fresh, accuracy: 1, "as tall as a fresh conversation at that scale draws it")
        XCTAssertEqual(landed, ConversationView.topInset, accuracy: 1, "the jump lands on the message")
        XCTAssertEqual(stays.min, ConversationView.topInset, accuracy: 1)
        XCTAssertEqual(stays.max, ConversationView.topInset, accuracy: 1)
    }

    /// Two long conversations with different rows. The first is opened and, while its rows
    /// are still being measured, the second is shown, then the first again. Nothing measured
    /// for one is used for the other: each settles at the height it has when opened alone.
    /// While one is shown, no row of the hidden one is measured.
    func testSwitchingChatsMidPassAndBackAppliesNothingOfTheOtherChat() throws {
        let model = try sample(turns: 248, chats: [3, 5])
        func alone(_ chat: Int) throws -> Int {
            model.selected = chat
            let hosted = try host(model, width: 737)
            defer { hosted.window.close() }
            settle(hosted)
            return Int(Self.doc(hosted))
        }
        let three = try alone(3)
        let five = try alone(5)
        XCTAssertNotEqual(three, five, "the two conversations differ")
        model.selected = 3
        let hosted = try host(model, width: 737, wait: 0.25)
        defer { hosted.window.close() }
        model.selected = 5
        spin(0.25)
        // While chat 5 is shown: every measure made is its own.
        let total = TranscriptProbe.measuresTotal, shown = TranscriptProbe.measures(hosted.scroll)
        spin(0.6)
        if let total, let shown, let totalNow = TranscriptProbe.measuresTotal, let shownNow = TranscriptProbe.measures(hosted.scroll) {
            XCTAssertGreaterThan(shownNow - shown, 0, "the shown conversation's rows are being measured")
            XCTAssertEqual(totalNow - total, shownNow - shown, "no row of the hidden conversation is measured")
        }
        model.selected = 3
        spin(0.2)
        model.selected = 5
        settle(hosted)
        let fiveAfter = Int(Self.doc(hosted))
        model.selected = 3
        settle(hosted)
        let threeAfter = Int(Self.doc(hosted))
        print("PORT37 switching alone=\(three),\(five) after=\(threeAfter),\(fiveAfter)")
        XCTAssertEqual(Double(threeAfter), Double(three), accuracy: 1, "chat 3 settles at its own height")
        XCTAssertEqual(Double(fiveAfter), Double(five), accuracy: 1, "chat 5 settles at its own height")
    }

    // MARK: The anchored row shrinking, and going

    private func history(_ model: AppModel, turns: Int, change: (Int, String) -> String?) {
        var events: [ServerMessage] = []
        var seq = 0
        for turn in 1...turns {
            seq += 1
            events.append(.userText(UserText(chat: 3, turn: turn, text: "Question \(turn) from Jordan", seq: seq)))
            let text = "Answer \(turn). " + (0..<(turn % 4 == 0 ? 8 : 1)).map { TranscriptSample.paragraph(turn + $0, sentences: 6) }.joined(separator: "\n\n")
            if let text = change(turn, text) {
                seq += 1
                events.append(.textDelta(TextDelta(chat: 3, turn: turn, text: text, seq: seq)))
            }
        }
        model.apply(.chatHistory(ChatHistory(chat: 3, events: events, truncated: false)))
        model.apply(.chatLive(ChatLive(chat: 3)))
    }

    /// The view's top is 300 pt inside a long reply (reply 20) of a transcript read from the
    /// gateway, and no other row starts in the upper half of the view: the view is held by
    /// the point in that reply.
    private func deepInsideReply20(_ model: AppModel) throws -> Hosted {
        history(model, turns: 40) { _, text in text }
        let hosted = try host(model, width: 737)
        settle(hosted)
        let long = try reply(turn: 20, in: model)
        model.jumpToMessage(try personMessage(turn: 20, in: model), chat: 3)
        spin(0.5)
        let top = try XCTUnwrap(frame(long), "reply 20 is on screen").minY
        XCTAssertGreaterThan(try XCTUnwrap(frame(long)).height, 700, "reply 20 is long")
        personScroll(hosted, to: hosted.scroll.contentView.bounds.origin.y + top + 300)
        spin(0.3)
        let inside = try XCTUnwrap(frame(long), "reply 20 is still on screen")
        XCTAssertEqual(inside.minY, -300, accuracy: 1, "the view's top is 300 pt inside reply 20")
        XCTAssertGreaterThan(inside.maxY, hosted.scroll.contentView.bounds.height / 2, "and reply 20 fills the upper half of the view")
        return hosted
    }

    /// The row the view is anchored in shrinks so the point in it no longer exists (the
    /// transcript is read again with that reply one line long): the view's top goes to
    /// the row's new end, so the next row starts at the top.
    func testTheAnchoredRowShrinkingPutsTheViewAtItsNewEnd() throws {
        probe()
        let model = try sample(turns: 2)
        let hosted = try deepInsideReply20(model)
        defer { hosted.window.close() }
        history(model, turns: 40) { turn, text in turn == 20 ? "Answer 20. Short now." : text }
        spin(0.5)
        let next = try XCTUnwrap(frame(try personMessage(turn: 21, in: model)), "the row after reply 20 is on screen").minY
        let short = frame(try reply(turn: 20, in: model))
        print("PORT37 anchor-shrinks nextTop=\(next) reply20=\(String(describing: short))")
        XCTAssertEqual(next, 0, accuracy: 1, "the view's top is at the shrunken row's end: the next row starts there")
    }

    /// The row the view is anchored in is removed (the transcript is read again without
    /// it): the next row below it is at the view's top.
    func testTheAnchoredRowRemovedPutsTheNextRowAtTheTop() throws {
        probe()
        let model = try sample(turns: 2)
        let hosted = try deepInsideReply20(model)
        defer { hosted.window.close() }
        history(model, turns: 40) { turn, text in turn == 20 ? nil : text }
        spin(0.5)
        let next = try XCTUnwrap(frame(try personMessage(turn: 21, in: model)), "the row after the removed one is on screen").minY
        print("PORT37 anchor-removed nextTop=\(next)")
        XCTAssertEqual(next, 0, accuracy: 1, "the next row below the removed one is at the view's top")
    }
}
