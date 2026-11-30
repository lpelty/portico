import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: the scroll's phase, which the diagnostics record and the trace names, comes
/// from the scroll view's own live-scroll notices and the wheels over the transcript:
/// `interacting` while the person scrolls, `decelerating` while a gesture's momentum
/// runs, `idle` otherwise. That the names are v0.28.2's for the same synthesized wheels
/// is `TranscriptPhaseParityTests`'; these are what synthesized wheels cannot show: a
/// gesture's momentum inside its live scroll (the live-scroll notices are posted by the
/// test, standing for AppKit's), and the measuring pass waiting for the person.
@MainActor
final class TranscriptPhaseTests: TranscriptHostedTestCase {
    private func phases() -> [String] { ConversationProbe.phaseNames[3] ?? [] }

    private func hostWithPhases() throws -> Hosted {
        probe()
        ConversationProbe.phaseNames = [:]
        addTeardownBlock { @MainActor in ConversationProbe.phaseNames = [:] }
        let hosted = try host(try sample(turns: 31), width: 737)
        settle(hosted)
        XCTAssertEqual(phases(), ["idle"], "the open's idle, and nothing scrolled yet")
        ConversationProbe.phaseNames = [:]
        return hosted
    }

    /// A wheel event over the transcript with its momentum phase set, run through the
    /// app's event monitors (it is not handed to the scroll view).
    private func momentumWheel(_ hosted: Hosted, phase: Int64) throws {
        let scroll = hosted.scroll
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 12, wheel2: 0, wheel3: 0))
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: phase)
        let inWindow = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        let screen = hosted.window.convertPoint(toScreen: inWindow)
        cg.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        NSApp.sendEvent(try XCTUnwrap(NSEvent(cgEvent: cg)))
    }

    func testAGestureIsInteractingItsMomentumDeceleratingAndItsEndIdle() throws {
        let hosted = try hostWithPhases()
        defer { hosted.close() }
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: hosted.scroll)
        XCTAssertEqual(phases(), ["interacting"])
        XCTAssertEqual(TranscriptProbe.list(hosted.scroll)?.personScrolling, true)
        try momentumWheel(hosted, phase: 1)  // momentum began
        try momentumWheel(hosted, phase: 2)  // momentum goes on
        XCTAssertEqual(phases(), ["interacting", "decelerating"], "one change, however many momentum wheels")
        try momentumWheel(hosted, phase: 3)  // momentum ended
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: hosted.scroll)
        XCTAssertEqual(phases(), ["interacting", "decelerating", "idle"])
        XCTAssertEqual(TranscriptProbe.list(hosted.scroll)?.personScrolling, false)
    }

    func testAPlainWheelIsThePersonsWhileItScrolls() throws {
        let hosted = try hostWithPhases()
        defer { hosted.close() }
        let before = hosted.scroll.contentView.bounds.minY
        try phaselessWheel(hosted, pixels: 40)
        XCTAssertEqual(phases(), ["interacting"], "the person's from the moment the wheel turns")
        spin(0.3)
        XCTAssertEqual(phases(), ["interacting", "idle"], "and idle once it has scrolled")
        XCTAssertEqual(hosted.scroll.contentView.bounds.minY, before - 40, accuracy: 1, "it scrolled")
        // Three wheels one after another are one stretch of scrolling.
        for _ in 0..<3 { try phaselessWheel(hosted, pixels: 40) }
        spin(0.3)
        XCTAssertEqual(phases(), ["interacting", "idle", "interacting", "idle"])
        XCTAssertEqual(hosted.scroll.contentView.bounds.minY, before - 160, accuracy: 1)
    }

    /// The measuring pass waits while the person scrolls, and goes on when they stop.
    func testTheMeasuringPassWaitsWhileThePersonScrolls() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737, wait: 0.2)
        defer { hosted.close() }
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: hosted.scroll)
        spin(0.05)
        let measures = try XCTUnwrap(TranscriptProbe.measures(hosted.scroll))
        let left = try XCTUnwrap(TranscriptProbe.passLeft(hosted.scroll))
        XCTAssertGreaterThan(left, 0, "rows are still unmeasured")
        spin(0.5)
        XCTAssertEqual(TranscriptProbe.measures(hosted.scroll), measures, "nothing is measured under the person's hand")
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: hosted.scroll)
        spin(0.5)
        XCTAssertGreaterThan(try XCTUnwrap(TranscriptProbe.measures(hosted.scroll)), measures, "the pass goes on when they stop")
    }
}
