import AppKit
import WebKit
import XCTest

@testable import Portico

/// v0.34 (PORT-99): the web pane's side of Back, Forward and Reload, in a
/// real web view. It tells the history where links went and how far the
/// page is scrolled, and takes the header's requests.
@MainActor
final class ViewerHistoryPaneTests: XCTestCase {
    private var keepAlive: [AnyObject] = []

    override func tearDown() async throws { keepAlive = [] }

    private final class Seen {
        var followed: [(address: URL?, file: URL?)] = []
        var scroll: Double?
        var taken: [Int] = []
    }

    private struct Rig {
        let coordinator: WebPane.Coordinator
        let address: ViewerPageAddress
        let view: WKWebView
        let file: URL
        let other: URL
        let seen: Seen
    }

    private func page(_ heading: String) -> String {
        """
        <!doctype html><html><head><meta charset=utf-8><title>\(heading)</title></head>
        <body><h1>\(heading)</h1><div style="height:3000px"></div><a id="next" href="other.html">next</a></body></html>
        """
    }

    /// Two HTML files side by side; the first open in a pane wired as the viewer wires it.
    private func rig() async throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("portico-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("trail-detail.html")
        let other = dir.appendingPathComponent("other.html")
        try page("Trail").write(to: file, atomically: true, encoding: .utf8)
        try page("Other").write(to: other, atomically: true, encoding: .utf8)
        let seen = Seen()
        let address = ViewerPageAddress()
        address.onFollowed = { seen.followed.append(($0, $1)) }
        address.onScrolled = { seen.scroll = $0 }
        address.onRequestTaken = { seen.taken.append($0) }
        let coordinator = WebPane.Coordinator()
        coordinator.address = address
        let view = coordinator.makeWebView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = view
        keepAlive = [window, view, coordinator, address, seen]
        coordinator.apply(.html(file), to: view)
        let rig = Rig(coordinator: coordinator, address: address, view: view, file: file, other: other, seen: seen)
        try await poll("the file loads") { !view.isLoading && view.url?.lastPathComponent == "trail-detail.html" }
        try await pollAsync("the page is drawn") { await self.heading(rig) == "Trail" }
        return rig
    }

