import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: rows that keep something for themselves. The list builds a row's view when
/// the row comes into view and lets it go when it leaves, so what a view keeps (a tool
/// row's open disclosure, a picture it loaded) must not leave the row at a height its
/// next view does not draw. And the controls on a reply, each row now in a hosted view
/// of its own, still do what they did.
@MainActor
final class TranscriptRowStateTests: TranscriptHostedTestCase {
    /// The row's height on screen, sampled every 30 ms for `seconds`.
    private func heights(of id: String, for seconds: Double) -> [CGFloat] {
        var seen: [CGFloat] = []
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            spin(0.03)
            if let row = frame(id) { seen.append(row.height) }
        }
        return seen
    }

    // MARK: A picture

    /// A message with an image: the row is its placeholder's height until the picture
    /// loads (that change is the content arriving, as on v0.28.2), and from then on it is
    /// the picture's height: off screen, at another width, and each time it comes back
    /// into view, with no return to the placeholder.
    func testAMessageWithAnImageKeepsThePicturesHeightOnceItHasLoaded() throws {
        probe()
        let path = try png(width: 200, height: 100)
        let model = try sample(turns: 93, image: (turn: 40, path: path))
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
        let message = try personMessage(turn: 40, in: model)
        let placeholder = try XCTUnwrap(list.rowHeights[message], "the row measured off screen, its picture not loaded yet")
        model.jumpToMessage(message, chat: 3)
        spin(0.8)
        let loaded = try XCTUnwrap(frame(message), "the message is on screen").height
        XCTAssertNotEqual(loaded, placeholder, "the picture loaded and is not as tall as its placeholder (the change was drawn)")
        XCTAssertEqual(try builtRowMismatches(hosted, "the picture loaded").bad, [])
        // Away, to the end; the row's view goes.
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        XCTAssertNil(frame(message))
        XCTAssertEqual(list.rowHeights[message], loaded, "off screen the row keeps the picture's height")
        // Another width, measured off screen with the picture.
        resize(hosted, from: 737, to: 600)
        settle(hosted)
        resize(hosted, from: 600, to: 737)
        settle(hosted)
        XCTAssertEqual(list.rowHeights[message], loaded, "and at the first width again")
        // Back into view: the picture's height from the first moment, and no other.
        model.jumpToMessage(message, chat: 3)
        let seen = Set(heights(of: message, for: 0.6))
        print("PORT37 image placeholder=\(placeholder) loaded=\(loaded) backInView=\(seen.sorted())")
        XCTAssertEqual(seen, [loaded], "back in view the row is the picture's height throughout")
        XCTAssertEqual(try builtRowMismatches(hosted, "back in view").bad, [])
    }

    // MARK: A tool row's own disclosure

    /// The tool row of `turn` (a turn with one tool call) and the button a client presses to open it.
    private func toolRow(turn: Int, in hosted: Hosted, model: AppModel) throws -> (id: String, button: AnyObject) {
        let id = "tool:tool-\(turn)-0"
        XCTAssertTrue((model.transcripts[3] ?? []).contains { $0.id == id }, "turn \(turn) has a tool row")
        let found = accessibilityElements(hosted).first { $0.role == "AXButton" && $0.label.contains("notes-\(turn)-0.md") }
        return (id, try XCTUnwrap(found, "the tool row's button").element)
    }

    /// A tool row is opened (its disclosure is the view's own state), scrolled far out of
    /// view and back. Its view is a new one when it comes back, folded: the row is at its
    /// folded height from the first moment, with no change after, and the row and its
    /// hosted view are as tall as a fresh measure.
    func testAnOpenedToolRowScrolledAwayComesBackFoldedAtItsFoldedHeight() throws {
        probe()
        let model = try sample(turns: 93)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        // Turn 43: one tool call (a Read), drawn as a single row.
        model.jumpToMessage(try personMessage(turn: 43, in: model), chat: 3)
        spin(0.5)
        let row = try toolRow(turn: 43, in: hosted, model: model)
        let folded = try XCTUnwrap(frame(row.id), "the tool row is on screen").height
        XCTAssertTrue(row.button.accessibilityPerformPress?() ?? false, "the row's button was pressed")
        spin(0.5)
        let open = try XCTUnwrap(frame(row.id)).height
        XCTAssertGreaterThan(open, folded + 10, "the row opened")
        XCTAssertEqual(try builtRowMismatches(hosted, "open").bad.filter { !$0.contains(row.id) }, [], "the rows round it are right")
        XCTAssertEqual(try XCTUnwrap(frame(try personMessage(turn: 43, in: model))).minY, ConversationView.topInset, accuracy: 1, "the message above kept its place")
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
        XCTAssertEqual(list.rowHeights[row.id], folded, "its view gone, the row is measured as a new view draws it: folded")
        model.jumpToMessage(try personMessage(turn: 43, in: model), chat: 3)
        let seen = Set(heights(of: row.id, for: 0.6))
        print("PORT37 tool-row folded=\(folded) open=\(open) backInView=\(seen.sorted())")
        XCTAssertEqual(seen, [folded], "back in view it is folded, at one height throughout")
        XCTAssertEqual(try builtRowMismatches(hosted, "back in view").bad, [])
    }

    // MARK: A reply's own controls

    /// The buttons a client finds after the reply that starts `prefix`, by name.
    private func buttons(after prefix: String, in hosted: Hosted) throws -> [String: AnyObject] {
        let all = accessibilityElements(hosted)
        let reply = try XCTUnwrap(all.firstIndex { $0.role == "AXTextArea" && $0.value.hasPrefix(prefix) }, "the reply \(prefix)")
        var found: [String: AnyObject] = [:]
        for element in all[(reply + 1)...] {
            if element.role == "AXTextArea" || element.role == "AXGroup" || element.role == "AXScrollBar" { break }
            if element.role == "AXButton", found[element.label] == nil { found[element.label] = element.element }
        }
        return found
    }

    /// The reply of `turn`: its id as the reader knows it, and its text.
    private func replyItem(turn: Int, in model: AppModel) throws -> (key: String, text: String) {
        try XCTUnwrap((model.transcripts[3] ?? []).compactMap { item -> (String, String)? in
            if case .assistantText(let id, let text, _) = item, text.hasPrefix("Answer \(turn).") { return (id, text) }
            return nil
        }.first, "the reply of turn \(turn)")
    }

    /// A reply's controls (Read aloud, Copy) are drawn while the pointer is over the reply
    /// or the reply is being read, and a test cannot put the pointer there. So the reply
    /// is set reading through the conversation's reader, as its button would: the row, in
    /// a hosted view of its own, shows its controls (it is given the same reader), and the
    /// button, pressed, stops the reading (it toggles that reader).
    func testAReplysReadAloudButtonTogglesTheConversationsReader() throws {
        probe()
        let model = try sample(turns: 31)
        let speaker = FakeSynthesizer()
        // Read aloud is offered when the deployment has it and the person's setting is on.
        let settings = Settings(defaults: defaults)
        settings.deploymentReadAloud = true
        settings.readAloudEnabled = true
        XCTAssertTrue(settings.readAloudShown, "read aloud is offered")
        let reader = ReadAloud(settings: settings, synthesizer: speaker)
        let hosted = try host(model, width: 737, settings: settings, reader: reader)
        defer { hosted.close() }
        settle(hosted)
        XCTAssertNil(try buttons(after: "Answer 31.", in: hosted)["Copy"], "no controls drawn before")
        let reply = try replyItem(turn: 31, in: model)
        reader.read(reply.text, key: reply.key)
        spin(0.3)
        XCTAssertTrue(reader.isReading(reply.key))
        XCTAssertTrue(speaker.spoken.first?.text.hasPrefix("Answer 31.") ?? false, "the speaker was handed the reply")
        let found = try buttons(after: "Answer 31.", in: hosted)
        XCTAssertNotNil(found["Copy"], "the row shows its controls while it is read: \(found.keys.sorted())")
        let button = try XCTUnwrap(found["Stop reading"], "the reply's read-aloud button says Stop reading, among \(found.keys.sorted())")
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        spin(0.2)
        XCTAssertFalse(reader.isReading(reply.key), "pressed, the row's button stopped the conversation's reader")
        XCTAssertGreaterThanOrEqual(speaker.stops, 1)
    }

    /// The reply's Copy button puts the reply on the pasteboard. The person's own
    /// pasteboard is put back as it was.
    func testAReplysCopyButtonCopiesThatReply() throws {
        probe()
        let model = try sample(turns: 31)
        let speaker = FakeSynthesizer()
        let reader = ReadAloud(settings: Settings(defaults: defaults), synthesizer: speaker)
        let hosted = try host(model, width: 737, reader: reader)
        defer { hosted.close() }
        settle(hosted)
        let reply = try replyItem(turn: 31, in: model)
        reader.read(reply.text, key: reply.key)  // the reply's controls are drawn while it is read
        spin(0.3)
        defer { reader.stop() }
        let found = try buttons(after: "Answer 31.", in: hosted)
        let button = try XCTUnwrap(found["Copy"], "the reply's Copy button, among \(found.keys.sorted())")
        let board = NSPasteboard.general
        let kept: [[(NSPasteboard.PasteboardType, Data)]] = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        defer {
            board.clearContents()
            let items = kept.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { board.writeObjects(items) }
        }
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        spin(0.2)
        XCTAssertEqual(board.string(forType: .string), reply.text, "the reply, as Markdown")
    }
}
