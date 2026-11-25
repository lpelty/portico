import AppKit
import SwiftUI

@testable import Portico

/// PORT-37: a sample conversation of varied rows for the hosted transcript tests: person
/// messages, tool rows, tool runs, replies from one line to eight paragraphs, lists and
/// code. About 3.2 rows a turn: 31 turns are about 100 rows, 93 about 300, 248 about 800.
@MainActor
enum TranscriptSample {
    private static let sentences = [
        "Sam asked Priya about the Acme launch plan and the reply ran long.",
        "The second draft moves the pricing table above the fold and trims the intro.",
        "Jordan flagged two open questions on the rollout order for the Northwind accounts.",
        "Nothing in the config needed to change; the defaults already cover that case.",
        "The export job finished in four minutes and wrote 1,204 rows to the shared sheet.",
        "I compared both branches and the only difference is the retry policy on uploads.",
        "That leaves the migration, which is the part with real risk if the order is wrong.",
        "Here is what I would do first, and what can wait until the review on Thursday.",
    ]

    static func paragraph(_ seed: Int, sentences count: Int) -> String {
        (0..<count).map { sentences[(seed &* 7 &+ $0 &* 3) % sentences.count] }.joined(separator: " ")
    }

    /// A reply of the given kind: 0 one line, 1 a paragraph, 2 three paragraphs, 3 a list,
    /// 4 a heading with code, 5 a long answer of eight paragraphs.
    private static func reply(_ turn: Int, kind: Int) -> String {
        switch kind {
        case 0: return "Done."
        case 1: return paragraph(turn, sentences: 3)
        case 2: return (0..<3).map { paragraph(turn + $0, sentences: 4) }.joined(separator: "\n\n")
        case 3:
            return "Three things changed:\n\n" + (0..<5).map { "- " + sentences[(turn + $0) % sentences.count] }.joined(separator: "\n")
                + "\n\n" + paragraph(turn, sentences: 2)
        case 4:
            return "## What the script does\n\n" + paragraph(turn, sentences: 2)
                + "\n\n```swift\nfunc export(rows: [Row]) throws {\n    for row in rows where row.changed {\n        try writer.append(row)\n    }\n    try writer.close()\n}\n```\n\n"
                + paragraph(turn + 1, sentences: 3)
        default: return (0..<8).map { paragraph(turn + $0, sentences: 6) }.joined(separator: "\n\n")
        }
    }

    /// The entry id of `longRun`'s run of tool rows, and the key its open state is kept under.
    static func longRunID(turn: Int) -> String { "tool-run:tool-\(turn)-0" }
    static func longRunKey(chat: Int = 3, turn: Int) -> String { ToolRunFolds.key(chat: chat, id: longRunID(turn: turn)) }

    /// The workflow `openWorkflow` leaves running in the background in the turn it names.
    static func workflowID(turn: Int) -> String { "workflow-\(turn)" }
    static func workflowAgents(turn: Int) -> [String] { (0..<3).map { "wf-agent-\(turn)-\($0)" } }

    /// The gateway's events that finish `openWorkflow`'s workflow: its row in the
    /// transcript, one line while it runs, becomes its record (a block for each phase).
    /// No text of the conversation changes.
    static func finishWorkflow(chat: Int, turn: Int, seq: Int) -> [ServerMessage] {
        var seq = seq
        func next() -> Int { seq += 1; return seq }
        var events: [ServerMessage] = workflowAgents(turn: turn).map {
            .agentFinished(AgentFinished(chat: chat, id: $0, outcome: .done, summary: "Done.", seq: next()))
        }
        for index in 0..<3 {
            events.append(.workflowPhase(WorkflowPhase(chat: chat, id: workflowID(turn: turn), index: index, state: .done, seq: next())))
        }
        events.append(.workflowFinished(WorkflowFinished(
            chat: chat, id: workflowID(turn: turn), outcome: .done, summary: "Reviewed.", seq: next())))
        return events
    }

