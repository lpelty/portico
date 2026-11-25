import CoreGraphics
import XCTest

@testable import Portico

/// v0.26.4 (D9): the replay invariants, each one the shape a field log already showed.
final class InvariantsTests: XCTestCase {
    private let row = RowInView(id: "assistant:A", kind: .reply, height: 100, minY: 0)

    private func reading(_ step: Int, input: RecordingEvent? = nil, offset: Double = 500, doc: Double = 5000,
                         clip: CGRect? = nil, rows: [RowInView]? = nil, hasRows: Bool = true,
                         settled: [Double] = []) -> Reading {
        Reading(step: step, input: input, offset: offset, documentHeight: doc,
                clip: clip ?? CGRect(x: 0, y: offset, width: 600, height: 800),
                rowsInView: rows ?? [row], phase: .idle, settledReadings: settled, hasRows: hasRows)
    }

    func testAlternationIsCaughtAndNamedWithTheStep() {
        let v = Invariants.check([reading(6), reading(7, settled: [3850, 4050, 3850, 4050, 3850])])
        XCTAssertEqual(v.map(\.rule), [.alternation])
        XCTAssertEqual(v.first?.step, 7)
        XCTAssertTrue(v[0].detail.contains("3850") && v[0].detail.contains("4050") && v[0].detail.contains("4 times"))
    }

    func testAlternationNeedsFourAndARealGap() {
        XCTAssertTrue(Invariants.check([reading(1, settled: [3850, 4050, 3850])]).isEmpty)
        XCTAssertTrue(Invariants.check([reading(1, settled: [3850, 3850.4, 3850, 3850.4, 3850])]).isEmpty)
        XCTAssertEqual(Invariants.check([reading(1, settled: [3850, 4050, 3850, 4050])]).map(\.rule), [.alternation])
    }

    func testAWheelThatDoesNotMoveIsAViolationUnlessAtAnEnd() {
        let wheel = RecordingEvent.wheel(deltaY: 100, precise: true, phase: 0, momentum: 0)
        let stuck = Invariants.check([reading(1, offset: 500), reading(2, input: wheel, offset: 500)])
        XCTAssertEqual(stuck.map(\.rule), [.wheelMoves])
        XCTAssertEqual(stuck.first?.step, 2)
        // The wrong way (the offset grew with a positive delta) is a violation too.
        XCTAssertEqual(Invariants.check([reading(1, offset: 500), reading(2, input: wheel, offset: 600)]).map(\.rule), [.wheelMoves])
        // Moved against the delta, within tolerance: fine.
        XCTAssertTrue(Invariants.check([reading(1, offset: 500), reading(2, input: wheel, offset: 404)]).isEmpty)
        // Started at the top, pushed further into it.
        XCTAssertTrue(Invariants.check([reading(1, offset: 0), reading(2, input: wheel, offset: 0)]).isEmpty)
        // I1: started at the bottom (5000 - 800 = 4200), a wheel up (positive) must move: checked.
        XCTAssertEqual(Invariants.check([reading(1, offset: 4200), reading(2, input: wheel, offset: 4200)]).map(\.rule), [.wheelMoves])
        // Not a wheel: no rule.
        XCTAssertTrue(Invariants.check([reading(1, offset: 500), reading(2, input: .phase(.idle), offset: 500)]).isEmpty)
    }

