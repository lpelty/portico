import CoreGraphics
import Foundation
import XCTest

@testable import Portico

/// V2/V3: the viewer's artifacts menu heading and focus — the sidebar
/// hidden, the viewer at about 75 % (conversation at least 320 pt), and
/// the exact previous layout back on the second press. Focus lives in the
/// model only, so a launch never starts focused.
@MainActor
final class ArtifactFocusTests: XCTestCase {

    private func model() throws -> (AppModel, Settings) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "portico-v03-focus-\(UUID().uuidString)"))
        let settings = Settings(defaults: defaults)
        let model = AppModel(settings: settings)
        model.outbound = { _ in }
        return (model, settings)
    }

    func testFocusWidths() {
        XCTAssertEqual(ColumnWidths.focusViewer(window: 1440), 1080, "the conversation keeps a quarter")
        XCTAssertEqual(ColumnWidths.focusViewer(window: 960), 640, "never below 320 for the conversation")
        XCTAssertEqual(ColumnWidths.focusViewer(window: 600), ColumnWidths.viewerMinimum, "the viewer keeps its own minimum")
    }

    /// v0.31 (PORT-102): the focus divider can be dragged; the split is
    /// focus's own, kept between launches, and the other widths stay.
    func testTheFocusSplitCanBeDraggedWithinBothMinimums() throws {
        XCTAssertEqual(ColumnWidths.focusConversation(viewer: 900, window: 1440), 540)
        XCTAssertEqual(ColumnWidths.focusConversation(viewer: 1400, window: 1440), ColumnWidths.focusConversationMinimum)
        XCTAssertEqual(ColumnWidths.focusConversation(viewer: 100, window: 1440), 1440 - ColumnWidths.viewerMinimum)
        XCTAssertEqual(ColumnWidths.focusViewer(window: 1440, conversation: 540), 900)
        XCTAssertEqual(ColumnWidths.focusViewer(window: 700, conversation: 540), ColumnWidths.viewerMinimum,
                       "a window narrower than the remembered split keeps the viewer's minimum")

        let name = "portico-focus-split-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        XCTAssertNil(settings.focusConversationWidth, "unset: the quarter share")
        let reading = settings.readingWidth
        settings.focusConversationWidth = 540
        XCTAssertEqual(Settings(defaults: defaults).focusConversationWidth, 540)
        XCTAssertEqual(settings.readingWidth, reading, "the width out of focus is not touched")
        settings.focusConversationWidth = nil
        XCTAssertNil(Settings(defaults: defaults).focusConversationWidth, "a double-click goes back to the share")
    }

    /// v0.26.5: show-sidebar in focus leaves focus and opens the sidebar in
    /// one step, whether or not the sidebar was open before the focus; out
    /// of focus it is the plain toggle.
    func testShowSidebarInFocusLeavesFocusAndOpensTheSidebar() throws {
        let (model, _) = try model()
        model.selected = 1
        for before in [true, false] {
            model.sidebarVisible = before
            model.toggleFocus(chat: 1)
            XCTAssertTrue(model.isFocused(chat: 1))
            XCTAssertFalse(model.sidebarVisible)
            model.toggleSidebar()
            XCTAssertFalse(model.isFocused(chat: 1), "focus is off")
            XCTAssertTrue(model.sidebarVisible, "the sidebar is open (it was \(before ? "open" : "hidden") before the focus)")
            XCTAssertTrue(model.isViewerShown(for: 1), "the viewer stays up, at its own width")
        }
        model.toggleSidebar()
        XCTAssertFalse(model.sidebarVisible)
        model.toggleSidebar()
        XCTAssertTrue(model.sidebarVisible)
    }

    func testFocusHidesTheSidebarAndPutsEverythingBack() throws {
        let (model, settings) = try model()
        settings.sidebarWidth = 300
        settings.setViewerWidth(500, for: .reading)
        model.selected = 1
        model.sidebarVisible = true

        model.toggleFocus(chat: 1)
        XCTAssertTrue(model.isFocused(chat: 1))
        XCTAssertFalse(model.sidebarVisible)
        XCTAssertTrue(model.isViewerShown(for: 1), "focus opens the viewer")
        XCTAssertEqual(settings.sidebarWidth, 300, "the remembered widths are not touched")
        XCTAssertEqual(settings.viewerWidth(for: .reading), 500)

        model.toggleFocus(chat: 1)
        XCTAssertFalse(model.isFocused(chat: 1))
        XCTAssertTrue(model.sidebarVisible)
        XCTAssertEqual(settings.sidebarWidth, 300)
        XCTAssertEqual(settings.viewerWidth(for: .reading), 500)

        // A sidebar that was hidden before focus stays hidden after it.
        model.sidebarVisible = false
        model.toggleFocus(chat: 1)
        model.toggleFocus(chat: 1)
        XCTAssertFalse(model.sidebarVisible)
    }

    func testCollapsingTheViewerOrShowingAnotherChatEndsFocus() throws {
        let (model, _) = try model()
        model.selected = 1
        model.toggleFocus(chat: 1)
        model.setViewer(visible: false, for: 1)
        XCTAssertNil(model.viewerFocus)
        XCTAssertTrue(model.sidebarVisible)

        model.toggleFocus(chat: 1)
        model.selected = 2
        XCTAssertNil(model.viewerFocus)
        XCTAssertTrue(model.sidebarVisible)
    }

    /// PORT-111: each conversation keeps its own layout across switches.
    func testEachConversationKeepsItsOwnFocusAcrossSwitches() throws {
        let (model, _) = try model()
        model.sidebarVisible = true
        model.selected = 1
        model.toggleFocus(chat: 1)
        model.selected = 2
        XCTAssertNil(model.viewerFocus, "2 was never put in Focus: the ordinary layout")
        XCTAssertTrue(model.sidebarVisible)
        model.selected = 1
        XCTAssertTrue(model.isFocused(chat: 1), "1 is in Focus again")
        XCTAssertFalse(model.sidebarVisible)

        // Two conversations both in Focus: it stays across the switch, either way.
        model.selected = 2
        model.toggleFocus(chat: 2)
        model.selected = 1
        XCTAssertTrue(model.isFocused(chat: 1))
        XCTAssertFalse(model.sidebarVisible, "from Focus to Focus the sidebar never shows")
        model.selected = 2
        XCTAssertTrue(model.isFocused(chat: 2))
        XCTAssertEqual(model.viewerFocus?.sidebarWasVisible, true, "what to put back is from before any Focus")

        // Leaving Focus by hand is for that conversation only, and sticks.
        model.toggleFocus(chat: 2)
        XCTAssertTrue(model.sidebarVisible)
        model.selected = 1
        XCTAssertTrue(model.isFocused(chat: 1))
        model.selected = 2
        XCTAssertNil(model.viewerFocus)
        XCTAssertTrue(model.sidebarVisible)

        // A conversation whose viewer closed while it was away is not in Focus on return.
        model.setViewer(visible: false, for: 1)
        model.selected = 1
        XCTAssertNil(model.viewerFocus)
        XCTAssertTrue(model.keptFocus.isEmpty)

        // The start screen (no conversation selected) is never in Focus; the one left keeps it.
        model.toggleFocus(chat: 1)
        model.selected = nil
        XCTAssertNil(model.viewerFocus)
        XCTAssertTrue(model.sidebarVisible)
        model.selected = 1
        XCTAssertTrue(model.isFocused(chat: 1))
    }

    func testANewModelIsNeverFocused() throws {
        let (model, _) = try model()
        XCTAssertNil(model.viewerFocus)
    }

    func testMadeHereHeading() throws {
        let (model, _) = try model()
        XCTAssertEqual(model.madeHereLabel, "This chat")
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.3.0", epoch: "e",
            brand: Brand(name: "Portico", agentName: "Agent"), actions: [], roots: [], commands: [],
            capabilities: [], presentation: "single")))
        XCTAssertEqual(model.madeHereLabel, "This session")
    }
}
