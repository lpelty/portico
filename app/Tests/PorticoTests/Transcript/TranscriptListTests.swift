import AppKit
import Combine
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
        @Published var scheme: ColorScheme = .light
        @Published var enabled = true
        let fold = Fold()
        /// What a row last read from its environment.
        var seen: (scheme: ColorScheme, scale: CGFloat, enabled: Bool, column: CGFloat?, objects: Bool)?
    }

    /// A fold a row keeps for itself: nothing the list is handed changes when it opens.
    private final class Fold: ObservableObject {
        @Published var open: Set<String> = []
    }

    /// A row as tall as its text says, and 300 pt taller while its own fold is open.
    private struct Folds: View {
        @ObservedObject var fold: Fold
        let id: String
        let height: CGFloat

        var body: some View {
            Color.clear.frame(height: fold.open.contains(id) ? 300 : 0)
        }
    }

    /// A row that keeps a fold for itself in its view's own state, as a tool row does: it
    /// opens when told by name, and the state goes when the view does.
    private struct KeepsItsOwnFold: View {
        static let toggle = Notification.Name("TranscriptListTests.toggle")
        let id: String
        let height: CGFloat
        @State private var open = false

        var body: some View {
            Color.clear.frame(height: height + (open ? 300 : 0))
                .onReceive(NotificationCenter.default.publisher(for: Self.toggle)) { note in
                    if note.object as? String == id { open.toggle() }
                }
        }
    }

    /// A row that reads what rows read from their environment.
    private struct Reads: View {
        let rows: Rows
        let height: CGFloat
        @Environment(\.colorScheme) private var scheme
        @Environment(\.textScale) private var scale
        @Environment(\.isEnabled) private var enabled
        @Environment(\.conversationColumn) private var column
        @EnvironmentObject private var model: AppModel
        @EnvironmentObject private var settings: Portico.Settings
        @EnvironmentObject private var reader: ReadAloud

        var body: some View {
            let _ = rows.seen = (scheme, scale, enabled, column, model.transcripts.isEmpty && settings.textScale > 0 && reader.objectWillChange is ObservableObjectPublisher)
            Color.clear.frame(height: height)
        }
    }

    private struct Hosting: View {
        @ObservedObject var rows: Rows
        let controller: TranscriptListController
        let frames: TranscriptRowFrames
        let input: TranscriptPersonInput
        let environment: TranscriptRowEnvironment

        var body: some View {
            TranscriptList(
                controller: controller, conversation: 3,
                rows: rows.heights.map {
                    TranscriptListRow(entry: .item(.notice(id: $0.id, text: "\($0.height)")), gap: 0)
                },
                rowContext: TranscriptRowContext(textScale: rows.scale, highlighted: nil, brief: nil),
                head: TranscriptEdgeRow(key: 0, view: AnyView(Color.clear.frame(height: 10))),
                tail: TranscriptEdgeRow(key: 0, view: AnyView(Color.clear.frame(height: 20))),
                row: { [rows] entry in
                    guard case .item(.notice(_, let text)) = entry else { return AnyView(EmptyView()) }
                    return AnyView(VStack(spacing: 0) {
                        Reads(rows: rows, height: 0)
                        Folds(fold: rows.fold, id: entry.id, height: 0)
                        KeepsItsOwnFold(id: entry.id, height: CGFloat(Int(text) ?? 1))
                    })
                },
                rowEnvironment: environment, frames: frames, input: input, onRead: { _ in })
                .environment(\.colorScheme, rows.scheme)
                .disabled(!rows.enabled)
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
        let slice = TranscriptListController.passSliceMs
        addTeardownBlock { @MainActor in TranscriptListController.passSliceMs = slice }
        if !measuring { TranscriptListController.passSliceMs = 0 }
        let rows = Rows()
        rows.heights = heights.enumerated().map { ("r\($0.offset)", $0.element) }
        let list = TranscriptListController()
        let frames = TranscriptRowFrames()
        let suite = "portico-list-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = Portico.Settings(defaults: defaults)
        let environment = TranscriptRowEnvironment(
            model: AppModel(settings: settings), settings: settings, reader: ReadAloud(settings: settings), tint: nil)
        let view = NSHostingView(rootView: Hosting(
            rows: rows, controller: list, frames: frames, input: TranscriptPersonInput(), environment: environment))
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
        if TranscriptListController.passSliceMs == 0 { TranscriptListController.passSliceMs = 4 }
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
        TranscriptListController.passSliceMs = 0.2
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

    /// v0.26.2's rule, without its watch: a view forced past the document's end is inside
    /// it again at once, at the end; a view inside stays; a document shorter than the
    /// view sits at the top.
    func testAViewCannotRestPastTheEnd() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.05)
        let inside = hosted.top
        hosted.clip.setBoundsOrigin(NSPoint(x: 0, y: hosted.document + 1500))
        hosted.scroll.reflectScrolledClipView(hosted.clip)
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "back at the end in the same turn, with nothing waiting for it")
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.05)
        XCTAssertEqual(hosted.top, inside, "a view inside the document stays where it is put")
        hosted.rows.heights = [("only", 50)]
        spin(0.1)
        XCTAssertEqual(hosted.top, 0, "a document shorter than the view is at the top")
        XCTAssertLessThan(hosted.document, Self.viewHeight)
    }

    // MARK: A row that changes height by itself (a fold it keeps)

    func testARowOpeningAFoldOfItsOwnIsTakenInAndThePlaceIsKept() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r150", topAt: 100)
        spin(0.1)
        let before = hosted.list.rowHeights
        let document = hosted.document
        // Row 149 is partly above the view and has a view; row 151 is below row 150.
        XCTAssertNotNil(top(of: "r149", in: hosted))
        hosted.rows.fold.open.insert("notice:r149")
        spin(0.15)
        XCTAssertEqual(hosted.list.rowHeights["notice:r149"], (before["notice:r149"] ?? 0) + 300, "the row is as tall as it now draws")
        XCTAssertEqual(hosted.document, document + 300)
        XCTAssertEqual(top(of: "r150", in: hosted), 100, "the row at the top kept its place while the one above it grew")
        hosted.rows.fold.open.insert("notice:r151")
        spin(0.15)
        XCTAssertEqual(top(of: "r150", in: hosted), 100, "and while the one below it grew")
        XCTAssertEqual(hosted.document, document + 600)
        hosted.rows.fold.open = []
        spin(0.15)
        XCTAssertEqual(hosted.document, document, "folded again: the heights are what they were")
        XCTAssertEqual(top(of: "r150", in: hosted), 100)
        XCTAssertEqual(hosted.list.rowHeights, before)
    }

    func testAtTheEndARowOpeningAFoldKeepsTheEndInView() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1)
        hosted.rows.fold.open.insert("notice:r298")
        spin(0.15)
        XCTAssertEqual(hosted.list.rowHeights["notice:r298"], CGFloat(Self.varied[298] + 300))
        XCTAssertEqual(hosted.clip.bounds.maxY, hosted.document, accuracy: 1, "the end stays in view")
    }

    /// A row's report of its own size is for the row as it was built: a row that has
    /// changed since is measured for what it is now, never set to what it was.
    func testARowsOwnReportIsDroppedWhenTheRowHasChangedSince() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        // The fold opens (the row will report 300 pt more) and, before that report is
        // taken in, the row itself changes to another height.
        hosted.rows.fold.open.insert("notice:r299")
        hosted.rows.heights[299].height = 500
        spin(0.2)
        XCTAssertEqual(hosted.list.rowHeights["notice:r299"], 800, "the row as it is now, with its fold open")
        hosted.rows.fold.open = []
        spin(0.2)
        XCTAssertEqual(hosted.list.rowHeights["notice:r299"], 500)
    }

    /// A row opens a fold it keeps in its own view (a tool row's disclosure), scrolls out
    /// of view and comes back. The view it comes back in is a new one, folded, so the
    /// height kept for the open row is dropped when its view goes: the row is measured
    /// again folded before it is next shown, and does not change height after it is.
    func testARowThatKeptAFoldInItsOwnViewComesBackFoldedAtItsFoldedHeight() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.1)
        let folded = CGFloat(Self.varied[150])
        NotificationCenter.default.post(name: KeepsItsOwnFold.toggle, object: "notice:r150")
        spin(0.15)
        XCTAssertEqual(hosted.list.rowHeights["notice:r150"], folded + 300, "open: the row is as tall as it draws")
        // Far away: the row's view goes.
        hosted.list.scroll(to: "notice:r20", topAt: 0)
        spin(0.1)
        finishPass(hosted)
        XCTAssertEqual(hosted.list.rowHeights["notice:r150"], folded, "its view gone, the row is measured as a new view draws it")
        // Back: built folded at the folded height, and it stays so.
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        var seen: Set<CGFloat> = []
        for _ in 0..<10 {
            spin(0.03)
            if let row = hosted.list.builtRows.first(where: { $0.id == "notice:r150" }) {
                seen.insert(row.item.height)
                XCTAssertEqual(row.hosted.height, row.item.height, "its hosted view is as tall as the row")
            }
        }
        XCTAssertEqual(seen, [folded], "back on screen it is folded, at one height throughout")
    }

    // MARK: What is noted is what is drawn

    /// The rows noted for the markers, the trace and the blank-space watch are the rows
    /// whose views are in the window, where those views are. When nothing is drawn where
    /// the list places rows, nothing is noted: the watch sees a blank.
    func testRowsAreNotedBecauseTheirViewsAreThereNotBecauseTheListPlacesThem() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.1)
        let built = Set(hosted.list.builtRows.filter { $0.item.maxY > hosted.top && $0.item.minY < hosted.clip.bounds.maxY }.map(\.id))
        XCTAssertEqual(Set(hosted.frames.frames.keys), built.subtracting(["\u{1}head", "\u{1}tail"]), "every drawn row in view, and only those")
        for (id, frame) in hosted.frames.frames {
            let row = try XCTUnwrap(hosted.list.builtRows.first { $0.id == id })
            XCTAssertEqual(frame.minY, row.item.minY - hosted.top, "noted where its view is")
        }
        let clip = hosted.clip.bounds
        XCTAssertFalse(TranscriptBlankSpace.isBlank(
            hasRows: true, rowFrames: Array(hosted.frames.frames.values), clip: clip, documentHeight: hosted.document))
        // The fault the watch is for: the list places rows in view and none is drawn.
        for view in hosted.scroll.documentView?.subviews ?? [] where view is TranscriptRowCell { view.removeFromSuperview() }
        hosted.clip.scroll(to: NSPoint(x: 0, y: hosted.top - 1))  // a move, so a reading is taken
        hosted.scroll.reflectScrolledClipView(hosted.clip)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        // Rows the collection lays out again in that turn are drawn again; take them out once more and read.
        for view in hosted.scroll.documentView?.subviews ?? [] where view is TranscriptRowCell { view.isHidden = true }
        hosted.clip.scroll(to: NSPoint(x: 0, y: hosted.top + 1))
        hosted.scroll.reflectScrolledClipView(hosted.clip)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(hosted.frames.frames.isEmpty, "no row is drawn, so none is noted: \(hosted.frames.frames.keys.sorted())")
        XCTAssertTrue(TranscriptBlankSpace.isBlank(
            hasRows: true, rowFrames: Array(hosted.frames.frames.values), clip: hosted.clip.bounds, documentHeight: hosted.document),
            "and the watch's own test says blank")
    }

    // MARK: One cycle for one input, and nothing for none

    /// A scroll of the person's through rows already measured: the list measures
    /// nothing, commits nothing and does not move the view (the scroll moved it).
    func testAPersonsScrollThroughMeasuredRowsIsLeftExactlyWhereItWent() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.list.scroll(to: "notice:r150", topAt: 0)
        spin(0.1)
        let before = hosted.list.counts
        var y = hosted.top
        for step in 0..<30 {
            y += step < 15 ? -37 : 23
            hosted.clip.scroll(to: NSPoint(x: 0, y: y))
            hosted.scroll.reflectScrolledClipView(hosted.clip)
            XCTAssertEqual(hosted.top, y, "the view is where the scroll put it")
        }
        spin(0.1)
        XCTAssertEqual(hosted.list.counts, before, "thirty scrolls: no measure, no commit, no move by the list")
    }

    /// A new width is one commit, and at a width seen before nothing is measured.
    func testAWidthStepIsOneCommit() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let host = try XCTUnwrap(hosted.window.contentView)
        func setWidth(_ width: CGFloat) {
            host.setFrameSize(NSSize(width: width, height: Self.viewHeight))
            hosted.window.setContentSize(NSSize(width: width, height: Self.viewHeight))
            host.layoutSubtreeIfNeeded()
        }
        var before = hosted.list.counts
        setWidth(460)
        XCTAssertEqual(hosted.list.counts.commits - before.commits, 1, "one commit for the new width")
        finishPass(hosted)
        before = hosted.list.counts
        setWidth(500)
        XCTAssertEqual(hosted.list.counts.commits - before.commits, 1, "one commit coming back")
        XCTAssertEqual(hosted.list.counts.measures, before.measures, "and nothing measured at a width seen before")
        spin(0.2)
        XCTAssertEqual(hosted.list.counts.commits - before.commits, 1, "nothing follows it")
    }

    // MARK: What a row is given of the environment

    func testARowIsGivenItsObjectsTheReadingColumnAndTheEnvironmentsValues() throws {
        let hosted = try host(Self.varied)
        let seen = try XCTUnwrap(hosted.rows.seen, "a row was drawn")
        XCTAssertEqual(seen.scheme, .light)
        XCTAssertEqual(seen.scale, 1)
        XCTAssertTrue(seen.enabled)
        XCTAssertTrue(seen.objects, "the model, the settings and the reader reached the row")
        XCTAssertEqual(seen.column, ConversationColumn.width(available: 500, sideInset: ConversationView.sideInset, scale: 1))
    }

    func testAColourSchemeChangeReachesTheRowsOnScreenAndMeasuresNothing() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        let before = hosted.list.counts
        hosted.rows.seen = nil
        hosted.rows.scheme = .dark
        spin(0.1)
        XCTAssertEqual(hosted.rows.seen?.scheme, .dark, "the rows on screen were drawn again in the dark scheme")
        XCTAssertEqual(hosted.list.counts.measures, before.measures, "a colour changes no height: nothing is measured")
        // A row that comes on screen later is given the scheme as it is then.
        hosted.rows.seen = nil
        hosted.list.scroll(to: "notice:r10", topAt: 0)
        spin(0.1)
        XCTAssertEqual(hosted.rows.seen?.scheme, .dark)
        hosted.rows.enabled = false
        spin(0.1)
        XCTAssertEqual(hosted.rows.seen?.enabled, false, "and whether the conversation is enabled")
    }

    func testATextScaleChangeReachesTheRowsAndTheirColumn() throws {
        let hosted = try host(Self.varied)
        finishPass(hosted)
        hosted.rows.seen = nil
        hosted.rows.scale = 1.3
        spin(0.1)
        XCTAssertEqual(hosted.rows.seen?.scale, 1.3)
        XCTAssertEqual(hosted.rows.seen?.column, ConversationColumn.width(available: 500, sideInset: ConversationView.sideInset, scale: 1.3))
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
        TranscriptListController.passSliceMs = 4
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
