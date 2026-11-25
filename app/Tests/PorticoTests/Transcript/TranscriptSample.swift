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

    /// The tool row that `openTool` leaves running in the turn it names.
    static func openToolID(turn: Int) -> String { "open-tool-\(turn)" }

    /// The gateway's events for `turns` turns of one chat. `openTool`: that turn holds one
    /// tool row left running (a row whose state can change later with no text changing).
    static func events(chat: Int, turns: Int, seed: Int = 0, openTool: Int? = nil) -> [ServerMessage] {
        var events: [ServerMessage] = []
        var seq = 0
        func next() -> Int { seq += 1; return seq }
        for turn in 1...turns {
            let pick = turn + seed
            let question = pick % 5 == 0
                ? "Question \(turn) from Jordan: " + paragraph(pick, sentences: 2)
                : "Question \(turn) from Jordan"
            events.append(.userText(UserText(chat: chat, turn: turn, text: question, seq: next())))
            let tools = [0, 1, 3, 0, 2, 5, 1][pick % 7]
            if tools > 0, pick % 2 == 0 {
                events.append(.textDelta(TextDelta(chat: chat, turn: turn, text: "Let me look at that. " + paragraph(pick, sentences: 1), seq: next())))
            }
            if turn == openTool {
                events.append(.toolStarted(ToolStarted(
                    chat: chat, turn: turn, toolUseId: openToolID(turn: turn), tool: "Read", summary: "/tmp/demo/open-\(turn).md",
                    input: [:], seq: next())))
                events.append(.textDelta(TextDelta(chat: chat, turn: turn, text: "Reading it now.", seq: next())))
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
    static func fill(_ model: AppModel, chats: [Int] = [3], turns: Int, openTool: Int? = nil) {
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
                chat: chat, events: events(chat: chat, turns: turns, seed: seed, openTool: openTool), truncated: false)))
            model.apply(.chatLive(ChatLive(chat: chat)))
        }
    }
}
