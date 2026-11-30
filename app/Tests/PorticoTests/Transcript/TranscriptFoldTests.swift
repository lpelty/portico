import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: a tool run opening or folding ends at its measured height with the place
/// kept, in a still view, and during a resize while a reply streams. The height may step
/// (it is not animated in this release).
@MainActor
final class TranscriptFoldTests: TranscriptHostedTestCase {
    private func toggle(turn: Int) { ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: turn)) }

    func testAToolRunOpeningAndFoldingInViewEndsAtItsMeasuredHeightAndKeepsThePlace() throws {
        probe()
        let model = try sample(turns: 93, longRun: 40)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let question = try personMessage(turn: 40, in: model)
        let run = TranscriptSample.longRunID(turn: 40)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let folded = try XCTUnwrap(frame(run), "the run is in view under the message").height
        toggle(turn: 40)
        spin(0.3)
        let open = try XCTUnwrap(frame(run), "the open run").height
        XCTAssertGreaterThan(open, folded + 500, "thirty steps are drawn")
        XCTAssertEqual(try XCTUnwrap(frame(question)).minY, ConversationView.topInset, accuracy: 1, "the message above it kept its place")
        XCTAssertEqual(try builtRowMismatches(hosted, "open").bad, [], "the open run and its hosted view are as tall as a fresh measure")
        toggle(turn: 40)
        spin(0.3)
        XCTAssertEqual(try XCTUnwrap(frame(run)).height, folded, accuracy: 1, "folded again: its one line")
        XCTAssertEqual(try XCTUnwrap(frame(question)).minY, ConversationView.topInset, accuracy: 1)
        XCTAssertEqual(try builtRowMismatches(hosted, "folded").bad, [])
    }

    /// The run opens and folds again while the column's width changes every 16 ms and a
    /// reply streams in at the end. When everything has stopped, every built row is as
    /// tall as a fresh measure, and the message at the top never left its place.
    func testAToolRunOpeningAndFoldingDuringAResizeWhileAReplyStreamsEndsRightAndKeepsThePlace() throws {
        probe()
        let model = try sample(turns: 93, longRun: 40)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let question = try personMessage(turn: 40, in: model)
        let run = TranscriptSample.longRunID(turn: 40)
        model.jumpToMessage(question, chat: 3)
        spin(0.5)
        let folded = try XCTUnwrap(frame(run)).height
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.textDelta(TextDelta(chat: 3, turn: 94, text: "Answer 94. It begins.", seq: next())))
        var worst: CGFloat = 0, missing = 0
        var width: CGFloat = 737
        for step in 1...160 {
            width += step <= 80 ? -2 : 2
            hosted.host.setFrameSize(NSSize(width: width, height: Self.height))
            hosted.window.setContentSize(NSSize(width: width, height: Self.height))
            if step % 4 == 0 {
                model.apply(.textDelta(TextDelta(chat: 3, turn: 94, text: " More of the reply, step \(step), as it is written.", seq: next())))
            }
            if step == 40 || step == 120 { toggle(turn: 40) }
            spin(0.016)
            if let row = frame(question) { worst = max(worst, abs(row.minY - ConversationView.topInset)) } else { missing += 1 }
        }
        settle(hosted)
        let found = try builtRowMismatches(hosted, "after the resize")
        print("PORT37 fold-in-resize worstDrift=\(worst) missing=\(missing) built=\(found.checked) mismatches=\(found.bad.count)")
        XCTAssertEqual(missing, 0, "the message at the top stayed on screen")
        XCTAssertLessThanOrEqual(worst, 1, "and in its place, at every step")
        XCTAssertEqual(found.bad, [], "every built row is as tall as a fresh measure once everything has stopped")
        XCTAssertEqual(try XCTUnwrap(frame(run)).height, folded, accuracy: 1, "the run is folded again, at its one line")
    }

    /// At the end, an open run above the view in the same turn folds while the reply
    /// under it streams: the end stays in view.
    func testAtTheEndAToolRunFoldingAboveTheViewWhileTheReplyStreamsKeepsTheEndInView() throws {
        let model = try sample(turns: 31, longRun: 31)
        toggle(turn: 31)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.textDelta(TextDelta(
            chat: 3, turn: 32, text: "Answer 32. " + (0..<8).map { TranscriptSample.paragraph($0, sentences: 6) }.joined(separator: "\n\n"), seq: next())))
        settle(hosted)
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 1)
        var lost = 0
        for step in 1...40 {
            model.apply(.textDelta(TextDelta(chat: 3, turn: 32, text: " More of the reply, step \(step).", seq: next())))
            if step == 20 { toggle(turn: 31) }
            spin(0.03)
            if Self.toEnd(hosted) > 1 { lost += 1 }
        }
        settle(hosted)
        XCTAssertEqual(lost, 0, "the end stayed in view at every step")
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 1)
        XCTAssertEqual(try builtRowMismatches(hosted, "at the end").bad, [])
    }
}
