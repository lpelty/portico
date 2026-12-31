import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import Portico

/// v0.38.1 (PORT-178): the gateway's limit (`hello.threads_max`) may be 1, 2
/// or 3. Every place that counts threads reads it: the proposal card, the
/// sidebar's rows and its New thread row, the narrow bar, the View menu's
/// keys, the Board's Answer, and each sentence that names the limit.
@MainActor
final class ThreadLimitTests: XCTestCase {

    final class Sent {
        var frames: [ClientMessage] = []
    }

    private static let created = "2026-12-30T12:00:00Z"

    private static func main(_ chat: Int = 3) -> ChatSummary {
        var summary = ChatSummary(chat: chat, folder: "/tmp/acme", alias: nil, state: .idle, created: created)
        summary.title = "Acme launch plan"
        summary.lastReply = created
        summary.contextPercent = 64
        return summary
    }

    private static func thread(_ chat: Int, slot: Int, state: ChatStateWord = .idle) -> ChatSummary {
        var summary = ChatSummary(chat: chat, folder: "/tmp/acme", alias: nil, state: state, created: created)
        summary.title = "Notes app login flow and the log-out panel, part \(slot)"
        summary.parent = 3
        summary.lastReply = created
        summary.contextPercent = 7
        summary.thread = ThreadInfo(
            label: "Thread \(slot)", slot: slot, parent: 3, brief: "Build the notes page.", files: [], openedAt: created)
        return summary
    }