    /// I1: the expected movement is clamped to the document; only a wheel pushing into the
    /// end the view is already at is exempt (at the top with a positive delta, at the bottom
    /// with a negative one; positive is toward the top, ruling 10).
    /// v0.29: rows above the view were measured between the two readings, so the document
    /// grew there by 238 and the offset with it. The wheel still moved what is on screen
    /// by its 40: the row on screen in both readings says so, and nothing is reported. A
    /// wheel that left that row where it was on screen is reported, whatever the offset did.
    func testAWheelIsCountedAgainstARowOnScreenInBothReadings() {
        let wheel = RecordingEvent.wheel(deltaY: 40, precise: true, phase: 0, momentum: 0)
        func rows(at y: Double) -> [RowInView] { [RowInView(id: "assistant:A", kind: .reply, height: 100, minY: y)] }
        let before = reading(1, offset: 5000, doc: 9000, rows: rows(at: 5100))
        // The document grew 238 above the view: the row is 238 further down it, the offset 198 (238 - 40).
        let measured = reading(2, input: wheel, offset: 5198, doc: 9238, rows: rows(at: 5338))
        XCTAssertTrue(Invariants.check([before, measured]).isEmpty, "the view moved up the row by 40, as the wheel said")
        // The same growth, and the wheel moved nothing on screen: the row is where it was against the view's top.
        let stuck = reading(2, input: wheel, offset: 5238, doc: 9238, rows: rows(at: 5338))
        XCTAssertEqual(Invariants.check([before, stuck]).map(\.rule), [.wheelMoves])
        // With no row on screen in both readings, the offsets themselves are compared, as before.
        let other = reading(2, input: wheel, offset: 5198, doc: 9238, rows: [RowInView(id: "assistant:B", kind: .reply, height: 100, minY: 5338)])
        XCTAssertEqual(Invariants.check([before, other]).map(\.rule), [.wheelMoves])
        // Rows that cannot be told apart (two unmapped ones) are not used: the offsets are compared.
        func twins(_ y: Double) -> [RowInView] {
            [RowInView(id: "unmapped", kind: .notice, height: 50, minY: y), RowInView(id: "unmapped", kind: .notice, height: 50, minY: y + 50)]
        }
        let a = reading(1, offset: 5000, doc: 9000, rows: twins(5100))
        XCTAssertEqual(Invariants.check([a, reading(2, input: wheel, offset: 5198, doc: 9238, rows: twins(5338))]).map(\.rule), [.wheelMoves])
        // A document whose height did not change is read as it always was, by its offsets.
        XCTAssertTrue(Invariants.check([before, reading(2, input: wheel, offset: 4960, doc: 9000, rows: rows(at: 5100))]).isEmpty)
        XCTAssertEqual(Invariants.check([before, reading(2, input: wheel, offset: 5000, doc: 9000, rows: rows(at: 5100))]).map(\.rule), [.wheelMoves])
    }

    func testAWheelAtAnEndIsExemptOnlyWhenItPushesIntoThatEnd() {
        func wheel(_ dy: Double) -> RecordingEvent { .wheel(deltaY: dy, precise: true, phase: 0, momentum: 0) }
        // At the bottom (4200): a negative delta pushes into it, no movement is fine.
        XCTAssertTrue(Invariants.check([reading(1, offset: 4200), reading(2, input: wheel(-100), offset: 4200)]).isEmpty)
        // At the bottom: a positive delta is checked; it moved up by it, clean; it did not move, a violation.
        XCTAssertTrue(Invariants.check([reading(1, offset: 4200), reading(2, input: wheel(100), offset: 4100)]).isEmpty)
        let stuck = Invariants.check([reading(1, offset: 4200), reading(2, input: wheel(100), offset: 4200)])
        XCTAssertEqual(stuck.map(\.rule), [.wheelMoves])
        XCTAssertEqual(stuck.first?.detail, "wheel delta 100 moved the offset 0, expected -100")
        // A wheel up from the bottom snapped back (moved 100, then put back to 4196): a violation.
        XCTAssertEqual(Invariants.check([reading(1, offset: 4200), reading(2, input: wheel(100), offset: 4196)]).map(\.rule), [.wheelMoves])
        // A wheel up that lands at the top partway: 120 asked, 30 moved, clean (clamped).
        XCTAssertTrue(Invariants.check([reading(1, offset: 30), reading(2, input: wheel(120), offset: 0)]).isEmpty)
        // ... but stopping short of the top is not.
        XCTAssertEqual(Invariants.check([reading(1, offset: 30), reading(2, input: wheel(120), offset: 20)]).map(\.rule), [.wheelMoves])
        // A wheel down that lands at the bottom partway: 150 asked, 50 moved, clean.
        XCTAssertTrue(Invariants.check([reading(1, offset: 4150), reading(2, input: wheel(-150), offset: 4200)]).isEmpty)
        // At the top, a negative delta is checked.
        XCTAssertEqual(Invariants.check([reading(1, offset: 0), reading(2, input: wheel(-100), offset: 0)]).map(\.rule), [.wheelMoves])
        // A line wheel up from the bottom that did not move: a violation (Ruling 12 still checks its direction).
        let lineUp = RecordingEvent.wheel(deltaY: 1, precise: false, phase: 0, momentum: 0)
        XCTAssertEqual(Invariants.check([reading(1, offset: 4200), reading(2, input: lineUp, offset: 4200)]).map(\.rule), [.wheelMoves])
        let lineDown = RecordingEvent.wheel(deltaY: -1, precise: false, phase: 0, momentum: 0)
        XCTAssertTrue(Invariants.check([reading(1, offset: 4200), reading(2, input: lineDown, offset: 4200)]).isEmpty)
    }

