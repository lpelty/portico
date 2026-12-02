import AppKit
import SwiftUI
import XCTest
@testable import Portico

/// A double-click on the header does what a double-click on a Mac title
/// bar does (v0.31, PORT-96): the action comes from the Mac's own setting.
@MainActor
final class HeaderDoubleClickTests: XCTestCase {
    func testTheSettingChoosesTheAction() {
        XCTAssertEqual(TitleBarDoubleClick.action(forSetting: "Maximize"), .zoom, "Zoom is stored as Maximize")
        XCTAssertEqual(TitleBarDoubleClick.action(forSetting: "Fill"), .zoom, "Fill has no call of its own")
        XCTAssertEqual(TitleBarDoubleClick.action(forSetting: "Minimize"), .minimize)
        XCTAssertEqual(TitleBarDoubleClick.action(forSetting: "None"), .nothing)
    }

    func testAMacThatNeverSetItZooms() {
        XCTAssertEqual(TitleBarDoubleClick.action(forSetting: nil), .zoom)
        XCTAssertEqual(TitleBarDoubleClick.action(forSetting: ""), .zoom)
    }

    func testZoomMakesTheWindowLargeAndASecondOneBringsItBack() throws {
        let screen = try XCTUnwrap(NSScreen.main, "needs a screen")
        let start = NSRect(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.minY + 40, width: 480, height: 320)
        let window = NSWindow(
            contentRect: start, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let before = window.frame

        TitleBarDoubleClick.zoom.perform(on: window)
        XCTAssertTrue(window.isZoomed)
        XCTAssertGreaterThan(window.frame.width, before.width)
        XCTAssertGreaterThan(window.frame.height, before.height)

        TitleBarDoubleClick.zoom.perform(on: window)
        XCTAssertEqual(window.frame, before, "the size and place it had")
    }

    func testDoNothingLeavesTheWindowAsItWas() {
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 480, height: 320),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let before = window.frame

        TitleBarDoubleClick.nothing.perform(on: window)
        XCTAssertEqual(window.frame, before)
        XCTAssertFalse(window.isMiniaturized)
    }

    func testNoWindowIsNotAnError() {
        TitleBarDoubleClick.zoom.perform(on: nil)
    }

    // MARK: - The view behind the header

    private func window(_ size: NSSize = NSSize(width: 480, height: 320)) throws -> NSWindow {
        let screen = try XCTUnwrap(NSScreen.main, "needs a screen")
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.minY + 40), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func mouseDown(in window: NSWindow, x: CGFloat, yFromTop: CGFloat, clicks: Int) throws -> NSEvent {
        let height = try XCTUnwrap(window.contentView).bounds.height
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: x, y: height - yFromTop), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    func testAPressDragsTheWindowAndADoubleClickDoesTheAction() throws {
        let window = try window()
        defer { window.close() }
        let view = TitleBarStandInView(frame: NSRect(x: 0, y: 0, width: 480, height: 44))
        window.contentView?.addSubview(view)
        var drags = 0
        view.drag = { _, _ in drags += 1 }
        view.action = { .zoom }
        let before = window.frame

        view.mouseDown(with: try mouseDown(in: window, x: 200, yFromTop: 300, clicks: 1))
        XCTAssertEqual(drags, 1, "one press begins a drag")
        XCTAssertEqual(window.frame, before)

        view.mouseDown(with: try mouseDown(in: window, x: 200, yFromTop: 300, clicks: 2))
        XCTAssertEqual(drags, 1, "the second click of a double-click is not a drag")
        XCTAssertTrue(window.isZoomed)
        XCTAssertGreaterThan(window.frame.width, before.width)

        view.mouseDown(with: try mouseDown(in: window, x: 200, yFromTop: 300, clicks: 2))
        XCTAssertEqual(window.frame, before, "the second double-click brings back the size and place it had")
    }

    func testTheViewLeavesTheDragToItself() {
        XCTAssertFalse(TitleBarStandInView().mouseDownCanMoveWindow)
    }

    // MARK: - In a hosted header

    /// A header as the app builds it: an empty stretch that stands in for
    /// the title bar, with one control and, as the brand is, a label that
    /// lets clicks through.
    private struct Header: View {
        let pressed: () -> Void
        var body: some View {
            HStack(spacing: 0) {
                Button(action: pressed) { Color.red.frame(width: 100, height: 30) }.buttonStyle(.plain)
                Text("Name").frame(width: 100).allowsHitTesting(false)
                Spacer(minLength: 0)
            }
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .standsInForTitleBar()
        }
    }

    /// The middle of the hosted header, from the content's top: the test
    /// window has a title bar (28 pt) and the 44-pt header is laid out below it.
    private static let headerMiddle: CGFloat = 54

    /// The header across the top of a window that can grow.
    private func hostedHeader(pressed: @escaping () -> Void = {}) throws -> NSWindow {
        let window = try window()
        window.contentView = NSHostingView(
            rootView: VStack(spacing: 0) { Header(pressed: pressed); Color.clear }
                .frame(minWidth: 300, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity))
        window.setContentSize(NSSize(width: 480, height: 320))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return window
    }

    private func doubleClick(_ window: NSWindow, x: CGFloat, yFromTop: CGFloat) throws {
        window.sendEvent(try mouseDown(in: window, x: x, yFromTop: yFromTop, clicks: 2))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    /// The Mac's setting is whatever this machine has; the test follows it.
    func testADoubleClickOnTheEmptyHeaderZoomsAndASecondBringsItBack() throws {
        try XCTSkipUnless(TitleBarDoubleClick.current == .zoom, "this Mac's setting is not zoom")
        let window = try hostedHeader()
        defer { window.close() }
        let before = window.frame

        try doubleClick(window, x: 350, yFromTop: Self.headerMiddle)
        XCTAssertGreaterThan(window.frame.width, before.width, "the first double-click zooms")
        XCTAssertGreaterThan(window.frame.height, before.height)

        try doubleClick(window, x: 350, yFromTop: Self.headerMiddle)
        XCTAssertEqual(window.frame, before, "the second brings back the size and place it had")
    }

    func testADoubleClickOnALabelInTheHeaderZoomsToo() throws {
        try XCTSkipUnless(TitleBarDoubleClick.current == .zoom, "this Mac's setting is not zoom")
        let window = try hostedHeader()
        defer { window.close() }
        let before = window.frame

        try doubleClick(window, x: 150, yFromTop: Self.headerMiddle)
        XCTAssertGreaterThan(window.frame.width, before.width)
    }

    func testAClickOnAControlNeverReachesTheStandIn() throws {
        let window = try hostedHeader()
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let top = content.bounds.height

        let onControl = content.hitTest(NSPoint(x: 50, y: top - Self.headerMiddle))
        XCTAssertFalse(onControl is TitleBarStandInView, "the control is in front")
        XCTAssertTrue(content.hitTest(NSPoint(x: 350, y: top - Self.headerMiddle)) is TitleBarStandInView, "the empty stretch is the stand-in")

        let before = window.frame
        try doubleClick(window, x: 50, yFromTop: Self.headerMiddle)
        XCTAssertEqual(window.frame, before, "the window is not zoomed from a control")
    }

    func testADoubleClickBelowTheHeaderDoesNothing() throws {
        let window = try hostedHeader()
        defer { window.close() }
        let before = window.frame

        try doubleClick(window, x: 350, yFromTop: 200)
        XCTAssertEqual(window.frame, before)
    }
}
