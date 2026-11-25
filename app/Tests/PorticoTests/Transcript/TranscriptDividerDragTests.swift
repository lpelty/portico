import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37 / PORT-69: a person drags the viewer divider for over five seconds beside a
/// conversation of about 800 rows: a width step every 16 ms, 737 down to 417 and back.
/// The main thread never stalls over 250 ms; at the end the end stays in view; scrolled
/// up, the same reply stays at the top within 4 pt on every step.
@MainActor
final class TranscriptDividerDragTests: TranscriptHostedTestCase {
    static let stallLimit: Double = 250
    /// A drag that takes longer than this for its 427 steps (7 s when nothing stalls) has frozen.
    static let frozenAfter: Double = 60

    private func assertNoFreeze(_ result: Drag, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(result.stall, Self.stallLimit, "\(what): no main-thread stall over 250 ms", file: file, line: line)
        XCTAssertGreaterThanOrEqual(result.seconds, 5, "\(what): at least five seconds of drag", file: file, line: line)
        XCTAssertLessThan(result.seconds, Self.frozenAfter, "\(what): the drag kept its pace", file: file, line: line)
    }

    func testADividerDragAtTheEndNeverStallsAndKeepsTheEndInView() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        let rows = TranscriptEntry.entries(model.transcripts[3] ?? []).count
        settle(hosted)
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: nil)
        print("PORT37 drag-end rows=\(rows) \(result.summary) toEndAfter=\(Int(Self.toEnd(hosted)))")
        assertNoFreeze(result, "at the end")
        XCTAssertEqual(result.endLost, 0, "the end stayed in view on every step")
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 4, "the end is in view when the drag stops")
    }

    func testADividerDragScrolledToTheMiddleNeverStallsAndKeepsTheSameRowAtTheTop() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        settle(hosted)
        scrollUp(hosted, toFraction: 0.5)
        settle(hosted)
        let before = try XCTUnwrap(Self.topText(in: hosted.scroll), "a reply starts in view")
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: before)
        let after = Self.replies(in: hosted.scroll).first { $0.text == before.text }
        print("PORT37 drag-middle \(result.summary) before=\(before) after=\(String(describing: after))")
        assertNoFreeze(result, "in the middle")
        XCTAssertEqual(result.topLost, 0, "the same reply at the top within 4 pt on every step")
        XCTAssertEqual(Double(after?.dy ?? -1000), Double(before.dy), accuracy: 4, "and when the drag stops")
    }

    /// The same drag at the end while a reply streams into the chat and a row above the
    /// view changes height: the turn's agents row (one line while they run) becomes its
    /// record (a block for each agent) when they finish.
    func testADividerDragAtTheEndWhileAReplyStreamsAndARowAboveChangesHeight() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.turnStarted(TurnStarted(chat: 3, turn: 249, seq: next())))
        model.apply(.userText(UserText(chat: 3, turn: 249, text: "Question 249 from Jordan", seq: next())))
        model.apply(.chatState(ChatState(chat: 3, state: .working, seq: next())))
        let agents = (1...6).map { "agent-\($0)" }
        for (index, id) in agents.enumerated() {
            model.apply(.toolStarted(ToolStarted(
                chat: 3, turn: 249, toolUseId: "t-\(id)", tool: "Task", summary: "Agent \(id)", input: [:], seq: next())))
            model.apply(.agentStarted(AgentStarted(
                chat: 3, turn: 249, id: id, toolUseId: "t-\(id)", description: "Checking the Acme notes, part \(index + 1)",
                kind: "subagent", workflowId: nil, phase: nil, background: nil, seq: next())))
        }
        // A reply long enough to put the agents row above the view.
        model.apply(.textDelta(TextDelta(
            chat: 3, turn: 249,
            text: "Answer 249. " + (0..<8).map { TranscriptSample.paragraph($0, sentences: 6) }.joined(separator: "\n\n"), seq: next())))
        settle(hosted)
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 4, "following the reply at the end")
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: nil) { step in
            if step % 4 == 0 {
                model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: " More of the reply, step \(step), as it is written.", seq: next())))
            }
            if step == 120 {
                for id in agents {
                    model.apply(.agentFinished(AgentFinished(chat: 3, id: id, outcome: .done, summary: "Done.", seq: next())))
                }
            }
        }
        print("PORT37 drag-end-streaming \(result.summary) toEndAfter=\(Int(Self.toEnd(hosted)))")
        assertNoFreeze(result, "at the end, streaming")
        XCTAssertEqual(result.endLost, 0, "the end stayed in view on every step")
        settle(hosted)
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 4, "the end is in view once everything has settled")
    }

    /// The same drag scrolled to the middle while a reply streams in at the end and a tool
    /// row far above the view changes height (it fails: a line of why is drawn under it).
    func testADividerDragInTheMiddleWhileAReplyStreamsAndARowAboveChangesHeight() throws {
        let model = try sample(turns: 248, openTool: 20)
        let hosted = try host(model, width: 737)
        defer { hosted.window.close() }
        settle(hosted)
        scrollUp(hosted, toFraction: 0.5)
        settle(hosted)
        let before = try XCTUnwrap(Self.topText(in: hosted.scroll), "a reply starts in view")
        var seq = 200_000
        func next() -> Int { seq += 1; return seq }
        model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: "Answer 249. It begins.", seq: next())))
        let result = drag(hosted, from: 737, to: 417, trips: 3, top: before) { step in
            if step % 4 == 0 {
                model.apply(.textDelta(TextDelta(chat: 3, turn: 249, text: " More of the reply, step \(step), as it is written.", seq: next())))
            }
            if step == 120 {
                model.apply(.toolFinished(ToolFinished(
                    chat: 3, turn: 20, toolUseId: TranscriptSample.openToolID(turn: 20), ok: false,
                    summary: "The file could not be read: no such file in the folder.", seq: next())))
            }
        }
        let stopped = Self.replies(in: hosted.scroll).first { $0.text == before.text }
        settle(hosted)
        let after = Self.replies(in: hosted.scroll).first { $0.text == before.text }
        print("PORT37 drag-middle-streaming \(result.summary) before=\(before) stopped=\(String(describing: stopped)) settled=\(String(describing: after))")
        assertNoFreeze(result, "in the middle, streaming")
        XCTAssertEqual(result.topLost, 0, "the same reply at the top within 4 pt on every step")
        XCTAssertEqual(Double(after?.dy ?? -1000), Double(before.dy), accuracy: 4, "and once everything has settled")
    }
}