    /// The gateway's events for `turns` turns of one chat. `openWorkflow`: that turn starts
    /// a background workflow that is still running when the history ends (a row whose
    /// state can change later with no text changing).
    /// `longRun`: that turn runs thirty tools in a row, which fold into one run (`longRunID`):
    /// one line folded, about a thousand points open.
    /// `image`: that turn's question carries an image attachment at the path.
    static func events(
        chat: Int, turns: Int, seed: Int = 0, openWorkflow: Int? = nil, longRun: Int? = nil,
        image: (turn: Int, path: String)? = nil
    ) -> [ServerMessage] {
        var events: [ServerMessage] = []
        var seq = 0
        func next() -> Int { seq += 1; return seq }
        for turn in 1...turns {
            let pick = turn + seed
            let question = pick % 5 == 0
                ? "Question \(turn) from Jordan: " + paragraph(pick, sentences: 2)
                : "Question \(turn) from Jordan"
            events.append(.userText(UserText(
                chat: chat, turn: turn, text: question, attachments: turn == image?.turn ? [image!.path] : nil, seq: next())))
            let tools = turn == longRun ? 30 : [0, 1, 3, 0, 2, 5, 1][pick % 7]
            if tools > 0, pick % 2 == 0 {
                events.append(.textDelta(TextDelta(chat: chat, turn: turn, text: "Let me look at that. " + paragraph(pick, sentences: 1), seq: next())))
            }
            if turn == openWorkflow {
                let workflow = workflowID(turn: turn)
                events.append(.workflowStarted(WorkflowStarted(
                    chat: chat, turn: turn, id: workflow, name: "Acme review", phases: ["Review", "Verify", "Report"], seq: next())))
                events.append(.workflowPhase(WorkflowPhase(chat: chat, id: workflow, index: 0, state: .running, seq: next())))
                for (index, id) in workflowAgents(turn: turn).enumerated() {
                    events.append(.toolStarted(ToolStarted(
                        chat: chat, turn: turn, toolUseId: "t-\(id)", tool: "Task", summary: "Agent \(id)", input: [:], seq: next())))
                    events.append(.agentStarted(AgentStarted(
                        chat: chat, turn: turn, id: id, toolUseId: "t-\(id)", description: "Checking the Acme notes, part \(index + 1)",
                        kind: "subagent", workflowId: workflow, phase: .index(index), background: true, seq: next())))
                }
            }
            for tool in 0..<tools {
                let id = "tool-\(turn)-\(tool)"
                let name = ["Read", "Bash", "Edit", "Grep"][(pick + tool) % 4]
                let summary = name == "Bash" ? "swift test --filter Export\(turn)" : "/tmp/demo/notes-\(turn)-\(tool).md"
                events.append(.toolStarted(ToolStarted(
                    chat: chat, turn: turn, toolUseId: id, tool: name, summary: summary, input: [:], seq: next())))
                events.append(.toolFinished(ToolFinished(chat: chat, turn: turn, toolUseId: id, ok: true, summary: "done", seq: next())))
            }
            let kind = [0, 2, 5, 1, 3, 0, 4, 1, 5, 2][pick % 10]
            events.append(.textDelta(TextDelta(chat: chat, turn: turn, text: "Answer \(turn). " + reply(pick, kind: kind), seq: next())))
            events.append(.turnFinished(TurnFinished(chat: chat, turn: turn, outcome: .done, seq: next())))
        }
        return events
    }

    /// A connected model with no gateway behind it, holding the sample in each of `chats`
    /// (each chat's rows differ: its number seeds them). The first chat is selected.
    static func fill(
        _ model: AppModel, chats: [Int] = [3], turns: Int, openWorkflow: Int? = nil, longRun: Int? = nil,
        image: (turn: Int, path: String)? = nil
    ) {
        model.outbound = { _ in }
        model.relistDelay = .zero
        model.setConnection(.connected)
        model.apply(.hello(HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.28.2", epoch: "sample",
            brand: Brand(name: "Acme", agentName: "Agent"), actions: [], roots: [],
            commands: [], capabilities: ["sessions"], presentation: "single", canLog: true)))
        model.apply(.chatList(ChatList(chats: chats.map { ChatSummary(
            chat: $0, folder: "/tmp/demo", alias: nil, state: .idle, created: "2026-11-01T09:00:00Z") })))
        model.selected = chats[0]
        for chat in chats {
            let seed = chat == chats[0] ? 0 : chat
            model.apply(.chatHistory(ChatHistory(
                chat: chat, events: events(chat: chat, turns: turns, seed: seed, openWorkflow: openWorkflow, longRun: longRun, image: image), truncated: false)))
            model.apply(.chatLive(ChatLive(chat: chat)))
        }
    }
}
