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

    func testALinkWithATargetOpensInTheBrowserOnceAndThePageStays() async throws {
        let (_, view, opened) = try await pane()
        let before = view.url

        try await click("join", in: view)
        try await poll("the address is handed over") { !opened().isEmpty }
        XCTAssertEqual(opened().map(\.absoluteString), ["https://example.com/join?room=1"])
        XCTAssertEqual(view.url, before, "the viewer's own page does not change")
    }

    func testAMailLinkWithATargetOpensToo() async throws {
        let (_, view, opened) = try await pane()
        try await click("mail", in: view)
        try await poll("the address is handed over") { !opened().isEmpty }
        XCTAssertEqual(opened().map(\.absoluteString), ["mailto:someone@example.com"])
    }

    func testAnAddressALinkMayNotHaveOpensNothing() async throws {
        let (_, view, opened) = try await pane()
        let before = view.url
        try await click("bad", in: view)
        XCTAssertEqual(opened(), [])
        XCTAssertEqual(view.url, before)
    }

    func testTheRule() {
        let web = URL(string: "https://example.com/a")!
        XCTAssertTrue(WebPane.Coordinator.opensOutside(web, agentActing: false))
        XCTAssertFalse(WebPane.Coordinator.opensOutside(web, agentActing: true), "the agent's clicks do not open the person's browser")
        XCTAssertFalse(WebPane.Coordinator.opensOutside(URL(string: "javascript:alert(1)")!, agentActing: false))
        XCTAssertFalse(WebPane.Coordinator.opensOutside(URL(string: "file:///etc/hosts")!, agentActing: false))
        XCTAssertFalse(WebPane.Coordinator.opensOutside(URL(string: "space-action:run")!, agentActing: false))
    }
}
