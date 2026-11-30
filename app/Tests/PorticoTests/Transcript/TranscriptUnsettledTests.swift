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
        defer { hosted.close() }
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
        defer { hosted.close() }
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

    /// The conversation opens at a place in its middle, where nothing round it has been
    /// measured yet (the pass starts at the end). Page Up moves what is on screen down by
    /// the page and Page Down moves it back, exactly: the page is the one the same keys
    /// move a settled conversation by.
    func testStraightAfterAColdOpenPageUpAndPageDownMoveWhatIsOnScreenByThePage() throws {
        probe()
        let model = try sample(turns: 248, chats: [5, 3])
        let saved = try reply(turn: 100, in: model)
        model.notePlace(ConversationPlace(atBottom: false, topItem: saved, topOffset: -30), chat: 3)
        let hosted = try host(model, width: 737, wait: 0.2)
        defer { hosted.close() }
        model.selected = 3
        spin(0.3)
        let unmeasured = TranscriptProbe.passLeft(hosted.scroll)
        let was = try XCTUnwrap(frame(saved), "the saved row is on screen").minY
        XCTAssertEqual(was, -30, accuracy: 1)
        try pageUp(hosted)
        spin(0.4)
        let up = try XCTUnwrap(frame(saved), "the same row after Page Up").minY
        try pageDown(hosted)
        spin(0.4)
        let down = try XCTUnwrap(frame(saved), "the same row after Page Down").minY
        // The same keys once every row is measured: the page.
        settle(hosted)
        let settledWas = try XCTUnwrap(frame(saved), "the saved row, settled").minY
        try pageUp(hosted)
        spin(0.4)
        let page = try XCTUnwrap(frame(saved), "the same row after a settled Page Up").minY - settledWas
        print("PORT37 unsettled page unmeasured=\(String(describing: unmeasured)) before=\(was) afterUp=\(up) afterDown=\(down) settledPage=\(page)")
        if let unmeasured { XCTAssertGreaterThan(unmeasured, 300, "most rows were still unmeasured when the keys were pressed") }
        XCTAssertGreaterThan(page, 300, "a page is most of the view")
        XCTAssertEqual(Double(up - was), Double(page), accuracy: 1, "Page Up moved what was on screen down by the page")
        XCTAssertEqual(Double(down), Double(was), accuracy: 1, "Page Down moved it back by the page")
    }

    func testStraightAfterAColdOpenAScrollBarDragKeepsTheRowItLandedOn() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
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
        defer { other.close(); ConversationProbe.rows = [:] }
        other.scale.value = scale
        spin(0.3)
        model.jumpToMessage(try personMessage(turn: turn, in: model), chat: 3)
        spin(0.5)
        return try XCTUnwrap(frame(id), "the row in the fresh conversation").height
    }

    /// A background workflow started early in the conversation finishes while its row is
    /// far above the view: the row's one line becomes its record, and no text of the
    /// conversation changed length. Its height is measured again: a jump to the message
    /// above it lands exactly, and the row is as tall as a fresh conversation draws it.
    func testAnOffScreenRowChangingWithNoTextChangeIsMeasuredAgainAndAJumpLandsThere() throws {
        probe()
        let model = try sample(turns: 248, openWorkflow: 60)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let row = try XCTUnwrap((model.transcripts[3] ?? []).first {
            if case .agents(let group) = $0 { group.turn == 60 } else { false }
        }, "the workflow's row").id
        let question = try personMessage(turn: 60, in: model)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let running = try XCTUnwrap(frame(row), "the workflow's row is on screen after the jump").height
        // Back to the end; the row is far above the view again.
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        XCTAssertNil(frame(row), "the workflow's row is off screen")
        for event in TranscriptSample.finishWorkflow(chat: 3, turn: 60, seq: 300_000) { model.apply(event) }
        spin(0.3)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let landed = try XCTUnwrap(frame(question), "the message's row is on screen").minY
        let finished = try XCTUnwrap(frame(row), "the workflow's row is on screen after the second jump").height
        let stays = watch(question, in: hosted)
        let fresh = try freshHeight(of: row, jumpingTo: 60, model: model, width: 737)
        print("PORT37 offscreen-change running=\(running) finished=\(finished) fresh=\(fresh) landed=\(landed) stays=\(stays)")
        XCTAssertGreaterThan(fresh, running + 5, "the record is taller than the running line (the change was drawn)")
        XCTAssertEqual(finished, fresh, accuracy: 1, "the changed row is as tall as a fresh conversation draws it")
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
        defer { hosted.close() }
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
            defer { hosted.close() }
            settle(hosted)
            return Int(Self.doc(hosted))
        }
        let three = try alone(3)
        let five = try alone(5)
        XCTAssertNotEqual(three, five, "the two conversations differ")
        model.selected = 3
        let hosted = try host(model, width: 737, wait: 0.25)
        defer { hosted.close() }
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

    // MARK: The anchored row shrinking

    /// The view's top is 300 pt inside an open run of thirty tool rows (about a thousand
    /// points) and no other row starts in the upper half of the view: the view is held by
    /// the point in that row. The run folds to its one line, so the point no longer
    /// exists: the view's top goes to the row's new end, and the next row starts there.
    /// (A removed anchored row is `TranscriptListTests`': the conversation's rows are
    /// only ever removed at its end.)
    func testTheAnchoredRowShrinkingPutsTheViewAtItsNewEnd() throws {
        probe()
        let model = try sample(turns: 93, longRun: 40)
        ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 40))
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let run = TranscriptSample.longRunID(turn: 40)
        let after = try reply(turn: 40, in: model)
        model.jumpToMessage(try personMessage(turn: 40, in: model), chat: 3)
        spin(0.5)
        let top = try XCTUnwrap(frame(run), "the open run is on screen").minY
        personScroll(hosted, to: hosted.scroll.contentView.bounds.origin.y + top + 300)
        spin(0.3)
        let inside = try XCTUnwrap(frame(run), "the run is still on screen")
        XCTAssertEqual(inside.minY, -300, accuracy: 1, "the view's top is 300 pt inside the run")
        XCTAssertGreaterThan(inside.maxY, hosted.scroll.contentView.bounds.height / 2, "and the run fills the upper half of the view")
        ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 40))
        spin(0.5)
        let next = try XCTUnwrap(frame(after), "the row after the run is on screen").minY
        let folded = frame(run)
        print("PORT37 anchor-shrinks open=\(inside.height) folded=\(String(describing: folded)) nextTop=\(next)")
        XCTAssertEqual(next, 0, accuracy: 1, "the view's top is at the folded row's end: the next row starts there")
    }
}
