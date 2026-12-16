import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// v0.33 (PORT-109; Bill's row CE, amended 2026-12-05): a closed sidebar
/// leaves a narrow bar of buttons; nothing opens on hover; History and
/// Files open as callouts beside the bar on a click.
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

    private static func ended(_ chat: Int) -> ChatSummary {
        var summary = ChatSummary(chat: chat, folder: "/tmp/acme", alias: nil, state: .idle, created: created)
        summary.title = "Persona refresh"
        summary.ended = created
        return summary
    }

    private func model(
        chats: [ChatSummary], agentName: String = "Bill", presentation: String = "single",
        capabilities: [String] = ["sessions", "files", "threads.v1", "threads.new.v1", "idle.v1"], settings: Portico.Settings? = nil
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

    func testAMarksTooltipIsItsNameAndWhatItIsAboutAndNothingElse() {
        let model = model(chats: three)
        model.selected = 3
        let marks = model.sidebarBarMarks()
        XCTAssertEqual(marks[2].help, "Thread 2 · Onboarding copy")
        XCTAssertEqual(marks[1].help, "Thread 1 · Notes app login flow")
        XCTAssertEqual(marks[0].help, "Bill (Main) · Mobile login screen")
        // VoiceOver cannot see the corner signs: the state is spoken.
        XCTAssertEqual(marks[2].spoken, "Thread 2, Onboarding copy, needs you")
        XCTAssertEqual(marks[1].spoken, "Thread 1, Notes app login flow, working")
        XCTAssertEqual(marks[0].spoken, "Bill (Main), Mobile login screen")
    }

    func testANewReplyIsToldApartFromIdleWorkingAndNeedsYou() {
        let model = model(chats: [
            Self.main(), Self.thread(4, slot: 1, title: "Notes app login flow"),
            Self.thread(5, slot: 2, title: "Onboarding copy"),
        ])
        model.selected = 3
        XCTAssertEqual(model.sidebarBarMarks().map(\.state), [.idle, .idle, .idle])
        model.newThreadReplies = [4]
        let marks = model.sidebarBarMarks()
        XCTAssertEqual(marks.map(\.state), [.idle, .newReply, .idle])
        XCTAssertEqual(marks[1].spoken, "Thread 1, Notes app login flow, new reply")
        XCTAssertEqual(Set([SidebarBarMark.State.idle, .working, .needsYou, .newReply].map(\.word)).count, 4)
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

    func testAClosedSidebarLeavesTheBarOnceThereIsASession() {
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

    func testFocusClosesTheSidebarAndTheBarStays() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-bar-focus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("spec.md")
        try "# A page".write(to: page, atomically: true, encoding: .utf8)
        let model = model(chats: three)
        model.selected = 3
        model.openArtifact(file: page.path, in: 3)
        XCTAssertFalse(model.sidebarBarShown, "the sidebar is open")
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.layoutFocused)
        XCTAssertTrue(model.sidebarBarShown, "focus closes the sidebar, and a closed sidebar always leaves its bar")
        model.toggleFocus(chat: 3)
        XCTAssertFalse(model.sidebarBarShown, "out of focus the sidebar is back, as it was")
        // Focus belongs to one conversation: a switch from the bar shows the other
        // one's own layout, and this one is in Focus again on return (PORT-111).
        model.toggleFocus(chat: 3)
        model.switchToConversation(slot: 1)
        XCTAssertFalse(model.layoutFocused)
        XCTAssertTrue(model.sidebarVisible, "the sidebar was open before focus, so it is back")
        model.selected = 3
        XCTAssertTrue(model.layoutFocused, "back in the conversation left in Focus")
        XCTAssertTrue(model.sidebarBarShown)
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.sidebarVisible)
        // Closed before focus: the bar before, in and after.
        model.toggleSidebar()
        XCTAssertTrue(model.sidebarBarShown)
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.sidebarBarShown)
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.sidebarBarShown)
    }

    func testTheDividersGripGivesWayOnlyToACalloutThatReachesIt() {
        XCTAssertEqual(SidebarBarPresentation.calloutRight(.files), 375)
        XCTAssertEqual(SidebarBarPresentation.calloutRight(.history), 395)
        XCTAssertFalse(SidebarBarPresentation.calloutCovers(nil, gripLeading: 357), "nothing open")
        XCTAssertTrue(SidebarBarPresentation.calloutCovers(.files, gripLeading: 357), "focus at its narrowest")
        XCTAssertTrue(SidebarBarPresentation.calloutCovers(.history, gripLeading: 385))
        XCTAssertFalse(SidebarBarPresentation.calloutCovers(.files, gripLeading: 385), "Files stops short of it")
        XCTAssertFalse(SidebarBarPresentation.calloutCovers(.history, gripLeading: 1000), "an ordinary layout: the grip stays")
    }

    // MARK: - New thread, History, the callouts

    func testThePlusIsThereWhereTheSidebarHasNewThreadAndGreyAtTheLimit() {
        let one = model(chats: [Self.main(), Self.thread(4, slot: 1, title: "Notes app login flow")])
        XCTAssertTrue(one.sidebarBarShowsNewThread)
        XCTAssertTrue(one.sidebarBarNewThreadEnabled)
        XCTAssertEqual(one.sidebarBarNewThreadHelp, "New thread")

        // Two threads open, which is the most: grey, and the tooltip says why.
        let full = model(chats: three)
        XCTAssertTrue(full.sidebarBarShowsNewThread)
        XCTAssertFalse(full.sidebarBarNewThreadEnabled)
        XCTAssertEqual(full.sidebarBarNewThreadHelp, NewThreadRow.limitSentence(limit: 2))

        let offline = model(chats: [Self.main()])
        offline.setConnection(.disconnected)
        XCTAssertFalse(offline.sidebarBarNewThreadEnabled)

        // A gateway that opens no thread without a proposal: the sidebar has no New thread row, the bar no plus.
        let old = model(chats: [Self.main()], capabilities: ["sessions", "files", "threads.v1"])
        XCTAssertFalse(old.sidebarBarShowsNewThread)
    }

    func testHistoryIsOnTheBarWhereTheSidebarHasItsRow() {
        XCTAssertFalse(model(chats: [Self.main()]).sidebarBarShowsHistory, "no ended session: no History row, no button")
        XCTAssertTrue(model(chats: [Self.main(), Self.ended(1)]).sidebarBarShowsHistory)
        XCTAssertFalse(model(chats: [Self.main(), Self.ended(1)], presentation: "multiple").sidebarBarShowsHistory)
    }

    func testOneCalloutAtATimeAndASecondClickClosesIt() {
        let callouts = SidebarBarCallouts()
        XCTAssertNil(callouts.open)
        callouts.toggle(.files)
        XCTAssertEqual(callouts.open, .files)
        callouts.toggle(.history)
        XCTAssertEqual(callouts.open, .history, "Files closed and History opened")
        callouts.toggle(.history)
        XCTAssertNil(callouts.open, "a second click on its button closes it")
        callouts.toggle(.files)
        callouts.close()
        XCTAssertNil(callouts.open)
    }

    func testTheFilesCalloutFollowsTheWindowsHeight() {
        // The room is the window under its toolbar and the line below it.
        let bar = Theme.toolbarHeight + 1
        XCTAssertGreaterThanOrEqual(SidebarBarPresentation.filesCalloutHeight(room: 900 - bar), 600)
        let short = SidebarBarPresentation.filesCalloutHeight(room: 600 - bar)
        XCTAssertGreaterThan(short, 300)
        XCTAssertLessThanOrEqual(SidebarBarPresentation.filesCalloutTop + short, 600 - bar, "inside a 600-point window")
        XCTAssertEqual(SidebarBarPresentation.filesCalloutHeight(room: 40), 0)
    }

    func testTheHistoryCalloutSitsByItsButtonAndStaysInTheWindow() {
        XCTAssertEqual(SidebarBarPresentation.historyCalloutTop(button: 300, height: 400, room: 847), 284)
        XCTAssertEqual(SidebarBarPresentation.historyCalloutTop(button: 500, height: 400, room: 547), 139, "moved up to fit")
        XCTAssertEqual(SidebarBarPresentation.historyCalloutTop(button: 10, height: 100, room: 547), 8)
    }

    func testABarTooltipGoesBesideItsButtonNeverOverTheBar() {
        let window = CGRect(x: 100, y: 100, width: 1200, height: 800)
        let button = CGRect(x: 108, y: 600, width: 32, height: 32)
        let size = CGSize(width: 180, height: 22)
        let tip = TipPlacement.frame(for: button, size: size, in: window, beside: SidebarBarPresentation.tipGap)
        XCTAssertEqual(tip.minX, button.maxX + 14)
        XCTAssertGreaterThan(tip.minX, window.minX + SidebarBarPresentation.width, "clear of the whole bar")
        XCTAssertEqual(tip.midY, button.midY, "level with its button")
        // By the window's foot it stays inside the window, and still beside the bar.
        let low = TipPlacement.frame(
            for: CGRect(x: 108, y: 102, width: 32, height: 14), size: size, in: window, beside: SidebarBarPresentation.tipGap)
        XCTAssertGreaterThanOrEqual(low.minY, window.minY)
        XCTAssertEqual(low.minX, tip.minX)
        // Every other tip in the app is still under its control.
        let under = TipPlacement.frame(for: button, size: size, in: window)
        XCTAssertLessThan(under.maxY, button.minY)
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


    func testTheBarSitsUnderTheToolbarAndACalloutOpensBesideItAndMovesNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-bar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let suite = "portico-sidebar-bar-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let model = model(
            chats: (three + [Self.ended(1)]).map { var chat = $0; chat.folder = folder.path; return chat }, settings: settings)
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

        let callouts = SidebarBarCallouts()
        let host = NSHostingView(rootView: MainWindow(callouts: callouts)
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
        window.appearance = NSAppearance(named: Self.snapshotsLight ? .aqua : .darkAqua)
        defer { window.close() }
        spin(0.6)
        host.layoutSubtreeIfNeeded()

        // Open: no bar, and the columns as they are today.
        XCTAssertNil(Self.find("sidebar-bar", in: host), "open, the sidebar is today's sidebar")
        let pinnedGrip = try XCTUnwrap(Self.frames(of: DividerGripView.self, in: host).first)

        model.toggleSidebar()
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        let bar = try XCTUnwrap(Self.find("sidebar-bar", in: host))
        let barFrame = bar.convert(bar.bounds, to: nil)
        XCTAssertEqual(barFrame.minX, 0, accuracy: 0.01, "at the window's left edge")
        XCTAssertEqual(barFrame.width, 48, accuracy: 0.01)
        // Window coordinates run up from the bottom: the bar's top is the toolbar's bottom line.
        let top = Theme.toolbarHeight + 1
        XCTAssertEqual(host.bounds.height - barFrame.maxY, top, accuracy: 0.01, "under the toolbar")
        XCTAssertEqual(barFrame.minY, 0, accuracy: 0.01, "down to the window's foot")
        XCTAssertNil(Self.find(SidebarBarClicks.calloutName, in: host), "nothing is open until a click")
        let closedGrip = try XCTUnwrap(Self.frames(of: DividerGripView.self, in: host).first)
        XCTAssertEqual(closedGrip, pinnedGrip, "closing the sidebar widens the chat, not the viewer")
        let before = Self.frames(of: NSScrollView.self, in: host)
        XCTAssertGreaterThanOrEqual(before.count, 2, "the conversation's and the viewer's scroll views are there to compare")
        Self.snapshot(host, to: "sidebar-bar-closed")

        // Files: a tall callout beside the bar, and nothing else moves.
        callouts.toggle(.files)
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        var callout = try XCTUnwrap(Self.find(SidebarBarClicks.calloutName, in: host), "Files opens its callout")
        var frame = callout.convert(callout.bounds, to: nil)
        XCTAssertEqual(frame.minX, 55, accuracy: 0.01, "beside the bar and its line, 6 points off")
        XCTAssertFalse(frame.intersects(barFrame), "a callout never covers the bar")
        XCTAssertEqual(frame.width, 320, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(frame.height, 600, "in a window 900 high")
        XCTAssertEqual(host.bounds.height - frame.maxY, top + 78, accuracy: 0.01)
        XCTAssertEqual(frame.minY, 55, accuracy: 0.01)
        XCTAssertEqual(Self.frames(of: DividerGripView.self, in: host).first, closedGrip, "the viewer did not move by a point")
        let after = Self.frames(of: NSScrollView.self, in: host)
        for scroll in before {
            XCTAssertTrue(after.contains(scroll), "a scroll view of the chat or the viewer moved: \(scroll)")
        }
        XCTAssertGreaterThan(after.count, before.count, "the callout's own list scrolls inside it")
        Self.snapshot(host, to: "sidebar-bar-files")

        // A click: on the bar or the callout it is not outside; anywhere else it is.
        let content = try XCTUnwrap(window.contentView)
        XCTAssertFalse(SidebarBarClicks.isOutside(NSPoint(x: frame.midX, y: frame.midY), bar: bar, in: content))
        XCTAssertFalse(SidebarBarClicks.isOutside(NSPoint(x: 24, y: 300), bar: bar, in: content))
        XCTAssertTrue(SidebarBarClicks.isOutside(NSPoint(x: frame.maxX + 40, y: frame.midY), bar: bar, in: content))
        XCTAssertTrue(SidebarBarClicks.isOutside(NSPoint(x: 24, y: host.bounds.height - 20), bar: bar, in: content), "the toolbar")

        // A window 600 high: it fits inside and still scrolls.
        window.setContentSize(NSSize(width: 1440, height: 600))
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        callout = try XCTUnwrap(Self.find(SidebarBarClicks.calloutName, in: host))
        frame = callout.convert(callout.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
        XCTAssertLessThanOrEqual(frame.maxY, host.bounds.height - top)
        XCTAssertGreaterThan(frame.height, 300)
        XCTAssertNotNil(Self.find("sidebar-bar", in: host))
        window.setContentSize(NSSize(width: 1440, height: 900))
        spin(0.4)

        // History: Files closes, today's History list opens beside the bar.
        callouts.toggle(.history)
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(Self.all(SidebarBarClicks.calloutName, in: host).count, 1, "only one callout is open")
        callout = try XCTUnwrap(Self.find(SidebarBarClicks.calloutName, in: host))
        frame = callout.convert(callout.bounds, to: nil)
        XCTAssertEqual(frame.minX, 55, accuracy: 0.01)
        XCTAssertEqual(frame.width, 340, accuracy: 0.01, "the History list at its own width")
        XCTAssertFalse(frame.intersects(barFrame))
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
        Self.snapshot(host, to: "sidebar-bar-history")

        // Escape that nothing else used closes it; so with the cursor in the composer.
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        spin(0.3)
        XCTAssertNil(callouts.open, "Escape closed History")
        XCTAssertNil(Self.find(SidebarBarClicks.calloutName, in: host))
        callouts.toggle(.files)
        spin(0.4)
        let composer = try XCTUnwrap(Self.views(of: NSTextView.self, in: host).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(composer))
        window.sendEvent(escape)
        spin(0.3)
        XCTAssertNil(callouts.open, "Escape from the composer closed Files")

        // A file chosen closes Files.
        callouts.toggle(.files)
        spin(0.3)
        let other = folder.appendingPathComponent("notes.md")
        try "# Notes".write(to: other, atomically: true, encoding: .utf8)
        model.openArtifact(file: other.path, in: 4)
        spin(0.3)
        XCTAssertNil(callouts.open, "choosing a file closes the callout")

        // Another conversation closes it.
        callouts.toggle(.files)
        spin(0.3)
        model.switchToConversation(slot: 0)
        spin(0.6)
        XCTAssertEqual(model.shownChat, 3)
        XCTAssertNil(callouts.open)
        XCTAssertNotNil(Self.find("sidebar-bar", in: host), "the bar stays")

        // The toolbar's button opens the full sidebar: the callout and the bar go.
        model.switchToConversation(slot: 1)
        spin(0.6)
        callouts.toggle(.history)
        spin(0.4)
        XCTAssertEqual(callouts.open, .history)
        model.toggleSidebar()
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(callouts.open, "opening the sidebar closes the callout")
        XCTAssertNil(Self.find(SidebarBarClicks.calloutName, in: host))
        XCTAssertNil(Self.find("sidebar-bar", in: host))
        XCTAssertEqual(Self.frames(of: DividerGripView.self, in: host).first, pinnedGrip, "open again, exactly as before")

        // Focus closes the sidebar: the bar is there, beside a conversation that keeps focus's width.
        window.setContentSize(NSSize(width: 1200, height: 900))
        model.toggleFocus(chat: 4)
        spin(0.6)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(model.layoutFocused)
        let focusBar = try XCTUnwrap(Self.find("sidebar-bar", in: host), "in focus the bar stays")
        XCTAssertEqual(focusBar.convert(focusBar.bounds, to: nil).width, 48, accuracy: 0.01)
        let focusGrip = try XCTUnwrap(Self.frames(of: DividerGripView.self, in: host).first)
        XCTAssertEqual(focusGrip.midX, 49 + ColumnWidths.focusConversationMinimum, accuracy: 1.5, "the bar, then the conversation at its focus width")
        Self.snapshot(host, to: "sidebar-bar-focus")

        // A callout in focus is wider than the room beside the bar: it lies over the viewer and the grip.
        for kind in [SidebarBarCallouts.Kind.history, .files] {
            callouts.toggle(kind)
            spin(0.5)
            host.layoutSubtreeIfNeeded()
            let panel = try XCTUnwrap(Self.find("sidebar-bar-callout", in: host), "\(kind) opens in focus")
            let frame = panel.convert(panel.bounds, to: nil)
            XCTAssertGreaterThan(frame.maxX, focusGrip.minX, "\(kind) reaches past the divider's grip")
            XCTAssertTrue(Self.frames(of: DividerGripView.self, in: host).isEmpty, "under the \(kind) callout there is no grip to press")
            Self.snapshot(host, to: "sidebar-bar-focus-\(kind)")
            callouts.close()
            spin(0.3)
        }
        XCTAssertEqual(Self.frames(of: DividerGripView.self, in: host).first, focusGrip, "with no callout the grip is back where it was")

        // Out of focus the callouts stop well short of the grip, and it stays while one is open.
        model.toggleFocus(chat: 4)
        if model.sidebarVisible { model.toggleSidebar() }
        spin(0.6)
        callouts.toggle(.history)
        spin(0.5)
        host.layoutSubtreeIfNeeded()
        XCTAssertNotNil(Self.find("sidebar-bar-callout", in: host))
        XCTAssertEqual(Self.frames(of: DividerGripView.self, in: host).count, 1, "the grip stays beside a callout that does not reach it")
        callouts.close()
    }

    private static func all(_ name: String, in view: NSView) -> [NSView] {
        (view.identifier?.rawValue == name ? [view] : []) + view.subviews.flatMap { all(name, in: $0) }
    }

    /// `PORTICO_SNAPSHOT_LIGHT=1`: the pictures in the light appearance.
    private static var snapshotsLight: Bool { ProcessInfo.processInfo.environment["PORTICO_SNAPSHOT_LIGHT"] == "1" }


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
