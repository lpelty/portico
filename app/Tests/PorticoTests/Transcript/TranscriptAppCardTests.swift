import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: the list measures rows it has not shown yet, off screen. Measuring makes a
/// row's platform views, and an MCP app card's view takes hold of the app's page. A card
/// that is only being measured must not: its page is made when the card is shown, and
/// stays with the card that shows it.
@MainActor
final class TranscriptAppCardTests: TranscriptHostedTestCase {
    private func appCard(_ model: AppModel, id: String, turn: Int, seq: Int) {
        model.apply(.toolStarted(ToolStarted(
            chat: 3, turn: turn, toolUseId: id, tool: "mcp__acme-tracker__show_project", summary: "show_project",
            input: ["project": .string("Acme launch")], seq: seq)))
        model.apply(.appOpen(AppOpen(
            chat: 3, toolUseId: id, server: "acme-tracker", serverTitle: "Acme Tracker", tool: "show_project",
            resourceUri: "ui://tracker/project.html", html: "<!doctype html><title>Acme</title><p>Acme launch</p>", csp: nil,
            prefersBorder: true, input: ["project": .string("Acme launch")], id: nil)))
    }

    func testAnAppCardMeasuredOffScreenMakesNoPageAndIsAsTallAsWhenItIsShown() throws {
        probe()
        let model = try sample(turns: 93)
        // A live app's card in a new turn, then enough replies after it to put it far above the view.
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.turnStarted(TurnStarted(chat: 3, turn: 94, seq: next())))
        model.apply(.userText(UserText(chat: 3, turn: 94, text: "Question 94 from Jordan", seq: next())))
        appCard(model, id: "toolu_app", turn: 94, seq: next())
        for turn in 95...110 {
            model.apply(.userText(UserText(chat: 3, turn: turn, text: "Question \(turn) from Jordan", seq: next())))
            model.apply(.textDelta(TextDelta(
                chat: 3, turn: turn, text: "Answer \(turn). " + (0..<4).map { TranscriptSample.paragraph(turn + $0, sentences: 6) }.joined(separator: "\n\n"), seq: next())))
        }
        let key = AppPageKey(toolUseId: "toolu_app", placement: .card)
        XCTAssertNotNil(model.app(forToolUse: "toolu_app"), "the app is open")
        XCTAssertNil(model.appPages[key], "and has no page before anything shows it")
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let list = try XCTUnwrap(TranscriptProbe.list(hosted.scroll))
        XCTAssertEqual(list.passLeft, 0, "every row is measured, the card's among them")
        let measured = try XCTUnwrap(list.rowHeights["tool:toolu_app"], "the card's row")
        XCTAssertNil(frame("tool:toolu_app"), "the card is far above the view")
        XCTAssertNil(model.appPages[key], "measuring the card off screen made no page")
        // A new width: measured again off screen, still no page.
        resize(hosted, from: 737, to: 600)
        settle(hosted)
        XCTAssertNil(model.appPages[key], "nor at a new width")
        resize(hosted, from: 600, to: 737)
        settle(hosted)
        // Shown: the page is made, by the card on screen, and the row is as tall as it was measured.
        model.jumpToMessage(try personMessage(turn: 94, in: model), chat: 3)
        spin(0.5)
        let shown = try XCTUnwrap(frame("tool:toolu_app"), "the card is on screen after the jump")
        let page = try XCTUnwrap(model.appPages[key], "the page is made when the card is shown")
        XCTAssertEqual(shown.height, measured, accuracy: 1, "the card is as tall shown as it was measured")
        XCTAssertNotNil(page.webView.window, "and its page is in the window")
        // Scrolled away and measured again at another width: the page is not taken from the card.
        personScroll(hosted, to: Self.doc(hosted))
        spin(0.3)
        resize(hosted, from: 737, to: 640)
        settle(hosted)
        XCTAssertTrue(model.appPages[key] === page, "the same page, not another made for the measure")
        model.jumpToMessage(try personMessage(turn: 94, in: model), chat: 3)
        spin(0.5)
        XCTAssertNotNil(page.webView.window, "back on screen, the page is in the window again")
        XCTAssertEqual(try builtRowMismatches(hosted, "the app card shown").bad, [])
    }
}
