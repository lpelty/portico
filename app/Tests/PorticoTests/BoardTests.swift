import AppKit
import Combine
import Foundation
import SwiftUI
import XCTest

@testable import Portico

/// v0.36 (PORT-145 to PORT-149): the Board in the app. What the gateway
/// sends is held and drawn as sent; these check the words, the groupings
/// and what each action does, against Bill's spec of 2026-12-23.
@MainActor
final class BoardTests: XCTestCase {

    final class Sent {
        var frames: [ClientMessage] = []
        var stops: [BoardStop] {
            frames.compactMap { if case .boardStop(let stop) = $0 { stop } else { nil } }
        }
    }

    // MARK: - fixtures

    private static let t0 = "2026-12-23T10:00:00Z"
    private static let now = ISO8601DateFormatter().date(from: "2026-12-23T10:06:30Z")!
    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private static let us = Locale(identifier: "en_US")

    private static func agent(
        _ id: String, _ state: BoardAgentRow.State = .working, kind: BoardAgentRow.Kind = .agent, model: String? = nil,
        reason: String? = nil, step: String? = nil, ended: String? = nil, endedWhy: BoardAgentRow.EndedWhy? = nil
    ) -> BoardAgentRow {
        let open = state == .working || state == .needsYou
        return BoardAgentRow(
            id: id, kind: kind, description: "Agent \(id)", state: state, started: t0, ended: ended, step: step,
            model: model, reason: reason, canStop: open, endedWhy: endedWhy)
    }

    private static func task(
        _ id: String, _ state: BoardTaskRow.State = .working, chat: Int = 3, thread: Int? = nil, ownerClosed: Bool = false,
        outcome: BoardTaskRow.Outcome? = nil, started: String = t0, ended: String? = nil, line: String? = nil,
        agents: [BoardAgentRow] = [], endedWhy: BoardAgentRow.EndedWhy? = nil
    ) -> BoardTaskRow {
        BoardTaskRow(
            id: id, chat: chat, name: "Task \(id)", state: state, started: started, thread: thread, ownerClosed: ownerClosed,
            outcome: outcome, ended: ended, line: line, asks: state == .needsYou ? ["card-1"] : [], agents: agents,
            endedWhy: endedWhy)
    }

