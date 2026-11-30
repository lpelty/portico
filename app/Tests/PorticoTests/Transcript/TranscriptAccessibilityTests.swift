import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: the transcript's accessibility tree, walked the way an assistive client walks
/// it (NSAccessibility children, in order). A floor, not a VoiceOver session: every reply
/// and person message of a long conversation is in the tree in order, built or not; a
/// reply, a person message and a tool row carry the role and text they do on v0.28.2;
/// and a row that has no view yet is built when a client asks for it.
@MainActor
final class TranscriptAccessibilityTests: TranscriptHostedTestCase {
    private struct Node {
        var role: String
        var label: String
        var value: String
        var kind: String
    }

    private static func string(_ value: Any?) -> String {
        switch value {
        case let text as String: text
        case let text as NSAttributedString: text.string
        case let number as NSNumber: number.stringValue
        default: ""
        }
    }

    /// The tree under `root`, depth first, in the order children are given, with each element.
    private static func walk(_ root: Any, depth: Int = 0, into found: inout [(Any, Node)]) {
        guard found.count < 20000, depth < 40 else { return }
        let object = root as AnyObject
        found.append((root, Node(
            role: (object.accessibilityRole?() as NSAccessibility.Role?)?.rawValue ?? "?",
            label: (object.accessibilityLabel?() as String?) ?? "",
            value: string(object.accessibilityValue?() as Any?),
            kind: String(describing: type(of: root)))))
        for child in (object.accessibilityChildren?() as [Any]?) ?? [] { walk(child, depth: depth + 1, into: &found) }
    }

    /// SwiftUI builds its accessibility elements only once an assistive client has said it
    /// is there (in a test, this attribute set in process) and has asked once.
    private func tree(_ hosted: Hosted) -> [(Any, Node)] {
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        addTeardownBlock { @MainActor in
            NSApplication.shared.accessibilitySetValue(false, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        }
        spin(0.5)
        var warm: [(Any, Node)] = []
        Self.walk(hosted.host, into: &warm)
        spin(0.5)
        var first: [(Any, Node)] = []
        Self.walk(hosted.scroll, into: &first)
        spin(0.5)
        var nodes: [(Any, Node)] = []
        Self.walk(hosted.scroll, into: &nodes)
        return nodes
    }

    /// The numbers after `prefix` in the tree's labels and values, in order, each once.
    private static func numbers(_ prefix: String, in nodes: [(Any, Node)]) -> [Int] {
        var seen: [Int] = []
        for (_, node) in nodes {
            for text in [node.label, node.value] where text.hasPrefix(prefix) {
                if let n = Int(text.dropFirst(prefix.count).prefix { $0.isNumber }), seen.last != n { seen.append(n) }
            }
        }
        return seen
    }

    func testEveryReplyAndPersonMessageOfALongConversationIsInTheTreeInOrder() throws {
        let model = try sample(turns: 248)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        personScroll(hosted, to: Self.doc(hosted) / 2)
        settle(hosted, quiet: 0.5)
        let nodes = tree(hosted)
        let answers = Self.numbers("Answer ", in: nodes), questions = Self.numbers("Question ", in: nodes)
        print("PORT37 ax-long nodes=\(nodes.count) replies=\(answers.count) persons=\(questions.count)")
        XCTAssertEqual(answers, Array(1...248), "every reply, in order")
        XCTAssertEqual(questions, Array(1...248), "every person message, in order")
        // A client comes in from the window, not from the scroll view: the same rows are there.
        var fromWindow: [(Any, Node)] = []
        Self.walk(hosted.host, into: &fromWindow)
        XCTAssertEqual(Self.numbers("Answer ", in: fromWindow), Array(1...248), "every reply, from the window's content")
    }

    /// A reply, a person message and a tool row, as v0.28.2 gives them to a client.
    func testAReplyAPersonMessageAndAToolRowCarryTheirRoleAndText() throws {
        let model = try sample(turns: 3)
        var seq = 1000
        func next() -> Int { seq += 1; return seq }
        model.apply(.turnStarted(TurnStarted(chat: 3, turn: 4, seq: next())))
        model.apply(.userText(UserText(chat: 3, turn: 4, text: "Which format should the Acme report use?", seq: next())))
        model.apply(.toolStarted(ToolStarted(
            chat: 3, turn: 4, toolUseId: "tool-ax", tool: "Read", summary: "/tmp/demo/report.md", input: [:], seq: next())))
        model.apply(.toolFinished(ToolFinished(chat: 3, turn: 4, toolUseId: "tool-ax", ok: true, summary: "read", seq: next())))
        model.apply(.textDelta(TextDelta(chat: 3, turn: 4, text: "Answer 4. I read the report and have one question for Priya.", seq: next())))
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted, quiet: 0.5)
        let nodes = tree(hosted).map(\.1)
        let spoken = nodes.filter { !$0.label.isEmpty || !$0.value.isEmpty }.map { "\($0.role): \($0.label) | \($0.value.prefix(40))" }
        print("PORT37 ax-kinds\n" + spoken.joined(separator: "\n"))
        XCTAssertTrue(nodes.contains { $0.role == "AXTextArea" && $0.value == "Answer 4. I read the report and have one question for Priya." },
                      "the reply is a text area holding its text")
        XCTAssertTrue(nodes.contains { $0.role == "AXStaticText" && ($0.value == "Which format should the Acme report use?" || $0.label == "Which format should the Acme report use?") },
                      "the person's message is static text")
        XCTAssertTrue(nodes.contains { $0.role == "AXButton" && $0.label == "Read, report.md" }, "the tool row is a button named by its tool and what it touched")
    }

