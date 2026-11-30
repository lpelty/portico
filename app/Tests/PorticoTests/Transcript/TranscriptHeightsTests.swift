import CoreGraphics
import XCTest

@testable import Portico

/// PORT-37: the transcript's kept heights, its anchor and its measuring pass, as plain logic.
final class TranscriptHeightsTests: XCTestCase {
    private func cache(rows: [String] = ["a", "b", "c"], width: CGFloat = 737) -> TranscriptHeights {
        var heights = TranscriptHeights(conversation: 3, scale: 1)
        heights.setWidth(width)
        for id in rows { heights.row(id, gap: 20) }
        return heights
    }

    private func keep(_ height: CGFloat, _ id: String, in heights: inout TranscriptHeights) {
        XCTAssertTrue(heights.keep(height, for: heights.ticket(id)!))
    }

    // MARK: What a kept height is valid for

    func testAMeasureIsKeptForItsWidthAndComesBackWithIt() {
        var heights = cache()
        XCTAssertNil(heights.measured("a"))
        keep(100, "a", in: &heights)
        XCTAssertEqual(heights.measured("a"), 100)
        heights.setWidth(417)
        XCTAssertNil(heights.measured("a"), "not measured at this width")
        XCTAssertEqual(heights.standIn("a"), 100, "its last height stands in")
        keep(180, "a", in: &heights)
        heights.setWidth(737)
        XCTAssertEqual(heights.measured("a"), 100, "the first width's measure is still there")
        XCTAssertEqual(heights.standIn("a"), 180)
    }

    func testAGuessStandsInOnlyUntilTheRowIsMeasuredAndIsNeverReplacedByAnother() {
        var heights = cache()
        XCTAssertNil(heights.standIn("a"))
        heights.seed("a", standIn: 48)
        heights.seed("a", standIn: 90)
        XCTAssertEqual(heights.standIn("a"), 48, "the first guess stays: a stand-in is the same on every pass")
        keep(100, "a", in: &heights)
        heights.seed("a", standIn: 48)
        XCTAssertEqual(heights.standIn("a"), 100)
    }

    func testWidthsAreWholePoints() {
        var heights = cache(width: 737.4)
        keep(100, "a", in: &heights)
        heights.setWidth(737.9)
        XCTAssertEqual(heights.measured("a"), 100)
        heights.setWidth(738)
        XCTAssertNil(heights.measured("a"))
    }

    func testAContentChangeDropsTheRowsMeasuresAtEveryWidth() {
        var heights = cache()
        keep(100, "a", in: &heights)
        keep(50, "b", in: &heights)
        heights.setWidth(417)
        keep(180, "a", in: &heights)
        heights.contentChanged("a")
        XCTAssertNil(heights.measured("a"))
        heights.setWidth(737)
        XCTAssertNil(heights.measured("a"), "at the other width too")
        XCTAssertEqual(heights.standIn("a"), 180, "its last height stands in until it is measured")
        XCTAssertEqual(heights.measured("b"), 50, "another row keeps its measure")
    }

    func testAGapChangeDropsTheRowsMeasuresAndTheSameGapDoesNot() {
        var heights = cache()
        keep(100, "a", in: &heights)
        heights.row("a", gap: 20)
        XCTAssertEqual(heights.measured("a"), 100, "the same gap: nothing changes")
        heights.row("a", gap: 2)
        XCTAssertNil(heights.measured("a"))
    }

    func testATextScaleChangeDropsEveryMeasure() {
        var heights = cache()
        keep(100, "a", in: &heights)
        keep(50, "b", in: &heights)
        XCTAssertFalse(heights.setScale(1), "the same scale")
        XCTAssertEqual(heights.measured("a"), 100)
        XCTAssertTrue(heights.setScale(1.3))
        XCTAssertNil(heights.measured("a"))
        XCTAssertNil(heights.measured("b"))
        XCTAssertEqual(heights.standIn("a"), 100)
    }

    func testAnotherConversationKeepsNothing() {
        var heights = cache()
        keep(100, "a", in: &heights)
        heights.setConversation(3)
        XCTAssertEqual(heights.measured("a"), 100, "the same conversation")
        heights.setConversation(5)
        heights.row("a", gap: 20)
        XCTAssertNil(heights.measured("a"))
        XCTAssertNil(heights.standIn("a"), "not even a stand-in from the other conversation")
    }

