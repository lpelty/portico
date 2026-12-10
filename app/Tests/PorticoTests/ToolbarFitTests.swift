import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-113: in a narrow column the toolbar's brand and spaces picker were
/// cut to "…" beside empty room, because the spacer was offered an equal
/// share of the width. The items come first; the spacer takes what is left.
@MainActor
final class ToolbarFitTests: XCTestCase {
    private func focusedModel() -> AppModel {
        let model = AppModel()
        model.outbound = { _ in }
        model.setConnection(.connected)
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.16.0", epoch: "e",
            brand: Brand(name: "Acme", agentName: "Agent"), actions: [], roots: [], commands: ["log"],
            capabilities: ["sessions", "files", "threads.v1"], presentation: "single", canLog: true)))
        model.apply(.chatList(ChatList(chats: [
            ChatSummary(chat: 3, folder: "/tmp/acme", alias: nil, state: .idle, created: "2026-10-29T09:14:00Z")
        ])))
        model.open(chat: 3)
        model.toggleFocus(chat: 3)
        return model
    }

    /// The toolbar drawn `width` wide: each run of ink, left to right, in points
    /// (runs closer than 7 points are one item).
    private func items(_ model: AppModel, width: CGFloat) throws -> [ClosedRange<CGFloat>] {
        let host = NSHostingView(rootView: MainToolbar().environmentObject(model).frame(width: width))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 60), styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        var runs: [ClosedRange<CGFloat>] = []
        var start: Int?
        func close(_ end: Int) {
            guard let from = start else { return }
            let run = (CGFloat(from) / scale)...(CGFloat(end) / scale)
            if let last = runs.last, run.lowerBound - last.upperBound < 7 {
                runs[runs.count - 1] = last.lowerBound...run.upperBound
            } else {
                runs.append(run)
            }
            start = nil
        }
        for x in 0..<bitmap.pixelsWide {
            let ink = (0..<bitmap.pixelsHigh).contains { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.05 }
            if ink, start == nil { start = x }
            if !ink { close(x) }
        }
        close(bitmap.pixelsWide)
        return runs
    }

    /// Focus at its narrowest with the bar (320 + 49): the toolbar's own
    /// width fits, so the brand and the picker are drawn as in a wide one.
    func testInFocusAtItsNarrowestTheBrandAndThePickerAreWhole() throws {
        let model = focusedModel()
        let narrow = ColumnWidths.focusConversationMinimum + SidebarBarPresentation.width + 1
        let ideal = NSHostingView(rootView: MainToolbar().fixedSize().environmentObject(model)).fittingSize.width
        XCTAssertLessThanOrEqual(ideal, narrow, "every item at its own size fits")
        let tight = try items(model, width: narrow)
        let wide = try items(model, width: 900)
        // The sidebar button, the brand's mark, its name, the picker, the viewer button.
        XCTAssertEqual(tight.count, 5)
        XCTAssertEqual(wide.count, 5)
        for index in 0..<min(4, tight.count, wide.count) {
            XCTAssertEqual(tight[index].lowerBound, wide[index].lowerBound, accuracy: 1, "item \(index) starts where it does with room")
            XCTAssertEqual(tight[index].upperBound, wide[index].upperBound, accuracy: 1, "item \(index) is as wide as with room")
        }
    }

    func testThePickerIsAsWideAsItsTitleUpToTheCap() {
        let cap = ToolbarLayout.switcherTitleMaxWidth
        let work = ToolbarLayout.switcherTitleWidth("Work")
        XCTAssertGreaterThan(work, 20)
        XCTAssertLessThan(work, 50, "a short title's own width: the pill holds no empty room")
        XCTAssertEqual(ToolbarLayout.switcherTitleWidth("Groundwork Shark Tank Competition Planning"), cap, "a long one stops at the cap")
        XCTAssertGreaterThan(ToolbarLayout.switcherTitleWidth("Work", scale: 1.5), work, "larger text is wider")
        XCTAssertEqual(ToolbarLayout.priority(of: .spacer), -1, "the spacer takes only what the items leave")
        XCTAssertGreaterThan(ToolbarLayout.priority(of: .switcher), ToolbarLayout.priority(of: .brand))
    }
}