    func testARowWithNoViewIsBuiltWhenAClientAsksForIt() throws {
        let model = try sample(turns: 93)
        let hosted = try host(model, width: 737)
        defer { hosted.close() }
        settle(hosted)
        let nodes = tree(hosted)
        let standIn = try XCTUnwrap(nodes.first { $0.1.kind.contains("StandIn") && $0.1.label.hasPrefix("Answer 20.") }, "a stand-in for a reply far above the view")
        XCTAssertEqual(standIn.1.role, "AXGroup")
        let frame = (standIn.0 as AnyObject).accessibilityFrame?() as NSRect?
        XCTAssertGreaterThan(frame?.height ?? 0, 10, "it says where the row is")
        // Looking at it or putting the focus on it moves nothing: the person stays at the
        // end, and the conversation goes on following. (It offers no press.)
        let atTheEnd = hosted.scroll.contentView.bounds.minY
        (standIn.0 as AnyObject).setAccessibilityFocused?(true)
        spin(0.3)
        XCTAssertEqual(hosted.scroll.contentView.bounds.minY, atTheEnd, "a client's focus on a stand-in does not move the view")
        XCTAssertEqual(TranscriptProbe.list(hosted.scroll)?.atBottom, true)
        model.apply(.textDelta(TextDelta(chat: 3, turn: 94, text: "Answer 94. It begins.", seq: 400_000)))
        spin(0.3)
        XCTAssertLessThanOrEqual(Self.toEnd(hosted), 1, "and a reply that arrives is still followed")
        let selector = NSSelectorFromString("accessibilityPerformScrollToVisible")
        let object = try XCTUnwrap(standIn.0 as? NSObject)
        XCTAssertTrue(object.responds(to: selector))
        _ = object.perform(selector)
        spin(0.6)
        var after: [(Any, Node)] = []
        Self.walk(hosted.scroll, into: &after)
        XCTAssertGreaterThan(Self.toEnd(hosted), 1000, "asked to scroll it into view, the view went to it")
        XCTAssertTrue(after.contains { $0.1.role == "AXTextArea" && $0.1.value.hasPrefix("Answer 20.") }, "the real reply is in the tree now")
        XCTAssertFalse(after.contains { $0.1.kind.contains("StandIn") && $0.1.label.hasPrefix("Answer 20.") }, "and its stand-in is not")
    }
}
