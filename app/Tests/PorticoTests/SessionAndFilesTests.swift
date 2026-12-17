import Foundation
import XCTest

@testable import Portico

/// v0.2 in the model: the single-session presentation (S1/S2/S5), renewing,
/// context and compaction, and the files work (Quick, quick open, the
/// document view, text search, Obsidian). Model-only, like AppModelTests.
@MainActor
final class SessionAndFilesTests: XCTestCase {

    // MARK: - helpers

    final class Sent {
        var frames: [ClientMessage] = []
        func types() -> [String] { frames.map(\.type) }
    }

    private func model() throws -> (AppModel, Sent) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "portico-v02-\(UUID().uuidString)"))
        let model = AppModel(settings: Settings(defaults: defaults))
        let sent = Sent()
        model.outbound = { sent.frames.append($0) }
        return (model, sent)
    }

    private func hello(
        single: Bool = true, canLog: Bool = true,
        capabilities: [String] = ["files", "sessions", "files.search", "context", "idle.v1"],
        roots: [Root] = []
    ) -> HelloServer {
        HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.2.0", epoch: "e",
            brand: Brand(name: "Portico", agentName: "Agent"), actions: [], roots: roots, commands: [],
            capabilities: capabilities, presentation: single ? "single" : "multiple", canLog: canLog)
    }

    private func session(
        _ chat: Int, ended: String? = nil, logged: Bool? = nil, parent: Int? = nil, title: String? = nil,
        compactions: Int? = nil, percent: Double? = nil, folder: String = "/tmp/demo", workSince: String? = nil
    ) -> ChatSummary {
        ChatSummary(
            chat: chat, folder: folder, alias: nil, state: ended == nil ? .idle : .stopped,
            created: "2026-10-27T11:42:00Z", title: title, ended: ended, logged: logged, parent: parent,
            compactions: compactions, contextPercent: percent, workSince: workSince)
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // MARK: - protocol tolerance

    func testV01HelloAndRecordsDecodeWithDefaults() throws {
        let hello = try JSONDecoder().decode(HelloServer.self, from: Data("""
            {"protocol":1,"gateway_version":"0.1.0","epoch":"e","brand":{"name":"P","agent_name":"A"},
             "actions":[],"roots":[],"commands":[],"capabilities":["files"],"ts":"2026-10-27T12:00:00Z"}
            """.utf8))
        XCTAssertFalse(hello.isSingle, "no presentation means the v0.1 chat list")
        XCTAssertNil(hello.canLog)
        let record = try JSONDecoder().decode(ChatSummary.self, from: Data("""
            {"chat":3,"folder":"/tmp","state":"idle","created":"2026-10-27T12:00:00Z"}
            """.utf8))
        XCTAssertNil(record.ended)
        XCTAssertNil(record.contextPercent)
    }

    // MARK: - launch

    func testSingleLaunchContinuesTheLiveSessionFromTheWelcome() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(12, ended: "2026-10-26T10:00:00Z", logged: true), session(14), session(13, ended: "2026-10-27T11:40:00Z")])))
        // v0.6 (Y1): the welcome continues Session 14; it is loaded, not shown.
        XCTAssertNil(model.selected)
        XCTAssertEqual(model.continuingSession, 14)
        XCTAssertEqual(sent.types().last, "chat.open")
        XCTAssertEqual(model.earlierSessions.map(\.chat), [13, 12], "ended sessions, newest first")
    }

    func testSingleWithNoSessionShowsTheStartScreen() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [])))
        XCTAssertNil(model.selected)
    }

    func testMultiplePresentationDoesNotAutoOpen() throws {
        let (model, _) = try model()
        model.apply(.hello(hello(single: false)))
        model.apply(.chatList(ChatList(chats: [session(1)])))
        XCTAssertNil(model.selected, "the v0.1 chat list is unchanged")
        XCTAssertFalse(model.canRenew(chat: 1))
    }

    func testEarlierSearchFiltersByTitle() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [
            session(10, ended: "2026-10-23T10:00:00Z", title: "Pricing notes"),
            session(11, ended: "2026-10-24T10:00:00Z", title: "Onboarding study"),
            session(12),
        ])))
        XCTAssertEqual(model.earlierSessions(matching: "pric").map(\.chat), [10])
        XCTAssertEqual(model.earlierSessions(matching: "  ").map(\.chat), [11, 10])
    }

    // MARK: - renewing

    func testRenewSendsSessionRenewWithLogAndSwitchesOnRenewed() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(canLog: true)))
        model.apply(.chatList(ChatList(chats: [session(14, title: "Q3 synthesis")])))
        model.renew(chat: 14)
        guard case .sessionRenew(let renew)? = sent.frames.last else { return XCTFail("expected session.renew, got \(sent.types())") }
        XCTAssertEqual(renew.chat, 14)
        XCTAssertTrue(renew.log)
        XCTAssertTrue(model.isRenewing(chat: 14))
        model.renew(chat: 14)
        XCTAssertEqual(sent.types().filter { $0 == "session.renew" }.count, 1, "one renew at a time")

        model.apply(.sessionRenewed(SessionRenewed(
            ended: session(14, ended: "2026-10-27T13:40:00Z", logged: true, title: "Q3 synthesis"),
            next: session(15, parent: 14), id: renew.id)))
        XCTAssertFalse(model.isRenewing(chat: 14))
        XCTAssertEqual(model.selected, 15)
        XCTAssertEqual(model.liveSession?.chat, 15)
        XCTAssertEqual(model.earlierSessions.map(\.chat), [14])
        XCTAssertTrue(model.isEnded(chat: 14))
        XCTAssertEqual(sent.types().last, "chat.open")
    }

    func testRenewWithoutALogStepSaysSo() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(canLog: false)))
        model.apply(.chatList(ChatList(chats: [session(2)])))
        model.renew(chat: 2)
        guard case .sessionRenew(let renew)? = sent.frames.last else { return XCTFail("expected session.renew") }
        XCTAssertFalse(renew.log)
    }

    func testTypingNewAloneRenewsInSingleAndIsTextOtherwise() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(4)])))
        model.setDraft(" /new ", for: 4)
        model.sendMessage(chat: 4, text: " /new ")
        XCTAssertEqual(sent.types().last, "session.renew")
        XCTAssertEqual(model.draft(for: 4), "", "the composer clears")

        model.sendMessage(chat: 4, text: "/new please")
        XCTAssertEqual(sent.types().last, "message.send", "only /new alone renews")

        let (multi, multiSent) = try self.model()
        multi.apply(.hello(hello(single: false)))
        multi.apply(.chatList(ChatList(chats: [session(4)])))
        multi.sendMessage(chat: 4, text: "/new")
        XCTAssertEqual(multiSent.types().last, "message.send", "multiple presentation sends it as text")
    }

    func testRenewNeedsTheSessionsCapability() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(capabilities: ["files"])))
        model.apply(.chatList(ChatList(chats: [session(4)])))
        model.renew(chat: 4)
        XCTAssertFalse(sent.types().contains("session.renew"))
    }

    func testRefusedRenewIsNoLongerBusy() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(4)])))
        model.renew(chat: 4)
        guard case .sessionRenew(let renew)? = sent.frames.last else { return XCTFail() }
        model.apply(.error(ErrorMessage(code: "chat.busy", message: "busy", chat: 4, id: renew.id)))
        XCTAssertFalse(model.isRenewing(chat: 4))
        XCTAssertEqual(model.status[4], "busy")
    }

    // MARK: - context, compaction, the nudge

    func testContextUsageReachesTheCardAndTheStrip() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1, percent: 40)])))
        XCTAssertEqual(model.contextPercent(for: 1), 40, "the record's value until a usage arrives")
        XCTAssertNil(model.modelName(for: 1))
        model.apply(.contextUsage(ContextUsage(chat: 1, percent: 62.4, model: "claude-sonnet-5-5")))
        XCTAssertEqual(model.contextPercent(for: 1), 62.4)
        XCTAssertEqual(model.modelName(for: 1), "claude-sonnet-5-5")
        let strip = model.statusStrip(gateway: .running(port: 1))
        XCTAssertEqual(strip.modelText, "Claude Sonnet 5.5")
        XCTAssertEqual(StatusStripPresentation.modelDisplayName("claude-opus-4-1-20250805"), "Claude Opus 4.1")
        XCTAssertEqual(StatusStripPresentation.modelDisplayName("gpt-6"), "gpt-6")
        XCTAssertFalse(strip.text.contains("context"), "the context is on the session card only (v0.11, item 64)")
    }

    func testCompactionDrawsALineLiveAndInReplay() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1)])))
        model.apply(.chatCompacted(ChatCompacted(chat: 1, trigger: "auto", seq: 5)))
        model.apply(.chatCompacted(ChatCompacted(chat: 1, trigger: "auto", seq: 5)))
        XCTAssertEqual(model.compactions(for: 1), 1, "a re-sent frame is not applied twice")

        model.apply(.chatHistory(ChatHistory(chat: 1, events: [
            .turnStarted(TurnStarted(chat: 1, turn: 1)),
            .chatCompacted(ChatCompacted(chat: 1, trigger: "auto")),
            .chatCompacted(ChatCompacted(chat: 1, trigger: "manual")),
        ], truncated: false)))
        let lines = (model.transcripts[1] ?? []).filter { if case .compacted = $0 { true } else { false } }
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(model.compactions(for: 1), 2)
    }

    // v0.35 (CF2): by the day, never by the meter.

    private func at(_ stamp: String) -> Date { SessionTime.parse(stamp)! }

    /// A model whose one session's earliest unlogged work is from `workSince`, not yet come back to.
    private func worked(_ workSince: String?, canLog: Bool = true) throws -> AppModel {
        let (model, _) = try model()
        model.apply(.hello(hello(canLog: canLog)))
        model.cameBack = false
        model.apply(.chatList(ChatList(chats: [session(4, compactions: 9, percent: 99, workSince: workSince)])))
        return model
    }

    func testNoNudgeAtAnyLevelOrCount() throws {
        let model = try worked("2026-12-15T09:00:00Z")
        model.noteCameBack(now: at("2026-12-15T15:00:00Z"), calendar: utc)
        XCTAssertFalse(model.shouldNudge(chat: 4), "99%, nine summaries, work from today only")
        let logged = try worked(nil)
        logged.noteCameBack(now: at("2026-12-15T15:00:00Z"), calendar: utc)
        XCTAssertFalse(logged.shouldNudge(chat: 4), "nothing new since the log")
    }

    func testWorkFromAnEarlierDayNudgesOnlyOnComingBack() throws {
        let model = try worked("2026-12-14T23:50:00Z")
        XCTAssertFalse(model.shouldNudge(chat: 4), "the day changed while working: not until the next return")
        model.noteCameBack(now: at("2026-12-15T00:10:00Z"), calendar: utc)
        XCTAssertTrue(model.shouldNudge(chat: 4))
        // A turn begins: it goes, and its end does not bring it back.
        model.apply(.chatState(ChatState(chat: 4, state: .working, unlogged: true, workSince: "2026-12-14T23:50:00Z")))
        XCTAssertFalse(model.shouldNudge(chat: 4))
        model.noteCameBack(now: at("2026-12-15T00:20:00Z"), calendar: utc)
        XCTAssertFalse(model.shouldNudge(chat: 4), "never in the middle of a turn")
        model.apply(.chatState(ChatState(chat: 4, state: .idle, unlogged: true, workSince: "2026-12-14T23:50:00Z")))
        XCTAssertFalse(model.shouldNudge(chat: 4))
        model.noteCameBack(now: at("2026-12-15T00:30:00Z"), calendar: utc)
        XCTAssertTrue(model.shouldNudge(chat: 4))
        // Logged: nothing left to offer.
        model.apply(.chatState(ChatState(chat: 4, state: .idle, unlogged: false)))
        XCTAssertFalse(model.shouldNudge(chat: 4))
    }

    func testOpeningTheAppCountsAsComingBack() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.noteCameBack()
        XCTAssertFalse(model.shouldNudge(chat: 4), "no sessions known yet")
        model.apply(.chatList(ChatList(chats: [session(4, workSince: "2026-10-27T12:00:00Z")])))
        XCTAssertTrue(model.shouldNudge(chat: 4))
    }

    func testNotNowHoldsForTheDayThroughARelaunch() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "portico-v035-\(UUID().uuidString)"))
        func launch() -> AppModel {
            let model = AppModel(settings: Settings(defaults: defaults))
            model.apply(.hello(hello()))
            model.cameBack = false
            model.apply(.chatList(ChatList(chats: [session(4, workSince: "2026-12-11T12:00:00Z")])))
            return model
        }
        let first = launch()
        first.noteCameBack(now: at("2026-12-15T09:00:00Z"), calendar: utc)
        XCTAssertTrue(first.shouldNudge(chat: 4))
        first.dismissNudge(chat: 4, now: at("2026-12-15T09:01:00Z"), calendar: utc)
        XCTAssertFalse(first.shouldNudge(chat: 4))
        let second = launch()
        second.noteCameBack(now: at("2026-12-15T18:00:00Z"), calendar: utc)
        XCTAssertFalse(second.shouldNudge(chat: 4))
        second.noteCameBack(now: at("2026-12-16T09:00:00Z"), calendar: utc)
        XCTAssertTrue(second.shouldNudge(chat: 4), "the next day")
    }

    func testTheNudgeNamesTheDay() {
        let us = Locale(identifier: "en_US")
        func says(_ since: String, canLog: Bool = true) -> String {
            NudgePresentation.sentence(
                workSince: since, canLog: canLog, now: at("2026-12-15T09:00:00Z"), calendar: utc, locale: us)
        }
        XCTAssertEqual(says("2026-12-14T09:00:00Z"), "This session has work from yesterday that isn't logged. Log it and start fresh for the next goal.")
        XCTAssertEqual(says("2026-12-11T09:00:00Z"), "This session has work from Friday that isn't logged. Log it and start fresh for the next goal.")
        XCTAssertEqual(says("2026-12-08T09:00:00Z"), "This session has work from Dec 8 that isn't logged. Log it and start fresh for the next goal.")
        XCTAssertEqual(says("2026-12-14T09:00:00Z", canLog: false), "This session started yesterday. Start fresh for the next goal.")
        XCTAssertEqual(says("2026-12-11T09:00:00Z", canLog: false), "This session started on Friday. Start fresh for the next goal.")
    }

    // v0.35 (CF1 row B, CF3).

    func testAnOlderGatewaysPercentageIsNotShown() throws {
        // Before v0.35 it was the room used before the next summary: 88 there is about 35 of the window.
        let (model, _) = try model()
        model.apply(.hello(hello(capabilities: ["files", "sessions", "context"])))
        model.apply(.chatList(ChatList(chats: [session(1, percent: 88)])))
        XCTAssertNil(model.contextPercent(for: 1))
        model.apply(.contextUsage(ContextUsage(chat: 1, percent: 88, model: "claude-opus-5-5")))
        XCTAssertNil(model.contextPercent(for: 1))
        XCTAssertEqual(model.modelName(for: 1), "claude-opus-5-5", "the model's name still shows")
    }

    func testTheMetersShowTheWholeWindowAndTheMark() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        var record = session(1, percent: 12)
        record.contextCompactPercent = 36.7
        model.apply(.chatList(ChatList(chats: [record])))
        XCTAssertEqual(model.contextCompactPercent(for: 1), 36.7)
        model.apply(.contextUsage(ContextUsage(chat: 1, percent: 35.2, compactPercent: 46.7)))
        XCTAssertEqual(model.contextPercent(for: 1), 35.2)
        XCTAssertEqual(model.contextCompactPercent(for: 1), 46.7, "the mark follows the setting")
        model.apply(.contextUsage(ContextUsage(chat: 1, model: "m")))
        XCTAssertNil(model.contextPercent(for: 1), "the window is not known: no figure, not an old one")
        XCTAssertNil(model.contextCompactPercent(for: 1))

        XCTAssertEqual(ContextMeterPresentation.tip(percent: 35.2, compactPercent: 36.7), "35% of the context window · summarizes at about 37%")
        XCTAssertEqual(ContextMeterPresentation.tip(percent: 71, compactPercent: nil), "71% of the context window")
        XCTAssertEqual(ContextMeterPresentation.fill(percent: 50, length: 200, minimum: 4), 100)
        XCTAssertEqual(ContextMeterPresentation.fill(percent: 0, length: 200, minimum: 4), 4)
        XCTAssertEqual(ContextMeterPresentation.mark(compactPercent: 40, length: 200, thickness: 2), 80)
        XCTAssertEqual(ContextMeterPresentation.mark(compactPercent: 100, length: 200, thickness: 2), 199)
        XCTAssertNil(ContextMeterPresentation.mark(compactPercent: nil, length: 200))
        // v0.35.4: with no reading the meter still shows, empty.
        XCTAssertEqual(ContextMeterPresentation.figure(nil), "–")
        XCTAssertEqual(ContextMeterPresentation.fill(percent: nil, length: 200, minimum: 4), 0)
        XCTAssertEqual(ContextMeterPresentation.tip(percent: nil, compactPercent: 36.7), "No context reading yet")
        XCTAssertEqual(ContextMeterPresentation.spoken(nil), "Context, no reading yet")
        XCTAssertEqual(ContextMeterPresentation.spoken(35.2), "Context 35 percent")
    }

    func testAnIdleSummaryHasItsOwnWordsAndCounts() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1)])))
        model.apply(.chatCompacted(ChatCompacted(chat: 1, trigger: "idle", seq: 5)))
        XCTAssertEqual(model.compactions(for: 1), 1)
        guard case .compacted(_, let trigger)? = model.transcripts[1]?.last else { return XCTFail() }
        XCTAssertEqual(CompactedLine.text(trigger: trigger), "Summarized while idle.")
        XCTAssertEqual(CompactedLine.text(trigger: "auto"), "Earlier in this session was summarized to make room.")
    }

    func testTheIdleSwitchIsTheGateways() throws {
        XCTAssertEqual(GeneralSettingsPresentation.sectionTitles(capabilities: ["idle.v1"]), ["Folder", "Viewer", "Conversation"])
        let (model, sent) = try model()
        model.apply(.hello(hello(capabilities: ["files", "sessions"])))
        model.setIdleSummaries(false)
        XCTAssertFalse(sent.types().contains("idle.settings"), "a gateway without it is sent nothing")
        model.apply(.hello(hello(capabilities: ["sessions", "idle.v1"])))
        model.apply(.idleState(IdleState(enabled: true)))
        model.setIdleSummaries(false)
        guard case .idleSettings(let message)? = sent.frames.last else { return XCTFail() }
        XCTAssertFalse(message.enabled)
        XCTAssertEqual(model.idleState?.enabled, false)
        model.apply(.idleState(IdleState(enabled: true, problem: "Not saved: x.", id: message.id)))
        XCTAssertEqual(model.idleState?.enabled, true, "it was not saved: the switch goes back and says why")
        model.apply(.hello(hello(capabilities: ["files", "sessions"])))
        XCTAssertNil(model.idleState)
    }

    // MARK: - what the frames say

    func testSessionLinesAndTimes() {
        // v0.7 decision 1: the full form, on a pinned clock, zone and locale.
        let us = Locale(identifier: "en_US")
        let sameDay = SessionTime.parse("2026-10-27T15:00:00Z")!
        let parent = SessionPresentation(summary: session(13, ended: "2026-10-27T11:40:00Z", logged: true, title: "Interview codebook"))
        XCTAssertEqual(parent.parentLine(now: sameDay, calendar: utc, locale: us), "Session 13 · Interview codebook · logged today, 11:40 AM")
        XCTAssertEqual(
            parent.parentLine(now: SessionTime.parse("2026-10-28T15:00:00Z")!, calendar: utc, locale: us),
            "Session 13 · Interview codebook · logged yesterday, 11:40 AM")
        let unlogged = SessionPresentation(summary: session(13, ended: "2026-10-27T11:40:00Z", logged: false))
        XCTAssertEqual(unlogged.parentLine(now: sameDay, calendar: utc, locale: us), "Session 13 · not logged")
        // Log session, then New without logging again: logged, at the log's time.
        var loggedEarlier = session(13, ended: "2026-10-27T11:40:00Z")
        loggedEarlier.loggedAt = "2026-10-27T11:10:00Z"
        XCTAssertEqual(
            SessionPresentation(summary: loggedEarlier).parentLine(now: sameDay, calendar: utc, locale: us),
            "Session 13 · logged today, 11:10 AM")
        let current = SessionPresentation(summary: session(14, title: "Q3 synthesis"))
        XCTAssertEqual(current.startedLine(now: sameDay, calendar: utc, locale: us), "Started today, 11:42 AM · Q3 synthesis")
        XCTAssertEqual(current.startedSecondLine(now: sameDay, calendar: utc, locale: us), "Session 14 · started today, 11:42 AM")
        XCTAssertEqual(
            current.startedLine(now: SessionTime.parse("2026-10-27T12:00:00Z")!, calendar: utc, locale: us),
            "Started 18 min ago · Q3 synthesis", "within the hour, relative")

        let start = SessionTime.parse("2026-10-27T11:42:00Z")!
        XCTAssertEqual(SessionTime.age(since: start, now: start.addingTimeInterval(2 * 3600 + 120)), "2 h")
        XCTAssertEqual(SessionTime.age(since: start, now: start.addingTimeInterval(12 * 60)), "12 m")
        XCTAssertNotNil(SessionTime.parse("2026-10-27T11:42:00.123Z"), "fractional seconds parse too")
    }

    // MARK: - Quick: touched and pinned

    private func tool(_ chat: Int, _ id: String, _ tool: String, path: String, seq: Int) -> ServerMessage {
        .toolStarted(ToolStarted(chat: chat, turn: 1, toolUseId: id, tool: tool, summary: path, input: ["file_path": .string(path)], seq: seq))
    }

    func testTouchedFilesComeFromToolEventsNewestFirst() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        model.apply(tool(1, "a", "Read", path: "/tmp/demo/P01.md", seq: 1))
        model.apply(tool(1, "b", "Read", path: "notes/P02.md", seq: 2))
        model.apply(tool(1, "c", "Write", path: "/tmp/demo/Q3.md", seq: 3))
        model.apply(tool(1, "d", "Read", path: "/tmp/demo/P01.md", seq: 4))
        model.apply(.toolStarted(ToolStarted(chat: 1, turn: 1, toolUseId: "e", tool: "Bash", summary: "ls -la", input: ["command": .string("ls")], seq: 5)))
        let touched = model.touchedFiles(chat: 1)
        XCTAssertEqual(touched.map(\.path), ["/tmp/demo/P01.md", "/tmp/demo/Q3.md", "/tmp/demo/notes/P02.md"])
        XCTAssertEqual(touched.map(\.wrote), [false, true, false])
    }

    func testChangedFilesAreWritesOnlyNewestFirstWithTheirLastTime() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        func started(_ id: String, _ tool: String, _ path: String, _ ts: String, seq: Int) -> ServerMessage {
            .toolStarted(ToolStarted(chat: 1, turn: 1, toolUseId: id, tool: tool, summary: path, input: ["file_path": .string(path)], seq: seq, ts: ts))
        }
        func finished(_ id: String, ok: Bool = true, _ ts: String, seq: Int) -> ServerMessage {
            .toolFinished(ToolFinished(chat: 1, turn: 1, toolUseId: id, ok: ok, summary: "", seq: seq, ts: ts))
        }
        model.apply(started("a", "Write", "mobile-ui.html", "2026-10-28T09:10:00Z", seq: 1))
        model.apply(finished("a", "2026-10-28T09:11:00Z", seq: 2))
        model.apply(started("b", "Read", "/tmp/demo/notes.md", "2026-10-28T09:12:00Z", seq: 3))
        model.apply(started("c", "Edit", "/tmp/demo/plan.md", "2026-10-28T09:12:30Z", seq: 4))
        model.apply(finished("c", ok: false, "2026-10-28T09:12:40Z", seq: 5))
        model.apply(started("d", "Edit", "/tmp/demo/mobile-ui.html", "2026-10-28T09:13:00Z", seq: 6))
        model.apply(finished("d", "2026-10-28T09:14:00Z", seq: 7))

        let changed = model.changedFiles(chat: 1)
        XCTAssertEqual(changed.map(\.path), ["/tmp/demo/mobile-ui.html"], "no reads, no failed edits, one row per file")
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(
            changed.first?.time(now: SessionTime.parse("2026-10-28T15:00:00Z")!, calendar: utc, locale: us), "9:14 AM",
            "the last change's time, compact (v0.7 decision 1)")
        XCTAssertEqual(changed.first?.time(now: SessionTime.parse("2026-10-28T09:20:00Z")!, calendar: utc, locale: us), "6 min ago")
    }

    /// v0.34.4 (PORT-130): a file the agent commented on is a changed file.
    /// The comment tools name their file as `path`; listing comments is a read.
    func testAFileTheAgentCommentedOnIsChanged() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        func call(_ id: String, _ tool: String, _ path: String, ok: Bool = true, seq: Int) {
            model.apply(.toolStarted(ToolStarted(chat: 1, turn: 1, toolUseId: id, tool: tool, summary: "", input: ["path": .string(path)], seq: seq, ts: "2026-12-14T09:10:00Z")))
            model.apply(.toolFinished(ToolFinished(chat: 1, turn: 1, toolUseId: id, ok: ok, summary: "", seq: seq + 1, ts: "2026-12-14T09:1\(seq):00Z")))
        }
        call("a", "mcp__portico__comments_list", "read-only.md", seq: 1)
        call("b", "mcp__portico__comment_add", "review.md", seq: 3)
        call("c", "mcp__portico__comment_reply", "/tmp/demo/answers.md", seq: 5)
        call("d", "mcp__portico__comment_add", "refused.md", ok: false, seq: 7)
        call("e", "mcp__files__write_file", "/tmp/demo/other-tool.md", seq: 9)
        let changed = model.changedFiles(chat: 1)
        XCTAssertEqual(changed.map(\.path), ["/tmp/demo/answers.md", "/tmp/demo/review.md"], "newest first; no list, no failed add, no other write tool's `path`")
        XCTAssertEqual(changed.last?.at, SessionTime.parse("2026-12-14T09:13:00Z"), "the time the comment was added")
        XCTAssertFalse(model.touchedFiles(chat: 1).contains { $0.path.hasSuffix("read-only.md") }, "listing comments names no file, as before")
    }

    func testDeclinedOrBlockedWritesAreNotChanged() throws {
        let (model, _) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        func write(_ id: String, _ path: String, seq: Int) -> ServerMessage {
            .toolStarted(ToolStarted(chat: 1, turn: 1, toolUseId: id, tool: "Write", summary: path, input: ["file_path": .string(path)], seq: seq, ts: "2026-10-28T09:10:00Z"))
        }
        model.apply(write("a", "test.csv", seq: 1))
        model.apply(.cardAnswered(CardAnswered(chat: 1, id: "card-a", toolUseId: "a", outcome: .declined, seq: 2)))
        // The engine reports the refusal as the tool's result, which may read as ok.
        model.apply(.toolFinished(ToolFinished(chat: 1, turn: 1, toolUseId: "a", ok: true, summary: "", seq: 3, ts: "2026-10-28T09:10:05Z")))
        model.apply(write("b", "secrets.env", seq: 4))
        model.apply(.cardAnswered(CardAnswered(chat: 1, id: "card-b", toolUseId: "b", outcome: .blocked, seq: 5)))
        model.apply(write("c", "notes.md", seq: 6))
        model.apply(.cardAnswered(CardAnswered(chat: 1, id: "card-c", toolUseId: "c", outcome: .once, seq: 7)))
        model.apply(.toolFinished(ToolFinished(chat: 1, turn: 1, toolUseId: "c", ok: true, summary: "", seq: 8, ts: "2026-10-28T09:11:00Z")))

        XCTAssertEqual(model.changedFiles(chat: 1).map(\.path), ["/tmp/demo/notes.md"])
    }

    func testPinsPersistInSettings() throws {
        let suite = "portico-pins-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: Settings(defaults: defaults))
        model.toggleBookmark("/tmp/demo/Q3.md")
        model.toggleBookmark("/tmp/demo/plan.md")
        XCTAssertTrue(model.isBookmarked("/tmp/demo/Q3.md"))
        XCTAssertEqual(Settings(defaults: defaults).pinnedFiles, ["/tmp/demo/Q3.md", "/tmp/demo/plan.md"])
        model.toggleBookmark("/tmp/demo/Q3.md")
        XCTAssertEqual(Settings(defaults: defaults).pinnedFiles, ["/tmp/demo/plan.md"])
    }

    // MARK: - quick open

    func testQuickOpenRanksPinnedThenTouchedThenPrefix() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(roots: [Root(name: "Research vault", path: "/vault")])))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        model.listFiles(chat: 1, root: "Research vault", path: "Reports")
        guard case .filesList(let request)? = sent.frames.last else { return XCTFail() }
        model.apply(.filesList(FilesList(root: "Research vault", path: "Reports", entries: [
            Entry(name: "Q2-synthesis.md", dir: false), Entry(name: "Q3-synthesis.md", dir: false),
            Entry(name: "synthesis-template.md", dir: false), Entry(name: "other.md", dir: false),
            Entry(name: "Archive", dir: true),
        ], id: request.id)))
        model.toggleBookmark("/vault/Reports/Q3-synthesis.md")
        model.apply(tool(1, "a", "Read", path: "/vault/Reports/Q2-synthesis.md", seq: 1))

        let items = model.quickOpenItems(chat: 1, query: "synth")
        XCTAssertEqual(items.map(\.name), ["Q3-synthesis.md", "Q2-synthesis.md", "synthesis-template.md"])
        XCTAssertTrue(items[0].pinned)
        XCTAssertTrue(items[1].touched)
        XCTAssertEqual(items[0].location, "Research vault / Reports")
        XCTAssertEqual(model.quickOpenItems(chat: 1, query: "").count, 4, "empty query lists every file, no folders")
    }

    func testPrefetchIsBoundedAndSkipsHiddenFolders() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(roots: [])))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        model.prefetchFiles(chat: 1)
        guard case .filesList(let top)? = sent.frames.last else { return XCTFail("expected files.list, got \(sent.types())") }
        XCTAssertEqual(top.path, "")
        let dirs = (0..<40).map { Entry(name: "d\($0)", dir: true) } + [Entry(name: ".git", dir: true)]
        model.apply(.filesList(FilesList(root: "chat", path: "", entries: dirs, id: top.id)))
        sent.frames.removeAll()
        model.prefetchFiles(chat: 1)
        let asked = sent.frames.compactMap { if case .filesList(let r) = $0 { r.path } else { nil } }
        XCTAssertEqual(asked.count, AppModel.prefetchInFlight, "a few at a time")
        XCTAssertFalse(asked.contains(".git"))
    }

    // MARK: - the document view and search

    func testDocumentViewSwitchesTheSidebarToQuickAndBack() throws {
        let (model, _) = try model()
        XCTAssertEqual(model.filesTab, .folder)
        model.openDocumentView(file: "/tmp/demo/Q3.md")
        XCTAssertTrue(model.documentMode)
        XCTAssertEqual(model.filesTab, .bookmarks)
        XCTAssertEqual(model.documentFile, "/tmp/demo/Q3.md")
        model.reveal(file: "/tmp/demo/plan.md", in: 1)
        XCTAssertEqual(model.documentFile, "/tmp/demo/plan.md", "quick open lands in the document view while it is open")
        model.toggleDocumentView()
        XCTAssertFalse(model.documentMode)
        XCTAssertEqual(model.filesTab, .folder)
        model.reveal(file: "/tmp/demo/plan.md", in: 1)
        XCTAssertEqual(model.current[1]?.location, "/tmp/demo/plan.md", "otherwise it opens in the viewer")
    }

    func testComposerAimedAtTheOpenFileAttachesIt() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello()))
        model.apply(.chatList(ChatList(chats: [session(1)])))
        model.attach(["/tmp/a.md"], to: 1)
        model.sendMessage(chat: 1, text: "What is this?", about: "/tmp/demo/Q3.md")
        guard case .messageSend(let message)? = sent.frames.last else { return XCTFail() }
        XCTAssertEqual(message.attachments, ["/tmp/a.md", "/tmp/demo/Q3.md"])
    }

    func testSearchSendsOnePerRootAndGathersHits() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(roots: [Root(name: "projects", path: "/Users/someone/projects")])))
        model.apply(.chatList(ChatList(chats: [session(1, folder: "/tmp/demo")])))
        model.selected = 1
        model.searchFiles(chat: 1, query: "synthesis")
        let searches = sent.frames.compactMap { if case .filesSearch(let s) = $0 { s } else { nil } }
        XCTAssertEqual(searches.map(\.root), ["chat", "projects"])
        XCTAssertTrue(model.fileSearch?.isSearching == true)
        model.apply(.filesResults(FilesResults(root: "projects", query: "synthesis", hits: [Hit(path: "demo/Q3-synthesis.md", snippet: "Across…")], id: searches[1].id)))
        XCTAssertEqual(model.fileSearch?.hits.map(\.absolutePath), ["/Users/someone/projects/demo/Q3-synthesis.md"])
        model.apply(.filesResults(FilesResults(root: "chat", query: "synthesis", hits: [], id: searches[0].id)))
        XCTAssertFalse(model.fileSearch?.isSearching == true)
        // A stale answer goes nowhere; an empty query clears the search.
        model.apply(.filesResults(FilesResults(root: "chat", query: "x", hits: [Hit(path: "x.md")], id: "old")))
        XCTAssertEqual(model.fileSearch?.hits.count, 1)
        model.searchFiles(chat: 1, query: " ")
        XCTAssertNil(model.fileSearch)
    }

    func testSearchNeedsTheCapability() throws {
        let (model, sent) = try model()
        model.apply(.hello(hello(capabilities: ["files"])))
        model.apply(.chatList(ChatList(chats: [session(1)])))
        model.searchFiles(chat: 1, query: "x")
        XCTAssertFalse(sent.types().contains("files.search"))
        XCTAssertNil(model.fileSearch)
    }

    func testObsidianURLEncodesThePath() {
        XCTAssertEqual(
            Obsidian.url(path: "/Users/me/My Vault/Q3 & notes.md")?.absoluteString,
            "obsidian://open?path=%2FUsers%2Fme%2FMy%20Vault%2FQ3%20%26%20notes.md")
    }

    /// v0.11 (69): the viewer offers Open in Obsidian only for a file in
    /// a vault: some folder above it holds `.obsidian/`.
    func testObsidianVaultIsTheNearestFolderWithItsSettings() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("portico-vault-\(UUID().uuidString)")
        let vault = base.appendingPathComponent("Notes")
        let deep = vault.appendingPathComponent("projects/round-2")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        // A file named .obsidian is not a vault's settings folder.
        let other = base.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appendingPathComponent(".obsidian"))
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }

        XCTAssertEqual(Obsidian.vault(containing: deep.appendingPathComponent("synthesis.md").path), vault.path)
        XCTAssertEqual(Obsidian.vault(containing: vault.appendingPathComponent("index.md").path), vault.path)
        XCTAssertNil(Obsidian.vault(containing: other.appendingPathComponent("a.md").path))
        XCTAssertNil(Obsidian.vault(containing: base.appendingPathComponent("loose.md").path))
    }

    /// v0.11 (69), measured since v0.14: the open buttons keep their
    /// words while the header has room, icons with tooltips when it has not
    /// (the thresholds themselves are `HeaderFitTests`).
    func testViewerHeaderLabelsOnlyWhenWide() {
        let alone = HeaderFit.Widths(title: 180, note: 0, chipFull: 0, chipShort: 0, chipCount: 0,
                                     buttonsLabelled: 125, buttonsIcons: 30, fixed: 108)
        XCTAssertTrue(HeaderFit.step(available: 420, alone).labelled)
        XCTAssertFalse(HeaderFit.step(available: 380, alone).labelled)
        XCTAssertTrue(HeaderFit.step(available: nil, alone).labelled, "not measured yet: words")
    }

    /// v0.11 (70): CHANGED THIS SESSION shows five rows in the folder
    /// list, the rest behind "N more".
    func testChangedThisSessionShowsFiveUntilAskedForMore() {
        XCTAssertEqual(ChangedFiles.shown(count: 3, expanded: false), 3)
        XCTAssertEqual(ChangedFiles.shown(count: 9, expanded: false), 5)
        XCTAssertEqual(ChangedFiles.shown(count: 9, expanded: true), 9)
    }

    func testTitleFromFirstMessageMatchesTheGatewayRule() {
        XCTAssertEqual(SessionPresentation.title(from: "\n  Pull the themes out  \nsecond line"), "Pull the themes out")
        XCTAssertNil(SessionPresentation.title(from: "  \n \n"))
        XCTAssertEqual(SessionPresentation.title(from: String(repeating: "a", count: 80)), String(repeating: "a", count: 60) + "…")
        XCTAssertEqual(
            SessionPresentation.title(from: "Plan the interview codebook for the Q3 research synthesis, with themes and quotes"),
            "Plan the interview codebook for the Q3 research synthesis…")
    }
}

