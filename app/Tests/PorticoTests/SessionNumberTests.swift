import Foundation
import XCTest

@testable import Portico

/// v0.37 (PORT-172): a session shows the number the deployment gave it, which may be below the
/// gateway's counter or one another session shows; `chat` stays its identity. Model-only.
@MainActor
final class SessionNumberTests: XCTestCase {

    private func model() throws -> AppModel {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "portico-v037-numbers-\(UUID().uuidString)"))
        let model = AppModel(settings: Settings(defaults: defaults))
        model.outbound = { _ in }
        return model
    }

    private func hello() -> HelloServer {
        HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.37.0", epoch: "e",
            brand: Brand(name: "Portico", agentName: "Agent"), actions: [], roots: [], commands: [],
            capabilities: ["sessions"], presentation: "single")
    }

    private func session(_ chat: Int, shows number: Int? = nil, ended: String? = nil) -> ChatSummary {
        var summary = ChatSummary(chat: chat, folder: "/tmp/demo", alias: nil, state: .idle, created: "2026-12-29T12:00:00Z")
        summary.sessionNumber = number
        summary.ended = ended
        return summary
    }

    func testTheWireFieldDecodesAndAnOlderGatewaysSummaryShowsItsChat() throws {
        let json = #"{"chat":199,"folder":"/tmp/demo","state":"idle","created":"2026-12-29T12:00:00Z","session_number":191}"#
        let summary = try JSONDecoder().decode(ChatSummary.self, from: Data(json.utf8))
        XCTAssertEqual(summary.chat, 199)
        XCTAssertEqual(summary.shown, 191)
        let older = #"{"chat":96,"folder":"/tmp/demo","state":"idle","created":"2026-12-29T12:00:00Z"}"#
        XCTAssertEqual(try JSONDecoder().decode(ChatSummary.self, from: Data(older.utf8)).shown, 96)
        let list = #"{"type":"chat.list","ts":"2026-12-29T12:00:00Z","chats":[],"next_chat":199,"next_session":191}"#
        XCTAssertEqual(try JSONDecoder().decode(ChatList.self, from: Data(list.utf8)).nextSession, 191)
    }

    func testEveryLineThatNamesTheSessionNamesTheNumberItShows() {
        let shown = SessionPresentation(summary: session(199, shows: 191, ended: "2026-12-29T13:00:00Z"))
        XCTAssertEqual(shown.number, "Session 191")
        XCTAssertTrue(shown.endedBarLine().hasPrefix("Session 191 · ended"))
        XCTAssertTrue(shown.parentLine().hasPrefix("Session 191 · "))
        XCTAssertTrue(shown.continuingLine().hasPrefix("Continuing Session 191"))
        XCTAssertTrue(shown.startedSecondLine().hasPrefix("Session 191"))
        XCTAssertEqual(SessionPresentation(summary: session(96)).number, "Session 96", "no number given: the chat's own")
        XCTAssertEqual(ChatRow(summary: session(199, shows: 191)).number, "#191")
        XCTAssertEqual(AskToLogDialog.title(chat: 191), "Log Session 191 before starting a new one?")
    }

    func testTheWelcomeNamesTheNumberTheNextSessionWillShow() throws {
        let model = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [], nextChat: 199, nextSession: 191)))
        XCTAssertEqual(model.startTitle, "Session 191")
        model.apply(.chatList(ChatList(chats: [], nextChat: 199)))
        XCTAssertEqual(model.startTitle, "Session 199", "the deployment gave none: the gateway's own")
    }

    func testTwoSessionsThatShowOneNumberStayTwo() throws {
        let model = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [
            session(199, shows: 191, ended: "2026-12-29T13:00:00Z"), session(200, shows: 191),
        ])))
        XCTAssertEqual(model.chats.map(\.chat), [199, 200])
        XCTAssertEqual(model.shownNumber(of: 199), 191)
        XCTAssertEqual(model.shownNumber(of: 200), 191)
        XCTAssertEqual(model.summary(of: 200)?.ended, nil, "a chat is looked up by its identity, never by the number shown")
        XCTAssertNotNil(model.summary(of: 199)?.ended)
        XCTAssertNil(model.summary(of: 191), "the number shown addresses nothing")
        XCTAssertEqual(model.shownNumber(of: 7), 7, "a chat the list does not hold shows its own number")
    }

    func testTheRestartQuestionNamesTheNumbersShown() {
        XCTAssertEqual(GatewayConfirmation.runningSentence([191]), "A turn is running in Session 191.")
    }
}
