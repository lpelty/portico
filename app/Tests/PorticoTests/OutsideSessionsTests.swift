import XCTest
@testable import Portico

/// The welcome when sessions ran outside the app (PORT-114; it replaced
/// spec §6's "Start Session N" welcome).
@MainActor
final class OutsideSessionsTests: XCTestCase {
    final class Sent {
        var frames: [ClientMessage] = []
        func types() -> [String] { frames.map(\.type) }
    }

    private func make(next: Int?, extra: [ChatSummary] = []) throws -> (AppModel, Sent) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "outside-\(UUID().uuidString)"))
        let model = AppModel(settings: Settings(defaults: defaults))
        let sent = Sent()
        model.outbound = { sent.frames.append($0) }
        model.relistDelay = .zero
        model.setConnection(.connected)
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.6.0", epoch: "e",
            brand: Brand(name: "Portico", agentName: "Agent"), actions: [], roots: [],
            commands: ["log"], capabilities: ["files", "sessions", "context"], presentation: "single", canLog: true)))
        model.apply(.chatList(ChatList(chats: [session(152)] + extra, nextChat: next)))
        return (model, sent)
    }

    private func session(_ chat: Int, ended: String? = nil) -> ChatSummary {
        ChatSummary(chat: chat, folder: "/tmp/demo", alias: nil, state: ended == nil ? .idle : .stopped,
                    created: "2026-10-29T09:14:00Z", ended: ended, unlogged: true, lastReply: nil)
    }

    private func thread(_ chat: Int) -> ChatSummary {
        var summary = session(chat)
        summary.thread = ThreadInfo(label: "t", slot: 1, parent: 152, brief: "b", openedAt: "2026-10-29T09:14:00Z")
        return summary
    }

    /// PORT-114: a session run in a terminal took a number; the welcome
    /// still continues the live session, with the usual title.
    func testASessionRunOutsideTheAppDoesNotChangeTheWelcome() throws {
        for next in [153, 154, 159, nil] as [Int?] {
            let (model, _) = try make(next: next)
            XCTAssertEqual(model.mainScreen, .continuing(152), "next \(String(describing: next))")
            XCTAssertEqual(model.shownChat, 152, "the sidebar's Main and the welcome are the same session")
            XCTAssertEqual(model.startTitle, "New session")
        }
        // A thread opened and discarded in the app leaves the same gap in the numbers: no different.
        let (model, _) = try make(next: 155, extra: [thread(153)])
        XCTAssertEqual(model.mainScreen, .continuing(152))
    }

    /// The welcome's Send continues the live session: it ends nothing, so
    /// no session is ended unlogged from here. Ending one is "Start a new
    /// session", which asks to log first when there is unlogged work.
    func testSendingContinuesTheLiveSessionAndEndsNothing() throws {
        let (model, sent) = try make(next: 159)
        model.startDraft = "hello"
        XCTAssertTrue(StartView.canSend(model))
        StartView.sendSpoken(model)
        XCTAssertFalse(sent.types().contains("session.renew"), "nothing is ended")
        guard case .messageSend(let message)? = sent.frames.last else { return XCTFail("expected message.send, got \(sent.types())") }
        XCTAssertEqual(message.chat, 152)
        XCTAssertEqual(message.text, "hello")
        model.requestNew(chat: 152)
        XCTAssertEqual(model.askingToLog, 152, "New asks before ending a session with unlogged work")
    }
}
