import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: a height that is stable and wrong would pass every other test here. For every
/// row that has a view, the row's frame and its hosted view's frame both equal a measure
/// made apart from the list: a hosting view made for the check, given only the row's view
/// and the width, that never reads the kept heights. Read while rows are still being
/// measured after a cold open, through a jump, a scroll and a new width, and again once
/// everything is measured; with the measuring pass at 4 ms of each 16 and at 12 (at 12 the
/// spike's stale hosted height went unseen).
@MainActor
final class TranscriptBuiltRowsTests: TranscriptHostedTestCase {
    private func everyBuiltRowIsAsTallAsAFreshMeasure(slice: Double) throws {
        let was = TranscriptListController.Testing.idleSliceMs
        TranscriptListController.Testing.idleSliceMs = slice
        addTeardownBlock { @MainActor in TranscriptListController.Testing.idleSliceMs = was }
        let model = try sample(turns: 248, longRun: 100)
        let hosted = try host(model, width: 737, wait: 0.2)
        defer { hosted.close() }
        var checked = 0, unsettled = 0
        var bad: [String] = []
        func check(_ when: String) throws {
            let left = TranscriptProbe.passLeft(hosted.scroll) ?? 0
            let found = try builtRowMismatches(hosted, "\(when), \(left) rows to measure")
            checked += found.checked
            if left > 0 { unsettled += found.checked }
            bad += found.bad
        }
        try check("cold open")
        model.jumpToMessage(try personMessage(turn: 120, in: model), chat: 3)
        spin(0.1)
        try check("after a jump")
        personScroll(hosted, to: (Self.doc(hosted) * 0.3).rounded())
        spin(0.1)
        try check("after a scroll far away")
        resize(hosted, from: 737, to: 600)
        try check("at a new width")
        model.jumpToMessage(try personMessage(turn: 100, in: model), chat: 3)
        spin(0.1)
        try check("at the long tool run")
        ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 100))
        spin(0.2)
        try check("the run opened")
        while (TranscriptProbe.passLeft(hosted.scroll) ?? 0) > 0 {
            spin(0.25)
            try check("while the pass runs")
        }
        settle(hosted)
        try check("settled")
        resize(hosted, from: 600, to: 737)
        spin(0.2)
        try check("back at the first width")
        personScroll(hosted, to: Self.doc(hosted))
        spin(0.2)
        try check("at the end")
        print("PORT37 built-rows slice=\(slice) ms checked=\(checked) whileUnmeasured=\(unsettled) mismatches=\(bad.count)")
        XCTAssertGreaterThan(unsettled, 20, "rows were checked while others were still unmeasured")
        XCTAssertTrue(bad.isEmpty, "every built row and its hosted view are as tall as a fresh measure: \(bad.prefix(8))")
    }

    func testEveryBuiltRowIsAsTallAsAFreshMeasureWithThePassAt4ms() throws {
        try everyBuiltRowIsAsTallAsAFreshMeasure(slice: 4)
    }

    func testEveryBuiltRowIsAsTallAsAFreshMeasureWithThePassAt12ms() throws {
        try everyBuiltRowIsAsTallAsAFreshMeasure(slice: 12)
    }

    /// The check itself: with a row's hosted view left at a stale height (the fault the
    /// spike had), it finds the rows. Kept while the switch for that fault is.
    func testTheCheckSeesAHostedViewLeftAtAStaleHeight() throws {
        let model = try sample(turns: 31)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        XCTAssertTrue(try builtRowMismatches(hosted, "before").bad.isEmpty)
        TranscriptListController.Testing.staleHostedHeights = true
        addTeardownBlock { @MainActor in TranscriptListController.Testing.staleHostedHeights = false }
        resize(hosted, from: 737, to: 417)
        spin(0.3)
        XCTAssertFalse(try builtRowMismatches(hosted, "stale").bad.isEmpty, "rows re-wrapped at 417 and their hosted views kept the height they had at 737")
    }
}
