import Foundation
import XCTest

@testable import Portico

/// v0.31 (PORT-98): the viewer keeps the person's place. A file the viewer
/// went to by itself that then disappears gives the place back, and the
/// documents a turn made are a line of links in the conversation.
@MainActor
final class ViewerKeepsPlaceTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("keeps-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func makeModel() throws -> AppModel {
        let suite = "portico-keeps-place-\(UUID().uuidString)"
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

    /// A file the gateway marks to open, as at the end of a turn or from the agent's show.
    private func autoOpen(_ id: String, _ path: String, in model: AppModel, chat: Int = 1) {
        model.apply(.artifactCreated(ArtifactCreated(chat: chat, artifact: Artifact(
            id: id, kind: .file, location: path, media: Media.of(path: path),
            title: URL(fileURLWithPath: path).lastPathComponent, source: .tool, open: true))))
    }

    /// A step of the agent's finished, as the gateway reports it.
    private func stepFinished(in model: AppModel, chat: Int = 1) {
        model.apply(.toolFinished(ToolFinished(chat: chat, turn: 1, toolUseId: "t-\(UUID().uuidString)", ok: true, summary: "ok")))
    }

    private func turnFinished(in model: AppModel, chat: Int = 1) {
        model.apply(.turnFinished(TurnFinished(chat: chat, turn: 1, outcome: .done)))
    }

    // MARK: - a vanished file gives the place back

    func testATemporaryCopyThatDisappearsGivesBackTheDeckThePersonHadOpen() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        XCTAssertEqual(model.current[1]?.location, temp, "the viewer went to the copy by itself")

        try FileManager.default.removeItem(atPath: temp)
        // The step that removed it finishes: that is when the app looks.
        stepFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, deck, "back on the deck")
        XCTAssertTrue(model.isViewerShown(for: 1))
        XCTAssertNil(model.viewerReturn[1])
    }

    /// The person collapsed the viewer while it showed the copy: going back
    /// does not open it on them.
    func testAViewerCollapsedWhileTheCopyShowedStaysCollapsed() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        model.setViewer(visible: false, for: 1)
        try FileManager.default.removeItem(atPath: temp)
        stepFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, deck, "the deck is what it holds")
        XCTAssertFalse(model.isViewerShown(for: 1), "and it stays collapsed")
    }

    /// Going back changes the document only: a viewer the automatic open
    /// opened stays open on the deck, focus and all.
    func testGoingBackLeavesTheColumnAndFocusAsTheyAre() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        model.setViewer(visible: false, for: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        model.selected = 1
        model.toggleFocus(chat: 1)
        XCTAssertTrue(model.isFocused(chat: 1))
        try FileManager.default.removeItem(atPath: temp)
        stepFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, deck)
        XCTAssertTrue(model.isViewerShown(for: 1))
        XCTAssertTrue(model.isFocused(chat: 1))
    }

    /// Two automatic opens in a row, from a collapsed viewer: the person is
    /// reading the critique when the copy comes and goes, and keeps it.
    func testAfterTwoAutomaticOpensTheViewerStaysOpenOnTheDocumentBefore() throws {
        let model = try makeModel()
        model.setViewer(visible: false, for: 1)
        let critique = try file("critique.md")
        autoOpen("a-critique", critique, in: model)
        turnFinished(in: model)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        try FileManager.default.removeItem(atPath: temp)
        stepFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, critique)
        XCTAssertTrue(model.isViewerShown(for: 1))
    }

    /// Collapsed and opened again by hand while the copy showed: it stays open.
    func testAViewerThePersonOpenedAgainStaysOpen() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        model.setViewer(visible: false, for: 1)
        model.setViewer(visible: true, for: 1)
        try FileManager.default.removeItem(atPath: temp)
        stepFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, deck)
        XCTAssertTrue(model.isViewerShown(for: 1))
    }

    func testTheEndOfTheTurnLooksToo() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        try FileManager.default.removeItem(atPath: temp)
        XCTAssertEqual(model.current[1]?.location, temp, "nothing has looked yet")
        turnFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, deck)
    }

    func testAStepThatFinishesWhileTheFileIsThereChangesNothing() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        stepFinished(in: model)
        turnFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, temp)
    }

    /// The scenario of the ticket: the person reads the critique the last
    /// turn opened, then a temporary copy comes and goes. Back to the
    /// critique, not past it to the deck.
    func testItGoesBackToTheDocumentShownJustBeforeNotToTheFirstOne() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let critique = try file("critique.md")
        autoOpen("a-critique", critique, in: model)
        turnFinished(in: model)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        try FileManager.default.removeItem(atPath: temp)
        stepFinished(in: model)
        XCTAssertEqual(model.current[1]?.location, critique)
    }

    /// The agent rewrote the document the person has open (the gateway lists
    /// it under its own id), then the file is deleted: the person chose that
    /// document, so it says it isn't on disk; the viewer does not close.
    func testARewriteOfTheOpenDocumentThatIsThenDeletedKeepsItsPage() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        autoOpen("g-deck", deck, in: model)
        try FileManager.default.removeItem(atPath: deck)
        stepFinished(in: model)
        XCTAssertTrue(model.isViewerShown(for: 1))
        XCTAssertEqual(model.current[1]?.location, deck)
    }

    func testARunOfTemporaryCopiesKeepsTheFirstPlace() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let first = try file("deck.1.html"), second = try file("deck.2.html")
        autoOpen("a-1", first, in: model)
        autoOpen("a-2", second, in: model)
        try FileManager.default.removeItem(atPath: first)
        try FileManager.default.removeItem(atPath: second)
        model.returnFromVanished(chat: 1)
        XCTAssertEqual(model.current[1]?.location, deck)
    }

    func testAFileThatIsStillThereStays() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let critique = try file("critique.md")
        autoOpen("a-critique", critique, in: model)
        model.returnFromVanished(chat: 1)
        XCTAssertEqual(model.current[1]?.location, critique, "an automatic open of a real document is unchanged")
        XCTAssertNotNil(model.viewerReturn[1], "and still gives the place back if it goes later")
    }

    func testWithNothingOpenBeforeTheViewerClosesOnTheVanishedFile() throws {
        let model = try makeModel()
        let temp = try file("scratch.html")
        autoOpen("a-temp", temp, in: model)
        XCTAssertTrue(model.isViewerShown(for: 1))
        try FileManager.default.removeItem(atPath: temp)
        model.returnFromVanished(chat: 1)
        XCTAssertFalse(model.isViewerShown(for: 1), "not left open on a file that isn't there")
        XCTAssertNil(model.current[1])
    }

    func testAFileThePersonOpenedThatDisappearsKeepsItsPage() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        try FileManager.default.removeItem(atPath: deck)
        model.returnFromVanished(chat: 1)
        XCTAssertEqual(model.current[1]?.location, deck, "the person chose it: it says it isn't on disk")
        XCTAssertTrue(model.isViewerShown(for: 1))
    }

    func testOnceThePersonOpensSomethingElseThePlaceIsForgotten() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        let notes = try file("notes.md")
        model.openArtifact(file: notes, in: 1)
        try FileManager.default.removeItem(atPath: temp)
        try FileManager.default.removeItem(atPath: notes)
        model.returnFromVanished(chat: 1)
        XCTAssertEqual(model.current[1]?.location, notes, "the person's own choice is not undone")
        XCTAssertNil(model.viewerReturn[1])
    }

    func testWithEveryEarlierDocumentGoneTooTheViewerStaysAsItIs() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 1)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model)
        try FileManager.default.removeItem(atPath: temp)
        try FileManager.default.removeItem(atPath: deck)
        model.returnFromVanished(chat: 1)
        XCTAssertTrue(model.isViewerShown(for: 1), "there was a document before: the viewer is not closed on the person")
        XCTAssertEqual(model.current[1]?.location, temp)
    }

    func testAnotherChatsViewerIsNotTouched() throws {
        let model = try makeModel()
        let deck = try file("deck.html")
        model.openArtifact(file: deck, in: 2)
        let temp = try file("deck.tmp.html")
        autoOpen("a-temp", temp, in: model, chat: 1)
        try FileManager.default.removeItem(atPath: temp)
        model.returnFromVanished(chat: 2)
        XCTAssertEqual(model.current[2]?.location, deck)
        XCTAssertEqual(model.current[1]?.location, temp, "chat 1 is asked about itself")
    }

    // MARK: - the line of created documents

    private func notice(_ text: String, kind: String?, files: [NoticeFile]?) -> ServerMessage {
        .chatNotice(ChatNotice(chat: 1, text: text, kind: kind, files: files))
    }

    func testTheCreatedNoticeBecomesALineOfLinks() throws {
        let model = try makeModel()
        let files = [
            NoticeFile(title: "critique.md", location: "/work/critique.md"),
            NoticeFile(title: "summary.html", location: "/work/summary.html"),
        ]
        model.apply(notice("Created critique.md, summary.html", kind: ChatNotice.filesCreated, files: files))
        let items = model.transcripts[1] ?? []
        guard case .filesCreated(_, let shown)? = items.last else { return XCTFail("got \(items)") }
        XCTAssertEqual(shown, files)
        XCTAssertEqual(CreatedFilesLine.text(shown), "Created critique.md, summary.html", "the same words an older app shows")
    }

    func testAPlainNoticeAndACreatedOneWithNoFilesStayPlainLines() throws {
        let model = try makeModel()
        model.apply(notice("No command /foo here", kind: nil, files: nil))
        model.apply(notice("Created nothing", kind: ChatNotice.filesCreated, files: []))
        let items = model.transcripts[1] ?? []
        XCTAssertEqual(items.count, 2)
        for item in items {
            guard case .notice = item else { return XCTFail("not a plain line: \(item)") }
        }
    }

    func testTheGatewaysExampleDecodes() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("protocol/examples/server.chat.notice.files-created.json")
        let message = try JSONDecoder().decode(ServerMessage.self, from: Data(contentsOf: url))
        guard case .chatNotice(let notice) = message else { return XCTFail("got \(message)") }
        XCTAssertEqual(notice.kind, ChatNotice.filesCreated)
        XCTAssertEqual(notice.files?.map(\.title), ["critique.md", "summary.html"])
        XCTAssertEqual(notice.text, "Created critique.md, summary.html")
    }

    func testAClickOnANameOpensItInTheViewer() throws {
        let model = try makeModel()
        let critique = try file("critique.md")
        model.reveal(file: critique, in: 1)
        XCTAssertEqual(model.current[1]?.location, critique)
        XCTAssertTrue(model.isViewerShown(for: 1))
    }
}
