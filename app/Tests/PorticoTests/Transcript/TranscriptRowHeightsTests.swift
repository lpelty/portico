import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: a row's height, once measured at a width, is not estimated again until its
/// content or the width changes. The idle case (a redraw with nothing changed) is
/// `ConversationRoundTripTests.testNearTheEndARedrawWithNothingChangedLeavesTheHeightAlone`;
/// these two are the cases that one cannot show: the chat itself changing, and the width.
@MainActor
final class TranscriptRowHeightsTests: TranscriptHostedTestCase {
    /// After an open or a new width, a conversation of about 800 rows is measured within this.
    static let deadline: Double = 8

    /// Settled, scrolled up a little near the end, 40 deltas stream into the chat's own
    /// last reply. No row above changes height and the document grows by what the last row
    /// grew, and by nothing else. It cannot pass by not redrawing: the last row must grow.
    func testSettledAndScrolledUpAStreamIntoTheLastReplyGrowsTheDocumentOnlyByThatRow() throws {
        probe()
        let model = try sample(turns: 31)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        model.apply(.textDelta(TextDelta(chat: 3, turn: 32, text: "Answer 32. It begins.", seq: 100_000)))
        settle(hosted)
        let last = try reply(turn: 32, in: model)
        let lastBefore = try XCTUnwrap(frame(last), "the last reply is on screen at the end").height
        for _ in 0..<2 { try phaselessWheel(hosted, pixels: 150); spin(0.05) }
        settle(hosted)
        let clip = hosted.scroll.contentView
        let above = (ConversationProbe.rows[3]?.frames ?? [:]).filter { $0.key != last }.mapValues { $0.height }
        XCTAssertFalse(above.isEmpty, "rows above the last are on screen")
        let kept = TranscriptProbe.rowHeights(hosted.scroll)
        let start = Int(Self.doc(hosted))
        let top = clip.bounds.origin.y
        var heights: [Int] = []
        for n in 1...40 {
            model.apply(.textDelta(TextDelta(chat: 3, turn: 32, text: " word\(n) and a few more", seq: 100_000 + n)))
            spin(0.03)
            heights.append(Int(Self.doc(hosted)))
        }
        spin(0.5)
        heights.append(Int(Self.doc(hosted)))
        let moved = clip.bounds.origin.y - top
        var changed: [String] = []
        for (id, height) in above {
            if let now = frame(id), abs(now.height - height) > 1 { changed.append("\(id) \(Int(height))->\(Int(now.height))") }
        }
        // Every row, on screen or not, where the transcript keeps heights.
        if let kept, let now = TranscriptProbe.rowHeights(hosted.scroll) {
            for (id, height) in kept where id != last {
                if let after = now[id], abs(after - height) > 1 { changed.append("kept \(id) \(Int(height))->\(Int(after))") }
            }
        }
        // To the end, to read what the last row grew by.
        for _ in 0..<12 { try phaselessWheel(hosted, pixels: -300); spin(0.05) }
        settle(hosted)
        let lastAfter = try XCTUnwrap(frame(last), "the last reply, back at the end").height
        let grew = Int((lastAfter - lastBefore).rounded())
        let drops = zip([start] + heights, heights).map { $1 - $0 }.filter { $0 < -1 }
        print("PORT37 stream start=\(start) end=\(heights.last ?? 0) lastRowGrew=\(grew) offsetMoved=\(Int(moved)) changedAbove=\(changed) heights=\(heights)")
        XCTAssertGreaterThan(grew, 10, "the last row grew (the stream was drawn)")
        XCTAssertTrue(changed.isEmpty, "no row above changed height: \(changed)")
        XCTAssertTrue(drops.isEmpty, "the document never shrank while the reply grew: \(heights)")
        XCTAssertEqual(Double(heights.last! - start), Double(grew), accuracy: 2, "the document grew by the last row's growth (\(grew)): \(start) -> \(heights)")
        XCTAssertEqual(Double(moved), 0, accuracy: 1, "scrolled up, the view stayed put")
    }

    /// The width goes 737 -> 417 -> 737 at about 800 rows, scrolled up a little near the
    /// end. After each step the measuring pass finishes within the deadline, the height
    /// then holds through 40 redraws, and at 737 again it is what it was at 737 before.
    /// Until the pass finishes, each row changes height at most once.
    func testAWidthStepSettlesWithinTheDeadlineThenHoldsAndComingBackGivesTheSameHeight() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        for _ in 0..<2 { try phaselessWheel(hosted, pixels: 150); spin(0.05) }
        var settled: [Int] = []
        var report: [String] = []
        func hold(_ what: String, after step: () -> Void) {
            step()
            var changes: [String: Int] = [:]
            var before = TranscriptProbe.rowHeights(hosted.scroll)
            let began = Date()
            var finished: Double?
            var lastDoc = Int(Self.doc(hosted))
            var lastChange = Date()
            while Date().timeIntervalSince(began) < Self.deadline {
                spin(0.02)
                if let now = TranscriptProbe.rowHeights(hosted.scroll) {
                    if let before {
                        for (id, height) in now { if let old = before[id], abs(old - height) >= 0.5 { changes[id, default: 0] += 1 } }
                    }
                    before = now
                }
                let doc = Int(Self.doc(hosted))
                if doc != lastDoc { lastDoc = doc; lastChange = Date() }
                if let left = TranscriptProbe.passLeft(hosted.scroll) {
                    if left == 0 { finished = Date().timeIntervalSince(began); break }
                } else if Date().timeIntervalSince(lastChange) >= 1 {
                    // No pass to ask (v0.28.2): the height has held for a second.
                    finished = lastChange.timeIntervalSince(began)
                    break
                }
            }
            XCTAssertNotNil(finished, "\(what): every row is measured within \(Self.deadline) s")
            spin(0.1)
            let height = Int(Self.doc(hosted))
            var heights: [Int] = []
            for _ in 0..<40 {
                model.objectWillChange.send()
                spin(0.03)
                heights.append(Int(Self.doc(hosted)))
            }
            settled.append(height)
            let twice = changes.filter { $0.value > 1 }
            report.append("\(what): measured after \(finished.map { String(format: "%.2f", $0) } ?? "never") s, height \(height), then \(heights.min()!)...\(heights.max()!), rows that changed more than once: \(twice.count)")
            XCTAssertLessThanOrEqual(
                max(heights.max()!, height) - min(heights.min()!, height), 1,
                "\(what): the height (\(height)) held through 40 redraws: \(heights)")
            XCTAssertTrue(twice.isEmpty, "\(what): until the pass finished each row changed height at most once: \(twice)")
        }
        hold("737 first") {}
        hold("417") { resize(hosted, from: 737, to: 417) }
        hold("737 again") { resize(hosted, from: 417, to: 737) }
        print("PORT37 width \(report.joined(separator: " | "))")
        XCTAssertNotEqual(settled[1], settled[0], "the narrow column wrapped the rows again (the width step was drawn)")
        XCTAssertEqual(Double(settled[2]), Double(settled[0]), accuracy: 1, "back at 737 the height is what it was")
    }
}
