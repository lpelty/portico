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
        let (model, _) = try make(next: 159)
        XCTAssertEqual(model.mainScreen, .continuing(152))
        XCTAssertEqual(model.continuingSession, 152)
        XCTAssertEqual(model.shownChat, 152, "the sidebar's Main and the welcome are the same session")
        XCTAssertEqual(model.startTitle, "New session")
        XCTAssertEqual(model.outsideSessions, Array(153...158))
    }

    func testNothingRanOutside() throws {
        XCTAssertEqual(try make(next: 153).0.outsideSessions, [])
        XCTAssertEqual(try make(next: nil).0.outsideSessions, [])
        XCTAssertEqual(try make(next: 153).0.mainScreen, .continuing(152))
    }

    func testTheNote() throws {
        XCTAssertEqual(SessionsPresentation.outsideLine(live: 152, outside: Array(153...158)),
                       "Sessions 153\u{2013}158 ran outside the app. This continues Session 152.")
        XCTAssertEqual(SessionsPresentation.outsideLine(live: 152, outside: [153]),
                       "Session 153 ran outside the app. This continues Session 152.")
        XCTAssertNil(SessionsPresentation.outsideLine(live: 152, outside: []))
    }

    func testThreadsSharingTheCounterDidNotRunOutside() throws {
        let (model, _) = try make(next: 155, extra: [thread(153), thread(154)])
        XCTAssertEqual(model.outsideSessions, [])
        let (other, _) = try make(next: 159, extra: [thread(153)])
        XCTAssertEqual(other.outsideSessions, Array(154...158))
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
