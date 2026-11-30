import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: selecting text in a reply works on the list as it does on v0.28.2 (the same
/// test passes there). The window here is not key (the test process is not the active
/// app), so the key Command-C is not pressed: what is run is the drag that selects, which
/// view the click reaches, and the copy command on that view, which is what Command-C
/// sends to the text view with the focus. (A reply's Copy and Read aloud buttons are
/// `TranscriptRowStateTests`'.)
@MainActor
final class TranscriptSelectionTests: TranscriptHostedTestCase {
    /// The replies wholly in view, top first.
    private static func wholeReplies(in scroll: NSScrollView) -> [NSTextView] {
        guard let document = scroll.documentView else { return [] }
        let visible = scroll.contentView.bounds
        var found: [(NSTextView, CGFloat)] = []
        func walk(_ view: NSView) {
            if let text = view as? NSTextView, !text.isHiddenOrHasHiddenAncestor, text.string.hasPrefix("Answer") {
                let frame = text.convert(text.bounds, to: document)
                if frame.minY >= visible.minY, frame.maxY <= visible.maxY { found.append((text, frame.minY)) }
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(document)
        return found.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private static func mouse(_ type: NSEvent.EventType, _ point: NSPoint, _ window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// A press at `from`, a drag to `to`, a release. The press goes to the view the
    /// window's own hit test finds there; the drag and the release wait in the queue for
    /// the text view's own tracking loop. The app's click monitor
    /// (`SelectableTextView.deselect`) is called as the monitor calls it.
    @discardableResult
    private func dragMouse(in window: NSWindow, from: NSPoint, to: NSPoint) -> NSView? {
        let app = NSApplication.shared
        guard let content = window.contentView else { return nil }
        let hit = content.hitTest(content.superview?.convert(from, from: nil) ?? from)
        SelectableTextView.deselect(in: window, except: hit)
        for step in 1...6 {
            let t = CGFloat(step) / 6
            let point = NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            app.postEvent(Self.mouse(.leftMouseDragged, point, window), atStart: false)
        }
        app.postEvent(Self.mouse(.leftMouseUp, to, window), atStart: false)
        hit?.mouseDown(with: Self.mouse(.leftMouseDown, from, window))
        spin(0.1)
        return hit
    }

    /// A point in a text view (from its top left), in the window's coordinates.
    private static func point(_ text: NSTextView, x: CGFloat, y: CGFloat) -> NSPoint {
        text.convert(NSPoint(x: x, y: text.isFlipped ? y : text.bounds.height - y), to: nil)
    }

    func testADragInsideAReplySelectsItsTextAndAClickInAnotherReplyClearsIt() throws {
        let model = try sample(turns: 30)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted, quiet: 0.5)
        let clip = hosted.scroll.contentView
        var views: [NSTextView] = []
        for _ in 0..<20 {
            views = Self.wholeReplies(in: hosted.scroll)
            if views.count >= 2, views[0].bounds.height > 40 { break }
            personScroll(hosted, to: max(0, clip.bounds.origin.y - 150))
            spin(0.3)
        }
        guard views.count >= 2 else { return XCTFail("two replies wholly in view") }
        let a = views[0], b = views[1]

        let hit = dragMouse(in: hosted.window, from: Self.point(a, x: 6, y: 10), to: Self.point(a, x: 220, y: 10))
        XCTAssertTrue(hit === a, "the click reaches the reply's own text view, not \(hit.map { String(describing: type(of: $0)) } ?? "nothing")")
        let selected = a.selectedRange()
        let text = (a.string as NSString).substring(with: selected)
        XCTAssertGreaterThan(selected.length, 10, "a drag inside a reply selects text")
        XCTAssertTrue(a.string.contains(text), "text of the reply: \(text.debugDescription)")
        XCTAssertTrue(a.isSelectable)
        XCTAssertFalse(a.isEditable)

        // The copy command, which Command-C sends to the text view with the focus, puts
        // the selection on the pasteboard. (The person's pasteboard is put back.)
        let board = NSPasteboard.general
        let kept: [[(NSPasteboard.PasteboardType, Data)]] = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        a.copy(nil)
        let copied = board.string(forType: .string)
        board.clearContents()
        let items = kept.map { pairs -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in pairs { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
        XCTAssertEqual(copied, text, "the copy command on the reply takes its selection")

        // From one reply into the next: the selection stays in the first, as on v0.28.2.
        dragMouse(in: hosted.window, from: Self.point(a, x: 6, y: 10), to: Self.point(b, x: 120, y: 10))
        XCTAssertGreaterThan(a.selectedRange().length, 0)
        XCTAssertEqual(b.selectedRange().length, 0, "a selection does not run from one reply into the next")

        // A click in another reply clears the first one's selection.
        dragMouse(in: hosted.window, from: Self.point(a, x: 6, y: 10), to: Self.point(a, x: 220, y: 10))
        XCTAssertGreaterThan(a.selectedRange().length, 0)
        let at = Self.point(b, x: 8, y: 10)
        dragMouse(in: hosted.window, from: at, to: at)
        XCTAssertEqual(a.selectedRange().length, 0, "a click elsewhere clears it")
        print("PORT37 selection selected=\(selected.length) text=\(text.prefix(30).debugDescription) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil")")
    }

    /// A selection holds while the conversation changes round it: a reply streams in at
    /// the end, and tool rows fold into a run (rows are taken out and put in).
    func testASelectionHoldsWhileTheConversationChangesRoundIt() throws {
        let model = try sample(turns: 30)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted, quiet: 0.5)
        let clip = hosted.scroll.contentView
        var views: [NSTextView] = []
        for _ in 0..<20 {
            views = Self.wholeReplies(in: hosted.scroll)
            if views.count >= 1, views[0].bounds.height > 40 { break }
            personScroll(hosted, to: max(0, clip.bounds.origin.y - 150))
            spin(0.3)
        }
        let a = try XCTUnwrap(views.first, "a reply wholly in view")
        dragMouse(in: hosted.window, from: Self.point(a, x: 6, y: 10), to: Self.point(a, x: 220, y: 10))
        let selected = a.selectedRange()
        XCTAssertGreaterThan(selected.length, 10)
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.turnStarted(TurnStarted(chat: 3, turn: 31, seq: next())))
        model.apply(.userText(UserText(chat: 3, turn: 31, text: "Question 31 from Jordan", seq: next())))
        for tool in 0..<4 {
            model.apply(.toolStarted(ToolStarted(
                chat: 3, turn: 31, toolUseId: "late-\(tool)", tool: "Read", summary: "/tmp/demo/late-\(tool).md", input: [:], seq: next())))
            model.apply(.toolFinished(ToolFinished(chat: 3, turn: 31, toolUseId: "late-\(tool)", ok: true, summary: "read", seq: next())))
            spin(0.05)
        }
        for step in 1...10 {
            model.apply(.textDelta(TextDelta(chat: 3, turn: 31, text: step == 1 ? "Answer 31. It begins." : " More of it.", seq: next())))
            spin(0.03)
        }
        XCTAssertTrue(TranscriptEntry.entries(model.transcripts[3] ?? []).contains { $0.id == "tool-run:late-0" }, "the tool rows folded into a run")
        XCTAssertFalse(a.isHiddenOrHasHiddenAncestor, "the reply's own view is still the one on screen")
        XCTAssertEqual(a.selectedRange(), selected, "and its selection is what it was")
    }
}
