import AppKit
import SwiftUI
import XCTest
@testable import Portico

/// One scroll bar in the app (v0.31, PORT-97): the viewer's thin bar, drawn
/// by AppKit for every scroll view.
@MainActor
final class ThinScrollerTests: XCTestCase {
    override func setUp() async throws { OverlayScrollers.install() }

    private func css() throws -> String {
        let url = try XCTUnwrap(AppResources.url(forResource: "viewer", withExtension: "css"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The numbers and tones are the viewer stylesheet's, so the two cannot
    /// drift apart unseen.
    func testTheBarIsTheViewersBar() throws {
        let css = try css()
        XCTAssertTrue(css.contains("::-webkit-scrollbar { width: \(Int(ThinScroller.width))px; height: \(Int(ThinScroller.width))px;"))
        XCTAssertTrue(css.contains("border: \(Int(ThinScroller.edge))px solid transparent;"))
        XCTAssertTrue(css.contains("min-height: \(Int(ThinScroller.minimumLength))px;"))
        XCTAssertTrue(css.contains("::-webkit-scrollbar-thumb {\n  background-color: var(--rule);"))
        XCTAssertTrue(css.contains("::-webkit-scrollbar-thumb:hover, ::-webkit-scrollbar-thumb:active { background-color: var(--fg-muted); }"))
        let tokens = Dictionary(uniqueKeysWithValues: ViewerTheme.variables.map { ($0.name, $0.token) })
        XCTAssertEqual(tokens["--rule"], ThinScroller.restToken)
        XCTAssertEqual(tokens["--fg-muted"], ThinScroller.pointedToken)
    }

    func testTheBarIsFourPointsWideInsideATenPointSlot() {
        XCTAssertEqual(ThinScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay), 10)
        XCTAssertEqual(ThinScroller.thickness, 4)
        let slot = NSRect(x: 0, y: 0, width: 10, height: 300)
        // AppKit's own knob rectangle is narrower than the slot; the bar is centred in the slot.
        let bar = ThinScroller.bar(for: NSRect(x: 1, y: 40, width: 6, height: 120), in: slot, vertical: true)
        XCTAssertEqual(bar, NSRect(x: 3, y: 43, width: 4, height: 114))
        let across = ThinScroller.bar(for: NSRect(x: 40, y: 1, width: 120, height: 6), in: NSRect(x: 0, y: 0, width: 300, height: 10), vertical: false)
        XCTAssertEqual(across, NSRect(x: 43, y: 3, width: 114, height: 4))
    }

    func testAShortKnobKeepsTheMinimumLength() {
        let slot = NSRect(x: 0, y: 0, width: 10, height: 300)
        let bar = ThinScroller.bar(for: NSRect(x: 1, y: 40, width: 6, height: 20), in: slot, vertical: true)
        XCTAssertEqual(bar.height, 18, "24 less the clear edge at each end, as the viewer's")
        XCTAssertEqual(bar.width, 4)
        XCTAssertEqual(bar.midY, 50)
    }

    func testAnAppKitScrollViewGetsTheBarOnBothAxes() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        XCTAssertTrue(scroll.verticalScroller is ThinScroller)
        XCTAssertTrue(scroll.horizontalScroller is ThinScroller)
        XCTAssertEqual(scroll.verticalScroller?.scrollerStyle, .overlay)
    }

    func testSomeoneElsesScrollerIsLeftAlone() {
        final class Own: NSScroller {}
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        scroll.verticalScroller = Own()
        scroll.hasVerticalScroller = true
        XCTAssertTrue(scroll.verticalScroller is Own)
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? [] + view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func host<V: View>(_ view: V) -> (NSWindow, NSView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: view.frame(width: 300, height: 300))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return (window, hosting)
    }

    func testSwiftUIScrollViewsAndListsGetTheBar() {
        let (scrollWindow, scrollHost) = host(ScrollView { VStack { ForEach(0..<80, id: \.self) { Text("Row \($0)") } } })
        defer { scrollWindow.close() }
        let (listWindow, listHost) = host(List(0..<80, id: \.self) { Text("Row \($0)") })
        defer { listWindow.close() }
        for (name, root) in [("ScrollView", scrollHost), ("List", listHost)] {
            let found = scrollViews(in: root)
            XCTAssertFalse(found.isEmpty, "\(name) is an NSScrollView underneath")
            for scroll in found where scroll.hasVerticalScroller {
                XCTAssertTrue(scroll.verticalScroller is ThinScroller, "\(name): \(String(describing: scroll.verticalScroller))")
            }
            XCTAssertTrue(found.contains { $0.verticalScroller is ThinScroller }, "\(name) has a vertical bar and it is ours")
        }
    }

    /// The drawn bar, in a real scroll view on screen: the rest tone in the
    /// middle of the knob, a clear edge beside it and no track above it.
    func testItDrawsTheBarAndNoTrack() throws {
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 240, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .white
        defer { window.close() }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 300))
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 1200))
        scroll.documentView = document
        scroll.wantsLayer = true
        window.contentView = scroll
        window.orderFrontRegardless()
        scroll.flashScrollers()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let scroller = try XCTUnwrap(scroll.verticalScroller as? ThinScroller)
        XCTAssertEqual(scroller.frame.width, ThinScroller.width)
        scroller.layoutSubtreeIfNeeded()
        // The layers as they stand, drawn into a bitmap (the bar is a layer, not `draw(_:)`).
        let scale: CGFloat = 2
        let size = scroll.bounds.size
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        context.scaleBy(x: scale, y: scale)
        try XCTUnwrap(scroll.layer).render(in: context)
        if let out = ProcessInfo.processInfo.environment["PORTICO_SCROLLER_PNG"], let data = rep.representation(using: .png, properties: [:]) {
            try data.write(to: URL(fileURLWithPath: out))
        }
        let knob = scroller.convert(scroller.rect(for: .knob), to: scroll)
        XCTAssertGreaterThan(knob.height, 24)
        func pixel(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
            // The layers are drawn y-up into the bitmap, whose rows run from the top.
            let fromTop = size.height - y
            return rep.colorAt(x: Int(x * scale), y: Int(fromTop * scale))?.usingColorSpace(.sRGB)
        }
        let inside = try XCTUnwrap(pixel(scroller.frame.midX, knob.midY))
        XCTAssertGreaterThan(inside.alphaComponent, 0.9, "the bar is drawn")
        var expected: NSColor?
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            expected = Theme.nsColor(ThinScroller.restToken).usingColorSpace(.sRGB)
        }
        let want = try XCTUnwrap(expected)
        XCTAssertEqual(inside.redComponent, want.redComponent, accuracy: 0.03)
        XCTAssertEqual(inside.greenComponent, want.greenComponent, accuracy: 0.03)
        XCTAssertEqual(inside.blueComponent, want.blueComponent, accuracy: 0.03)
        XCTAssertLessThan(try XCTUnwrap(pixel(scroller.frame.minX + 1, knob.midY)).alphaComponent, 0.1, "a clear edge beside the bar")
        let offKnob = knob.midY < size.height / 2 ? size.height - 10 : 10
        XCTAssertLessThan(try XCTUnwrap(pixel(scroller.frame.midX, offKnob)).alphaComponent, 0.1, "no track")
    }
}
