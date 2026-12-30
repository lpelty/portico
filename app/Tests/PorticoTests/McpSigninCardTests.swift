import XCTest
@testable import Portico

/// v0.37 (PORT-168, ZO1 and ZO2): the card in the conversation when a server needs a sign-in.
@MainActor
final class McpSigninCardTests: XCTestCase {
    final class Sent { var frames: [ClientMessage] = [] }

    private func model() -> (AppModel, Sent) {
        let model = AppModel()
        let sent = Sent()
        model.outbound = { sent.frames.append($0) }
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.37.0", epoch: "e",
            brand: Brand(name: "Front", agentName: "Agent"), actions: [], roots: [], commands: [],
            capabilities: [McpSignin.capability])))
        model.setConnection(.connected)
        sent.frames = []
        return (model, sent)
    }

    private func server(_ name: String, _ state: String = "needs_auth") -> McpSignin.Server {
        McpSignin.Server(name: name, title: name.capitalized, state: state)
    }

    private func card(
        _ servers: [McpSignin.Server], id: String = "signin-1", more: Int = 0, afterTool: String? = nil,
        dismissed: Bool = false, seq: Int
    ) -> ServerMessage {
        .mcpSignin(McpSignin(
            chat: 1, card: id, servers: servers, more: more, afterTool: afterTool, dismissed: dismissed, seq: seq))
    }

    private func kinds(_ model: AppModel) -> [String] {
        (model.transcripts[1] ?? []).map {
            switch $0 {
            case .mcpSignin(let c): "signin:\(c.card)"
            case .tool(let row): "tool:\(row.toolUseId)"
            case .userText: "person"
            case .assistantText: "reply"
            default: "other"
            }
        }
    }

    private func held(_ model: AppModel, _ id: String = "signin-1") -> McpSignin? {
        for item in model.transcripts[1] ?? [] {
            if case .mcpSignin(let c) = item, c.card == id { return c }
        }
        return nil
    }

    // MARK: the frames

    func testTheAppListsItAndTheFramesDecodeAndEncode() throws {
        XCTAssertTrue(HelloClient.appCapabilities.contains("mcp.signin.v1"))
        let json = #"{"type":"mcp.signin","ts":"2026-12-29T19:00:00Z","chat":1,"seq":54,"card":"signin-1","servers":[{"name":"acme-calendar","title":"Acme Calendar","state":"needs_auth"},{"name":"x","title":"X","state":"a state from later"}],"more":2,"after_tool":"toolu_9","dismissed":false}"#
        guard case .mcpSignin(let frame) = try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8)) else {
            return XCTFail("not an mcp.signin")
        }
        XCTAssertEqual(frame.envelope.chat, 1)
        XCTAssertEqual(frame.envelope.seq, 54)
        XCTAssertEqual(frame.afterTool, "toolu_9")
        XCTAssertEqual(frame.servers.map(\.shown), [.needsAuth, .needsAuth], "a state this app does not know still needs the sign-in")
        let bare = #"{"type":"mcp.signin","ts":"2026-12-29T19:00:00Z","chat":1,"card":"c","servers":[]}"#
        XCTAssertNoThrow(try JSONDecoder().decode(ServerMessage.self, from: Data(bare.utf8)))

        func sent(_ message: ClientMessage) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        }
        let cancel = try sent(.mcpSignInCancel(McpSignInCancel(name: "acme", id: "a")))
        XCTAssertEqual(cancel["type"] as? String, "mcp.sign_in_cancel")
        XCTAssertEqual(cancel["name"] as? String, "acme")
        let dismiss = try sent(.mcpSigninDismiss(McpSigninDismiss(card: "signin-1", id: "a")))
        XCTAssertEqual(dismiss["type"] as? String, "mcp.signin_dismiss")
        XCTAssertEqual(dismiss["card"] as? String, "signin-1")
    }

    // MARK: the words

    func testOneServersLineInEachState() {
        typealias P = McpSigninPresentation
        XCTAssertEqual(
            P.line(title: "Acme Calendar", state: .needsAuth),
            P.Line(mark: .plug, strong: "Acme Calendar", rest: "needs you to sign in", action: .signIn, dismissable: true))
        XCTAssertEqual(
            P.line(title: "Acme Calendar", state: .signingIn),
            P.Line(mark: .spinner, strong: "Acme Calendar", rest: "Finish signing in in your browser", action: .cancel, dismissable: false))
        XCTAssertEqual(
            P.line(title: "Acme Calendar", state: .signedIn),
            P.Line(mark: .tick, strong: "Signed in", rest: "to Acme Calendar", action: nil, dismissable: false))
        XCTAssertEqual(
            P.line(title: "Acme Calendar", state: .failed),
            P.Line(mark: .warning, strong: "Couldn't sign in", rest: "to Acme Calendar", action: .tryAgain, dismissable: true))
        XCTAssertEqual([P.Action.signIn, .cancel, .tryAgain].map(\.label), ["Sign in", "Cancel", "Try again"])
    }

    func testSeveralServersShareOneCard() {
        typealias P = McpSigninPresentation
        let several = McpSignin(
            chat: 1, card: "c", servers: [server("calendar"), server("tracker", "signed_in"), server("docs")], more: 2)
        XCTAssertFalse(P.isSingle(several))
        XCTAssertEqual(P.heading(several).strong, "5 servers")
        XCTAssertEqual(P.heading(several).rest, "need you to sign in")
        XCTAssertEqual(P.moreLine(several), "2 more in Settings")
        XCTAssertEqual(P.primary(several), "calendar", "the first that still needs it has the filled button")
        XCTAssertEqual(P.row(several.servers[0]), P.Row(title: "Calendar", action: .signIn, note: nil, done: false))
        XCTAssertEqual(P.row(several.servers[1]), P.Row(title: "Tracker", action: nil, note: "Signed in", done: true))
        XCTAssertTrue(P.dismissable(several))

        let done = McpSignin(chat: 1, card: "c", servers: [server("a", "signed_in"), server("b", "signed_in")])
        XCTAssertFalse(P.dismissable(done), "every row signed in: a record, nothing to dismiss")
        XCTAssertNil(P.moreLine(done))
        XCTAssertNil(P.primary(done))
        XCTAssertTrue(P.isSingle(McpSignin(chat: 1, card: "c", servers: [server("a")])))
        XCTAssertFalse(P.isSingle(McpSignin(chat: 1, card: "c", servers: [server("a")], more: 1)))
    }

    // MARK: in the conversation

    func testACardIsInTheFlowAndNeverBlocksSending() {
        let (model, sent) = model()
        model.apply(card([server("calendar")], seq: 1))
        XCTAssertEqual(kinds(model), ["signin:signin-1"], "the first thing in the conversation")
        XCTAssertNil(model.dockedCard(for: 1), "it is not a docked card")
        model.sendMessage(chat: 1, text: "Good morning")
        XCTAssertTrue(sent.frames.contains { if case .messageSend(let m) = $0 { m.text == "Good morning" } else { false } })
    }

    func testAReSentCardChangesWhereItStandsAndIsNotAddedAgain() {
        let (model, _) = model()
        model.apply(card([server("calendar")], seq: 1))
        model.apply(.userText(UserText(chat: 1, turn: 1, text: "hello", seq: 2)))
        model.apply(card([server("calendar", "signing_in")], seq: 3))
        XCTAssertEqual(kinds(model), ["signin:signin-1", "person"])
        XCTAssertEqual(held(model)?.servers.first?.shown, .signingIn)
        model.apply(card([server("calendar", "signed_in")], seq: 4))
        XCTAssertEqual(kinds(model), ["signin:signin-1", "person"], "signed in: the line stays as a record")
        XCTAssertEqual(held(model)?.servers.first?.shown, .signedIn)
        model.apply(card([server("tracker")], id: "signin-2", seq: 5))
        XCTAssertEqual(kinds(model), ["signin:signin-1", "person", "signin:signin-2"], "another server has its own")
    }

    func testACardForAFailedCallSitsDirectlyUnderThatCall() {
        let (model, _) = model()
        model.apply(.turnStarted(TurnStarted(chat: 1, turn: 1, seq: 1)))
        model.apply(.toolStarted(ToolStarted(
            chat: 1, turn: 1, toolUseId: "toolu_1", tool: "mcp__calendar__list", summary: "list", input: [:], seq: 2)))
        model.apply(.toolFinished(ToolFinished(chat: 1, turn: 1, toolUseId: "toolu_1", ok: false, summary: "not signed in", seq: 3)))
        model.apply(.toolStarted(ToolStarted(
            chat: 1, turn: 1, toolUseId: "toolu_2", tool: "Read", summary: "a.md", input: [:], seq: 4)))
        model.apply(card([server("calendar")], afterTool: "toolu_1", seq: 5))
        XCTAssertEqual(kinds(model), ["tool:toolu_1", "signin:signin-1", "tool:toolu_2"])
        // A call the app does not hold: the card is still shown, at the end.
        model.apply(card([server("docs")], id: "signin-2", afterTool: "toolu_gone", seq: 6))
        XCTAssertEqual(kinds(model).last, "signin:signin-2")
    }

    func testTheCrossRemovesItAtOnceAndTellsTheGateway() throws {
        let (model, sent) = model()
        model.apply(card([server("calendar")], seq: 1))
        model.dismissSigninCard(try XCTUnwrap(held(model)))
        XCTAssertEqual(kinds(model), [])
        guard case .mcpSigninDismiss(let frame)? = sent.frames.last else { return XCTFail("got \(sent.frames)") }
        XCTAssertEqual(frame.card, "signin-1")
        // The gateway's own last word for the card, live or in a replayed history, leaves it gone.
        model.apply(card([server("calendar")], dismissed: true, seq: 2))
        XCTAssertEqual(kinds(model), [])
        // A history replayed in order ends the same way.
        let (again, _) = self.model()
        again.apply(card([server("calendar")], seq: 1))
        again.apply(card([server("calendar")], dismissed: true, seq: 2))
        XCTAssertEqual(kinds(again), [])
    }

    func testTheButtonsSendTheSignInItsCancelAndNothingWhenTheGatewayIsGone() {
        let (model, sent) = model()
        model.signinCard(.signIn, server: "calendar")
        model.signinCard(.cancel, server: "calendar")
        model.signinCard(.tryAgain, server: "calendar")
        let names: [String] = sent.frames.compactMap {
            switch $0 {
            case .mcpSignIn(let m): "sign_in:\(m.name)"
            case .mcpSignInCancel(let m): "cancel:\(m.name)"
            default: nil
            }
        }
        XCTAssertEqual(names, ["sign_in:calendar", "cancel:calendar", "sign_in:calendar"])
        model.setConnection(.disconnected)
        sent.frames = []
        model.signinCard(.signIn, server: "calendar")
        XCTAssertTrue(sent.frames.isEmpty)
    }

    func testTheCardHasItsOwnIdAndShape() {
        let a = TranscriptItem.mcpSignin(McpSignin(chat: 1, card: "signin-1", servers: [server("calendar")]))
        let b = TranscriptItem.mcpSignin(McpSignin(chat: 1, card: "signin-1", servers: [server("calendar", "signed_in")]))
        let c = TranscriptItem.mcpSignin(McpSignin(chat: 1, card: "signin-2", servers: [server("calendar")]))
        XCTAssertEqual(a.id, "mcpsignin:signin-1")
        XCTAssertTrue(a.hasSameID(as: b), "the same card after a change is the same row")
        XCTAssertFalse(a.hasSameID(as: c))
        XCTAssertNotEqual(a, b)
    }

    // MARK: round 3: a gateway that restarted

    func testACardFromBeforeAGatewayRestartGoesWithTheReplay() {
        let (model, sent) = model()
        model.noteOpened(chat: 1)  // the conversation is one the app has opened, as any it shows
        model.apply(.userText(UserText(chat: 1, turn: 1, text: "hello", seq: 1)))
        model.apply(card([server("calendar")], seq: 2))
        XCTAssertNotNil(held(model))
        // The gateway restarted: another epoch. The app opens its conversations from the beginning.
        let frames = model.handleHello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.37.0", epoch: "another",
            brand: Brand(name: "Front", agentName: "Agent"), actions: [], roots: [], commands: [],
            capabilities: [McpSignin.capability]))
        frames.forEach { sent.frames.append($0) }
        XCTAssertTrue(sent.frames.contains { if case .chatOpen(let open) = $0 { open.chat == 1 && open.since == nil } else { false } })
        // Its replay comes from the engine's transcript, which never held the card.
        model.apply(.chatHistory(ChatHistory(
            chat: 1, events: [.userText(UserText(chat: 1, turn: 1, text: "hello", seq: 1))], truncated: false,
            ts: "2026-12-29T19:00:00Z")))
        XCTAssertNil(held(model), "no card from the earlier start is left to dismiss or to go stale")
        XCTAssertEqual(kinds(model), ["person"])
    }
}
