import AppKit
import XCTest

@testable import Portico

/// v0.36.4: the trace says where a click landed and what holds the keyboard,
/// so a part of the window that stops answering leaves a record.
@MainActor
final class InputTraceTests: XCTestCase {
    private final class Composer: NSTextField {}
    private final class Cover: NSView {}

    private var defaults: UserDefaults!

    private func window() -> (NSWindow, Composer) {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: frame)
        let field = Composer(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        field.stringValue = "Jordan's private words"
        content.addSubview(field)
        window.contentView = content
        addTeardownBlock { window.close() }
        return (window, field)
    }

    private func capture(enabled: Bool, _ body: () throws -> Void) rethrows -> [String] {
        var lines: [String] = []
        let was = ScrollTrace.override
        ScrollTrace.override = enabled
        ScrollTrace.sink = { lines.append($0) }
        defer {
            ScrollTrace.override = was
            ScrollTrace.sink = nil
        }
        try body()
        return lines
    }

    func testAClickLineNamesTheViewHitAndWhatHoldsTheKeyboard() {
        let (window, field) = window()
        window.makeFirstResponder(field)
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 30, y: 30), state: "shown=3")
        XCTAssertTrue(line.hasPrefix("click down "), line)
        XCTAssertTrue(line.contains("x=30 y=30"), line)
        // The field holds the keyboard, so the press lands on its editor, inside it.
        XCTAssertTrue(line.contains("Composer<NSView"), line)
        XCTAssertTrue(line.contains("responder=NSTextView"), line)
        XCTAssertTrue(line.contains("responder="), line)
        XCTAssertTrue(line.contains("sheet=false"), line)
        XCTAssertTrue(line.hasSuffix(" shown=3"), line)
        XCTAssertFalse(line.contains("Jordan"), line)
    }

    func testAClickOnAViewLaidOverAnotherNamesTheOneOnTop() {
        let (window, _) = window()
        let cover = Cover(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(cover)
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 30, y: 30), state: "")
        XCTAssertTrue(line.contains("hit=Cover<NSView"), line)
    }

    private final class Hosting<Content>: NSView {}

    func testAGenericViewIsNamedWithoutWhatItIsGenericOver() {
        let (window, _) = window()
        let host = Hosting<[String: (Int, Double)]>(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(host)
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 30, y: 30), state: "")
        XCTAssertTrue(line.contains("hit=Hosting<NSView<"), line)
        XCTAssertFalse(line.contains("Dictionary"), line)
        XCTAssertEqual(InputTrace.typeName("NSHostingView<ModifiedContent<AnyView, Modifier<Bool>>>"), "NSHostingView")
    }

    func testAClickOutsideEveryViewSaysNothingWasHit() {
        let (window, _) = window()
        window.contentView = nil
        let line = InputTrace.mouseLine(kind: "up", window: window, point: NSPoint(x: 5, y: 5), state: "")
        XCTAssertTrue(line.hasPrefix("click up "), line)
        XCTAssertTrue(line.contains("hit=none"), line)
    }

    func testAKeyLineNamesWhatHoldsTheKeyboardAndNoCharacter() {
        let (window, field) = window()
        window.makeFirstResponder(field)
        let line = InputTrace.keyLine(window: window, state: "shown=3")
        XCTAssertTrue(line.hasPrefix("keydown win="), line)
        XCTAssertTrue(line.contains("responder="), line)
        XCTAssertFalse(line.contains("Jordan"), line)
    }

    func testWithNoWindowTheLineSaysSo() {
        XCTAssertTrue(InputTrace.mouseLine(kind: "down", window: nil, point: .zero, state: "").contains("win=none"))
        XCTAssertTrue(InputTrace.keyLine(window: nil, state: "").contains("win=none"))
    }

    // MARK: - PORT-167: a press that lands on the window's root view

    /// A view that takes no press itself or for what is in it, as a part SwiftUI holds disabled does.
    private final class Through: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    private final class Inner: NSView {}
    private final class Veiled: NSView {}

    /// What the app tells the trace is put back after each test.
    private func traceContext(shown: Int?, model: String = "model=focus:none") {
        let (wasShown, wasModel, wasEnabled) = (InputTrace.shown, InputTrace.model, InputTrace.transcriptEnabled)
        addTeardownBlock { @MainActor in
            InputTrace.shown = wasShown
            InputTrace.model = wasModel
            InputTrace.transcriptEnabled = wasEnabled
        }
        InputTrace.shown = { shown }
        InputTrace.model = { model }
        InputTrace.transcriptEnabled = [:]
    }

    func testAPressOnTheRootViewSaysWhatIsUnderItAndWhetherTheConversationIsEnabled() {
        let (window, _) = window()
        traceContext(shown: 3, model: "model=focus:3,kept:none")
        InputTrace.noteEnabled(chat: 3, false)
        let column = Through(frame: NSRect(x: 100, y: 0, width: 300, height: 300))
        let inner = Inner(frame: NSRect(x: 10, y: 20, width: 200, height: 100))
        column.addSubview(inner)
        let veiled = Veiled(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        veiled.isHidden = true
        veiled.alphaValue = 0.5
        window.contentView?.addSubview(column)
        window.contentView?.addSubview(veiled)
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 150, y: 50), state: "shown=3")
        XCTAssertTrue(line.contains("hit=NSView<"), line)
        XCTAssertTrue(line.contains(" enabled=false "), line)
        // Front to back: the hidden view lies on top, then what is in the column, then the column.
        XCTAssertTrue(
            line.contains(
                " under=Veiled(a=0.50,hid=true,f=0:0:400:300)|Inner(a=1.00,hid=false,f=110:20:200:100)"
                    + "|Through(a=1.00,hid=false,f=100:0:300:300) "),
            line)
        XCTAssertTrue(line.hasSuffix(" model=focus:3,kept:none shown=3"), line)
        XCTAssertFalse(line.contains("Jordan"), line)
    }

    func testAPressOnTheRootViewWithNothingUnderItSaysSoAndAnUnseenConversationIsUnknown() {
        let (window, _) = window()
        traceContext(shown: 3)
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 300, y: 200), state: "")
        XCTAssertTrue(line.contains(" enabled=unknown under=none model=focus:none"), line)
        InputTrace.shown = { nil }
        let none = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 300, y: 200), state: "")
        XCTAssertTrue(none.contains(" enabled=unknown "), none)
    }

    func testAPressThatLandsOnAViewOfItsOwnAddsNothing() {
        let (window, _) = window()
        traceContext(shown: 3)
        InputTrace.noteEnabled(chat: 3, true)
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 30, y: 30), state: "shown=3")
        XCTAssertTrue(line.contains("hit=Composer<NSView"), line)
        for field in ["enabled=", "under=", "model="] { XCTAssertFalse(line.contains(field), line) }
        // A release on the root view adds nothing either: the press's line has it.
        let up = InputTrace.mouseLine(kind: "up", window: window, point: NSPoint(x: 300, y: 200), state: "shown=3")
        for field in ["enabled=", "under=", "model="] { XCTAssertFalse(up.contains(field), up) }
    }

    func testTheViewsUnderAPressAreCappedAndTheRestCounted() {
        let (window, _) = window()
        traceContext(shown: nil)
        for _ in 0..<15 { window.contentView?.addSubview(Through(frame: NSRect(x: 250, y: 150, width: 100, height: 100))) }
        let line = InputTrace.mouseLine(kind: "down", window: window, point: NSPoint(x: 300, y: 200), state: "")
        XCTAssertEqual(line.components(separatedBy: "Through(").count - 1, InputTrace.underCap, line)
        XCTAssertEqual(InputTrace.underCap, 12)
        XCTAssertTrue(line.contains("|+3 "), line)
    }

    func testALayoutLineNamesWhatChangedFromWhatToWhat() {
        let before = InputTrace.Layout(sidebar: true, viewer: false, focused: false, fit: "reading", screen: "1512x982@2+0+0")
        var after = before
        XCTAssertNil(InputTrace.layoutLine(old: before, new: after), "nothing changed: no line")
        after.sidebar = false
        after.viewer = true
        after.focused = true
        XCTAssertEqual(
            InputTrace.layoutLine(old: before, new: after),
            "layout sidebar=true>false viewer=false>true focused=false>true fit=reading screen=1512x982@2+0+0")
        var moved = after
        moved.fit = "canvas"
        moved.screen = "2560x1440@1+1512+0"
        XCTAssertEqual(
            InputTrace.layoutLine(old: after, new: moved),
            "layout sidebar=false viewer=true focused=true fit=reading>canvas screen=1512x982@2+0+0>2560x1440@1+1512+0")
        // The first one has nothing to change from.
        XCTAssertEqual(
            InputTrace.layoutLine(old: nil, new: before),
            "layout sidebar=true viewer=false focused=false fit=reading screen=1512x982@2+0+0")
    }

    func testALayoutChangeIsWrittenOnceAndUntracedNothingIs() {
        let was = InputTrace.layout
        addTeardownBlock { @MainActor in InputTrace.layout = was }
        InputTrace.layout = nil
        let first = capture(enabled: true) {
            InputTrace.noteLayout(sidebar: true, viewer: false, focused: false, fit: "reading")
            InputTrace.noteLayout(sidebar: true, viewer: false, focused: false, fit: "reading")
        }
        XCTAssertEqual(first.count, 1, "\(first)")
        XCTAssertTrue(first.first?.contains(" layout sidebar=true viewer=false focused=false fit=reading screen=") ?? false, "\(first)")
        let off = capture(enabled: false) { InputTrace.noteLayout(sidebar: false, viewer: false, focused: false, fit: "reading") }
        XCTAssertEqual(off, [])
        // What changed while nothing was written is still what the next line changes from.
        let next = capture(enabled: true) { InputTrace.noteLayout(sidebar: false, viewer: true, focused: false, fit: "reading") }
        XCTAssertTrue(next.first?.contains(" layout sidebar=false viewer=false>true ") ?? false, "\(next)")
    }

    func testTheModelsPartOfARootPressLineIsNumbersAndFlags() throws {
        let model = try model()
        var line = model.inputTraceModel(callout: "none")
        XCTAssertEqual(
            line,
            "model=focus:none,kept:none,boardFocus:false,spaceViewer:true,drop:false,quickOpen:false,callout:none,app:false,renewing:false")
        model.setViewer(visible: true, for: 3)
        model.toggleFocus(chat: 3)
        model.quickOpenShown = true
        line = model.inputTraceModel(callout: "files")
        XCTAssertTrue(line.contains("focus:3,"), line)
        XCTAssertTrue(line.contains("quickOpen:true,callout:files,"), line)
        XCTAssertFalse(line.contains(" "), line)
        XCTAssertFalse(line.contains("/tmp/demo"), line)
    }

    private func event(_ type: NSEvent.EventType, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 30, y: 30), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    func testTracedAClickIsWrittenAndUntracedNothingIs() throws {
        let (window, _) = window()
        let down = try event(.leftMouseDown, in: window)
        let on = capture(enabled: true) { InputTrace.note(down) }
        XCTAssertEqual(on.count, 1)
        XCTAssertTrue(on.first?.contains("click down ") ?? false, on.first ?? "")
        let off = capture(enabled: false) { InputTrace.note(down) }
        XCTAssertEqual(off, [])
    }

    func testTheTracesClockLineSaysWhenItsTimesCountFrom() {
        XCTAssertEqual(ScrollTrace.clockLine(start: Date(timeIntervalSince1970: 0.75)), "0 clock start=1970-01-01T00:00:00.750Z")
    }

    private func model() throws -> AppModel {
        let suite = "portico-input-trace-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { [defaults] in defaults?.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: Settings(defaults: defaults))
        model.outbound = { _ in }
        model.relistDelay = .zero
        model.setConnection(.connected)
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.36.4", epoch: "e",
            brand: Brand(name: "Acme", agentName: "Agent"), actions: [], roots: [],
            commands: [], capabilities: ["sessions"], presentation: "single", canLog: true)))
        model.apply(.chatList(ChatList(chats: [ChatSummary(
            chat: 3, folder: "/tmp/demo", alias: nil, state: .idle, created: "2026-11-01T09:00:00Z")])))
        model.selected = 3
        model.apply(.chatHistory(ChatHistory(chat: 3, events: [], truncated: false)))
        model.apply(.chatLive(ChatLive(chat: 3)))
        return model
    }

    func testTheModelTracesATurnStartingAndEndingAndTheChatsState() throws {
        let model = try model()
        let lines = capture(enabled: true) {
            model.apply(.chatState(ChatState(chat: 3, state: .working)))
            model.apply(.turnStarted(TurnStarted(chat: 3, turn: 9)))
            model.apply(.turnFinished(TurnFinished(chat: 3, turn: 9, outcome: .done)))
        }
        XCTAssertTrue(lines.contains { $0.hasSuffix(" state chat=3 working\n") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasSuffix(" turn chat=3 started turn=9\n") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasSuffix(" turn chat=3 finished turn=9 outcome=done\n") }, "\(lines)")
    }

    func testTheModelsStateForAClickLineNamesTheChatShownAndItsState() throws {
        let model = try model()
        model.apply(.chatState(ChatState(chat: 3, state: .working)))
        let state = model.inputTraceState
        XCTAssertTrue(state.contains("shown=3"), state)
        XCTAssertTrue(state.contains("state=working"), state)
        XCTAssertTrue(state.contains("board=false"), state)
        XCTAssertFalse(state.contains("/tmp/demo"), state)
    }
}