// MARK: - column widths

@MainActor
final class ColumnWidthTests: XCTestCase {
    func testWebPagesAndPrototypesGetTheCanvasWidthEverythingElseReads() {
        XCTAssertEqual(ColumnWidths.Fit(media: .html), .canvas)
        XCTAssertEqual(ColumnWidths.Fit(media: .url), .canvas)
        for media in [Media.markdown, .text, .pdf, .image, .other] {
            XCTAssertEqual(ColumnWidths.Fit(media: media), .reading, "\(media)")
        }
        XCTAssertEqual(ColumnWidths.Fit(media: nil), .reading)
    }

    func testEachFitRemembersItsOwnWidthAcrossLaunches() throws {
        let suite = "portico-widths-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = Settings(defaults: defaults)
        XCTAssertEqual(first.viewerWidth(for: .reading), 440)
        XCTAssertEqual(first.viewerWidth(for: .canvas), 640)
        XCTAssertEqual(first.sidebarWidth, 260)
        first.setViewerWidth(900, for: .canvas)
        first.sidebarWidth = 330
        let again = Settings(defaults: defaults)
        XCTAssertEqual(again.viewerWidth(for: .canvas), 900)
        XCTAssertEqual(again.viewerWidth(for: .reading), 440, "widening a prototype leaves documents alone")
        XCTAssertEqual(again.sidebarWidth, 330)
    }