    private static func hello(board: Bool = true, single: Bool = true) -> HelloServer {
        var hello = HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.36.0", epoch: "e-\(board)",
            brand: Brand(name: "Portico", agentName: "Acme"), actions: [], roots: [], commands: [],
            capabilities: board ? ["board.v1", "threads.v1"] : ["threads.v1"])
        hello.presentation = single ? "single" : nil
        return hello
    }

    private static func chat(_ number: Int, slot: Int? = nil, ended: String? = nil) -> ChatSummary {
        var summary = ChatSummary(chat: number, folder: "/tmp/acme", alias: nil, state: .idle, created: t0)
        summary.title = slot == nil ? "Acme launch plan" : "Pricing review"
        summary.ended = ended
        if let slot {
            summary.parent = 3
            summary.thread = ThreadInfo(label: "Thread \(slot)", slot: slot, parent: 3, brief: "", files: [], openedAt: t0)
        }
        return summary
    }

    private func isolatedSettings() -> Portico.Settings {
        let name = "portico.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return Settings(defaults: defaults)
    }

    /// A connected model with Main (chat 3) and Thread 1 (chat 4), the Board offered and its snapshot in.
    private func model(board: Bool = true, tasks: [BoardTaskRow] = [], view: String = "tasks") -> (AppModel, Sent) {
        let model = AppModel(settings: isolatedSettings())
        let sent = Sent()
        model.outbound = { sent.frames.append($0) }
        model.setConnection(.connected)
        model.apply(.hello(Self.hello(board: board)))
        model.apply(.chatList(ChatList(chats: [Self.chat(3), Self.chat(4, slot: 1)])))
        if board { model.apply(.boardSnapshot(BoardSnapshot(tasks: tasks, view: view))) }
        model.open(chat: 3)
        return (model, sent)
    }

    // MARK: - the frames

    func testTheAppAsksForTheBoardAndReadsItsFrames() throws {
        XCTAssertTrue(HelloClient.appCapabilities.contains("board.v1"))
        let frame = #"{"type":"board.task","ts":"2026-12-23T10:00:00Z","task":{"id":"3:t:1","chat":3,"name":"Compare pricing","state":"needs_you","started":"2026-12-23T10:00:00Z","thread":1,"owner_closed":true,"line":"Wants your OK to send","asks":["c1"],"counts":{"needs_you":1,"stopped":2},"models":["claude-haiku-5-5"],"agents":[{"id":"a1","kind":"shell","description":"npm test","state":"needs_you","started":"2026-12-23T10:00:00Z","parent":"a0","can_stop":true}]}}"#
        guard case .boardTask(let changed) = try JSONDecoder().decode(ServerMessage.self, from: Data(frame.utf8)) else {
            return XCTFail("board.task decodes into its case")
        }
        let task = changed.task
        XCTAssertEqual([task.id, task.name, task.line], ["3:t:1", "Compare pricing", "Wants your OK to send"])
        XCTAssertEqual(task.state, .needsYou)
        XCTAssertEqual(task.thread, 1)
        XCTAssertTrue(task.ownerClosed)
        XCTAssertEqual([task.count(.needsYou), task.count(.stopped), task.count(.working)], [1, 2, 0])
        XCTAssertEqual(task.agents.first?.kind, .shell)
        XCTAssertEqual(task.agents.first?.parent, "a0")
        XCTAssertEqual(task.agents.first?.canStop, true)
        // A row with only what the gateway must send still decodes.
        let bare = #"{"type":"board.snapshot","ts":"2026-12-23T10:00:00Z","tasks":[{"id":"3:t:2","chat":3,"name":"n","state":"finished","started":"2026-12-23T10:00:00Z","outcome":"ended"}],"view":"agents"}"#
        guard case .boardSnapshot(let snapshot) = try JSONDecoder().decode(ServerMessage.self, from: Data(bare.utf8)) else {
            return XCTFail("board.snapshot decodes into its case")
        }
        XCTAssertEqual(snapshot.view, "agents")
        XCTAssertEqual(snapshot.tasks.first?.outcome, .ended)
        XCTAssertEqual(snapshot.tasks.first?.agents, [])
        XCTAssertNil(snapshot.tasks.first?.thread)
    }

    func testStopGoesOutAsBoardStop() throws {
        let data = try JSONEncoder().encode(ClientMessage.boardStop(BoardStop(task: "3:t:1", agent: "a1", id: "r1", ts: Self.t0)))
        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(raw, ["type": "board.stop", "task": "3:t:1", "agent": "a1", "id": "r1", "ts": Self.t0])
    }

    // MARK: - what the app holds

    func testTheBoardIsWhatTheGatewaySentLast() {
        var board = BoardState()
        XCTAssertFalse(board.received)
        board.replace(with: BoardSnapshot(tasks: [Self.task("a"), Self.task("b")], view: "agents"))
        XCTAssertTrue(board.received)
        XCTAssertEqual(board.deploymentView, "agents")
        board.apply(Self.task("a", .needsYou))
        board.apply(Self.task("c"))
        XCTAssertEqual(board.tasks.map(\.id), ["a", "b", "c"], "a changed task keeps its place; a new one is added")
        XCTAssertEqual(board.task("a")?.state, .needsYou)
        board.remove(["a", "c", "nobody"])
        XCTAssertEqual(board.tasks.map(\.id), ["b"])
        board.replace(with: BoardSnapshot(tasks: [Self.task("z")]))
        XCTAssertEqual(board.tasks.map(\.id), ["z"], "a snapshot replaces what was held")
        board.lost()
        XCTAssertEqual(board.tasks, [])
        XCTAssertFalse(board.received)
    }

    // MARK: - getting there (rules 1 to 5)

    func testTheSwitcherOffersBoardOnlyWhereTheGatewayDoes() {
        var menu = SpaceMenuState()
        XCTAssertEqual(menu.visible([]), [.work, .newSpace], "no Board row and no trace of it")
        menu.boardOffered = true
        XCTAssertEqual(menu.visible([]), [.work, .board, .newSpace], "Board sits after Work, above the spaces")
        menu.setQuery("boa", spaces: [])
        XCTAssertEqual(menu.visible([]), [.board])
        XCTAssertEqual(menu.selection, .board)

        let (without, _) = model(board: false)
        XCTAssertFalse(without.boardOffered)
        without.openBoard()
        XCTAssertFalse(without.boardOpen, "a gateway without the Board has no Board to open")
    }

    func testTheSwitchersLineCountsWhatNeedsThePersonAndWhatIsWorking() {
        let tasks = [Self.task("a", .needsYou), Self.task("b"), Self.task("c"), Self.task("d", .finished, outcome: .done)]
        XCTAssertEqual(BoardPresentation.switcherDetail(tasks, known: true), "1 needs you · 2 working")
        XCTAssertEqual(BoardPresentation.switcherDetail([Self.task("a", .needsYou), Self.task("b", .needsYou)], known: true), "2 need you")
        XCTAssertEqual(BoardPresentation.switcherDetail([Self.task("d", .finished, outcome: .done)], known: true), "Nothing is running")
        XCTAssertEqual(BoardPresentation.switcherDetail(tasks, known: false), "Cannot see the agents")
        XCTAssertEqual(BoardPresentation.Summary(tasks).needYouLine, "1 needs you")
        XCTAssertNil(BoardPresentation.Summary([Self.task("b")]).needYouLine)
    }

    func testChoosingBoardOpensTheViewerWideAndWorkPutsTheWindowBack() {
        let (model, _) = model(tasks: [Self.task("a")])
        XCTAssertTrue(model.sidebarVisible)
        XCTAssertFalse(model.viewerColumnShown)
        SpaceMenuState.Entry.board.choose(on: model)
        XCTAssertTrue(model.boardOpen)
        XCTAssertTrue(model.viewerColumnShown)
        XCTAssertTrue(model.layoutFocused, "the Board opens wide")
        XCTAssertFalse(model.sidebarVisible)
        // The viewer's usual button makes it narrow and wide again; the Board stays.
        model.toggleFocus(chat: 3)
        XCTAssertFalse(model.layoutFocused)
        XCTAssertTrue(model.boardOpen)
        XCTAssertTrue(model.viewerColumnShown)
        model.toggleFocus(chat: 3)
        XCTAssertTrue(model.layoutFocused)
        SpaceMenuState.Entry.work.choose(on: model)
        XCTAssertFalse(model.boardOpen)
        XCTAssertFalse(model.layoutFocused)
        XCTAssertTrue(model.sidebarVisible, "the sidebar is back as it was")
        XCTAssertFalse(model.viewerColumnShown, "and the conversation's own viewer is as it was: closed")
    }

    func testOpeningASpaceLeavesTheBoardAndTheBoardLeavesASpace() {
        let (model, _) = model(tasks: [Self.task("a")])
        model.spaces = [SpaceInfo(id: "brief", title: "Brief", icon: "doc", location: "/tmp/brief.md", media: "markdown", updated: Self.t0)]
        model.openBoard()
        model.setOpenSpace("brief")
        XCTAssertFalse(model.boardOpen)
        XCTAssertEqual(model.openSpace, "brief")
        model.openBoard()
        XCTAssertTrue(model.boardOpen)
        XCTAssertNil(model.openSpace)
        XCTAssertTrue(model.windowPageOpen)
    }

    func testAGatewayThatStopsOfferingTheBoardTakesItAway() {
        let (model, _) = model(tasks: [Self.task("a")])
        model.openBoard()
        model.apply(.hello(Self.hello(board: false)))
        XCTAssertFalse(model.boardOpen)
        XCTAssertFalse(model.boardOffered)
        XCTAssertEqual(model.board.tasks, [])
    }

    // MARK: - the task board (rules 6 to 11)

    func testThreeColumnsEachWithItsOwnCards() {
        let tasks = [
            Self.task("w-old", started: "2026-12-23T09:00:00Z"), Self.task("w-new", started: "2026-12-23T10:00:00Z"),
            Self.task("n-new", .needsYou, started: "2026-12-23T10:00:00Z"), Self.task("n-old", .needsYou, started: "2026-12-23T09:00:00Z"),
            Self.task("f-old", .finished, outcome: .done, ended: "2026-12-23T08:00:00Z"),
            Self.task("f-new", .finished, outcome: .failed, ended: "2026-12-23T09:30:00Z"),
        ]
        XCTAssertEqual(BoardPresentation.Column.allCases.map(\.title), ["Needs you", "Working", "Finished"])
        XCTAssertEqual(BoardPresentation.cards(.needsYou, in: tasks).map(\.id), ["n-old", "n-new"], "the longest waiting first")
        XCTAssertEqual(BoardPresentation.cards(.working, in: tasks).map(\.id), ["w-new", "w-old"])
        XCTAssertEqual(BoardPresentation.cards(.finished, in: tasks).map(\.id), ["f-new", "f-old"], "the most recent first")
    }

    func testFinishedShowsTheMostRecentFewAndACountOfTheRest() {
        let finished = (0..<20).map { Self.task("f\($0)", .finished, outcome: .done) }
        let fold = BoardPresentation.fold(finished, limit: BoardPresentation.finishedShown, open: false)
        XCTAssertEqual(fold.shown.count, 8)
        XCTAssertEqual(fold.more, 12)
        XCTAssertEqual(BoardPresentation.fold(finished, limit: 8, open: true).shown.count, 20)
        XCTAssertEqual(BoardPresentation.fold(Array(finished.prefix(8)), limit: 8, open: false).more, 0)
    }

    func testACardSaysWhoHasItAndAClosedThreadSaysSo() {
        XCTAssertEqual(BoardPresentation.owner(Self.task("a"), single: true), "Main")
        XCTAssertEqual(BoardPresentation.owner(Self.task("a", thread: 1), single: true), "Thread 1")
        XCTAssertEqual(
            BoardPresentation.owner(Self.task("a", thread: 1, ownerClosed: true), single: true), "Thread 1, closed",
            "never mistaken for a newer thread that took the same number")
        XCTAssertEqual(BoardPresentation.owner(Self.task("a"), single: false, chatTitle: "Pricing"), "Pricing")
        XCTAssertEqual(BoardPresentation.owner(Self.task("a", chat: 7), single: false), "Conversation 7")
        let (model, _) = model()
        XCTAssertEqual(model.boardOwner(Self.task("a", chat: 4, thread: 1)), "Thread 1")
    }

    func testACardsLineSaysWhatIsAskedWhatIsHappeningOrHowItEnded() {
        func line(_ task: BoardTaskRow) -> String { BoardPresentation.line(task, calendar: Self.utc, locale: Self.us) }
        XCTAssertEqual(line(Self.task("a", .needsYou, line: "Wants your OK to send")), "Wants your OK to send")
        XCTAssertEqual(line(Self.task("a", .needsYou)), "Needs you")
        XCTAssertEqual(line(Self.task("a", line: "Comparing five pricing pages")), "Comparing five pricing pages")
        XCTAssertEqual(line(Self.task("a", line: "  ")), "Working")
        let at = "2026-12-23T09:14:00Z"
        XCTAssertEqual(line(Self.task("a", .finished, outcome: .done, ended: at, line: "ignored")), "Done 9:14 AM")
        XCTAssertEqual(
            line(Self.task("a", .finished, outcome: .failed, ended: at, line: "the source site was down")),
            "Failed 9:14 AM: the source site was down")
        XCTAssertEqual(line(Self.task("a", .finished, outcome: .stopped, ended: at)), "Stopped by you 9:14 AM")
        XCTAssertEqual(line(Self.task("a", .finished, outcome: .ended, ended: at)), "Interrupted 9:14 AM")
        // Failed, stopped by the person and ended without them are three marks (rule 39).
        let marks = [BoardTaskRow.Outcome.done, .failed, .stopped, .ended].map {
            BoardPresentation.mark(Self.task("a", .finished, outcome: $0)).symbol
        }
        XCTAssertEqual(Set(marks).count, 4)
    }

    func testACardCountsItsAgentsAndItsTimeOnlyWhileItRuns() {
        let running = Self.task("a", agents: (0..<38).map { Self.agent("a\($0)") })
        XCTAssertEqual(BoardPresentation.agentsCount(running), "38 agents")
        XCTAssertEqual(BoardPresentation.agentsCount(Self.task("a", agents: [Self.agent("x")])), "1 agent")
        XCTAssertEqual(BoardPresentation.running(running, now: Self.now), "6 m")
        let done = Self.task("a", .finished, outcome: .done, agents: [Self.agent("x", .done)])
        XCTAssertNil(BoardPresentation.agentsCount(done))
        XCTAssertNil(BoardPresentation.running(done, now: Self.now))
    }

    func testANeedsYouCardTakesThePersonToItsConversationAndTheBoardStaysWide() {
        let (model, _) = model(tasks: [Self.task("a", .needsYou, chat: 4, thread: 1)])
        model.openBoard()
        XCTAssertEqual(model.shownChat, 3)
        let task = model.boardTasks[0]
        XCTAssertTrue(model.canOpenConversation(of: task))
        model.openConversation(of: task)
        XCTAssertEqual(model.shownChat, 4, "where the question is waiting")
        XCTAssertTrue(model.boardOpen)
        XCTAssertTrue(model.layoutFocused, "the Board is still wide beside it")
        // A conversation no longer listed cannot be gone to.
        XCTAssertFalse(model.canOpenConversation(of: Self.task("b", chat: 99)))
    }

    // MARK: - a task opened (rules 20 to 26)

    private static var busy: BoardTaskRow {
        task("big", line: "reading 212 new responses", agents: [
            agent("d1", .done, ended: "2026-12-23T10:03:00Z"), agent("w1", model: "claude-haiku-5-5", step: "Bash ls"),
            agent("f1", .failed, reason: "Ran out of turns"), agent("s1", .stopped), agent("n1", .needsYou),
            agent("w2", kind: .shell), agent("e1", .ended), agent("w3", model: "claude-haiku-5-5"), agent("w4", model: "claude-sonnet-5-5"),
        ])
    }

    func testTheOpenedTaskGroupsItsAgentsByStateTroubleFirst() {
        let groups = BoardPresentation.groups(Self.busy)
        XCTAssertEqual(groups.map(\.group.title), ["Need you", "Failed", "Interrupted", "Working", "Stopped by you", "Finished"])
        XCTAssertEqual(groups.map { $0.agents.map(\.id) }, [["n1"], ["f1"], ["e1"], ["w1", "w2", "w3", "w4"], ["s1"], ["d1"]])
        XCTAssertEqual(groups.reduce(0) { $0 + $1.agents.count }, Self.busy.agents.count, "every agent is listed once")
        XCTAssertTrue(BoardPresentation.Group.finished.startsFolded)
        XCTAssertFalse(BoardPresentation.Group.stopped.startsFolded, "Stopped by you starts open: it is how a stop is seen to work")
        XCTAssertFalse(BoardPresentation.Group.failed.startsFolded)
    }

    func testTheCountTilesMatchTheRowsAndStoppedShowsOnlyOnceSomethingWasStopped() {
        let tiles = BoardPresentation.tiles(Self.busy)
        XCTAssertEqual(tiles.map(\.group), [.needsYou, .working, .finished, .failed, .ended, .stopped])
        XCTAssertEqual(tiles.map(\.count), [1, 4, 1, 1, 1, 1])
        let calm = BoardPresentation.tiles(Self.task("a", agents: [Self.agent("w1")]))
        XCTAssertEqual(calm.map(\.group), [.needsYou, .working, .finished, .failed], "no Stopped tile until the person stops something")
        XCTAssertEqual(calm.map(\.count), [0, 1, 0, 0])
    }

    func testALongGroupShowsAFewRowsAndACountOfTheRest() {
        let task = Self.task("a", agents: (0..<24).map { Self.agent("w\($0)") })
        let working = BoardPresentation.agents(.working, in: task)
        let fold = BoardPresentation.fold(working, limit: BoardPresentation.groupShown, open: false)
        XCTAssertEqual(fold.shown.count, 6)
        XCTAssertEqual(fold.more, 18)
        XCTAssertEqual(BoardPresentation.Group.working.moreWord, "working")
    }

    func testARowSaysKindModelTimeAndWhatItIsDoing() {
        let busy = Self.busy
        func row(_ id: String) -> BoardAgentRow { busy.agents.first { $0.id == id }! }
        XCTAssertEqual(BoardPresentation.kind(row("w1")), "Subagent")
        XCTAssertEqual(BoardPresentation.kind(row("w2")), "Process")
        XCTAssertEqual(BoardPresentation.kind(Self.agent("m", kind: .monitor)), "Monitor")
        XCTAssertEqual(BoardPresentation.kind(Self.agent("x", kind: .workflow)), "Workflow agent")
        XCTAssertEqual(BoardPresentation.detail(row("w1")), "Bash ls")
        XCTAssertEqual(BoardPresentation.detail(row("f1")), "Ran out of turns")
        XCTAssertNil(BoardPresentation.detail(row("d1")))
        XCTAssertEqual(BoardPresentation.time(row("w1"), now: Self.now), "6 m")
        XCTAssertEqual(BoardPresentation.time(row("d1"), now: Self.now), "3 m", "a finished agent's time is how long it ran")
        XCTAssertEqual(BoardPresentation.modelName("claude-haiku-5-5"), "Haiku 5.5")
        XCTAssertEqual(BoardPresentation.modelName("claude-sonnet-5-5-20261001"), "Sonnet 5.5")
        XCTAssertEqual(BoardPresentation.modelName("claude-opus-5-5[1m]"), "Opus 5.5")
        XCTAssertEqual(BoardPresentation.modelName("us.anthropic.claude-haiku-5-5"), "Haiku 5.5")
        XCTAssertEqual(BoardPresentation.modelName("some-other-model"), "some-other-model", "an unknown name is shown as given")
    }

    func testTheTopOfTheTaskSaysStateOwnerTimeAndModels() {
        XCTAssertEqual(BoardPresentation.stateLine(Self.busy), "Working · reading 212 new responses")
        XCTAssertEqual(
            BoardPresentation.metaLine(Self.busy, owner: "Thread 1", now: Self.now),
            "Started by Thread 1 · running 6 m · Haiku 5.5 × 2, Sonnet 5.5 × 1")
        let plain = Self.task("a", agents: [Self.agent("w1")])
        XCTAssertEqual(
            BoardPresentation.metaLine(plain, owner: "Main", now: Self.now), "Started by Main · running 6 m",
            "no models named: none shown, never zero or none")
        let done = Self.task("a", .finished, outcome: .done, ended: "2026-12-23T10:04:00Z")
        XCTAssertEqual(BoardPresentation.metaLine(done, owner: "Main", now: Self.now), "Started by Main · ran 4 m")
    }

    func testOpeningATaskAndBackToTheBoard() {
        let (model, _) = model(tasks: [Self.busy])
        model.openBoard()
        model.showBoardTask("big")
        XCTAssertEqual(model.boardTaskOpen, "big")
        model.showBoardTask(nil)
        XCTAssertNil(model.boardTaskOpen)
        XCTAssertTrue(model.boardOpen, "Back returns to the board, not to Work")
    }

    func testStoppingOneAgentSendsItAtOnceAndStopAllAsksFirst() {
        let (model, sent) = model(tasks: [Self.busy])
        model.stopBoardAgent(task: "big", agent: "w1")
        XCTAssertEqual(sent.stops.map(\.task), ["big"])
        XCTAssertEqual(sent.stops.map(\.agent), ["w1"])
        XCTAssertNil(model.boardStopAllAsking, "stopping one does not ask")
        XCTAssertTrue(model.isStopping(task: "big", agent: "w1"))
        XCTAssertFalse(model.isStopping(task: "big", agent: "w2"))

        model.stopBoardTask("big", confirmed: false)
        XCTAssertEqual(model.boardStopAllAsking, "big")
        XCTAssertEqual(sent.stops.count, 1, "nothing is sent until the person says yes")
        XCTAssertEqual(
            BoardPresentation.stopAllQuestion(Self.busy), "Stop all 5 agents on “Task big”? What they have done so far stays.")
        model.stopBoardTask("big", confirmed: true)
        XCTAssertNil(model.boardStopAllAsking)
        XCTAssertEqual(sent.stops.count, 2)
        XCTAssertNil(sent.stops[1].agent, "Stop all names the task and no agent")
        XCTAssertTrue(model.isStopping(task: "big", agent: "w2"))
    }

    func testAStopIsAnsweredByTheRowTheGatewaySendsAndARefusalShowsItsReason() {
        let (model, sent) = model(tasks: [Self.task("t", agents: [Self.agent("w1"), Self.agent("w2")])])
        model.stopBoardAgent(task: "t", agent: "w1")
        model.apply(.boardTask(BoardTaskChanged(task: Self.task("t", agents: [Self.agent("w1", .stopped), Self.agent("w2")]))))
        XCTAssertFalse(model.isStopping(task: "t", agent: "w1"))
        XCTAssertEqual(model.boardTasks[0].agents.map(\.state), [.stopped, .working], "it shows as the gateway says: stopped by the person")

        model.stopBoardAgent(task: "t", agent: "w2")
        let id = try! XCTUnwrap(sent.stops.last?.id)
        model.apply(.error(ErrorMessage(code: "board.stop_failed", message: "it could not be stopped: no such task", id: id)))
        XCTAssertFalse(model.isStopping(task: "t", agent: "w2"))
        XCTAssertEqual(model.boardStopProblem, "it could not be stopped: no such task")
        model.stopBoardAgent(task: "t", agent: "w2")
        XCTAssertNil(model.boardStopProblem, "the next stop clears the last one's reason")
    }

    func testOnlyWhatCanStillBeStoppedOffersStop() {
        XCTAssertTrue(BoardPresentation.canStopAll(Self.busy))
        XCTAssertFalse(BoardPresentation.canStopAll(Self.task("a", .finished, outcome: .done, agents: [Self.agent("d", .done)])))
    }

    // MARK: - the agents view (rules 27 to 31)

    func testTheAgentsViewPutsEveryAgentOnceUnderItsTask() {
        let tasks = [Self.busy, Self.task("small", agents: [Self.agent("x1"), Self.agent("x2", .done)])]
        XCTAssertEqual(BoardPresentation.AgentColumn.allCases.map(\.title), ["Needs you", "Working", "Finished", "Stopped or failed"])
        var seen = 0
        for column in BoardPresentation.AgentColumn.allCases {
            let groups = BoardPresentation.agentGroups(column, in: tasks)
            seen += groups.reduce(0) { $0 + $1.agents.count }
            XCTAssertEqual(BoardPresentation.agentCount(column, in: tasks), groups.reduce(0) { $0 + $1.agents.count })
        }
        XCTAssertEqual(seen, tasks.reduce(0) { $0 + $1.agents.count })
        XCTAssertEqual(BoardPresentation.agentGroups(.working, in: tasks).map(\.task.id), ["big", "small"])
        XCTAssertEqual(BoardPresentation.agentGroups(.stoppedOrFailed, in: tasks).first?.agents.map(\.id), ["f1", "s1", "e1"])
        XCTAssertEqual(BoardPresentation.agentGroups(.needsYou, in: tasks).map(\.task.id), ["big"], "a task with nobody in the column has no group there")
        XCTAssertEqual(BoardPresentation.agentsLine(tasks), "10 agents · 1 process")
    }

    func testAnAgentCardSaysWhyItStoppedAndItsModelOrKind() {
        XCTAssertEqual(BoardPresentation.agentCardTitle(Self.agent("f", .failed, reason: "ran out of turns")), "Agent f: ran out of turns")
        XCTAssertEqual(BoardPresentation.agentCardTitle(Self.agent("s", .stopped)), "Agent s: stopped by you")
        XCTAssertEqual(BoardPresentation.agentCardTitle(Self.agent("w")), "Agent w")
        XCTAssertEqual(BoardPresentation.agentCardNote(Self.agent("w", model: "claude-haiku-5-5")), "Haiku 5.5")
        XCTAssertEqual(BoardPresentation.agentCardNote(Self.agent("w", kind: .shell)), "Process")
    }

    func testTheDeploymentsViewOpensFirstAndThePersonsChoiceIsKept() {
        let (model, _) = model(tasks: [Self.busy], view: "agents")
        XCTAssertEqual(model.boardView, .agents, "the deployment chooses which view opens first")
        model.setBoardView(.tasks)
        XCTAssertEqual(model.boardView, .tasks)
        model.apply(.boardSnapshot(BoardSnapshot(tasks: [], view: "agents")))
        XCTAssertEqual(model.boardView, .tasks, "the person's last choice is remembered after that")
        XCTAssertEqual(BoardPresentation.view(chosen: nil, deployment: "nonsense"), .tasks)
    }

    // MARK: - scale (done-when 12)

    func testThreeHundredAgentsOnTwentyTasksAreTwentyCardsAndFoldedGroups() {
        let tasks = (0..<20).map { t in Self.task("t\(t)", agents: (0..<15).map { Self.agent("t\(t)a\($0)") }) }
        XCTAssertEqual(tasks.reduce(0) { $0 + $1.agents.count }, 300)
        XCTAssertEqual(BoardPresentation.cards(.working, in: tasks).count, 20, "the Tasks view shows a card per task, none per agent")
        let groups = BoardPresentation.agentGroups(.working, in: tasks)
        XCTAssertEqual(groups.count, 20)
        let drawn = groups.reduce(0) { $0 + BoardPresentation.fold($1.agents, limit: BoardPresentation.agentsShown, open: false).shown.count }
        XCTAssertEqual(drawn, 60, "each group shows a few and a count: 60 cards drawn, not 300")
        XCTAssertEqual(BoardPresentation.fold(groups[0].agents, limit: BoardPresentation.agentsShown, open: false).more, 12)
        XCTAssertEqual(BoardPresentation.agentsLine(tasks), "300 agents")
    }

    // MARK: - what moves a card (rules 35 to 41)

    func testTheBoardShowsNothingAsCurrentWhileItCannotSeeTheGateway() {
        let (model, sent) = model(tasks: [Self.busy])
        XCTAssertTrue(model.boardKnown)
        XCTAssertEqual(model.boardTasks.count, 1)
        model.stopBoardAgent(task: "big", agent: "w1")
        model.setConnection(.disconnected)
        XCTAssertFalse(model.boardKnown)
        XCTAssertEqual(model.boardTasks, [], "no stale card is shown as current")
        XCTAssertFalse(model.isStopping(task: "big", agent: "w1"))
        model.stopBoardAgent(task: "big", agent: "w2")
        XCTAssertEqual(sent.stops.count, 1, "and nothing can be stopped from a board that cannot see")
        // Connected again, it still knows nothing until the gateway says.
        model.setConnection(.connected)
        XCTAssertFalse(model.boardKnown)
        model.apply(.boardSnapshot(BoardSnapshot(tasks: [Self.task("after")])))
        XCTAssertTrue(model.boardKnown)
        XCTAssertEqual(model.boardTasks.map(\.id), ["after"], "after a restart the board is what the gateway now says")
    }

    func testClearedTasksLeaveAndAPageOpenOnOneGoesBackToTheBoard() {
        let done = Self.task("done", .finished, outcome: .done)
        let (model, _) = model(tasks: [done, Self.busy])
        model.openBoard()
        model.showBoardTask("done")
        model.apply(.boardCleared(BoardCleared(tasks: ["done"])))
        XCTAssertEqual(model.boardTasks.map(\.id), ["big"], "only finished work clears; work still running stays")
        XCTAssertNil(model.boardTaskOpen)
        XCTAssertTrue(model.boardOpen)
    }

    func testACardMovesOnlyWhenTheGatewaySaysSo() {
        let (model, _) = model(tasks: [Self.task("a", agents: [Self.agent("w1")])])
        // The conversation's own events do not move a card: only a board frame does.
        model.apply(.chatState(ChatState(chat: 3, state: .idle)))
        XCTAssertEqual(model.boardTasks[0].state, .working)
        model.apply(.boardTask(BoardTaskChanged(task: Self.task("a", .needsYou, line: "Wants your OK to send", agents: [Self.agent("w1", .needsYou)]))))
        XCTAssertEqual(BoardPresentation.cards(.needsYou, in: model.boardTasks).map(\.id), ["a"])
        XCTAssertEqual(BoardPresentation.cards(.working, in: model.boardTasks), [])
        model.apply(.boardTask(BoardTaskChanged(task: Self.task("a", .finished, outcome: .done, agents: [Self.agent("w1", .done)]))))
        XCTAssertEqual(BoardPresentation.cards(.finished, in: model.boardTasks).map(\.id), ["a"])
    }

    // MARK: - width and the keyboard (rules 32, 33; done-when 16)

    func testNarrowBecomesSectionsAndTheArrowsStopAtTheEnds() {
        XCTAssertTrue(BoardPresentation.isWide(900))
        XCTAssertFalse(BoardPresentation.isWide(440), "at the viewer's usual width the columns are sections of one list")
        let order = ["a", "b", "c"]
        XCTAssertEqual(BoardPresentation.step(from: nil, by: 1, in: order), "a")
        XCTAssertEqual(BoardPresentation.step(from: nil, by: -1, in: order), "c")
        XCTAssertEqual(BoardPresentation.step(from: "a", by: 1, in: order), "b")
        XCTAssertEqual(BoardPresentation.step(from: "c", by: 1, in: order), "c")
        XCTAssertEqual(BoardPresentation.step(from: "a", by: -1, in: order), "a")
        XCTAssertEqual(BoardPresentation.step(from: "gone", by: 1, in: order), "a", "a card that left gives its place to the first")
        XCTAssertNil(BoardPresentation.step(from: "a", by: 1, in: []))
    }

    // MARK: - v0.36.1

    /// PORT-161: the views watch the model, and the choice is kept in the settings, a separate
    /// object. Setting the view must announce a change on the model or nothing redraws.
    @MainActor
    func testSettingTheBoardViewAnnouncesAChangeOnTheModel() {
        let (model, _) = model(tasks: [Self.busy])
        var announced = 0
        let watching = model.objectWillChange.sink { announced += 1 }
        model.setBoardView(.agents)
        watching.cancel()
        XCTAssertGreaterThanOrEqual(announced, 1, "the Board redraws when the person picks Agents")
        XCTAssertEqual(model.boardView, .agents)
    }

    /// PORT-162: where there is a Main session (the single presentation,
    /// the one whose owner label is "Main") the note names it as a session;
    /// elsewhere the words are unchanged.
    func testTheFinishedNoteNamesTheMainSessionWhereThereIsOne() {
        XCTAssertEqual(BoardPresentation.clearsNote(single: true), "Clears when you close the Main session")
        XCTAssertEqual(BoardPresentation.clearsNote(single: false), "Clears when its session ends")
        XCTAssertEqual(BoardPresentation.owner(Self.task("a"), single: true), "Main")
    }

    /// PORT-160: a card's changing text never changes the card's height.
    @MainActor
    func testACardsTextKeepsItsHeightAtOneRowOrTwo() {
        func height(_ text: String) -> CGFloat {
            NSHostingView(rootView: Text(text).font(.system(size: 12)).boardCardRows().frame(width: 180)).fittingSize.height
        }
        let short = height("Reading")
        let long = height("Comparing five pricing pages against last quarter's published list")
        let longer = height(String(repeating: "Comparing five pricing pages against the list. ", count: 6))
        XCTAssertEqual(short, long, accuracy: 0.5, "one row of text takes the room of two")
        XCTAssertEqual(long, longer, accuracy: 0.5, "text past two rows is cut, not given a third")
    }

    // MARK: v0.37 (PORT-159): the empty Board

    func testAnEmptyColumnSaysWhatLandsThere() {
        typealias P = BoardPresentation
        XCTAssertEqual(
            P.emptyLine(.needsYou, single: true),
            "Work that has stopped to ask you something: a question, or an OK before it goes on.")
        XCTAssertEqual(
            P.emptyLine(.working, single: true),
            "Work an agent has handed off, such as a batch of subagents or a long job in the background.")
        XCTAssertEqual(
            P.emptyLine(.finished, single: true),
            "What is done, failed or stopped. It clears when you start a new session in Main.")
        XCTAssertEqual(
            P.emptyLine(.finished, single: false), "What is done, failed or stopped. It clears when its session ends.",
            "with several conversations there is no Main to name")
        XCTAssertEqual(P.nothingRunning, "Nothing is running")
        XCTAssertEqual(P.emptyDetail, "Work an agent hands off in a conversation shows up here by itself.")
        XCTAssertEqual(P.nothingRunningSummary, "Nothing running")
    }

    func testTheHeadlineShowsOnlyWhileEveryColumnIsEmpty() {
        typealias P = BoardPresentation
        XCTAssertTrue(P.showsHeadline([]))
        XCTAssertFalse(P.showsHeadline([Self.task("a", .working)]))
        XCTAssertFalse(P.showsHeadline([Self.task("d", .finished, outcome: .done)]), "a finished card is a card")
    }

    func testAtZeroNothingIsColoured() {
        typealias P = BoardPresentation
        XCTAssertFalse(P.nameColoured(.needsYou, count: 0))
        XCTAssertTrue(P.nameColoured(.needsYou, count: 1))
        XCTAssertFalse(P.nameColoured(.working, count: 3), "only Needs you is ever named in the waiting colour")
        XCTAssertFalse(P.dotColoured(count: 0))
        XCTAssertTrue(P.dotColoured(count: 2))
    }

    func testNarrowASectionWithNothingInItIsAlwaysOpen() {
        typealias P = BoardPresentation
        XCTAssertFalse(P.sectionFolded(.finished, folded: [.finished], count: 0), "Finished starts folded, but empty its line shows")
        XCTAssertTrue(P.sectionFolded(.finished, folded: [.finished], count: 4))
        XCTAssertFalse(P.sectionFolded(.working, folded: [.finished], count: 4))
    }

    // MARK: v0.37 (PORT-176): Interrupted, and why

    func testInterruptedWorkSaysWhyWhereTheGatewaySawIt() {
        typealias P = BoardPresentation
        let at = "2026-12-23T10:12:00Z"
        func line(_ why: BoardAgentRow.EndedWhy?) -> String {
            P.line(
                Self.task("a", .finished, outcome: .ended, ended: at, endedWhy: why),
                calendar: Self.utc, locale: Self.us)
        }
        XCTAssertEqual(line(.restart), "Interrupted 10:12 AM: Portico restarted")
        XCTAssertEqual(line(.engine), "Interrupted 10:12 AM: its conversation quit unexpectedly")
        XCTAssertEqual(line(nil), "Interrupted 10:12 AM", "a reason nobody saw is not made up")
        XCTAssertEqual(P.detail(Self.agent("e", .ended, endedWhy: .restart), brand: "Acme"), "Acme restarted")
        XCTAssertEqual(
            P.line(Self.task("a", .finished, outcome: .ended, ended: at, endedWhy: .restart), brand: "Acme", calendar: Self.utc, locale: Self.us),
            "Interrupted 10:12 AM: Acme restarted", "the app's name is the deployment's")
        XCTAssertNil(P.detail(Self.agent("e", .ended)))
        XCTAssertEqual(P.agentCardTitle(Self.agent("e", .ended)), "Agent e: interrupted")
    }

    func testTheReasonIsReadFromTheGatewayAndAnOlderOrNewerGatewayIsNoReason() throws {
        func task(_ extra: String) throws -> BoardTaskRow {
            let json = """
                {"id": "t", "chat": 1, "name": "N", "state": "finished", "started": "2026-12-23T10:00:00Z",
                 "outcome": "ended"\(extra),
                 "agents": [{"id": "a", "kind": "agent", "description": "d", "state": "ended",
                             "started": "2026-12-23T10:00:00Z"\(extra)}]}
                """
            return try JSONDecoder().decode(BoardTaskRow.self, from: Data(json.utf8))
        }
        let restart = try task(#", "ended_why": "restart""#)
        XCTAssertEqual(restart.endedWhy, .restart)
        XCTAssertEqual(restart.agents.first?.endedWhy, .restart)
        XCTAssertEqual(try task(#", "ended_why": "engine""#).endedWhy, .engine)
        XCTAssertNil(try task("").endedWhy, "a gateway from before the reason")
        let unknown = try task(#", "ended_why": "meteor""#)
        XCTAssertNil(unknown.endedWhy, "a reason this build does not know is no reason, and the task still reads")
        XCTAssertNil(unknown.agents.first?.endedWhy)
    }

    func testInterruptedHasItsOwnMarkGroupAndTileAfterFailed() {
        typealias P = BoardPresentation
        XCTAssertEqual(P.Mark.ended.symbol, "powerplug")
        XCTAssertNotEqual(P.Mark.ended.symbol, P.Mark.failed.symbol)
        XCTAssertNotEqual(P.Mark.ended.symbol, P.Mark.stopped.symbol, "never the person's own stop")
        XCTAssertEqual(P.tiles(Self.busy).map(\.group.title), ["Need you", "Working", "Finished", "Failed", "Interrupted", "Stopped by you"])
        let none = Self.task("t", agents: [Self.agent("w", .working)])
        XCTAssertFalse(P.tiles(none).contains { $0.group == .ended }, "shown only when there is one")
        XCTAssertEqual(P.Group.ended.moreWord, "interrupted")
    }

    func testAnEmptyBoardsHeaderSaysNothingRunningInEitherView() {
        typealias P = BoardPresentation
        XCTAssertEqual(P.headerSummary([], agents: false), "Nothing running")
        XCTAssertEqual(P.headerSummary([], agents: true), "Nothing running", "the Agents view was the saved choice")
        let one = [Self.task("a", agents: [Self.agent("w")])]
        XCTAssertEqual(P.headerSummary(one, agents: true), P.agentsLine(one))
        XCTAssertEqual(P.headerSummary(one, agents: false), P.Summary(one).line)
    }
}
