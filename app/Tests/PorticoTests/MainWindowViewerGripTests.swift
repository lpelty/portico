import AppKit
import SwiftUI
import XCTest
@testable import Portico

/// v0.31.1 (PORT-104): the viewer divider's grip in the real main window
/// takes the mouse across its 24 points, in the three-column view and in
/// focus, and not past them.
@MainActor
final class MainWindowViewerGripTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-grip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let found = view as? T { return found }
        for sub in view.subviews { if let found = find(type, in: sub) { return found } }
        return nil
    }

    private func spin(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testTheGripAnswersAcross24PointsInThreeColumnsAndInFocus() throws {
        let suite = "portico-viewer-grip-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let model = AppModel(settings: settings)
        model.outbound = { _ in }
        model.relistDelay = .zero
        model.setConnection(.connected)
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.31.1", epoch: "e",
            brand: Brand(name: "Acme", agentName: "Agent"), actions: [], roots: [],
            commands: [], capabilities: ["sessions", "files"], presentation: "single", canLog: true)))
        model.apply(.chatList(ChatList(chats: [ChatSummary(
            chat: 3, folder: folder.path, alias: nil, state: .idle, created: "2026-11-01T09:00:00Z")])))
        model.selected = 3
        model.apply(.chatHistory(ChatHistory(chat: 3, events: [
            .userText(UserText(chat: 3, turn: 1, text: "A question from Jordan.")),
            .textDelta(TextDelta(chat: 3, turn: 1, text: String(repeating: "Priya replied at length. ", count: 30))),
            .turnFinished(TurnFinished(chat: 3, turn: 1, outcome: .done)),
        ], truncated: false)))
        model.apply(.chatLive(ChatLive(chat: 3)))
        let page = folder.appendingPathComponent("deck.html")
        try "<h1>deck</h1>".write(to: page, atomically: true, encoding: .utf8)
        model.openArtifact(file: page.path, in: 3)

        let host = NSHostingView(rootView: MainWindow()
            .environmentObject(model)
            .environmentObject(settings)
            .environmentObject(GatewaySupervisor(stateDir: folder.appendingPathComponent("state")))
            .environmentObject(ReadAloud(settings: settings))
            .environmentObject(Dictation(settings: settings)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 800),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        for focus in [false, true] {
            if model.isFocused(chat: 3) != focus { model.toggleFocus(chat: 3) }
            spin(1)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(model.sidebarShown, !focus, "three columns, then focus")
            let grip = try XCTUnwrap(Self.find(DividerGripView.self, in: host), "focus \(focus)")
            let frame = grip.convert(grip.bounds, to: nil)
            XCTAssertEqual(frame.width, 24, accuracy: 0.01, "focus \(focus)")
            // Rows of the header, the page and near the bottom.
            for down in [CGFloat(20), 300, 700] {
                let y = host.isFlipped ? down : host.bounds.height - down
                for dx in stride(from: CGFloat(0.5), to: 24, by: 1) {
                    XCTAssertTrue(
                        host.hitTest(NSPoint(x: frame.minX + dx, y: y)) === grip,
                        "\(dx) pt into the grip, \(down) pt down, focus \(focus)")
                }
                for dx in [CGFloat(-2.5), 26.5] {
                    XCTAssertFalse(
                        host.hitTest(NSPoint(x: frame.minX + dx, y: y)) === grip,
                        "\(dx) pt from the grip's edge, \(down) pt down, focus \(focus)")
                }
            }
        }
    }
}