    private func poll(_ what: String, seconds: Double = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            if ContinuousClock.now >= deadline { throw Timeout(what: what) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func pollAsync(_ what: String, seconds: Double = 10, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !(await condition()) {
            if ContinuousClock.now >= deadline { throw Timeout(what: what) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    struct Timeout: Error, CustomStringConvertible {
        let what: String
        var description: String { "timed out waiting until \(what)" }
    }

    private func heading(_ rig: Rig) async -> String {
        (try? await rig.view.evaluateJavaScript("document.querySelector('h1') ? document.querySelector('h1').textContent : ''")) as? String ?? ""
    }

    private func scrollTop(_ rig: Rig) async -> Double {
        ((try? await rig.view.evaluateJavaScript(WebPane.Coordinator.readScroll)) as? NSNumber)?.doubleValue ?? -1
    }

    private func request(_ serial: Int, _ kind: AppModel.ViewerPaneRequest.Kind) -> AppModel.ViewerPaneRequest {
        AppModel.ViewerPaneRequest(serial: serial, kind: kind)
    }

    /// The document's own load is home: it tells the history nothing.
    func testOpeningTheDocumentIsNotAFollowedLink() async throws {
        let rig = try await rig()
        XCTAssertTrue(rig.seen.followed.isEmpty)
    }

    /// Criterion 4's pane side: a link to a page beside the file is told
    /// once, with the file it shows; Back to the document shows the file
    /// again where it was left; Forward shows the linked page again without
    /// telling the history a second time.
    func testALinkIsToldOnceAndBackAndForwardMoveThePane() async throws {
        let rig = try await rig()
        _ = try await rig.view.evaluateJavaScript("window.scrollTo(0, 700); true")
        try await poll("the page reports its scroll") { rig.seen.scroll == 700 }

        _ = try await rig.view.evaluateJavaScript("document.getElementById('next').click(); true")
        try await pollAsync("the linked page shows") { await self.heading(rig) == "Other" }
        try await poll("the link is told") { rig.seen.followed.count == 1 }
        let told = try XCTUnwrap(rig.seen.followed.first)
        XCTAssertEqual(told.file?.lastPathComponent, "other.html")
        let linked = try XCTUnwrap(told.address)

        // Back: the document itself, scrolled as it was left.
        rig.coordinator.take(request(1, .page(address: nil, file: nil, scroll: 700)), in: rig.view, fresh: false)
        try await pollAsync("the file shows again") { await self.heading(rig) == "Trail" }
        try await pollAsync("at the place it was left") { await self.scrollTop(rig) == 700 }
        XCTAssertEqual(rig.seen.followed.count, 1, "Back is a move along the list, not a new place")

        // Forward: the linked page, not told again.
        rig.coordinator.take(request(2, .page(address: linked, file: told.file, scroll: nil)), in: rig.view, fresh: false)
        try await pollAsync("the linked page shows again") { await self.heading(rig) == "Other" }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.seen.followed.count, 1)
        try await poll("both requests are reported taken") { rig.seen.taken == [1, 2] }

        // The same request arriving again (a redraw) does nothing.
        rig.coordinator.take(request(2, .page(address: linked, file: told.file, scroll: nil)), in: rig.view, fresh: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.seen.taken, [1, 2])
    }

    /// A linked page's address belongs to the pane that served it. A new
    /// pane for the same document serves the file again.
    func testANewPaneShowsALinkedPageFromItsFile() async throws {
        let first = try await rig()
        _ = try await first.view.evaluateJavaScript("document.getElementById('next').click(); true")
        try await poll("the link is told") { first.seen.followed.count == 1 }
        let told = try XCTUnwrap(first.seen.followed.first)

        let second = try await rig()
        try FileManager.default.removeItem(at: second.other)
        try FileManager.default.copyItem(at: first.other, to: second.other)
        second.coordinator.take(
            request(1, .page(address: told.address, file: second.other, scroll: nil)), in: second.view, fresh: false)
        try await pollAsync("the linked page shows in the new pane") { await self.heading(second) == "Other" }
        XCTAssertTrue(second.seen.followed.isEmpty, "shown by Forward, not followed")
    }

    /// A linked page in a subfolder that reaches above itself (a shared
    /// stylesheet) is served in a new pane from the document's folder, as
    /// it was when the link was followed.
    func testANewPaneServesALinkedPageInASubfolderWithWhatIsAboveIt() async throws {
        let rig = try await rig()
        let dir = rig.file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "h1 { margin-left: 123px; }".write(to: dir.appendingPathComponent("s.css"), atomically: true, encoding: .utf8)
        let deep = dir.appendingPathComponent("sub/deep.html")
        try "<!doctype html><html><head><link rel=stylesheet href=\"../s.css\"></head><body><h1>Deep</h1></body></html>"
            .write(to: deep, atomically: true, encoding: .utf8)
        // An address from a pane that is gone.
        let stale = try XCTUnwrap(URL(string: "\(RenderedPageHandler.scheme)://gone/sub/deep.html"))
        rig.coordinator.take(request(1, .page(address: stale, file: deep, scroll: nil)), in: rig.view, fresh: false)
        try await pollAsync("the linked page shows") { await self.heading(rig) == "Deep" }
        try await pollAsync("with the stylesheet above it") {
            let margin = try? await rig.view.evaluateJavaScript("getComputedStyle(document.querySelector('h1')).marginLeft")
            return (margin as? String) == "123px"
        }
    }

    /// The same under a Markdown document.
    func testANewPaneServesALinkedPageUnderAMarkdownDocumentsFolder() async throws {
        let rig = try await rig()
        let dir = rig.file.deletingLastPathComponent()
        let note = dir.appendingPathComponent("note.md")
        try "# Note\n\ntext".write(to: note, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "h1 { margin-left: 123px; }".write(to: dir.appendingPathComponent("s.css"), atomically: true, encoding: .utf8)
        let deep = dir.appendingPathComponent("sub/deep.html")
        try "<!doctype html><html><head><link rel=stylesheet href=\"../s.css\"></head><body><h1>Deep</h1></body></html>"
            .write(to: deep, atomically: true, encoding: .utf8)
        rig.coordinator.apply(.markdown(note, hiding: []), to: rig.view)
        try await pollAsync("the note shows") { await self.heading(rig) == "Note" }
        let stale = try XCTUnwrap(URL(string: "\(RenderedPageHandler.scheme)://gone/sub/deep.html"))
        rig.coordinator.take(request(1, .page(address: stale, file: deep, scroll: nil)), in: rig.view, fresh: false)
        try await pollAsync("the linked page shows") { await self.heading(rig) == "Deep" }
        try await pollAsync("with the stylesheet above it") {
            let margin = try? await rig.view.evaluateJavaScript("getComputedStyle(document.querySelector('h1')).marginLeft")
            return (margin as? String) == "123px"
        }
    }

    /// A link the person clicks while the pane's own load is in flight (the
    /// page before it is still showing) is told: the click ends the own load.
    func testALinkClickedWhileThePanesOwnLoadIsInFlightIsTold() async throws {
        let rig = try await rig()
        let slow = rig.file.deletingLastPathComponent().appendingPathComponent("slow.html")
        try page("Slow").write(to: slow, atomically: true, encoding: .utf8)
        rig.coordinator.apply(.html(slow), to: rig.view)
        XCTAssertTrue(rig.view.isLoading, "the pane's own load is in flight")
        rig.view.evaluateJavaScript("document.getElementById('next').click(); true") { _, _ in }
        try await pollAsync("the linked page shows") { await self.heading(rig) == "Other" }
        try await poll("the link is told") { rig.seen.followed.contains { $0.file?.lastPathComponent == "other.html" } }
    }

    /// A document that sends itself elsewhere by script while it loads has
    /// not been left by a link: where it lands is home. Nothing is told,
    /// and Back to the document (which sends itself on again) tells nothing.
    func testADocumentThatRedirectsItselfWhileLoadingIsNotAFollowedLink() async throws {
        var landed = 0
        let rig = try await rig()
        rig.address.onOwnLoad = { _ in landed += 1 }
        let hop = rig.file.deletingLastPathComponent().appendingPathComponent("hop.html")
        try """
        <!doctype html><html><head><meta charset=utf-8><script>location.replace('other.html')</script></head>
        <body><h1>Hop</h1></body></html>
        """.write(to: hop, atomically: true, encoding: .utf8)
        rig.coordinator.apply(.html(hop), to: rig.view)
        try await pollAsync("the page it sent itself to shows") { await self.heading(rig) == "Other" }
        try await poll("the load is said to have landed") { landed == 1 && !rig.view.isLoading }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(rig.seen.followed.isEmpty, "a redirect is part of opening the document")

        rig.coordinator.take(request(1, .page(address: nil, file: nil, scroll: nil)), in: rig.view, fresh: false)
        try await poll("the document is loaded again, and lands") { landed == 2 && !rig.view.isLoading }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(rig.seen.followed.isEmpty)

        // A link followed from there is still told.
        _ = try await rig.view.evaluateJavaScript("location.href = 'trail-detail.html'; true")
        try await pollAsync("the linked page shows") { await self.heading(rig) == "Trail" }
        try await poll("the link is told") { rig.seen.followed.count == 1 }
    }

    /// The pane's own load of its document says so when it lands, so a
    /// list left on a followed link by a pane made again is put right.
    func testThePanesOwnLoadIsSaidWhenItLands() async throws {
        var landed = 0
        let rig = try await rig()
        rig.address.onOwnLoad = { _ in landed += 1 }
        let again = rig.file.deletingLastPathComponent().appendingPathComponent("again.html")
        try page("Again").write(to: again, atomically: true, encoding: .utf8)
        rig.coordinator.apply(.html(again), to: rig.view)
        try await poll("said once") { landed == 1 }
        _ = try await rig.view.evaluateJavaScript("document.getElementById('next').click(); true")
        try await pollAsync("the linked page shows") { await self.heading(rig) == "Other" }
        XCTAssertEqual(landed, 1, "a followed link is not the pane's own load")
    }

    /// The load a pane begins when it is made says so; one it is told to
    /// begin later (the agent showed the document again) says that instead.
    func testOnlyTheLoadAPaneIsMadeWithIsSaidFresh() async throws {
        let rig = try await rig()
        var landed: [Bool] = []
        let address = ViewerPageAddress()
        address.onOwnLoad = { landed.append($0) }
        let coordinator = WebPane.Coordinator()
        coordinator.address = address
        let view = coordinator.makeWebView()
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        keepAlive += [view, coordinator, address]
        coordinator.apply(.html(rig.file), to: view)
        try await poll("the first load lands") { landed == [true] }
        _ = try await view.evaluateJavaScript("document.getElementById('next').click(); true")
        try await poll("the linked page shows") { !view.isLoading && view.url?.lastPathComponent == "other.html" }
        coordinator.showAgain(in: view)
        try await poll("the document shown again lands, not as a pane just made") { landed == [true, false] }
        XCTAssertEqual(view.url?.lastPathComponent, "trail-detail.html")
    }

    /// The pane back on its document by the page's own doing (a link home,
    /// the web view's own Back) is a new place for the history.
    func testComingHomeOtherThanByBackIsTold() async throws {
        let rig = try await rig()
        _ = try await rig.view.evaluateJavaScript("document.getElementById('next').click(); true")
        try await poll("the link is told") { rig.seen.followed.count == 1 }
        rig.view.goBack()
        try await pollAsync("the file shows again") { await self.heading(rig) == "Trail" }
        try await poll("home is told") { rig.seen.followed.count == 2 }
        XCTAssertNil(rig.seen.followed.last?.address)
    }

    /// Criteria 6 and 7: Reload reads the file from disk again and keeps the reader's place.
    func testReloadReadsTheFileAgainAndKeepsThePlace() async throws {
        let rig = try await rig()
        _ = try await rig.view.evaluateJavaScript("window.scrollTo(0, 900); true")
        try await pollAsync("scrolled") { await self.scrollTop(rig) == 900 }
        try page("Trail v2").write(to: rig.file, atomically: true, encoding: .utf8)

        rig.coordinator.take(request(1, .reload), in: rig.view, fresh: false)
        try await pollAsync("the new content shows") { await self.heading(rig) == "Trail v2" }
        try await pollAsync("at the same place") { await self.scrollTop(rig) == 900 }
        XCTAssertTrue(rig.seen.followed.isEmpty, "Reload adds nothing to the list")
    }

    /// A pane made for Back's document starts where the document was left.
    func testAFreshPaneStartsAtThePlaceItIsAskedFor() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("portico-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("trail-detail.html")
        try page("Trail").write(to: file, atomically: true, encoding: .utf8)
        let coordinator = WebPane.Coordinator()
        let view = coordinator.makeWebView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = view
        keepAlive = [window, view, coordinator]
        coordinator.apply(.html(file), to: view)
        coordinator.take(request(1, .page(address: nil, file: nil, scroll: 650)), in: view, fresh: true)
        let rig = Rig(coordinator: coordinator, address: ViewerPageAddress(), view: view, file: file, other: file, seen: Seen())
        try await pollAsync("the file shows at the place asked for") { await self.scrollTop(rig) == 650 }
    }
}