    func testRowsThatAreGoneAreForgotten() {
        var heights = cache()
        keep(100, "a", in: &heights)
        heights.keepOnly(["b", "c"])
        XCTAssertNil(heights.ticket("a"))
        heights.row("a", gap: 20)
        XCTAssertNil(heights.measured("a"))
        XCTAssertNil(heights.standIn("a"))
    }

    // MARK: Stale work is rejected

    func testAMeasureMadeForAnEarlierRevisionIsDropped() {
        var heights = cache()
        let ticket = heights.ticket("a")!
        heights.contentChanged("a")
        XCTAssertFalse(heights.keep(100, for: ticket))
        XCTAssertNil(heights.measured("a"))
        XCTAssertNil(heights.standIn("a"))
    }

    func testAMeasureMadeForAnotherWidthScaleGapOrConversationIsDropped() {
        var heights = cache()
        var ticket = heights.ticket("a")!
        heights.setWidth(417)
        XCTAssertFalse(heights.keep(100, for: ticket), "another width")
        heights.setWidth(737)
        XCTAssertTrue(heights.isCurrent(ticket), "back at its width it is current again")

        heights.setScale(1.3)
        XCTAssertFalse(heights.keep(100, for: ticket), "another scale")
        heights.setScale(1)
        XCTAssertFalse(heights.keep(100, for: ticket), "the scale went and came back: every row was measured for another one meanwhile")

        ticket = heights.ticket("a")!
        heights.row("a", gap: 2)
        XCTAssertFalse(heights.keep(100, for: ticket), "another gap")

        ticket = heights.ticket("a")!
        heights.setConversation(5)
        heights.row("a", gap: 2)
        XCTAssertFalse(heights.keep(100, for: ticket), "another conversation")
    }

    func testAMeasureForARowThatWentAndCameBackIsDropped() {
        var heights = cache()
        let ticket = heights.ticket("a")!
        heights.keepOnly(["b", "c"])
        heights.row("a", gap: 20)
        XCTAssertFalse(heights.keep(100, for: ticket), "the id is the same, the row is not")
    }

    // MARK: The rows, compared

    private func changes(_ old: [(String, String)], _ new: [(String, String)]) -> TranscriptRowChanges {
        TranscriptRowChanges.between(old: old.map(\.0), new: new.map(\.0)) { old[$0].1 == new[$1].1 }
    }

    func testNothingChanged() {
        XCTAssertTrue(changes([("a", "x"), ("b", "y")], [("a", "x"), ("b", "y")]).isEmpty)
    }

    func testAContentChangeOfTheSameLengthIsAChange() {
        let found = changes([("a", "running"), ("b", "y")], [("a", "failed!"), ("b", "y")])
        XCTAssertEqual(found.changed, [0])
        XCTAssertNil(found.replaced)
    }

    func testRowsAddedAtTheEnd() {
        let found = changes([("a", "x")], [("a", "x"), ("b", "y"), ("c", "z")])
        XCTAssertEqual(found.replaced, .init(old: 1..<1, new: 1..<3))
        XCTAssertTrue(found.changed.isEmpty)
    }

    func testARowRemovedInsertedOrReplacedIsOneStretchAndTheRowsRoundItStay() {
        XCTAssertEqual(changes([("a", "x"), ("b", "y")], [("b", "y")]).replaced, .init(old: 0..<1, new: 0..<0))
        XCTAssertEqual(
            changes([("a", "x"), ("b", "y")], [("a", "x"), ("n", "n"), ("b", "y")]).replaced, .init(old: 1..<1, new: 1..<2))
        XCTAssertEqual(changes([("a", "x"), ("b", "y")], [("a", "x")]).replaced, .init(old: 1..<2, new: 1..<1))
        // Two tool rows fold into a run while the reply after them grows.
        let folded = changes(
            [("q", "q"), ("t1", "1"), ("t2", "2"), ("r", "short")], [("q", "q"), ("run", "3"), ("r", "longer")])
        XCTAssertEqual(folded.replaced, .init(old: 1..<3, new: 1..<2))
        XCTAssertEqual(folded.changed, [2], "the reply after the stretch, by its new position")
        // Everything different.
        XCTAssertEqual(changes([("a", "x")], [("b", "y"), ("c", "z")]).replaced, .init(old: 0..<1, new: 0..<2))
    }

    // MARK: The stack

