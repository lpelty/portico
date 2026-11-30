import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: the list builds a row's view when the row comes into view and lets it go
/// when it leaves, so what the row draws must not rest on what a view kept: a tool row's
/// opened state is kept for the conversation, and a picture's size is read from its file
/// before it loads. And the controls on a reply, each row now in a hosted view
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

    /// A message with an image has one height: measured off screen with nothing loaded,
    /// from the first moment it is shown, once its picture has loaded, off screen again,
    /// at another width and back, and back in view. The thumbnail takes its size from the
    /// file's header (200 x 100 lays out 160 x 100), so the load changes nothing.
    func testAMessageWithAnImageIsTheSameHeightBeforeItsPictureLoadsAndAfter() throws {
        probe()
        let path = try png(width: 200, height: 100)
        let model = try sample(turns: 93, image: (turn: 40, path: path))
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
        let message = try personMessage(turn: 40, in: model)
        XCTAssertFalse(try drawsThePicture(hosted), "the picture is off screen, never loaded by a view")
        let offScreen = try XCTUnwrap(list.rowHeights[message], "the row measured off screen, its picture not loaded yet")
        model.jumpToMessage(message, chat: 3)
        let shown = heights(of: message, for: 0.8)
        XCTAssertFalse(shown.isEmpty, "the message is on screen")
        XCTAssertTrue(try drawsThePicture(hosted), "the picture loaded and is drawn")
        XCTAssertEqual(Set(shown), [offScreen], "from its first showing through the load the row is the height measured off screen")
        XCTAssertEqual(list.rowHeights[message], offScreen)
        XCTAssertEqual(try builtRowMismatches(hosted, "the picture loaded").bad, [])
        // Away, to the end; the row's view goes.
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        XCTAssertNil(frame(message))
        XCTAssertEqual(list.rowHeights[message], offScreen, "off screen again the row keeps its height")
        // Another width, measured off screen, and back.
        resize(hosted, from: 737, to: 600)
        settle(hosted)
        resize(hosted, from: 600, to: 737)
        settle(hosted)
        XCTAssertEqual(list.rowHeights[message], offScreen, "and at the first width again")
        model.jumpToMessage(message, chat: 3)
        let seen = Set(heights(of: message, for: 0.6))
        print("PORT37 image offScreen=\(offScreen) firstShown=\(Set(shown).sorted()) backInView=\(seen.sorted())")
        XCTAssertEqual(seen, [offScreen], "back in view the row is the same height throughout")
        XCTAssertEqual(try builtRowMismatches(hosted, "back in view").bad, [])
    }

    /// The thumbnail's size comes from the file's header: a picture half as tall makes
    /// its message that much shorter before anything has loaded.
    func testAnImagesPlaceholderTakesThePicturesSizeFromTheFilesHeader() throws {
        func offScreenHeight(pictureHeight: Int) throws -> CGFloat {
            let path = try png(width: 200, height: pictureHeight)
            let model = try sample(turns: 93, image: (turn: 40, path: path))
            let hosted = try host(model, width: 737)
            defer { hosted.close() }
            settle(hosted)
            let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
            return try XCTUnwrap(list.rowHeights[try personMessage(turn: 40, in: model)])
        }
        let tall = try offScreenHeight(pictureHeight: 100)
        let short = try offScreenHeight(pictureHeight: 50)
        let capped = try offScreenHeight(pictureHeight: 400)
        XCTAssertEqual(tall - short, 50, "the placeholder is as tall as the picture")
        XCTAssertEqual(capped - tall, AttachmentThumbnail.bubbleMaxHeight - 100, "and no taller than a thumbnail may be")
    }

    /// A file whose header cannot be read has no size before it loads: its thumbnail is
    /// the fixed placeholder, as before v0.29.
    func testAFileWhoseHeaderCannotBeReadHasNoSizeBeforeItLoads() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("portico-transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("broken.png")
        try Data("not a picture".utf8).write(to: broken)
        XCTAssertNil(AttachmentImageCache.shared.headerSize(path: broken.path))
        XCTAssertNil(AttachmentImageCache.shared.headerSize(path: folder.appendingPathComponent("gone.png").path))
        let good = try png(width: 200, height: 100)
        XCTAssertEqual(AttachmentImageCache.shared.headerSize(path: good), CGSize(width: 200, height: 100))
        XCTAssertEqual(AttachmentThumbnail.bubbleBox(for: CGSize(width: 200, height: 100)), CGSize(width: 160, height: 100))
        XCTAssertEqual(AttachmentThumbnail.bubbleBox(for: CGSize(width: 2000, height: 1000)), CGSize(width: 160, height: 120))
    }

    // MARK: A tool row's own disclosure

    /// The tool row of `turn` (a turn with one tool call) and the button a client presses to open it.
    private func toolRow(turn: Int, in hosted: Hosted, model: AppModel) throws -> (id: String, button: AnyObject) {
        let id = "tool:tool-\(turn)-0"
        XCTAssertTrue((model.transcripts[3] ?? []).contains { $0.id == id }, "turn \(turn) has a tool row")
        let found = accessibilityElements(hosted).first { $0.role == "AXButton" && $0.label.contains("notes-\(turn)-0.md") }
        return (id, try XCTUnwrap(found, "the tool row's button").element)
    }

    /// A tool row the person opened stays open for the conversation while the app runs,
    /// as an opened run of tool rows does. Opened, scrolled far out of view and back: its
    /// view is a new one when it comes back, and it is open, at the height kept for it,
    /// from the first moment and with no change after. Nothing is measured again for it
    /// on the way, off screen it keeps the open height, and at another width it is
    /// measured open.
    func testAnOpenedToolRowScrolledAwayComesBackOpenAtItsKeptHeight() throws {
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
        XCTAssertTrue(ToolRunFolds.shared.isOpen(ToolRunFolds.rowKey(chat: 3, toolUseId: "tool-43-0")), "kept for the conversation")
        XCTAssertEqual(try builtRowMismatches(hosted, "open").bad, [], "the row and the rows round it are right")
        XCTAssertEqual(try XCTUnwrap(frame(try personMessage(turn: 43, in: model))).minY, ConversationView.topInset, accuracy: 1, "the message above kept its place")
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
        XCTAssertNil(frame(row.id), "its view is gone")
        XCTAssertEqual(list.rowHeights[row.id], open, "off screen the row keeps its open height")
        let measures = list.counts.measures
        model.jumpToMessage(try personMessage(turn: 43, in: model), chat: 3)
        let seen = Set(heights(of: row.id, for: 0.6))
        print("PORT37 tool-row folded=\(folded) open=\(open) backInView=\(seen.sorted()) measuredAgain=\(list.counts.measures - measures)")
        XCTAssertEqual(seen, [open], "back in view it is open, at one height throughout")
        XCTAssertEqual(list.counts.measures, measures, "nothing was measured again for it to come back")
        XCTAssertEqual(try builtRowMismatches(hosted, "back in view").bad, [])
        // Off screen again, another width: measured there as it is, open (taller than folded).
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        resize(hosted, from: 737, to: 600)
        settle(hosted)
        XCTAssertGreaterThan(try XCTUnwrap(list.rowHeights[row.id]), folded + 10, "at another width the row is measured open")
        resize(hosted, from: 600, to: 737)
        settle(hosted)
        XCTAssertEqual(list.rowHeights[row.id], open)
        // Pressed again it folds, and that is kept too.
        model.jumpToMessage(try personMessage(turn: 43, in: model), chat: 3)
        spin(0.5)
        XCTAssertTrue(try toolRow(turn: 43, in: hosted, model: model).button.accessibilityPerformPress?() ?? false)
        spin(0.5)
        XCTAssertEqual(try XCTUnwrap(frame(row.id)).height, folded, "folded again")
        XCTAssertEqual(try builtRowMismatches(hosted, "folded again").bad, [])
    }

    /// A tool row inside an open run of tool rows keeps its opened state the same way: the
    /// run, scrolled away and back, comes back with that row open, at one height.
    func testAToolRowOpenedInsideAnOpenRunComesBackOpenAtItsKeptHeight() throws {
        probe()
        let model = try sample(turns: 93, longRun: 40)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let run = TranscriptSample.longRunID(turn: 40)
        model.jumpToMessage(try personMessage(turn: 40, in: model), chat: 3)
        spin(0.4)
        ToolRunFolds.shared.toggle(TranscriptSample.longRunKey(turn: 40))
        spin(0.5)
        let runOpen = try XCTUnwrap(frame(run), "the run is on screen, open").height
        let found = accessibilityElements(hosted).first { $0.role == "AXButton" && $0.label.contains("notes-40-0.md") }
        XCTAssertTrue(try XCTUnwrap(found, "the run's first tool row").element.accessibilityPerformPress?() ?? false)
        spin(0.5)
        let withRowOpen = try XCTUnwrap(frame(run)).height
        XCTAssertGreaterThan(withRowOpen, runOpen + 10, "the row inside the run opened")
        XCTAssertEqual(try builtRowMismatches(hosted, "a row in the run open").bad, [])
        personScroll(hosted, to: Self.doc(hosted))
        settle(hosted)
        let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
        XCTAssertEqual(list.rowHeights[run], withRowOpen, "off screen the run keeps its height")
        model.jumpToMessage(try personMessage(turn: 40, in: model), chat: 3)
        let seen = Set(heights(of: run, for: 0.6))
        print("PORT37 run-row runOpen=\(runOpen) withRowOpen=\(withRowOpen) backInView=\(seen.sorted())")
        XCTAssertEqual(seen, [withRowOpen], "back in view the run is as it was left, at one height throughout")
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
