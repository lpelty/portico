import Foundation
import XCTest

@testable import Portico

/// v0.34 (PORT-99, Bill's design EX-039): the viewer's Back, Forward and
/// Reload walk one list per conversation. The model's side.
@MainActor
final class ViewerHistoryTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func makeModel() throws -> AppModel {
        let suite = "portico-viewer-history-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: Settings(defaults: defaults))
        model.outbound = { _ in }
        return model
    }

    private func file(_ name: String) throws -> String {
        let url = folder.appendingPathComponent(name)
        try "<p>\(name)</p>".write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func autoOpen(_ id: String, _ path: String, in model: AppModel, chat: Int = 1) {
        model.apply(.artifactCreated(ArtifactCreated(chat: chat, artifact: Artifact(
            id: id, kind: .file, location: path, media: Media.of(path: path),
            title: URL(fileURLWithPath: path).lastPathComponent, source: .tool, open: true))))
    }

    private func page(_ model: AppModel, chat: Int = 1) -> AppModel.ViewerPaneRequest.Kind? { model.viewerPaneRequest[chat]?.kind }

    // MARK: - the arrows

    /// Criterion 1: one document and nothing before it.
    func testWithOneDocumentThereIsNowhereToGo() throws {
        let model = try makeModel()
        model.openArtifact(file: try file("trail-detail.html"), in: 1)
        XCTAssertNil(model.viewerStepTarget(-1, chat: 1))
        XCTAssertNil(model.viewerStepTarget(1, chat: 1))
        XCTAssertFalse(model.viewerStep(-1, chat: 1), "a click does nothing")
        XCTAssertFalse(model.viewerStep(1, chat: 1))
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back")
    }

    /// Criteria 2, 3 and 14: the agent opens a second document; Back shows
    /// the first where it was left, and Forward returns.
    func testBackShowsTheDocumentBeforeWhereItWasLeftAndForwardReturns() throws {
        let model = try makeModel()
        let first = try file("trail-detail.html")
        let second = try file("release-note.html")
        model.openArtifact(file: first, in: 1)
        model.viewerScrolled(to: 480, chat: 1)
        autoOpen("a-2", second, in: model)
        XCTAssertEqual(model.current[1]?.location, second)
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to trail-detail.html")
        XCTAssertNil(model.viewerStepTarget(1, chat: 1))

        XCTAssertTrue(model.viewerStep(-1, chat: 1))
        XCTAssertEqual(model.current[1]?.location, first)
        XCTAssertEqual(page(model), .page(address: nil, file: nil, scroll: 480), "the pane is asked for the place it was left at")
        XCTAssertNil(model.viewerStepTarget(-1, chat: 1))
        XCTAssertEqual(model.viewerStepHelp(1, chat: 1), "Forward to release-note.html")

        XCTAssertTrue(model.viewerStep(1, chat: 1))
        XCTAssertEqual(model.current[1]?.location, second)
        XCTAssertEqual(model.viewerHistory[1]?.entries.count, 2, "moving along the list adds nothing to it")
    }

    /// Criterion 5: going somewhere new after Back drops Forward.
    func testGoingSomewhereNewAfterBackDropsForward() throws {
        let model = try makeModel()
        model.openArtifact(file: try file("a.html"), in: 1)
        model.openArtifact(file: try file("b.html"), in: 1)
        model.viewerStep(-1, chat: 1)
        XCTAssertNotNil(model.viewerStepTarget(1, chat: 1))
        model.openArtifact(file: try file("c.html"), in: 1)
        XCTAssertNil(model.viewerStepTarget(1, chat: 1), "Forward is grey")
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to a.html")
    }

    /// Criterion 4: two links followed in a page, then Back three times.
    func testBackWalksThePagesOwnLinksThenTheDocumentBefore() throws {
        let model = try makeModel()
        let before = try file("notes.html")
        let page = try file("trail-detail.html")
        model.openArtifact(file: before, in: 1)
        model.openArtifact(file: page, in: 1)
        let one = URL(string: "https://example.com/pricing")!
        let two = URL(string: "https://example.com/terms")!
        model.viewerFollowed(one, file: nil, chat: 1)
        model.viewerScrolled(to: 120, chat: 1)
        model.viewerFollowed(two, file: nil, chat: 1)
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to example.com/pricing")

        XCTAssertTrue(model.viewerStep(-1, chat: 1))
        XCTAssertEqual(self.page(model), .page(address: one, file: nil, scroll: 120))
        XCTAssertEqual(model.current[1]?.location, page, "still the same document's pane")
        XCTAssertTrue(model.viewerStep(-1, chat: 1))
        XCTAssertEqual(self.page(model), .page(address: nil, file: nil, scroll: nil), "the page itself")
        XCTAssertTrue(model.viewerStep(-1, chat: 1))
        XCTAssertEqual(model.current[1]?.location, before, "then the document before")
        XCTAssertFalse(model.viewerStep(-1, chat: 1))
    }

    /// The pane came back to its document by a link, not by Back: that is a new place.
    func testAPaneBackOnItsDocumentByItselfIsANewEntry() throws {
        let model = try makeModel()
        model.openArtifact(file: try file("trail-detail.html"), in: 1)
        model.viewerFollowed(URL(string: "https://example.com/pricing")!, file: nil, chat: 1)
        model.viewerFollowed(nil, file: nil, chat: 1)
        XCTAssertEqual(model.viewerHistory[1]?.entries.count, 3)
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to example.com/pricing")
    }

    /// Criterion 8, and what joins the list: Reload does not, nor does
    /// opening the document already showing.
    func testReloadAndTheSameDocumentAddNoEntry() throws {
        let model = try makeModel()
        let a = try file("a.html")
        model.openArtifact(file: a, in: 1)
        model.openArtifact(file: try file("b.txt"), in: 1)
        model.viewerReload(chat: 1)
        XCTAssertEqual(page(model), .reload)
        XCTAssertEqual(model.viewerReloads[1], 1, "a pane that is not a web page is made again")
        model.openArtifact(file: try file("b.txt"), in: 1)
        XCTAssertEqual(model.viewerHistory[1]?.entries.count, 2)
        XCTAssertEqual(model.viewerStepTarget(-1, chat: 1)?.artifact.location, a, "Back goes where it would have gone")
    }

    /// Criterion 13: a document deleted from disk is passed over.
    func testADocumentGoneFromDiskIsSkipped() throws {
        let model = try makeModel()
        let a = try file("a.html")
        let b = try file("b.html")
        model.openArtifact(file: a, in: 1)
        model.openArtifact(file: b, in: 1)
        model.openArtifact(file: try file("c.html"), in: 1)
        try FileManager.default.removeItem(atPath: b)
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to a.html")
        XCTAssertTrue(model.viewerStep(-1, chat: 1))
        XCTAssertEqual(model.current[1]?.location, a)
        XCTAssertEqual(model.viewerStepHelp(1, chat: 1), "Forward to c.html")
    }

    /// Spec part 2.13: the v0.31.0 return from a removed temporary file still
    /// works, and steps the list instead of adding to it.
    func testAFileTheViewerWentToThatIsRemovedStepsTheListBack() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        try FileManager.default.removeItem(atPath: temp)
        model.apply(.toolFinished(ToolFinished(chat: 1, turn: 1, toolUseId: "t-1", ok: true, summary: "ok")))
        XCTAssertEqual(model.current[1]?.location, deck)
        XCTAssertEqual(model.viewerHistory[1]?.index, 0)
        XCTAssertNil(model.viewerStepTarget(-1, chat: 1))
        XCTAssertNil(model.viewerStepTarget(1, chat: 1), "the removed file is passed over")
    }

    /// Criterion 16: Main and a thread each have their own list.
    func testEachConversationHasItsOwnList() throws {
        let model = try makeModel()
        model.openArtifact(file: try file("main-1.html"), in: 1)
        model.openArtifact(file: try file("main-2.html"), in: 1)
        model.openArtifact(file: try file("thread-1.html"), in: 2)
        XCTAssertNil(model.viewerStepTarget(-1, chat: 2), "the thread has one document")
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to main-1.html")
        model.viewerStep(-1, chat: 1)
        XCTAssertEqual(model.current[2]?.title, "thread-1.html", "the thread's viewer is untouched")
    }

    /// A pane made again under a list that is on a followed link (the
    /// conversation was switched away and back, the agent rewrote the
    /// document) loads its document: told so, the model asks the pane for
    /// the link's page. The list has not moved and Forward is kept.
    func testAPaneMadeAgainIsAskedForThePageTheListIsOn() throws {
        let model = try makeModel()
        model.openArtifact(file: try file("trail-detail.html"), in: 1)
        let one = URL(string: "https://example.com/pricing")!
        let two = URL(string: "https://example.com/terms")!
        model.viewerFollowed(one, file: nil, chat: 1)
        model.viewerScrolled(to: 240, chat: 1)
        model.viewerFollowed(two, file: nil, chat: 1)
        XCTAssertTrue(model.viewerStep(-1, chat: 1))
        let serial = try XCTUnwrap(model.viewerPaneRequest[1]?.serial)
        model.viewerPaneTook(serial, chat: 1)
        let before = model.viewerHistory[1]

        // The new pane reports its document's scroll, then that it landed.
        model.viewerScrolled(to: 0, chat: 1)
        model.viewerPaneLanded(fresh: true, chat: 1)
        XCTAssertEqual(page(model), .page(address: one, file: nil, scroll: 240))
        XCTAssertEqual(model.viewerHistory[1], before, "the list has not moved")
        XCTAssertEqual(model.viewerStepHelp(1, chat: 1), "Forward to example.com/terms")
        XCTAssertTrue(model.viewerStep(1, chat: 1))
        XCTAssertEqual(model.viewerHistory[1]?.entries[1].scroll, 240, "the document's scroll was not taken for the page's")

        // On the document itself there is nothing to ask for.
        model.openArtifact(file: try file("notes.html"), in: 2)
        model.viewerPaneLanded(fresh: true, chat: 2)
        XCTAssertNil(model.viewerPaneRequest[2])
    }

    /// The agent shows the open document again while the person is on a
    /// page a link went to: the pane loads the document (not a pane made
    /// again), and stays on it. The list records the document as a new place.
    func testTheDocumentShownAgainStaysShown() throws {
        let model = try makeModel()
        let trail = try file("trail-detail.html")
        model.openArtifact(file: trail, in: 1)
        let link = URL(string: "https://example.com/pricing")!
        model.viewerFollowed(link, file: nil, chat: 1)
        // The same pane, told to show its document again.
        model.viewerPaneLanded(fresh: false, chat: 1)
        XCTAssertNil(model.viewerPaneRequest[1], "the pane is not sent back to the link")
        XCTAssertNil(model.viewerHistory[1]?.current?.address)
        XCTAssertEqual(model.viewerStepHelp(-1, chat: 1), "Back to example.com/pricing")

        // Shown under a new artifact (the gateway makes one for every show): the pane is made again.
        model.viewerFollowed(link, file: nil, chat: 1)
        autoOpen("a-again", trail, in: model)
        model.viewerPaneLanded(fresh: true, chat: 1)
        XCTAssertNil(model.viewerPaneRequest[1], "the pane is not sent back to the link")
        XCTAssertNil(model.viewerHistory[1]?.current?.address)
        XCTAssertEqual(model.current[1]?.id, "a-again")
    }

    /// A pane made again under a list on a linked local page that is gone
    /// from disk stays on its document.
    func testAPaneMadeAgainIsNotSentToAPageThatIsGone() throws {
        let model = try makeModel()
        model.openArtifact(file: try file("trail-detail.html"), in: 1)
        let gone = URL(fileURLWithPath: try file("temp.html"))
        model.viewerFollowed(URL(string: "portico-page://p/temp.html")!, file: gone, chat: 1)
        try FileManager.default.removeItem(at: gone)
        model.viewerPaneLanded(fresh: true, chat: 1)
        XCTAssertNil(model.viewerPaneRequest[1])
        XCTAssertNil(model.viewerHistory[1]?.current?.address, "the list is on the document")
    }

    // MARK: - the header's room

    /// Criterion 15 and part 1.7: Reload moves into the title's menu before
    /// the title shortens; Back and Forward are in the fixed part and never leave.
    func testReloadGivesWayBeforeTheTitleAndTheArrowsNeverDo() {
        var w = HeaderFit.Widths(title: 150, note: 0, chipFull: 120, chipShort: 80, chipCount: 50,
                                 buttonsLabelled: 200, buttonsIcons: 90, fixed: 150)
        w.reload = ViewerNavButtons.reloadWidth
        let need = w.title + w.chipCount + w.buttonsIcons + w.fixed
        XCTAssertEqual(HeaderFit.step(available: need + w.reload, w), .chipCount)
        XCTAssertTrue(HeaderFit.Step.chipCount.showsReload)
        XCTAssertEqual(HeaderFit.step(available: need + w.reload - 1, w), .reloadInMenu)
        XCTAssertFalse(HeaderFit.Step.reloadInMenu.showsReload)
        XCTAssertEqual(HeaderFit.Step.reloadInMenu.chipForm, .count)
        XCTAssertEqual(HeaderFit.step(available: need - 1, w), .titleShrinks)
        // A header with no Reload (a space) has no such step.
        w.reload = 0
        XCTAssertEqual(HeaderFit.step(available: need - 1, w), .titleShrinks)
        XCTAssertEqual(HeaderFit.step(available: need, w), .chipCount)
    }
}
