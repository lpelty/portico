import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// v0.33 (PORT-109; Bill's row CD): a closed sidebar leaves a narrow bar,
/// and resting the pointer on it slides the sidebar out.
@MainActor
final class SidebarBarTests: XCTestCase {
    private static let created = "2026-12-05T12:00:00Z"

    private static func main(_ chat: Int = 3, state: ChatStateWord = .idle) -> ChatSummary {
        var summary = ChatSummary(chat: chat, folder: "/tmp/acme", alias: nil, state: state, created: created)
        summary.title = "Mobile login screen"
        summary.contextPercent = 34
        return summary
    }

    private static func thread(_ chat: Int, slot: Int, title: String? = nil, state: ChatStateWord = .idle) -> ChatSummary {
        var summary = ChatSummary(chat: chat, folder: "/tmp/acme", alias: nil, state: state, created: created)
        summary.title = title
        summary.parent = 3
        summary.contextPercent = slot == 1 ? 7 : 61
        summary.thread = ThreadInfo(label: "Thread \(slot)", slot: slot, parent: 3, brief: "", files: [], openedAt: created)
        return summary
    }

    private func model(
        chats: [ChatSummary], agentName: String = "Bill", presentation: String = "single",
        capabilities: [String] = ["sessions", "files", "threads.v1", "threads.new.v1"], settings: Portico.Settings? = nil
    ) -> AppModel {
        let model = settings.map { AppModel(settings: $0) } ?? AppModel()
        model.outbound = { _ in }
        model.setConnection(.connected)
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.33.0", epoch: "e",
            brand: Brand(name: "Portico", agentName: agentName), actions: [], roots: [], commands: [],
            capabilities: capabilities, presentation: presentation, canLog: true)))
        model.apply(.chatList(ChatList(chats: chats)))
        return model
    }

    private var three: [ChatSummary] {
        [Self.main(), Self.thread(4, slot: 1, title: "Notes app login flow", state: .working),
         Self.thread(5, slot: 2, title: "Onboarding copy", state: .waitingOnYou)]
    }

    // MARK: - the marks

    func testMainShowsTheAgentsInitialAndAThreadItsNumber() {
        let model = model(chats: three)
        model.selected = 4
        let marks = model.sidebarBarMarks()
        XCTAssertEqual(marks.map(\.glyph), ["B", "1", "2"])
        XCTAssertEqual(marks.map(\.slot), [0, 1, 2])
        XCTAssertEqual(marks.map(\.state), [.idle, .working, .needsYou])
        XCTAssertEqual(SidebarBarPresentation.mainGlyph(agentName: "wren"), "W")
        XCTAssertEqual(SidebarBarPresentation.mainGlyph(agentName: "Agent"), "M", "no real name: M for Main")
        XCTAssertEqual(SidebarBarPresentation.mainGlyph(agentName: nil), "M")
    }

    func testExactlyOneMarkIsCurrentAndItIsTheConversationOnScreen() {
        let model = model(chats: three)
        for (shown, expected) in [(3, 3), (4, 4), (5, 5)] {
            model.selected = shown
            let current = model.sidebarBarMarks().filter(\.isCurrent)
            XCTAssertEqual(current.map(\.chat), [expected])
        }
        // Thread 2 needs the person while they are in Thread 1: amber is not "you are here".
        model.selected = 4
        let marks = model.sidebarBarMarks()
        XCTAssertEqual(marks.first { $0.chat == 5 }?.state, .needsYou)
        XCTAssertEqual(marks.first { $0.chat == 5 }?.isCurrent, false)
        XCTAssertEqual(model.sidebarBarContextChat, 4)
        XCTAssertEqual(model.contextPercent(for: 4), 7)
    }

    func testAMarksHoverLineAndSpokenName() {
        let model = model(chats: three)
        model.selected = 3
        let marks = model.sidebarBarMarks()
        XCTAssertEqual(marks[2].help, "Thread 2 · Onboarding copy · needs you · context 61%")
        XCTAssertEqual(marks[2].spoken, "Thread 2, Onboarding copy, needs you")
        XCTAssertEqual(marks[1].help, "Thread 1 · Notes app login flow · working · context 7%")
        XCTAssertEqual(marks[0].help, "Bill (Main) · Mobile login screen · idle · context 34%")
        XCTAssertEqual(marks[0].spoken, "Bill (Main), Mobile login screen")
    }

    func testOneSessionWithoutThreadsIsOneMark() {
        let model = model(chats: [Self.main()], capabilities: ["sessions", "files"])
        XCTAssertEqual(model.sidebarBarMarks().map(\.glyph), ["B"])
        XCTAssertEqual(model.sidebarBarMarks().map(\.isCurrent), [true])
    }

    func testAGatewayThatListsManyChatsHasNoMarks() {
        let model = model(chats: [Self.main()], presentation: "multiple")
        XCTAssertEqual(model.sidebarBarMarks(), [])
    }

    func testTheMeterKeepsAVisibleFillWhenNearlyEmpty() {
        XCTAssertEqual(SidebarBarPresentation.meterFill(percent: 0), 4)
        XCTAssertEqual(SidebarBarPresentation.meterFill(percent: 3), 4)
        XCTAssertEqual(SidebarBarPresentation.meterFill(percent: 5), 4)
        XCTAssertEqual(SidebarBarPresentation.meterFill(percent: 50), 28)
        XCTAssertEqual(SidebarBarPresentation.meterFill(percent: 100), 56)
        XCTAssertEqual(SidebarBarPresentation.meterFill(percent: 140), 56)
    }

    // MARK: - when the bar is drawn

    func testClosedMeansTheBarAndFocusHidesIt() {
        let model = model(chats: three)
        model.selected = 3
        XCTAssertFalse(model.sidebarBarShown, "the sidebar is open")
        model.toggleSidebar()
        XCTAssertTrue(model.sidebarBarShown)
        XCTAssertFalse(model.sidebarShown)
        model.toggleSidebar()
        XCTAssertFalse(model.sidebarBarShown, "pinned: today's open sidebar")

        let empty = self.model(chats: [])
        empty.sidebarVisible = false
        XCTAssertFalse(empty.sidebarBarShown, "before the first session there is nothing for a bar to show")
    }

    func testFocusHidesTheBarAsItHidesTheSidebar() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-bar-focus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("spec.md")
        try "# A page".write(to: page, atomically: true, encoding: .utf8)
        let model = model(chats: three)
        model.selected = 3
        model.toggleSidebar()
        model.openArtifact(file: page.path, in: 3)
        XCTAssertTrue(model.sidebarBarShown, "closed, with the viewer up")
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.layoutFocused)
        XCTAssertFalse(model.sidebarBarShown, "focus is the conversation and the viewer alone")
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.sidebarBarShown, "out of focus the closed sidebar's bar is back")
    }

    // MARK: - the hover

    /// Timers the test steps by hand.
    private final class Clock {
        var now: TimeInterval = 0
        private var waiting: [(at: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
        private var nextId = 0

        @MainActor
        func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> SidebarSlideOut.Cancel {
            nextId += 1
            let id = nextId
            waiting.append((now + delay, id, work))
            return { [weak self] in self?.waiting.removeAll { $0.id == id } }
        }

        @MainActor
        func advance(_ seconds: TimeInterval) {
            now += seconds
            while let next = waiting.filter({ $0.at <= now + 0.0001 }).min(by: { $0.at < $1.at }) {
                waiting.removeAll { $0.id == next.id }
                next.work()
            }
        }
    }

    private func slideOut() -> (SidebarSlideOut, Clock) {
        let clock = Clock()
        return (SidebarSlideOut(schedule: { clock.schedule($0, $1) }), clock)
    }

    func testCrossingTheBarDoesNotOpenItAndRestingDoes() {
        let (slide, clock) = slideOut()
        slide.pointer(overBar: true)
        clock.advance(0.1)
        slide.pointer(overBar: false)
        clock.advance(1)
        XCTAssertFalse(slide.shown, "the pointer crossed the bar on its way elsewhere")

        slide.pointer(overBar: true)
        clock.advance(0.14)
        XCTAssertFalse(slide.shown)
        clock.advance(0.02)
        XCTAssertTrue(slide.shown, "rested about 150 ms")
    }

    func testItClosesAShortWaitAfterThePointerLeavesAndComingBackKeepsIt() {
        let (slide, clock) = slideOut()
        slide.pointer(overBar: true)
        clock.advance(0.2)
        // The slide-out lies over the bar: the pointer is on it now.
        slide.pointer(overPanel: true)
        slide.pointer(overBar: false)
        clock.advance(5)
        XCTAssertTrue(slide.shown, "it stays while the pointer is on it")

        slide.pointer(overPanel: false)
        clock.advance(0.2)
        XCTAssertTrue(slide.shown, "not instantly")
        slide.pointer(overPanel: true)
        clock.advance(1)
        XCTAssertTrue(slide.shown, "the pointer came back in time")

        slide.pointer(overPanel: false)
        clock.advance(0.29)
        XCTAssertTrue(slide.shown)
        clock.advance(0.02)
        XCTAssertFalse(slide.shown, "about 300 ms after the pointer left, not a second")
    }

    func testTheWayToTheSidebarButtonDoesNotCloseIt() {
        let (slide, clock) = slideOut()
        slide.pointer(overBar: true)
        clock.advance(0.2)
        slide.pointer(overPanel: true)
        slide.pointer(overBar: false)
        // Up from the slide-out into the toolbar's left end.
        slide.pointer(overToolbar: true)
        slide.pointer(overPanel: false)
        clock.advance(5)
        XCTAssertTrue(slide.shown)
        slide.pointer(overToolbar: false)
        clock.advance(0.31)
        XCTAssertFalse(slide.shown)

        // The toolbar alone never opens it.
        slide.pointer(overToolbar: true)
        clock.advance(5)
        XCTAssertFalse(slide.shown)
    }

    func testAClickOnAMarkSwitchesWithoutOpeningIt() {
        let (slide, clock) = slideOut()
        slide.pointer(overBar: true)
        clock.advance(0.1)
        slide.markClicked()
        clock.advance(5)
        XCTAssertFalse(slide.shown, "the pointer that clicked is still on the bar")
        slide.pointer(overBar: false)
        slide.pointer(overBar: true)
        clock.advance(0.2)
        XCTAssertTrue(slide.shown, "left and came back: the hover opens it again")
    }

    func testTheLowerMarkOpensItAtOnceAndItStaysUntilThePointerHasBeenOnItAndLeft() {
        let (slide, clock) = slideOut()
        // By a key: the pointer is nowhere near.
        slide.open()
        XCTAssertTrue(slide.shown)
        clock.advance(10)
        XCTAssertTrue(slide.shown, "no pointer has left it")
        slide.pointer(overPanel: true)
        slide.pointer(overPanel: false)
        clock.advance(0.31)
        XCTAssertFalse(slide.shown)
    }

    func testCloseIsAtOnceAndTheHoverDoesNotReopenItUnderAPointerStillOnTheBar() {
        let (slide, clock) = slideOut()
        slide.pointer(overBar: true)
        clock.advance(0.2)
        XCTAssertTrue(slide.shown)
        slide.close()
        XCTAssertFalse(slide.shown, "Escape, or a conversation chosen")
        clock.advance(5)
        XCTAssertFalse(slide.shown)

        // The slide-out covered the bar, so its hover had ended; the pointer is really still there.
        slide.pointer(overBar: false)
        slide.pointer(overBar: true)
        clock.advance(0.2)
        XCTAssertTrue(slide.shown)
        slide.pointer(overPanel: true)
        slide.pointer(overBar: false)
        slide.pointerIsOverBar = { true }
        slide.close()
        slide.pointer(overPanel: false)
        slide.pointer(overBar: true)
        clock.advance(5)
        XCTAssertFalse(slide.shown, "a row chosen over the bar's place does not bring it straight back")
    }

    func testATimedCloseWaitsWhileAStillPointerIsReallyOnIt() {
        let (slide, clock) = slideOut()
        var onPanel = true
        slide.pointerIsOverPanel = { onPanel }
        slide.pointer(overBar: true)
        clock.advance(0.2)
        // The slide-out covered the bar and the pointer has not moved: no hover says it is on the slide-out.
        slide.pointer(overBar: false)
        clock.advance(3)
        XCTAssertTrue(slide.shown, "it does not close under a pointer resting on it")
        onPanel = false
        clock.advance(0.31)
        XCTAssertFalse(slide.shown)
    }

    func testATimedCloseWaitsWhileAMenuOfItsIsUp() {
        let (slide, clock) = slideOut()
        var menuUp = true
        slide.holdsOpen = { menuUp }
        slide.pointer(overBar: true)
        clock.advance(0.2)
        slide.pointer(overBar: false)
        clock.advance(2)
        XCTAssertTrue(slide.shown)
        menuUp = false
        clock.advance(0.31)
        XCTAssertFalse(slide.shown)
    }

    func testAClickElsewhereIsOutsideTheSlideOutAndTheToolbar() {
        XCTAssertTrue(SlideOutEvents.isElsewhere(x: 400, fromTop: 300), "the chat beside it")
        XCTAssertFalse(SlideOutEvents.isElsewhere(x: 200, fromTop: 300), "on the slide-out")
        XCTAssertFalse(SlideOutEvents.isElsewhere(x: 90, fromTop: 26), "the sidebar button pins; it does not dismiss")
        XCTAssertFalse(SlideOutEvents.isElsewhere(x: 900, fromTop: 26), "the toolbar")
    }

    // MARK: - in the real window

    private static func find(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == name { return view }
        for sub in view.subviews { if let found = find(name, in: sub) { return found } }
        return nil
    }

    private static func views<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(of: type, in: $0) }
    }

    private static func frames<T: NSView>(of type: T.Type, in view: NSView) -> [NSRect] {
        var found: [NSRect] = (view as? T).map { [$0.convert($0.bounds, to: nil)] } ?? []
        for sub in view.subviews { found += frames(of: type, in: sub) }
        return found
    }

    private func spin(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testTheBarSitsUnderTheToolbarAndTheSlideOutMovesNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-bar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let suite = "portico-sidebar-bar-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let model = model(chats: three.map { var chat = $0; chat.folder = folder.path; return chat }, settings: settings)
        model.relistDelay = .zero
        model.selected = 4
        model.apply(.chatHistory(ChatHistory(chat: 4, events: [
            .userText(UserText(chat: 4, turn: 1, text: "A question from Jordan.")),
            .textDelta(TextDelta(chat: 4, turn: 1, text: String(repeating: "Priya replied at length. ", count: 30))),
            .turnFinished(TurnFinished(chat: 4, turn: 1, outcome: .done)),
        ], truncated: false)))
        model.apply(.chatLive(ChatLive(chat: 4)))
        let page = folder.appendingPathComponent("spec.md")
        try "# Saved trails\n\nA page.".write(to: page, atomically: true, encoding: .utf8)
        model.openArtifact(file: page.path, in: 4)

        let slide = SidebarSlideOut()
        let host = NSHostingView(rootView: MainWindow(slideOut: slide)
            .environmentObject(model)
            .environmentObject(settings)
            .environmentObject(GatewaySupervisor(stateDir: folder.appendingPathComponent("state")))
            .environmentObject(ReadAloud(settings: settings))
            .environmentObject(Dictation(settings: settings)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        spin(0.6)
        host.layoutSubtreeIfNeeded()

        // Open: no bar, and the columns as they are today.
        XCTAssertNil(Self.find("sidebar-bar", in: host), "pinned, the sidebar is today's open sidebar")
        let pinnedGrip = try XCTUnwrap(Self.frames(of: DividerGripView.self, in: host).first)

        model.toggleSidebar()
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        let bar = try XCTUnwrap(Self.find("sidebar-bar", in: host))
        let barFrame = bar.convert(bar.bounds, to: nil)
        XCTAssertEqual(barFrame.minX, 0, accuracy: 0.01, "at the window's left edge")
        XCTAssertEqual(barFrame.width, 48, accuracy: 0.01)
        // Window coordinates run up from the bottom: the bar's top is the toolbar's bottom line.
        XCTAssertEqual(host.bounds.height - barFrame.maxY, Theme.toolbarHeight + 1, accuracy: 0.01, "under the toolbar")
        XCTAssertEqual(barFrame.minY, 0, accuracy: 0.01, "down to the window's foot")
        XCTAssertNil(Self.find("sidebar-slide-out", in: host))
        let closedGrip = try XCTUnwrap(Self.frames(of: DividerGripView.self, in: host).first)
        XCTAssertEqual(closedGrip, pinnedGrip, "closing the sidebar widens the chat, not the viewer")
        let before = Self.frames(of: NSScrollView.self, in: host)
        XCTAssertGreaterThanOrEqual(before.count, 2, "the conversation's and the viewer's scroll views are there to compare")
        Self.snapshot(host, to: "sidebar-bar-closed")

        // The lower section's mark: the slide-out, over the chat, and nothing else moves.
        slide.open()
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        let panel = try XCTUnwrap(Self.find("sidebar-slide-out", in: host), "the Files mark opens the slide-out")
        let panelFrame = panel.convert(panel.bounds, to: nil)
        XCTAssertEqual(panelFrame.minX, 0, accuracy: 0.01)
        XCTAssertEqual(panelFrame.width, 260, accuracy: 0.01)
        XCTAssertEqual(host.bounds.height - panelFrame.maxY, Theme.toolbarHeight + 1, accuracy: 0.01, "its top meets the toolbar's bottom")
        XCTAssertEqual(Self.frames(of: DividerGripView.self, in: host).first, closedGrip, "the viewer did not move by a point")
        let after = Self.frames(of: NSScrollView.self, in: host)
        for frame in before {
            XCTAssertTrue(after.contains(frame), "a scroll view of the chat or the viewer moved: \(frame)")
        }
        Self.snapshot(host, to: "sidebar-bar-slide-out")

        // Choosing a conversation there switches and the slide-out is gone.
        model.switchToConversation(slot: 0)
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.shownChat, 3)
        XCTAssertNil(Self.find("sidebar-slide-out", in: host))
        XCTAssertNotNil(Self.find("sidebar-bar", in: host))

        // Escape that nothing else used closes it.
        slide.open()
        spin(0.4)
        XCTAssertTrue(slide.shown)
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        spin(0.2)
        XCTAssertFalse(slide.shown, "Escape closed the slide-out")

        // The same with the cursor in the composer and a word half typed: the text view passes Escape on.
        let composer = try XCTUnwrap(Self.views(of: NSTextView.self, in: host).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(composer))
        composer.insertText("A questio", replacementRange: composer.selectedRange())
        slide.open()
        spin(0.4)
        XCTAssertTrue(slide.shown)
        XCTAssertTrue(window.firstResponder === composer, "the cursor is still in the composer")
        window.sendEvent(escape)
        spin(0.2)
        XCTAssertFalse(slide.shown, "Escape from the composer closed the slide-out")

        // Pinned while it is out: the slide-out is gone at once, and the bar with it.
        slide.open()
        spin(0.4)
        XCTAssertTrue(slide.shown)
        model.toggleSidebar()
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(slide.shown, "pinning closes the slide-out")
        XCTAssertNil(Self.find("sidebar-slide-out", in: host))
        XCTAssertNil(Self.find("sidebar-bar", in: host))
    }

    /// A picture of the window, for a look beside Bill's screens (kept only
    /// when `PORTICO_SNAPSHOT_DIR` names a folder).
    private static func snapshot(_ view: NSView, to name: String) {
        guard let folder = ProcessInfo.processInfo.environment["PORTICO_SNAPSHOT_DIR"],
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
