import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: the scroll phases the diagnostics record are the ones v0.28.2 recorded for the
/// same wheels. This file uses nothing of the list, so the same test runs on v0.28.2:
/// the sequences below are what it reports there (run on a clean copy of 39e62e6), and
/// what this build reports. The wheels are synthesized and handed to the scroll view as
/// the diagnostics replay hands them.
@MainActor
final class TranscriptPhaseParityTests: TranscriptHostedTestCase {
    private func names() -> [String] { ConversationProbe.phaseNames[3] ?? [] }

    /// A wheel over the transcript, run through the app's event monitors and handed to the
    /// scroll view. Returns the phases it added.
    private func send(_ hosted: Hosted, phase: NSEvent.Phase, pixels: Int32, momentum: Int64 = 0) throws -> [String] {
        let scroll = hosted.scroll
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0))
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        let inWindow = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        let screen = hosted.window.convertPoint(toScreen: inWindow)
        cg.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        let had = names().count
        NSApp.sendEvent(event)
        scroll.scrollWheel(with: event)
        spin(0.15)
        return Array(names().dropFirst(had))
    }

    func testThePhasesForTheSameWheelsAreThoseOfV0282() throws {
        probe()
        ConversationProbe.phaseNames = [:]
        addTeardownBlock { @MainActor in ConversationProbe.phaseNames = [:] }
        let hosted = try host(try sample(turns: 31), width: 737)
        defer { hosted.window.close() }
        spin(2.0)
        XCTAssertEqual(names(), ["idle"], "at the open: idle, once")
        // A plain wheel (a mouse): the person's while it scrolls.
        XCTAssertEqual(try send(hosted, phase: [], pixels: 40), ["interacting", "idle"])
        XCTAssertEqual(try send(hosted, phase: [], pixels: 40), ["interacting", "idle"])
        // A trackpad gesture: fingers down, moving, lifted, then its momentum.
        XCTAssertEqual(try send(hosted, phase: .mayBegin, pixels: 0), ["interacting", "idle"])
        XCTAssertEqual(try send(hosted, phase: .began, pixels: 0), ["interacting"])
        XCTAssertEqual(try send(hosted, phase: .changed, pixels: 40), ["idle"])
        XCTAssertEqual(try send(hosted, phase: .changed, pixels: 40), [])
        XCTAssertEqual(try send(hosted, phase: .ended, pixels: 0), [])
        XCTAssertEqual(try send(hosted, phase: [], pixels: 30, momentum: 1), [])
        XCTAssertEqual(try send(hosted, phase: [], pixels: 20, momentum: 2), [])
        XCTAssertEqual(try send(hosted, phase: [], pixels: 0, momentum: 3), [])
        // The replay's envelope: a zero-delta began, plain wheels inside, a zero-delta ended.
        XCTAssertEqual(try send(hosted, phase: .began, pixels: 0), ["interacting"])
        XCTAssertEqual(try send(hosted, phase: [], pixels: 40), [])
        XCTAssertEqual(try send(hosted, phase: [], pixels: 40), [])
        XCTAssertEqual(try send(hosted, phase: .ended, pixels: 0), ["idle"])
    }
}