    func testAWideWindowKeepsTheRememberedWidthsAndTheConversationTakesTheRest() {
        let w = ColumnWidths.fit(sidebar: 300, viewer: 700, window: 2000)
        XCTAssertEqual(w.sidebar, 300)
        XCTAssertEqual(w.viewer, 700)
    }

    func testANarrowWindowNarrowsTheViewerFirstThenTheSidebar() {
        // 300 + 700 + 420 = 1420: 220 too wide, all of it from the viewer.
        var w = ColumnWidths.fit(sidebar: 300, viewer: 700, window: 1200)
        XCTAssertEqual(w.sidebar, 300)
        XCTAssertEqual(w.viewer, 480)
        // The viewer stops at 320, then the sidebar gives, down to 200.
        w = ColumnWidths.fit(sidebar: 300, viewer: 700, window: 960)
        XCTAssertEqual(w.viewer, 320)
        XCTAssertEqual(w.sidebar, 220)
        w = ColumnWidths.fit(sidebar: 300, viewer: 700, window: 700)
        XCTAssertEqual(w.viewer, 320)
        XCTAssertEqual(w.sidebar, 200)
        // A hidden column stays hidden and gives the space to the others.
        w = ColumnWidths.fit(sidebar: nil, viewer: 700, window: 1000)
        XCTAssertNil(w.sidebar)
        XCTAssertEqual(w.viewer, 580)
    }

    func testDraggingClampsToTheMinimumsAndLeavesTheConversationItsShare() {
        XCTAssertEqual(ColumnWidths.clampSidebar(50), 200)
        XCTAssertEqual(ColumnWidths.clampSidebar(900), 480)
        XCTAssertEqual(ColumnWidths.clampViewer(100, sidebar: 260, window: 1440), 320)
        XCTAssertEqual(ColumnWidths.clampViewer(2000, sidebar: 260, window: 1440), 760)
        XCTAssertEqual(ColumnWidths.clampViewer(2000, sidebar: 0, window: 1440), 1020)
    }

    func testDeepFoldersIndentLessPastFourLevels() {
        XCTAssertEqual(FileTree.indent(depth: 0), 0)
        XCTAssertEqual(FileTree.indent(depth: 4), 56)
        XCTAssertEqual(FileTree.indent(depth: 5), 62)
        XCTAssertEqual(FileTree.indent(depth: 9), 86)
    }
}
