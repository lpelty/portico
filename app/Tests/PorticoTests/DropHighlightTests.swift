import AppKit
import XCTest

@testable import Portico

/// v0.34 (PORT-116, Bill's EX-038): while a file is dragged over the
/// conversation, one border goes around the whole area that takes the drop.
/// The model's side: which parts a drag is over, as one answer.
@MainActor
final class DropHighlightTests: XCTestCase {
    private func makeModel() throws -> AppModel {
        let suite = "portico-drop-highlight-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: Settings(defaults: defaults))
        model.outbound = { _ in }
        return model
    }

    /// The transcript, the message box and its text are one region: moving
    /// from one to the next never leaves the highlight off, and it is gone
    /// when the drag has left them all.
    func testOneHighlightForTheWholeRegion() throws {
        let model = try makeModel()
        XCTAssertFalse(model.showsDropHighlight)
        model.setDropZone(.conversation, true, types: [.fileURL])
        XCTAssertTrue(model.showsDropHighlight)
        // Over the message box: the box takes the drag before the conversation lets go, or after.
        model.setDropZone(.bar, true, types: [.fileURL])
        model.setDropZone(.conversation, false)
        XCTAssertTrue(model.showsDropHighlight, "the same border, not a second one")
        model.dragOverText(true)
        model.setDropZone(.bar, false)
        XCTAssertTrue(model.showsDropHighlight)
        model.dragOverText(false)
        XCTAssertFalse(model.showsDropHighlight, "gone the moment the drag leaves or drops")
    }

    /// The drop targets are offered more than the app takes: dragged text
    /// or a link shows no border; a file, a promised file or image data does.
    func testADragTheAppWouldNotTakeShowsNoBorder() throws {
        let model = try makeModel()
        model.setDropZone(.conversation, true, types: [.string])
        model.setDropZone(.bar, true, types: [.URL, .string])
        XCTAssertFalse(model.showsDropHighlight)
        model.setDropZone(.conversation, true, types: [.png])
        XCTAssertTrue(model.showsDropHighlight)
        model.setDropZone(.conversation, false)
        model.setDropZone(.bar, true, types: [ComposerIntake.promiseTypes[0]])
        XCTAssertTrue(model.showsDropHighlight)
    }

    /// The text view is not always told a drag left (it ended outside the
    /// app): its part lapses by itself, and stays while it is said again.
    func testTheTextsPartLapsesUnlessSaidAgain() async throws {
        let model = try makeModel()
        model.dragOverText(true)
        try await Task.sleep(for: AppModel.textDragHold / 2)
        model.dragOverText(true)
        try await Task.sleep(for: AppModel.textDragHold * 3 / 4)
        XCTAssertTrue(model.showsDropHighlight, "said again in time: still over the text")
        try await Task.sleep(for: AppModel.textDragHold)
        XCTAssertFalse(model.showsDropHighlight, "no word: the drag has gone")
    }

    /// A text view hooked to an intake tells it when a drag it would take
    /// is over the text, and when that drag leaves.
    func testTheHookedTextViewSaysWhenADragLeaves() throws {
        var said: [Bool] = []
        let intake = ComposerIntake(attach: { _ in }, saveImage: { _ in "" })
        intake.onDragOver = { said.append($0) }
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        XCTAssertTrue(ComposerTextViewHook.install(on: view, intake: intake))
        view.draggingExited(nil)
        XCTAssertEqual(said, [false])
    }
}
