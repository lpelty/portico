import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: the list by itself, over rows whose heights the test knows (a notice row
/// drawn as a box as tall as its text says). What it measures, commits and moves is
/// counted; where it puts the view is read from its scroll view.
@MainActor
final class TranscriptListTests: XCTestCase {
    /// The rows the hosted list shows; changing them redraws it.
    private final class Rows: ObservableObject {
        @Published var heights: [(id: String, height: Int)] = []
        @Published var redraws = 0
        @Published var scale: CGFloat = 1
    }

    private struct Hosting: View {
        @ObservedObject var rows: Rows
        let controller: TranscriptListController
        let frames: TranscriptRowFrames
        let input: TranscriptPersonInput

        var body: some View {
            TranscriptList(
                controller: controller, conversation: 3,
                rows: rows.heights.map {
                    TranscriptListRow(entry: .item(.notice(id: $0.id, text: "\($0.height)")), gap: 0)
                },
                rowContext: TranscriptRowContext(textScale: rows.scale, highlighted: nil, brief: nil),
                head: TranscriptEdgeRow(key: 0, view: AnyView(Color.clear.frame(height: 10))),
                tail: TranscriptEdgeRow(key: 0, view: AnyView(Color.clear.frame(height: 20))),
                row: { entry in
                    guard case .item(.notice(_, let text)) = entry else { return AnyView(EmptyView()) }
                    return AnyView(Color.clear.frame(height: CGFloat(Int(text) ?? 1)))
                },
                frames: frames, input: input, onRead: { _ in })
        }
    }

    private struct Hosted {
        let window: NSWindow
        let rows: Rows
        let list: TranscriptListController
        let frames: TranscriptRowFrames
        let scroll: NSScrollView
        var clip: NSClipView { scroll.contentView }
        var top: CGFloat { clip.bounds.minY }
        var document: CGFloat { scroll.documentView?.frame.height ?? 0 }
    }

    private static let viewHeight: CGFloat = 400

    /// Hosts the list. `measuring: false` holds the measuring pass still (it gets no time
    /// in its slices), so only the rows the view needs are measured, until `finishPass`.
    private func host(_ heights: [Int], measuring: Bool = true) throws -> Hosted {
        _ = NSApplication.shared
        let slice = TranscriptListController.Testing.idleSliceMs
        addTeardownBlock { @MainActor in TranscriptListController.Testing.idleSliceMs = slice }
        if !measuring { TranscriptListController.Testing.idleSliceMs = 0 }
        let rows = Rows()
        rows.heights = heights.enumerated().map { ("r\($0.offset)", $0.element) }
        let list = TranscriptListController()
        let frames = TranscriptRowFrames()
        let view = NSHostingView(rootView: Hosting(rows: rows, controller: list, frames: frames, input: TranscriptPersonInput()))
        let frame = NSRect(x: 0, y: 0, width: 500, height: Self.viewHeight)
        view.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        addTeardownBlock { @MainActor in
            window.contentView = nil
            window.close()
        }
        spin(0.2)
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? TranscriptScrollView { return scroll }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        return Hosted(window: window, rows: rows, list: list, frames: frames, scroll: try XCTUnwrap(find(view), "the list's scroll view"))
    }

    private func spin(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    private func finishPass(_ hosted: Hosted, limit: Double = 20) {
        if TranscriptListController.Testing.idleSliceMs == 0 { TranscriptListController.Testing.idleSliceMs = 4 }
        let began = Date()
        while hosted.list.passLeft > 0, Date().timeIntervalSince(began) < limit { spin(0.02) }
        spin(0.05)
    }

    /// A row's top against the view's top, from the list's own note of the rows in view.
    private func top(of id: String, in hosted: Hosted) -> CGFloat? { hosted.frames.frames["notice:\(id)"]?.minY }

    /// 300 rows of 20 to 219 pt.
    private static let varied: [Int] = (0..<300).map { 20 + ($0 * 37) % 200 }

    // MARK: Heights

    func testItOpensAtTheEndAndTheDocumentIsTheSumOfItsRowsOnceTheyAreMeasured() throws {
        let hosted = try host(Self.varied)
        XCTAssertTrue(hosted.list.atBottom)
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "at the end as soon as it is shown")
        finishPass(hosted)
        XCTAssertEqual(hosted.list.passLeft, 0)
        XCTAssertEqual(hosted.document, CGFloat(Self.varied.reduce(0, +) + 10 + 20), "the head, every row and the tail")
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "still at the end")
        let kept = hosted.list.rowHeights
        for (index, height) in Self.varied.enumerated() {
            XCTAssertEqual(kept["notice:r\(index)"], CGFloat(height), "row \(index)")
        }
    }

    func testOnARedrawWithNothingChangedNothingIsMeasuredCommittedOrMoved() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let before = hosted.list.counts
        let top = hosted.top
        for _ in 0..<40 {
            hosted.rows.redraws += 1
            spin(0.02)
        }
        XCTAssertEqual(hosted.list.counts, before, "no measure, no commit, no move on unchanged input")
        XCTAssertEqual(hosted.top, top)
        // Scrolled up, the same.
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.1)
        let scrolled = hosted.list.counts
        for _ in 0..<40 {
            hosted.rows.redraws += 1
            spin(0.02)
        }
        XCTAssertEqual(hosted.list.counts, scrolled, "nor scrolled up")
    }

    func testOneChangeIsOneCommit() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let before = hosted.list.counts
        hosted.rows.heights[299].height += 50
        spin(0.1)
        let after = hosted.list.counts
        XCTAssertEqual(after.commits - before.commits, 1, "the geometry is committed once for one change")
        XCTAssertEqual(after.measures - before.measures, 1, "and only the changed row is measured")
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "at the end, the end stays in view")
    }

    func testARowAppendedAtTheEndIsFollowedAndScrolledUpIsNot() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.rows.heights.append(("new1", 120))
        spin(0.1)
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "followed at the end")
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.1)
        let top = hosted.top
        hosted.rows.heights.append(("new2", 120))
        spin(0.1)
        XCTAssertEqual(hosted.top, top, "scrolled up, the view stays where it is")
    }

    // MARK: The anchor

    func testAJumpStraightAfterOpeningLandsOnItsRowAndStaysWhileRowsAboveAreMeasured() throws {
        let hosted = try host(Self.varied, measuring: false)
        hosted.list.scroll(to: "notice:r100", topAt: 24)
        spin(0.05)
        XCTAssertGreaterThan(hosted.list.passLeft, 0, "rows are still unmeasured")
        XCTAssertEqual(top(of: "r100", in: hosted), 24)
        var seen: Set<CGFloat> = []
        TranscriptListController.Testing.idleSliceMs = 0.2
        while hosted.list.passLeft > 0 {
            spin(0.02)
            if let y = top(of: "r100", in: hosted) { seen.insert(y) }
        }
        XCTAssertEqual(seen, [24], "the row never moves while the rows above it are measured")
    }

    func testTheAnchoredRowRemovedPutsTheNextRowBelowItAtTheTop() throws {
        var heights = Self.varied
        heights[100] = 900  // taller than the view: the view is held by a point in it
        let hosted = try host(heights)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r100", topAt: -300)
        spin(0.1)
        XCTAssertEqual(top(of: "r100", in: hosted), -300)
        hosted.rows.heights.remove(at: 100)
        spin(0.1)
        XCTAssertNil(top(of: "r100", in: hosted))
        XCTAssertEqual(top(of: "r101", in: hosted), 0, "the next row below the removed one is at the view's top")
    }

    func testTheAnchoredRowRemovedWithNoneBelowGoesToTheEnd() throws {
        var heights = Self.varied
        heights[299] = 900
        let hosted = try host(heights)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r299", topAt: -300)
        spin(0.1)
        XCTAssertEqual(top(of: "r299", in: hosted), -300)
        hosted.rows.heights.removeLast()
        spin(0.1)
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "no row below: the end")
    }

    func testTheAnchoredRowShrinkingPastThePointPutsTheViewAtItsNewEnd() throws {
        var heights = Self.varied
        heights[100] = 900
        let hosted = try host(heights)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r100", topAt: -300)
        spin(0.1)
        hosted.rows.heights[100].height = 120
        spin(0.1)
        XCTAssertNil(top(of: "r100", in: hosted), "the shrunken row is above the view now")
        XCTAssertEqual(top(of: "r101", in: hosted), 0, "the view's top is at the row's new end: the next row starts there")
        // A row that shrinks but is still taller than the point keeps the point.
        hosted.rows.heights[101].height = 900
        spin(0.1)
        hosted.list.scroll(to: "notice:r101", topAt: -300)
        spin(0.1)
        hosted.rows.heights[101].height = 700
        spin(0.1)
        XCTAssertEqual(top(of: "r101", in: hosted), -300)
    }

    /// Where row `index`'s top is against the view's top, on screen or not, counted in
    /// the heights the list has now from the row at the view's top.
    private func position(ofRow index: Int, in hosted: Hosted) throws -> CGFloat {
        let top = try XCTUnwrap(hosted.list.top(), "a row at the view's top")
        let first = try XCTUnwrap(Int(top.id.dropFirst("notice:r".count)), "its number")
        let heights = hosted.list.rowHeights
        var y = top.offset
        if first <= index {
            for row in first..<index { y += heights["notice:r\(row)"] ?? 0 }
        } else {
            for row in index..<first { y -= heights["notice:r\(row)"] ?? 0 }
        }
        return y
    }

    /// A scroll the person makes (here a page key) moves what was on screen by exactly
    /// what the scroll moved the view, whatever is unmeasured on the way.
    func testAPageMovesWhatWasOnScreenByThePageWhateverIsUnmeasured() throws {
        let hosted = try host(Self.varied, measuring: false)
        hosted.list.scroll(to: "notice:r150", topAt: 40)
        spin(0.05)
        XCTAssertGreaterThan(hosted.list.passLeft, 0, "rows are still unmeasured")
        XCTAssertEqual(try position(ofRow: 150, in: hosted), 40)
        let before = hosted.list.rowHeights
        hosted.list.page(up: true)
        spin(0.05)
        let moved = try position(ofRow: 150, in: hosted) - 40
        XCTAssertGreaterThan(moved, Self.viewHeight / 2, "a page is most of the view")
        XCTAssertNotEqual(before, hosted.list.rowHeights, "rows on the way were measured for it")
        hosted.list.page(up: false)
        spin(0.05)
        XCTAssertEqual(try position(ofRow: 150, in: hosted), 40, "Page Down brought it back exactly")
        // Settled, the same key moves it by the same page.
        finishPass(hosted)
        hosted.list.page(up: true)
        spin(0.05)
        XCTAssertEqual(try position(ofRow: 150, in: hosted) - 40, moved, "the page straight after opening is the page of a settled list")
    }

    // MARK: What is stale, and whose the pass is

    func testAContentChangeOffScreenIsMeasuredAgain() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let before = hosted.document
        hosted.rows.heights[5].height += 80  // far above the view
        spin(0.05)
        finishPass(hosted)
        XCTAssertEqual(hosted.document, before + 80, "the changed row was measured again")
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "and the end stayed in view")
    }

    func testATextScaleChangeMeasuresEveryRowAgain() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let before = hosted.list.counts.measures
        hosted.rows.scale = 1.3
        spin(0.05)
        finishPass(hosted)
        XCTAssertGreaterThanOrEqual(hosted.list.counts.measures - before, Self.varied.count, "every row measured at the new scale")
    }

    func testThePassStopsWhenTheConversationIsHidden() throws {
        let hosted = try host(Self.varied, measuring: false)
        XCTAssertGreaterThan(hosted.list.passLeft, 0)
        TranscriptListController.Testing.idleSliceMs = 4
        hosted.window.contentView = nil  // the conversation's view goes: hidden
        spin(0.05)
        let measures = hosted.list.counts.measures
        XCTAssertEqual(hosted.list.passLeft, 0, "the pass has stopped")
        spin(0.4)
        XCTAssertEqual(hosted.list.counts.measures, measures, "a hidden conversation measures nothing")
    }

    func testThePassReportsHowLongItTook() throws {
        var lines: [String] = []
        ScrollTrace.override = true
        ScrollTrace.sink = { lines.append($0) }
        defer { ScrollTrace.sink = nil; ScrollTrace.override = nil }
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let settled = lines.filter { $0.contains(" settled chat=3 rows=302 width=500 ms=") }
        XCTAssertEqual(settled.count, 1, "one line when the pass has measured every row: \(lines.filter { $0.contains("settled") })")
    }
}
