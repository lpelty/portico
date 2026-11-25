import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37 / PORT-69: a person drags the viewer divider for over five seconds beside a
/// conversation of about 800 rows: a width step every 16 ms, 737 down to 417 and back.
/// The main thread never stalls over 250 ms; at the end the end stays in view; scrolled
/// up, the same row stays at the top within 4 pt on every step.
@MainActor
final class TranscriptDividerDragTests: TranscriptHostedTestCase {
    static let stallLimit: Double = 250
    /// A drag that takes longer than this for its 427 steps (7 s when nothing stalls) has frozen.
    static let frozenAfter: Double = 60

    private func assertNoFreeze(_ result: Drag, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(result.stall, Self.stallLimit, "\(what): no main-thread stall over 250 ms", file: file, line: line)
        XCTAssertGreaterThanOrEqual(result.seconds, 5, "\(what): at least five seconds of drag", file: file, line: line)
        XCTAssertLessThan(result.seconds, Self.frozenAfter, "\(what): the drag kept its pace", file: file, line: line)
    }

    func testADividerDragAtTheEndNeverStallsAndKeepsTheEndInView() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        let rows = TranscriptEntry.entries(model.transcripts[3] ?? []).count
        settle(hosted)
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: nil)
        print("PORT37 drag-end rows=\(rows) \(result.summary) toEndAfter=\(Int(Self.toEnd(hosted)))")
        assertNoFreeze(result, "at the end")
        XCTAssertEqual(result.endLost, 0, "the end stayed in view on every step")
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 4, "the end is in view when the drag stops")
    }

    func testADividerDragScrolledToTheMiddleNeverStallsAndKeepsTheSameRowAtTheTop() throws {
        probe()
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        scrollUp(hosted, toFraction: 0.5)
        settle(hosted)
        let before = try XCTUnwrap(rowAtTheTop(hosted), "a row at the top")
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: before)
        spin(0.1)
        let after = frame(before.id)?.minY
        print("PORT37 drag-middle \(result.summary) before=\(before) after=\(String(describing: after))")
        assertNoFreeze(result, "in the middle")
        XCTAssertEqual(result.topLost, 0, "the same row at the top within 4 pt on every step")
        XCTAssertEqual(Double(after ?? -1000), Double(before.y), accuracy: 4, "and when the drag stops")
    }

    /// The same drag at the end while a reply streams into the chat and a tall row above
    /// the view folds: a run of thirty tool rows the person opened, about a thousand
    /// points, goes back to its one line.
    func testADividerDragAtTheEndWhileAReplyStreamsAndATallRowAboveFolds() throws {
        let model = try sample(turns: 248, longRun: 200)
        ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 200))
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: "Answer 249. It begins.", seq: next())))
        settle(hosted)
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 4, "following the reply at the end")
        let run = TranscriptSample.longRunID(turn: 200)
        let open = TranscriptProbe.rowHeights(hosted.scroll)?[run]
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: nil) { step in
            if step % 4 == 0 {
                model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: " More of the reply, step \(step), as it is written.", seq: next())))
            }
            if step == 120 { ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 200)) }
        }
        print("PORT37 drag-end-streaming \(result.summary) toEndAfter=\(Int(Self.toEnd(hosted)))")
        assertNoFreeze(result, "at the end, streaming")
        XCTAssertEqual(result.endLost, 0, "the end stayed in view on every step")
        settle(hosted)
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 4, "the end is in view once everything has settled")
        if let open, let folded = TranscriptProbe.rowHeights(hosted.scroll)?[run] {
            XCTAssertGreaterThan(open, 800, "the run was open")
            XCTAssertLessThan(folded, 100, "and has folded to its one line")
        }
    }

    /// The same drag scrolled to the middle while a reply streams in at the end and a
    /// tall row far above the view folds (the same open run of thirty tool rows).
    func testADividerDragInTheMiddleWhileAReplyStreamsAndATallRowAboveFolds() throws {
        probe()
        let model = try sample(turns: 248, longRun: 20)
        ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 20))
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        scrollUp(hosted, toFraction: 0.5)
        settle(hosted)
        let before = try XCTUnwrap(rowAtTheTop(hosted), "a row at the top")
        let run = TranscriptSample.longRunID(turn: 20)
        let open = TranscriptProbe.rowHeights(hosted.scroll)?[run]
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: "Answer 249. It begins.", seq: next())))
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: before) { step in
            if step % 4 == 0 {
                model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: " More of the reply, step \(step), as it is written.", seq: next())))
            }
            if step == 120 { ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 20)) }
        }
        spin(0.1)
        let stopped = frame(before.id)?.minY
        settle(hosted)
        spin(0.1)
        let after = frame(before.id)?.minY
        print("PORT37 drag-middle-streaming \(result.summary) before=\(before) stopped=\(String(describing: stopped)) settled=\(String(describing: after))")
        assertNoFreeze(result, "in the middle, streaming")
        XCTAssertEqual(result.topLost, 0, "the same row at the top within 4 pt on every step")
        XCTAssertEqual(Double(after ?? -1000), Double(before.y), accuracy: 4, "and once everything has settled")
        if let open, let folded = TranscriptProbe.rowHeights(hosted.scroll)?[run] {
            XCTAssertGreaterThan(open, 800, "the run was open")
            XCTAssertLessThan(folded, 100, "and has folded to its one line")
        }
    }
}
