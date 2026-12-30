import AppKit
import SwiftUI
import XCTest
@testable import Portico

/// v0.36.5 (PORT-170): Browse builds the rows near what is on screen, not
/// one per plugin the marketplaces offer. A long list in a plain stack was
/// laid out whole on every redraw of the Settings window.
@MainActor
final class PluginBrowseListTests: XCTestCase {
    @MainActor
    final class Built {
        var ids: Set<String> = []
    }

    private func rows(_ count: Int) -> [PluginBrowseRowPresentation] {
        let state = PluginsState()
        return (0 ..< count).map {
            PluginBrowseRowPresentation(
                plugin: AvailablePlugin(id: "p\($0)@m", name: "plugin-\($0)", description: "What plugin \($0) does", marketplace: "m"),
                state: state, installed: [], connected: true)
        }
    }

    /// The list as the tab shows it: in a scroll view, in a window the size of Settings.
    private func host(_ rows: [PluginBrowseRowPresentation], built: Built) -> NSWindow {
        let view = ScrollView {
            PluginBrowseList(rows: rows) { row in
                Text(row.title)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .onAppear { built.ids.insert(row.id) }
            }
            .padding(.horizontal, 24)
        }
        let frame = NSRect(x: 0, y: 0, width: 700, height: 720)
        let host = NSHostingView(rootView: view)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        return window
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testALongListBuildsOnlyTheRowsNearTheScreen() {
        let built = Built()
        let window = host(rows(600), built: built)
        defer { window.close() }
        spin(1.0)
        XCTAssertTrue(built.ids.contains("p0@m"), "the first rows are built")
        XCTAssertLessThan(built.ids.count, 80, "600 rows of 48 points in a 720-point window: a few dozen at most")
        XCTAssertFalse(built.ids.contains("p599@m"), "the last row is far off screen")
    }

    func testAShortListBuildsEveryRow() {
        let built = Built()
        let window = host(rows(5), built: built)
        defer { window.close() }
        spin(1.0)
        XCTAssertEqual(built.ids, ["p0@m", "p1@m", "p2@m", "p3@m", "p4@m"])
    }

    func testTheListIsTheSameWhileItsRowsAre() {
        let some = rows(3)
        XCTAssertTrue(PluginBrowseList(rows: some) { Text($0.title) } == PluginBrowseList(rows: some) { Text($0.title) })
        XCTAssertFalse(PluginBrowseList(rows: some) { Text($0.title) } == PluginBrowseList(rows: rows(4)) { Text($0.title) })
    }
}