    func testTheStackPlacesRowsAndFindsThoseInARange() {
        var stack = TranscriptStack(heights: [100, 50, 200, 30])
        XCTAssertEqual(stack.height, 380)
        XCTAssertEqual(stack.top(2), 150)
        XCTAssertEqual(stack.rows(from: 0, to: 100), 0..<1)
        XCTAssertEqual(stack.rows(from: 99, to: 151), 0..<3)
        XCTAssertEqual(stack.rows(from: 150, to: 151), 2..<3)
        XCTAssertEqual(stack.rows(from: 400, to: 500), 4..<4)
        stack.set(1, height: 80)
        XCTAssertEqual(stack.top(2), 180)
        XCTAssertEqual(stack.height, 410)
        XCTAssertEqual(stack.height(1), 80)
    }

    // MARK: The anchor

    private let ids = ["a", "b", "c", "d"]
    private func index(_ id: String) -> Int? { ids.firstIndex(of: id) }

    func testTheEndStaysTheEnd() {
        let stack = TranscriptStack(heights: [100, 50, 200, 30])
        let placed = TranscriptAnchor.end.resolved(in: stack, viewHeight: 100, row: index)
        XCTAssertEqual(placed.top, 280)
        XCTAssertEqual(placed.anchor, .end)
        // A document shorter than the view: the top.
        XCTAssertEqual(TranscriptAnchor.end.resolved(in: stack, viewHeight: 1000, row: index).top, 0)
    }

    func testARowThatStartsInTheUpperHalfIsHeldByItsTop() {
        let stack = TranscriptStack(heights: [100, 50, 200, 30])
        // The view's top is 80 into row a; row b starts 20 below it, in the upper half of 100.
        let anchor = TranscriptAnchor.at(top: 80, viewHeight: 100, in: stack) { self.ids[$0] }
        XCTAssertEqual(anchor, .row(id: "b", offset: -20))
        // Row a above it grows by 40: the view moves with row b.
        let grown = TranscriptStack(heights: [140, 50, 200, 30])
        XCTAssertEqual(anchor?.resolved(in: grown, viewHeight: 100, row: index).top, 120)
    }

    func testWithNoRowStartingInTheUpperHalfThePointInTheTopRowIsHeld() {
        let stack = TranscriptStack(heights: [100, 50, 200, 30])
        // The view's top is 10 into row c (150...350); the next row starts 190 below.
        let anchor = TranscriptAnchor.at(top: 160, viewHeight: 100, in: stack) { self.ids[$0] }
        XCTAssertEqual(anchor, .row(id: "c", offset: 10))
    }

    func testAnAnchoredRowThatShrinksPastThePointClampsToItsNewHeight() {
        let anchor = TranscriptAnchor.row(id: "c", offset: 120)
        let shrunk = TranscriptStack(heights: [100, 50, 60, 300])
        let placed = anchor.resolved(in: shrunk, viewHeight: 100, row: index)
        XCTAssertEqual(placed.top, 210, "the view's top is at the row's new end")
        XCTAssertEqual(placed.anchor, .row(id: "c", offset: 60), "and the anchor is the clamped one")
        // A row that is still taller than the point keeps it.
        let taller = TranscriptStack(heights: [100, 50, 150, 300])
        XCTAssertEqual(anchor.resolved(in: taller, viewHeight: 100, row: index).top, 270)
    }

    func testAnAnchoredRowThatIsRemovedHandsOverToTheNextRowBelow() {
        let anchor = TranscriptAnchor.row(id: "b", offset: 30)
        XCTAssertEqual(anchor.carried(from: ids) { $0 != "b" }, .row(id: "c", offset: 0))
        XCTAssertEqual(anchor.carried(from: ids) { $0 != "b" && $0 != "c" }, .row(id: "d", offset: 0), "the next one still there")
        XCTAssertEqual(anchor.carried(from: ids) { $0 == "a" }, .end, "none below: the end")
        XCTAssertEqual(anchor.carried(from: ids) { _ in true }, anchor, "still there: unchanged")
        XCTAssertEqual(TranscriptAnchor.end.carried(from: ids) { _ in false }, .end)
    }

    func testThePlaceIsKeptInsideTheDocumentOnWholePoints() {
        let stack = TranscriptStack(heights: [100, 50, 200, 30])
        XCTAssertEqual(TranscriptAnchor.row(id: "a", offset: -40).resolved(in: stack, viewHeight: 100, row: index).top, 0)
        XCTAssertEqual(TranscriptAnchor.row(id: "d", offset: 0).resolved(in: stack, viewHeight: 100, row: index).top, 280)
        XCTAssertEqual(TranscriptAnchor.row(id: "b", offset: 10.4).resolved(in: stack, viewHeight: 100, row: index).top, 110)
        XCTAssertEqual(TranscriptAnchor.row(id: "gone", offset: 0).resolved(in: stack, viewHeight: 100, row: index).anchor, .end)
    }

