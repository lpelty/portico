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