    /// Ruling 12: a line wheel (`precise == false`) is in lines, so only its direction and
    /// some movement are checked, never the magnitude.
    func testALineWheelIsCheckedByDirectionAndMovementOnly() {
        let up = RecordingEvent.wheel(deltaY: 1, precise: false, phase: 0, momentum: 0)
        let down = RecordingEvent.wheel(deltaY: -0.4, precise: false, phase: 0, momentum: 0)
        // One line moved 10 pt (or 40): toward the top, so the offset falls. No violation.
        XCTAssertTrue(Invariants.check([reading(1, offset: 500), reading(2, input: up, offset: 490)]).isEmpty)
        XCTAssertTrue(Invariants.check([reading(1, offset: 500), reading(2, input: up, offset: 460)]).isEmpty)
        XCTAssertTrue(Invariants.check([reading(1, offset: 500), reading(2, input: down, offset: 504)]).isEmpty)
        // The wrong way, or not at all: a violation.
        XCTAssertEqual(Invariants.check([reading(1, offset: 500), reading(2, input: up, offset: 510)]).map(\.rule), [.wheelMoves])
        XCTAssertEqual(Invariants.check([reading(1, offset: 500), reading(2, input: down, offset: 500)]).map(\.rule), [.wheelMoves])
        XCTAssertEqual(Invariants.check([reading(1, offset: 500), reading(2, input: down, offset: 499.5)]).map(\.rule), [.wheelMoves])
        // At an end: exempt, as for a precise wheel.
        XCTAssertTrue(Invariants.check([reading(1, offset: 0), reading(2, input: up, offset: 0)]).isEmpty)
    }

    func testNoRowsInViewIsAViolation() {
        XCTAssertEqual(Invariants.check([reading(3, rows: [])]).map(\.rule), [.rowsInView])
        XCTAssertTrue(Invariants.check([reading(3, rows: [], hasRows: false)]).isEmpty)
    }

    func testPastEndUsesTheBlankSpaceSlack() {
        XCTAssertEqual(Invariants.pastEndSlack, TranscriptBlankSpace.slack)
        let at = reading(1, offset: 4200.5, doc: 5000)   // maxY 5000.5: inside the slack
        let past = reading(2, offset: 4202, doc: 5000)   // maxY 5002
        XCTAssertTrue(Invariants.check([at]).isEmpty)
        XCTAssertEqual(Invariants.check([past]).map(\.rule), [.pastEnd])
    }

    /// I3: a wheel read mid-gesture (unsettled) may stretch past the end (the rubber band);
    /// the run's settled reading is checked.
    func testPastEndWaitsForTheSettledReadingOfAGesture() {
        var mid = reading(2, offset: 4230, doc: 5000)
        mid.settled = false
        XCTAssertTrue(Invariants.check([mid]).isEmpty)
        XCTAssertEqual(Invariants.check([reading(3, offset: 4230, doc: 5000)]).map(\.rule), [.pastEnd])
    }