    // MARK: Measuring what the view will show, before it is placed

    func testAJumpMeasuresItsRowAndItsNeighboursAndLandsExactly() {
        // 100 rows standing in at 50; each is really 80. A jump to row 40, 24 below the top.
        var stack = TranscriptStack(heights: Array(repeating: 50, count: 100))
        var measured: Set<Int> = []
        let anchor = TranscriptAnchor.row(id: "40", offset: -24)
        let taken = TranscriptCover.measure(
            anchor: anchor, stack: &stack, viewHeight: 400, margin: 100,
            row: { Int($0) }, isMeasured: { measured.contains($0) },
            measure: { measured.insert($0); return 80 })
        XCTAssertTrue(taken.contains(40))
        let top = anchor.resolved(in: stack, viewHeight: 400, row: { Int($0) }).top
        XCTAssertEqual(stack.top(40) - top, 24, "the row is 24 below the view's top")
        // Every row within the margin of the view is measured, and none far from it.
        let reach = stack.rows(from: top - 100, to: top + 400 + 100)
        XCTAssertTrue(reach.allSatisfy { measured.contains($0) }, "rows \(reach) are all measured")
        XCTAssertLessThan(measured.count, 20)
        // Asked again with nothing changed: nothing is measured.
        let again = TranscriptCover.measure(
            anchor: anchor, stack: &stack, viewHeight: 400, margin: 100,
            row: { Int($0) }, isMeasured: { measured.contains($0) },
            measure: { _ in XCTFail("nothing to measure"); return 0 })
        XCTAssertTrue(again.isEmpty)
    }

    func testAtTheEndTheLastRowsAreMeasuredUpward() {
        var stack = TranscriptStack(heights: Array(repeating: 50, count: 100))
        var order: [Int] = []
        TranscriptCover.measure(
            anchor: .end, stack: &stack, viewHeight: 400, margin: 100,
            row: { Int($0) }, isMeasured: { order.contains($0) },
            measure: { order.append($0); return 200 })
        XCTAssertEqual(order, [99, 98, 97], "500 pt of 200 pt rows, from the last one up")
        XCTAssertEqual(stack.height, 97 * 50 + 3 * 200)
    }

    // MARK: The measuring pass

    func testThePassWalksFromTheEndAndTakesChangedRowsFirst() {
        var pass = TranscriptPass()
        XCTAssertFalse(pass.isRunning)
        pass.start(conversation: 3, width: 737, scale: 1, rows: 5, now: 10)
        pass.changed("1")
        var measured: Set<Int> = [3]
        var order: [Int] = []
        while let row = pass.next(rows: 5, row: { Int($0) }, isMeasured: { measured.contains($0) }, now: 12) {
            order.append(row)
            measured.insert(row)
        }
        XCTAssertEqual(order, [1, 4, 2, 0], "the changed row, then from the end, skipping what is measured")
        XCTAssertFalse(pass.isRunning, "nothing left: finished")
        XCTAssertEqual(pass.left, 0)
        XCTAssertEqual(pass.lastDuration, 2)
    }

    func testASliceScheduledForAnotherOwnerDoesNothing() {
        var pass = TranscriptPass()
        pass.start(conversation: 3, width: 737, scale: 1, rows: 5, now: 0)
        let first = pass.owner!
        XCTAssertTrue(pass.accepts(first))
        pass.start(conversation: 3, width: 417, scale: 1, rows: 5, now: 1)
        XCTAssertFalse(pass.accepts(first), "the width changed")
        let second = pass.owner!
        pass.stop()
        XCTAssertFalse(pass.accepts(second), "stopped: the conversation is hidden")
        XCTAssertNil(pass.next(rows: 5, row: { Int($0) }, isMeasured: { _ in false }, now: 2), "a stopped pass measures nothing")
        pass.start(conversation: 3, width: 417, scale: 1, rows: 5, now: 3)
        XCTAssertFalse(pass.accepts(second), "a slice from before the stop does nothing after a new start")
        XCTAssertTrue(pass.accepts(pass.owner!))
    }
}
