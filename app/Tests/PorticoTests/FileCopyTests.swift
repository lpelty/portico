import AppKit
import XCTest
@testable import Portico

/// Copy file (v0.31, PORT-100): the file goes on the pasteboard as Finder's
/// Copy puts it there.
@MainActor
final class FileCopyTests: XCTestCase {
    private var folder: URL!
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("filecopy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pasteboard = NSPasteboard(name: NSPasteboard.Name("portico-test-\(UUID().uuidString)"))
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: folder)
    }

    func testAFileGoesOnThePasteboardAsItsURL() throws {
        let file = folder.appendingPathComponent("Research notes.md")
        try "# Notes".write(to: file, atomically: true, encoding: .utf8)

        XCTAssertTrue(FileCopy.copy(path: file.path, to: pasteboard))

        let urls = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])
        XCTAssertEqual(urls.map(\.standardizedFileURL.path), [file.standardizedFileURL.path], "the file itself, once")
        XCTAssertNotNil(pasteboard.string(forType: .fileURL), "what Finder, Slack and Mail read")
    }

    func testACopyReplacesWhatWasThere() throws {
        pasteboard.clearContents()
        pasteboard.setString("earlier text", forType: .string)
        let file = folder.appendingPathComponent("page.html")
        try "<p>hi</p>".write(to: file, atomically: true, encoding: .utf8)

        XCTAssertTrue(FileCopy.copy(path: file.path, to: pasteboard))
        XCTAssertNotEqual(pasteboard.string(forType: .string), "earlier text")
    }

    func testAFileThatIsGoneCopiesNothingAndLeavesThePasteboard() {
        pasteboard.clearContents()
        pasteboard.setString("earlier text", forType: .string)
        let gone = folder.appendingPathComponent("gone.md").path

        XCTAssertFalse(FileCopy.canCopy(path: gone))
        XCTAssertFalse(FileCopy.copy(path: gone, to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "earlier text")
    }

    func testAFolderIsNotCopied() {
        XCTAssertFalse(FileCopy.canCopy(path: folder.path))
        XCTAssertFalse(FileCopy.copy(path: folder.path, to: pasteboard))
    }
}