    /// Ruling 19: a wheel that crosses into the bottom mid-gesture, read unsettled, sits in the
    /// rubber band past the end; its offset is clamped to the document before `wheelMoves`, so the
    /// stretch is not a violation, while direction and amount are still checked.
    func testAnUnsettledReadingPastTheEndIsClampedBeforeWheelMoves() {
        let down = RecordingEvent.wheel(deltaY: -60, precise: true, phase: 4, momentum: 0)
        // 20 pt above the bottom (4180 of max 4200); the wheel asks for 60, read 30 pt past the end.
        var stretched = reading(2, input: down, offset: 4230, doc: 5000)
        stretched.settled = false
        XCTAssertTrue(Invariants.check([reading(1, offset: 4180), stretched]).isEmpty, "the rubber band is not a violation")
        // The same reading settled: pastEnd, as before (the wheel itself is clamped only when unsettled).
        XCTAssertEqual(Invariants.check([reading(1, offset: 4180), reading(2, input: down, offset: 4230, doc: 5000)]).map(\.rule),
                       [.wheelMoves, .pastEnd])
        // Clamped, the direction is still checked: an unsettled wheel down that went up is a violation.
        var wrong = reading(2, input: down, offset: 4100, doc: 5000)
        wrong.settled = false
        XCTAssertEqual(Invariants.check([reading(1, offset: 4180), wrong]).map(\.rule), [.wheelMoves])
        // Ruling 20: the expectation starts from the clamped previous reading too. Previous
        // unsettled at 4230 (max 4200), a wheel up 10, read settled at 4190: moved -10, expected -10.
        var stretchedBefore = reading(1, offset: 4230, doc: 5000)
        stretchedBefore.settled = false
        let up = RecordingEvent.wheel(deltaY: 10, precise: true, phase: 4, momentum: 0)
        XCTAssertTrue(Invariants.check([stretchedBefore, reading(2, input: up, offset: 4190, doc: 5000)]).isEmpty)
    }

    func testEstimateDriftAboveAQuarterIsAViolationOnlyWithoutNewContent() {
        let a = reading(1, doc: 5000), b = reading(2, input: .phase(.idle), doc: 6300)
        XCTAssertEqual(Invariants.check([a, b]).map(\.rule), [.estimateDrift])
        XCTAssertEqual(Invariants.check([a, b]).first?.step, 2)
        // Exactly a quarter is not above it.
        XCTAssertTrue(Invariants.check([a, reading(2, doc: 6250)]).isEmpty)
        for input in [RecordingEvent.delta(turn: 1, chars: 5), .shape(EntryShape(id: "x", kind: .reply)),
                      .imageLoaded(id: "x", index: 0, height: 10), .removed(id: "x")] {
            XCTAssertTrue(Invariants.check([a, reading(2, input: input, doc: 6300)]).isEmpty, "\(input)")
            XCTAssertTrue(Invariants.check([reading(1, input: input, doc: 5000), reading(2, doc: 6300)]).isEmpty, "\(input)")
        }
    }

    /// I2: a geometry step (column, window, text scale, viewer, sidebar) re-wraps every row, so
    /// the document's height may change by any amount across it; a wheel step may not.
    func testEstimateDriftIsNotCheckedAcrossAGeometryStep() {
        let a = reading(1, doc: 5000)
        XCTAssertTrue(Invariants.check([a, reading(2, input: .column(width: 600), doc: 7000)]).isEmpty, "1000 -> 600 column, +40 %")
        for input in [RecordingEvent.window(width: 900, height: 700), .textScale(1.25),
                      .viewer(visible: true, width: 400, shown: nil), .sidebar(visible: false)] {
            XCTAssertTrue(Invariants.check([a, reading(2, input: input, doc: 7000)]).isEmpty, "\(input)")
            XCTAssertTrue(Invariants.check([reading(1, input: input, doc: 5000), reading(2, doc: 7000)]).isEmpty, "after \(input)")
        }
        let wheel = RecordingEvent.wheel(deltaY: 0, precise: true, phase: 0, momentum: 0)
        XCTAssertEqual(Invariants.check([a, reading(2, input: wheel, doc: 6500)]).map(\.rule), [.estimateDrift], "a wheel step, +30 %")
    }

    func testACleanRunHasNoViolations() {
        let wheel = RecordingEvent.wheel(deltaY: 100, precise: true, phase: 0, momentum: 0)
        let run = [reading(1, offset: 500), reading(2, input: wheel, offset: 400, settled: [5000, 5000]),
                   reading(3, input: wheel, offset: 300)]
        XCTAssertEqual(Invariants.check(run), [])
    }
}