    /// Main (chat 3) with `open` threads (chats 4…) under a gateway whose limit is `limit` (`nil`: it sends none).
    private func model(limit: Int?, open: Int, threads: Bool = true) -> (AppModel, Sent) {
        let model = AppModel()
        let sent = Sent()
        model.outbound = { sent.frames.append($0) }
        model.setConnection(.connected)
        var hello = HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.38.1", epoch: "e",
            brand: Brand(name: "Portico", agentName: "Acme"), actions: [], roots: [], commands: ["log"],
            capabilities: threads
                ? ["sessions", "files", "threads.v1", "threads.new.v1", "idle.v1"] : ["sessions", "files", "idle.v1"],
            presentation: "single", canLog: true)
        hello.threadsMax = limit
        model.apply(.hello(hello))
        model.apply(.chatList(ChatList(chats: [Self.main()] + (0..<open).map { Self.thread(4 + $0, slot: 1 + $0) })))
        model.open(chat: 3)
        return (model, sent)
    }

    private func starts(_ sent: Sent) -> [ThreadStart] {
        sent.frames.compactMap { if case .threadStart(let start) = $0 { start } else { nil } }
    }

    private static func proposal() -> ThreadProposal {
        ThreadProposal(
            chat: 3, proposal: "p1", toolUseId: "toolu_p1", brief: "Review the pricing page on its own.",
            files: [], state: .pending, thread: nil)
    }

    // MARK: - the wire

    func testAHelloWithALimitOfThreeAndAThreadInSlotThreeDecode() throws {
        let json = #"{"type":"hello","protocol":1,"gateway_version":"0.38.1","epoch":"e","brand":{"name":"Portico","agent_name":"Acme"},"actions":[],"roots":[],"commands":[],"capabilities":["threads.v1"],"threads_max":3,"ts":"2026-12-30T12:00:00Z"}"#
        guard case .hello(let hello) = try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8)) else {
            return XCTFail("expected hello")
        }
        XCTAssertEqual(hello.threadsMax, 3)
        let list = #"{"type":"chat.list","chats":[{"chat":6,"folder":"/tmp/acme","state":"idle","created":"2026-12-30T12:00:00Z","parent":3,"thread":{"label":"Thread 3","slot":3,"parent":3,"brief":"","files":[],"opened_at":"2026-12-30T12:00:00Z"}}],"ts":"2026-12-30T12:00:00Z"}"#
        guard case .chatList(let chats) = try JSONDecoder().decode(ServerMessage.self, from: Data(list.utf8)) else {
            return XCTFail("expected chat.list")
        }
        XCTAssertEqual(chats.chats.first?.thread?.slot, 3)
        XCTAssertEqual(chats.chats.first?.thread?.label, "Thread 3")
    }

    // MARK: - below the limit, and at it, for 1, 2 and 3

    func testBelowTheLimitTheNextThreadIsOfferedAndAtItOneMustClose() {
        for limit in 1...3 {
            for open in 0...limit {
                let (model, _) = model(limit: limit, open: open)
                let threads = model.threads
                XCTAssertEqual(threads.limit, limit)
                XCTAssertEqual(threads.open.count, open, "limit \(limit): every thread the gateway lists is open")
                XCTAssertEqual(threads.atLimit, open == limit, "limit \(limit), \(open) open")
                XCTAssertEqual(threads.freeSlot, open == limit ? nil : open + 1, "limit \(limit), \(open) open")
                let card = model.proposalPresentation(for: Self.proposal())
                if open == limit {
                    XCTAssertEqual(card.kind, .atLimit, "limit \(limit)")
                    XCTAssertEqual(card.title, "Close a thread to start another")
                    XCTAssertEqual(threads.limitChoices(now: Date()).count, limit, "every open thread is offered to close")
                } else {
                    XCTAssertEqual(card.kind, .offer, "limit \(limit), \(open) open")
                    XCTAssertEqual(card.title, "Start Thread \(open + 1)")
                }
                XCTAssertEqual(model.sidebarBarNewThreadEnabled, open < limit, "the narrow bar's plus: limit \(limit), \(open) open")
                XCTAssertEqual(model.boardAnswerAtLimit, open == limit, "the Board's Answer: limit \(limit), \(open) open")
                XCTAssertEqual(model.boardAnswerDefault, open == limit ? nil : .thread)
            }
        }
    }

    func testAThirdThreadOpensAtALimitOfThreeAndAFourthAsksToCloseOne() {
        let (two, sentTwo) = model(limit: 3, open: 2)
        two.newThread()
        XCTAssertFalse(two.newThreadLimitShown)
        XCTAssertEqual(starts(sentTwo).count, 1, "the third thread is asked for")
        XCTAssertNil(starts(sentTwo).first?.close)

        let (three, sentThree) = model(limit: 3, open: 3)
        three.newThread()
        XCTAssertTrue(three.newThreadLimitShown, "the row lists the three to close one")
        XCTAssertEqual(starts(sentThree), [], "nothing opens until one is closed")
        XCTAssertEqual(three.sidebarBarNewThreadHelp, "Three threads are open, which is the most. Close one to start another.")
        three.closeForNewThread(chat: 6)
        XCTAssertEqual(starts(sentThree).map(\.close), [6])
    }

    func testAtALimitOfTwoAThirdIsRefusedAsBefore() {
        for limit in [2, nil] as [Int?] {
            let (model, sent) = model(limit: limit, open: 2)
            XCTAssertEqual(model.threads.limit, 2, "a gateway that sends no limit is one whose limit is two")
            model.newThread()
            XCTAssertTrue(model.newThreadLimitShown)
            XCTAssertEqual(starts(sent), [])
            XCTAssertEqual(model.sidebarBarNewThreadHelp, "Two threads are open, which is the most. Close one to start another.")
            XCTAssertEqual(model.proposalPresentation(for: Self.proposal()).kind, .atLimit)
        }
    }

    /// Threads open under an earlier limit of two are all there once the limit is three, and a third joins them.
    func testThreadsOpenBeforeTheLimitRoseStayOpen() {
        let (model, _) = model(limit: 3, open: 2)
        XCTAssertEqual(model.threads.open.map(\.chat), [4, 5])
        XCTAssertEqual(model.proposalPresentation(for: Self.proposal()).title, "Start Thread 3")
    }

    /// More threads open than the limit allows (the deployment lowered it): all are shown, none is hidden.
    func testThreadsOverALoweredLimitAreStillAllShown() {
        let (model, _) = model(limit: 2, open: 3)
        XCTAssertEqual(model.threads.open.map(\.chat), [4, 5, 6])
        XCTAssertTrue(model.threads.atLimit)
        XCTAssertEqual(model.sidebarThreads.rows(now: Date()).map(\.slot), [0, 1, 2, 3])
        XCTAssertEqual(model.sidebarBarMarks().map(\.glyph), ["A", "1", "2", "3"])
        // The sentences say how many are open, not the limit.
        XCTAssertNil(model.threads.freeSlot)
        XCTAssertFalse(model.sidebarBarNewThreadEnabled)
        XCTAssertEqual(model.sidebarBarNewThreadHelp, "Three threads are open, which is the most. Close one to start another.")
        XCTAssertEqual(NewThreadRow.limitSentence(open: model.threads.open.count), model.sidebarBarNewThreadHelp)
        XCTAssertTrue(model.boardAnswerAtLimit)
        XCTAssertEqual(model.proposalPresentation(for: Self.proposal()).kind, .atLimit)
    }

    /// One open in slot 3 under a limit of two: a thread may open, and it is Thread 1.
    func testUnderALoweredLimitWithRoomTheNextThreadTakesTheLowestSlot() {
        let (model, _) = model(limit: 2, open: 0)
        model.apply(.chatList(ChatList(chats: [Self.main(), Self.thread(6, slot: 3)])))
        XCTAssertFalse(model.threads.atLimit)
        XCTAssertEqual(model.threads.freeSlot, 1)
        XCTAssertEqual(model.proposalPresentation(for: Self.proposal()).title, "Start Thread 1")
    }

    // MARK: - the sentences

    func testEachSentenceNamesTheLimitItWasGiven() {
        XCTAssertEqual(NewThreadRow.limitSentence(open: 1), "A thread is open, which is the most. Close it to start another.")
        XCTAssertEqual(NewThreadRow.limitSentence(open: 2), "Two threads are open, which is the most. Close one to start another.")
        XCTAssertEqual(NewThreadRow.limitSentence(open: 3), "Three threads are open, which is the most. Close one to start another.")
        typealias P = BoardPresentation
        XCTAssertEqual(P.answerAtLimit(open: 1), "One thread is open. Answer in Main, or close a thread first.")
        XCTAssertEqual(P.answerAtLimit(open: 2), "Two threads are open. Answer in Main, or close a thread first.")
        XCTAssertEqual(P.answerAtLimit(open: 3), "Three threads are open. Answer in Main, or close a thread first.")
    }

    /// A limit of 0 turns threads off: the gateway lists no `threads.v1`, and no sentence about a limit is shown.
    func testWithThreadsOffNothingSpeaksOfALimit() {
        let (model, sent) = model(limit: nil, open: 0, threads: false)
        XCTAssertFalse(model.threadsOn)
        XCTAssertFalse(model.canOpenThread)
        XCTAssertFalse(model.sidebarBarShowsNewThread, "no plus, so no tooltip about a limit")
        XCTAssertFalse(model.boardAnswerAtLimit)
        XCTAssertEqual(model.boardAnswerDefault, .main)
        model.newThread()
        XCTAssertFalse(model.newThreadLimitShown)
        XCTAssertEqual(starts(sent), [])
        XCTAssertTrue(ThreadMenuItem.items(threads: model.threads, threadsOn: model.threadsOn).isEmpty)
    }

    // MARK: - three threads on screen

    func testThreeThreadsAreListedKeyedAndReachable() {
        let (model, _) = model(limit: 3, open: 3)
        let rows = model.sidebarThreads.rows(now: Date())
        XCTAssertEqual(rows.map(\.slot), [0, 1, 2, 3], "Main, then the threads by number")
        XCTAssertEqual(rows.map(\.number), [nil, "Thread 1", "Thread 2", "Thread 3"])
        XCTAssertEqual(rows.last?.keyName, "Control-3")
        let menu = ThreadMenuItem.items(threads: model.threads, threadsOn: model.threadsOn)
        XCTAssertEqual(menu.map(\.key), ["0", "1", "2", "3"], "the View menu binds Control-3 to the third")
        let marks = model.sidebarBarMarks()
        XCTAssertEqual(marks.map(\.glyph), ["A", "1", "2", "3"])
        XCTAssertEqual(marks.map(\.slot), [0, 1, 2, 3])
        XCTAssertEqual(marks.filter(\.isCurrent).map(\.slot), [0])
        model.switchToConversation(slot: 3)
        XCTAssertEqual(model.shownChat, 6, "Control-3 goes to Thread 3")
        XCTAssertEqual(model.sidebarBarMarks().filter(\.isCurrent).map(\.slot), [3])
        model.switchToConversation(slot: 0)
        XCTAssertEqual(model.shownChat, 3)
    }

    /// A thread calling from each of three slots has its own card in Main.
    func testEachOfThreeThreadsCallsFromMain() {
        let (model, _) = model(limit: 3, open: 3)
        for chat in 4...6 {
            model.noteThreadTurnFinished(chat: chat, outcome: .done)
        }
        XCTAssertEqual(model.doneCards(in: 3).map(\.slot), [1, 2, 3])
        XCTAssertEqual(model.doneCards(in: 3).last?.goHelp, "Thread 3 (Control-3)")
    }

    // MARK: - three threads fit what holds them

    /// Lays `view` out at `width`, as tall as it wants, and returns that height.
    private func height<V: View>(of view: V, width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// The sidebar's top section is a column of rows: a third thread adds one row's height and
    /// nothing else, at 100% and at 150% text, in Main and in a thread.
    func testAThirdThreadAddsOneRowToTheSidebarsList() {
        for scale in [CGFloat(1), 1.5] {
            for shown in [3, 4] {
                var heights: [CGFloat] = []
                for open in 1...3 {
                    let (model, _) = model(limit: 3, open: open)
                    model.open(chat: shown)
                    heights.append(height(
                        of: SessionSidebar().environmentObject(model).environment(\.textScale, scale),
                        width: ColumnWidths.sidebarDefault))
                }
                let second = heights[1] - heights[0]
                let third = heights[2] - heights[1]
                XCTAssertGreaterThan(second, 20, "a row has a height (\(scale), chat \(shown))")
                XCTAssertEqual(third, second, accuracy: 0.5, "the third thread's row is the second's again (\(scale), chat \(shown))")
            }
        }
    }

    /// The narrow bar with Main and three threads, every button and the meter, is no taller than
    /// the smallest window leaves it; a third thread adds one button and its gap.
    func testTheNarrowBarHoldsThreeThreadsInTheSmallestWindow() {
        let room = Theme.minimumWindowSize.height - (Theme.toolbarHeight + 1)
        var heights: [CGFloat] = []
        for open in 1...3 {
            let (model, _) = model(limit: 3, open: open)
            XCTAssertEqual(model.sidebarBarMarks().count, open + 1)
            XCTAssertNotNil(model.sidebarBarContextChat, "the meter is drawn")
            heights.append(height(
                of: SidebarBar().environmentObject(model).environmentObject(SidebarBarCallouts()),
                width: SidebarBarPresentation.width))
        }
        let step = SidebarBarPresentation.markSide + SidebarBarPresentation.markGap
        XCTAssertEqual(heights[1] - heights[0], step, accuracy: 0.5)
        XCTAssertEqual(heights[2] - heights[1], step, accuracy: 0.5, "the third thread's button is the second's again")
        XCTAssertGreaterThan(heights[2], 300, "the bar was laid out")
        XCTAssertLessThanOrEqual(heights[2], room, "with the meter, in a window \(Theme.minimumWindowSize.height) high")
    }
}
