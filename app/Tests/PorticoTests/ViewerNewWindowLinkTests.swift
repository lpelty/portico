import AppKit
import WebKit
import XCTest
@testable import Portico

/// A link that asks for a new window (v0.31, PORT-52): the viewer has none
/// to give, so the address opens in the person's browser and the page stays.
@MainActor
final class ViewerNewWindowLinkTests: XCTestCase {
    private var keepAlive: [AnyObject] = []

    override func tearDown() async throws { keepAlive = [] }

    private static let page = """
        <!doctype html><html><body>
        <a id="join" target="_blank" href="https://example.com/join?room=1">Join</a>
        <a id="mail" target="_blank" href="mailto:someone@example.com">Message</a>
        <a id="bad" target="_blank" href="file:///etc/hosts">Bad</a>
        <button id="open" onclick="window.open('https://example.com/opened')">Open</button>
        </body></html>
        """

    private func pane() async throws -> (WebPane.Coordinator, WKWebView, () -> [URL]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("new-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("brief.html")
        try Self.page.write(to: file, atomically: true, encoding: .utf8)

        let coordinator = WebPane.Coordinator()
        final class Opened { var urls: [URL] = [] }
        let opened = Opened()
        coordinator.openOutside = { opened.urls.append($0) }
        let view = coordinator.makeWebView()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = view
        keepAlive = [view, coordinator, window, opened]
        coordinator.apply(.html(file), to: view)
        try await poll("the page loads") { !view.isLoading && view.url?.scheme == RenderedPageHandler.scheme }
        try await poll("the page is complete") {
            (try? await view.evaluateJavaScript("document.readyState") as? String) == "complete"
        }
        return (coordinator, view, { opened.urls })
    }

    private func poll(_ what: String, seconds: Double = 15, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !(await condition()) {
            if ContinuousClock.now >= deadline { return XCTFail("timed out waiting until \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func click(_ id: String, in view: WKWebView) async throws {
        _ = try await view.callAsyncJavaScript("document.getElementById(id).click()", arguments: ["id": id], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(400))
    }

    private static let join = URL(string: "https://example.com/join?room=1")!

    /// A real click cannot be made from a test (a script's click is never
    /// trusted, which is the point), so the recorder's report is given by
    /// hand, as the space-action tests do; the click that follows is the
    /// navigation WebKit then asks about.
    func testThePersonsClickOnALinkWithATargetOpensInTheBrowserOnceAndThePageStays() async throws {
        let (coordinator, view, opened) = try await pane()
        let before = view.url

        coordinator.trustedNewWindowClick(on: Self.join, isMainFrame: true)
        try await click("join", in: view)
        try await poll("the address is handed over") { !opened().isEmpty }
        XCTAssertEqual(opened().map(\.absoluteString), ["https://example.com/join?room=1"])
        XCTAssertEqual(view.url, before, "the viewer's own page does not change")

        // The click is used up: the same link asked for again by script opens nothing.
        try await click("join", in: view)
        XCTAssertEqual(opened().count, 1)
    }

    func testAScriptsClickOnTheLinkOpensNothing() async throws {
        let (_, view, opened) = try await pane()
        try await click("join", in: view)
        XCTAssertEqual(opened(), [], "no real click was reported")
    }

    func testAPagesOwnScriptCannotOpenTheBrowser() async throws {
        let (_, view, opened) = try await pane()
        _ = try await view.callAsyncJavaScript(
            """
            var s = document.createElement('script');
            s.textContent = "setTimeout(function(){ window.open('https://example.com/timer'); document.getElementById('join').click(); }, 30);";
            document.body.appendChild(s);
            """, arguments: [:], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(opened(), [])
    }

    func testAClickReportedFromAFrameDoesNotCount() async throws {
        let (coordinator, view, opened) = try await pane()
        coordinator.trustedNewWindowClick(on: Self.join, isMainFrame: false)
        try await click("join", in: view)
        XCTAssertEqual(opened(), [])
    }

    func testAMailLinkWithATargetOpensToo() async throws {
        let (coordinator, view, opened) = try await pane()
        coordinator.trustedNewWindowClick(on: URL(string: "mailto:someone@example.com")!, isMainFrame: true)
        try await click("mail", in: view)
        try await poll("the address is handed over") { !opened().isEmpty }
        XCTAssertEqual(opened().map(\.absoluteString), ["mailto:someone@example.com"])
    }

    func testAnAddressALinkMayNotHaveOpensNothing() async throws {
        let (coordinator, view, opened) = try await pane()
        let before = view.url
        coordinator.trustedNewWindowClick(on: URL(string: "file:///etc/hosts")!, isMainFrame: true)
        try await click("bad", in: view)
        XCTAssertEqual(opened(), [])
        XCTAssertEqual(view.url, before)
    }

    func testThePageMayNotOpenWindowsByItself() async throws {
        let (_, view, _) = try await pane()
        XCTAssertFalse(view.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
    }

    func testTheRule() {
        let web = URL(string: "https://example.com/a")!
        func opens(_ url: URL, acting: Bool = false, click: Bool = true, main: Bool = true) -> Bool {
            WebPane.Coordinator.opensOutside(url, agentActing: acting, trustedClick: click, sourceIsMainFrame: main)
        }
        XCTAssertTrue(opens(web))
        XCTAssertFalse(opens(web, click: false), "only the person's own click")
        XCTAssertFalse(opens(web, main: false), "not from a frame")
        XCTAssertFalse(opens(web, acting: true), "the agent's clicks do not open the person's browser")
        XCTAssertFalse(opens(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(opens(URL(string: "file:///etc/hosts")!))
        XCTAssertFalse(opens(URL(string: "space-action:run")!))
    }
}
