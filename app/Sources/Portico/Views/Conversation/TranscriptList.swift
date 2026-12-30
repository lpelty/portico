// v0.29 (PORT-37): the transcript's rows on an AppKit list that keeps their heights.
//
// An NSScrollView holding an NSCollectionView whose layout is the list's own. Each row
// hosts the conversation's SwiftUI row view. A row's height is measured once for its
// content, width and text scale and kept (`TranscriptHeights`); the layout places rows
// at kept heights only, so the document's height changes when something in the
// conversation changes, and by what changed. A row never measured at this width stands
// in at its last height, or at a guess from its kind and text made once.
//
// Every input (new rows, a width, a scroll, a report from a row, a slice of the
// measuring pass) runs one cycle: invalidate, measure what the view will show, commit
// the geometry, put the anchor back. On unchanged input nothing runs. Readings for the
// rest of the app leave at the next turn of the run loop.

import AppKit
import SwiftUI

/// What changes every row at once.
struct TranscriptRowContext: Equatable {
    var textScale: CGFloat
    var highlighted: String?
    var brief: String?
}

/// What a row is given of the conversation's environment. A row is hosted in a view of
/// its own and inherits nothing from the conversation's, so everything a row reads is
/// named here and handed to it; a row is handed it again when one of them changes.
/// (The reading column, the text scale and the highlighted message are the list's own:
/// `TranscriptRowContext` and the rows' width.)
struct TranscriptRowEnvironment {
    var model: AppModel
    var settings: Settings
    var reader: ReadAloud
    /// The deployment's accent.
    var tint: Color?
    var colorScheme: ColorScheme = .light
    var isEnabled = true
    var openURL: OpenURLAction?

    /// Whether a row drawn with `other` would draw the same.
    func draws(like other: TranscriptRowEnvironment?) -> Bool {
        guard let other else { return false }
        return model === other.model && settings === other.settings && reader === other.reader && tint == other.tint
            && colorScheme == other.colorScheme && isEnabled == other.isEnabled
    }
}

private struct RowEnvironment: ViewModifier {
    let environment: TranscriptRowEnvironment?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let environment {
            given(content, environment)
        } else {
            content
        }
    }

    @ViewBuilder
    private func given(_ content: Content, _ environment: TranscriptRowEnvironment) -> some View {
        let given = content
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.isEnabled, environment.isEnabled)
            .tint(environment.tint)
            .environmentObject(environment.model)
            .environmentObject(environment.settings)
            .environmentObject(environment.reader)
        if let openURL = environment.openURL {
            given.environment(\.openURL, openURL)
        } else {
            given
        }
    }
}

private struct TranscriptMeasuringKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The row is built off screen only to be measured. Measuring makes a row's platform
    /// views (it runs no `onAppear` or `task`), so a row that would take hold of something
    /// live when its view is made (an app card: its page belongs to the one view showing
    /// it) draws that thing's place at its size instead.
    var transcriptMeasuring: Bool {
        get { self[TranscriptMeasuringKey.self] }
        set { self[TranscriptMeasuringKey.self] = newValue }
    }
}

/// What a row draws from the model beyond its entry: when it changes, the row's kept
/// height is no longer valid, whether or not any text changed.
enum TranscriptRowExtras: Equatable {
    case none
    /// A tool row drawn as its proposal's card, its share's card or its app's page; its
    /// permission card open; the row opened by the person (kept for the session).
    case tool(proposal: ThreadProposal?, share: TeamShareCard?, app: AppState?, waiting: Bool, open: Bool)
    case card(CardStatus)
    /// The conversation's agents and workflows, which an agents row draws its state from.
    case agents(AgentActivity?)
    case brief(ThreadInfo?)
    /// A run of tool rows, open or folded, and the rows in it the person opened (their
    /// choices, kept for the session).
    case run(open: Bool, openRows: [String])
}

/// One row as the conversation hands it over.
struct TranscriptListRow: Equatable {
    var entry: TranscriptEntry
    /// The gap above it.
    var gap: CGFloat
    var extras: TranscriptRowExtras = .none

    var id: String { entry.id }
}

/// The first row (the top inset, the session divider, the empty state) or the last
/// (cards, the working line, the bottom marker): its view, and a key that changes
/// when what it draws does.
struct TranscriptEdgeRow {
    var key: AnyHashable
    var view: AnyView

    @MainActor static var empty: TranscriptEdgeRow { TranscriptEdgeRow(key: 0, view: AnyView(EmptyView())) }
}

/// Where the transcript is, read after it moved or changed: for the markers in view and
/// the scroll trace.
struct TranscriptReading: Equatable {
    var offset: CGFloat
    var content: CGFloat
    var visible: CGFloat
    var width: CGFloat
    /// The view shows the end of the transcript (within the slack).
    var atEnd: Bool
    /// The person is scrolling (`TranscriptListController.phase` is not idle).
    var scrolling: Bool
}

struct TranscriptList: NSViewRepresentable {
    let controller: TranscriptListController
    let conversation: Int
    let rows: [TranscriptListRow]
    let rowContext: TranscriptRowContext
    let head: TranscriptEdgeRow
    let tail: TranscriptEdgeRow
    let row: (TranscriptEntry) -> AnyView
    /// The conversation's objects and accent, for the rows (`TranscriptRowEnvironment`).
    let rowEnvironment: TranscriptRowEnvironment
    /// Where the rows in view are noted (the place a conversation keeps, the markers).
    let frames: TranscriptRowFrames
    let input: TranscriptPersonInput
    /// A reading after the view moved or changed.
    let onRead: (TranscriptReading) -> Void
    /// The scroll's phase changed.
    var onPhase: (ScrollPhaseName) -> Void = { _ in }

    func makeNSView(context: Context) -> NSScrollView {
        controller.frames = frames
        return controller.build(input: input)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // Fix I-1: the scroll bar keeps clear of the viewer divider's grip.
        let clearance = context.environment.viewerGripClearance
        if scroll.scrollerInsets.right != clearance {
            scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: clearance)
        }
        controller.frames = frames
        controller.onRead = onRead
        controller.onPhase = onPhase
        var environment = rowEnvironment
        environment.colorScheme = context.environment.colorScheme
        environment.isEnabled = context.environment.isEnabled
        // PORT-167: kept for the press trace, which says it when a press lands on nothing.
        InputTrace.noteEnabled(chat: conversation, context.environment.isEnabled)
        environment.openURL = context.environment.openURL
        controller.update(
            conversation: conversation, rows: rows, context: rowContext, environment: environment,
            head: head, tail: tail, row: row)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll as? TranscriptScrollView)?.list?.hidden()
    }
}

/// One row's view: the SwiftUI row, hosted, always exactly as large as the row.
final class TranscriptRowCell: NSView {
    let controller = NSHostingController(rootView: AnyView(EmptyView()))
    var rowID = ""

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        controller.sizingOptions = []
        controller.view.autoresizingMask = []
        addSubview(controller.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The hosted view takes the row's frame with it: the two are never committed apart.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        fit()
    }

    func fit() {
        if controller.view.frame != bounds { controller.view.frame = bounds }
    }
}

/// Rows stacked top to bottom at the heights the list gives: nothing here is estimated.
final class TranscriptLayout: NSCollectionViewLayout {
    var stack = TranscriptStack()
    var width: CGFloat = 0
    /// Whether a row may be built now: only rows measured at this width are.
    var builds: (Int) -> Bool = { _ in true }

    override var collectionViewContentSize: NSSize { NSSize(width: width, height: stack.height) }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        stack.rows(from: rect.minY, to: rect.maxY).filter(builds)
            .compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard indexPath.item >= 0, indexPath.item < stack.count else { return nil }
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attributes.frame = stack.rect(indexPath.item, width: width)
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool { false }
}

private final class TranscriptRowItem: NSCollectionViewItem {
    static let reuse = NSUserInterfaceItemIdentifier("row")
    override func loadView() { view = TranscriptRowCell() }
}

/// What an assistive client is given for a row that has no view yet: what the row says
/// first, where it is, and a way to ask for it to be scrolled into view (which builds the
/// row; the client is then told). v0.28.2 got this from SwiftUI's lazy stack; the list keeps it itself.
/// A session with VoiceOver has not been run on it (portico/PORT-90).
final class TranscriptRowStandIn: NSAccessibilityElement, @unchecked Sendable {
    nonisolated(unsafe) weak var list: TranscriptListController?
    nonisolated(unsafe) var rowID = ""

    private func reveal() {
        let list = list, id = rowID
        MainActor.assumeIsolated { list?.reveal(id) }
    }

    override func accessibilityFrame() -> NSRect {
        let list = list, id = rowID
        return MainActor.assumeIsolated { list?.screenFrame(ofRow: id) ?? .zero }
    }

    /// The one way a client moves the person's view through a stand-in: by asking for the
    /// row to be scrolled into view. Looking at a stand-in, or putting the focus on it,
    /// moves nothing.
    @objc func accessibilityPerformScrollToVisible() -> Bool {
        reveal()
        return true
    }
}

final class TranscriptCollectionView: NSCollectionView {
    weak var list: TranscriptListController?

    override var isFlipped: Bool { true }

    /// The collection builds the rows for where the view now is in its own layout pass.
    /// A reading of the rows drawn follows it (at the next turn of the run loop, as every
    /// reading does), so no reading has to ask for a layout of its own.
    override func layout() {
        super.layout()
        list?.laidOut()
    }

    /// Every row in reading order, built or not. AppKit's own answer is the rows that
    /// have a view, each inside a section and an item group.
    override func accessibilityChildren() -> [Any]? {
        list?.accessibilityRows(parent: self) ?? super.accessibilityChildren()
    }

    // The collection view keeps the page keys for its selection, and there is none: they
    // scroll. (With the focus in a row's text, the text view pages the scroll view itself.)
    override func scrollPageUp(_ sender: Any?) { list?.page(up: true) }
    override func scrollPageDown(_ sender: Any?) { list?.page(up: false) }
    override func pageUp(_ sender: Any?) { list?.page(up: true) }
    override func pageDown(_ sender: Any?) { list?.page(up: false) }
}

final class TranscriptScrollView: NSScrollView {
    weak var list: TranscriptListController?

    /// The transcript scrolls on the main thread, a wheel at a time, as SwiftUI's scroll
    /// view did on v0.28.2. AppKit's concurrent scrolling follows a gesture in a loop of
    /// its own that waits for the gesture's next event: the list would hear of a scroll
    /// only after it, and a gesture fed by the diagnostics replay never returned from it.
    /// With it off, the scroll view posts its live-scroll notices for the same wheels as
    /// on v0.28.2, and the phases the diagnostics record are the same.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        list?.windowChanged()
    }
}

/// The list's place and its row heights. One per hosted conversation.
@MainActor
final class TranscriptListController: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    /// Whether the list is at its end: the person's scrolls move it, the app's
    /// `scrollToBottom` sets it. At the end, the end stays in view through every change;
    /// scrolled up, the row at the top keeps its place.
    private(set) var atBottom = true
    /// The scroll's phase, from the scroll view's own notices and the wheels over it:
    /// `interacting` inside a live scroll (a trackpad gesture, the scroll bar's knob) and
    /// for a plain wheel; `decelerating` while a gesture's momentum runs; else `idle`.
    private(set) var phase = ScrollPhaseName.idle
    /// The person is scrolling: the phase is not idle.
    var personScrolling: Bool { phase != .idle }
    var onRead: (TranscriptReading) -> Void = { _ in }
    var onPhase: (ScrollPhaseName) -> Void = { _ in }
    var frames: TranscriptRowFrames?

    /// The measuring pass's share of each 16 ms, in milliseconds: one conservative budget.
    /// Nothing in the app changes it; the tests do (0 holds the pass still, 12 is the
    /// speed at which the spike's stale hosted height went unseen).
    static var passSliceMs: Double = 4

    /// What the list has done: row measures, geometry commits, moves of the view. Counted
    /// for the tests (on unchanged input all three stay as they are).
    struct Counts: Equatable {
        var measures = 0
        var commits = 0
        var moves = 0
    }

    private(set) var counts = Counts()
    /// Row measures made by every list since the process started.
    private(set) static var measuresTotal = 0

    /// How far beyond the view rows are measured before it is placed.
    static let margin: CGFloat = 200

    private static let headID = "\u{1}head"
    private static let tailID = "\u{1}tail"

    private var scroll: TranscriptScrollView?
    private let collection = TranscriptCollectionView()
    private let layout = TranscriptLayout()
    private var rows: [TranscriptListRow] = []
    private var ids: [String] = []
    private var index: [String: Int] = [:]
    private var context = TranscriptRowContext(textScale: 1, highlighted: nil, brief: nil)
    private var environment: TranscriptRowEnvironment?
    private var head = TranscriptEdgeRow.empty
    private var tail = TranscriptEdgeRow.empty
    private var rowView: (TranscriptEntry) -> AnyView = { _ in AnyView(EmptyView()) }
    /// The rows' width.
    private var width: CGFloat = 0
    private var heights = TranscriptHeights(conversation: 0, scale: 1)
    private var pass = TranscriptPass()
    private var passScheduled = false
    /// Scrolled up, the place is taken once and held until the person next scrolls:
    /// taken again at each step of a width change, it drifts.
    private var held: TranscriptAnchor?
    /// A place asked for before the list had its width.
    private var pending: TranscriptAnchor?
    private var inCycle = false
    private var readsAfresh = false
    /// The stretch of rows (list positions) the change in hand replaced, for the commit.
    private var replaced: TranscriptRowChanges.Replaced?
    private var lastClipSize = CGSize.zero
    /// Where the view's top was after the last cycle.
    private var lastTop: CGFloat = 0
    private var closed = false
    private var dismantled = false
    private let sizing = NSHostingController(rootView: AnyView(EmptyView()))
    private var reported: [String: (ticket: TranscriptMeasureTicket, size: CGSize)] = [:]
    private var reportScheduled = false
    private var readScheduled = false
    private var noted: Set<String> = []

    private var count: Int { rows.count + 2 }

    private func id(_ row: Int) -> String {
        row == 0 ? Self.headID : row == count - 1 ? Self.tailID : ids[row - 1]
    }

    private func row(of id: String) -> Int? {
        id == Self.headID ? 0 : id == Self.tailID ? count - 1 : index[id].map { $0 + 1 }
    }

    private var clip: NSClipView? { scroll?.contentView }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Building

    override init() {
        super.init()
        sizing.sizingOptions = []
        heights.row(Self.headID, gap: 0)
        heights.row(Self.tailID, gap: 0)
        collection.list = self
        collection.collectionViewLayout = layout
        collection.isSelectable = false
        collection.backgroundColors = [.clear]
        collection.register(TranscriptRowItem.self, forItemWithIdentifier: TranscriptRowItem.reuse)
        collection.dataSource = self
        collection.delegate = self
        layout.builds = { [weak self] row in self?.isMeasured(row) ?? false }
    }

    func build(input: TranscriptPersonInput) -> NSScrollView {
        let scroll = TranscriptScrollView()
        scroll.list = self
        scroll.hasVerticalScroller = true
        // The app's scroll bars are overlays (`OverlayScrollers`): the scroll bar coming or
        // going never changes the rows' width, so no change of the document's height can
        // change the view's size under the cycle that made it.
        scroll.scrollerStyle = .overlay
        // v0.31 (PORT-97): the viewer's thin bar, here as everywhere.
        ThinScroller.adopt(in: scroll)
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = collection
        // The person-input marks find their scroll view through this (and the tests find the marks).
        let probe = TranscriptScrollViewProbe.Probe()
        probe.input = input
        probe.isHidden = true
        scroll.contentView.addSubview(probe)  // beside the document, so its `enclosingScrollView` is this one
        input.scrollView = scroll
        input.onWheel = { [weak self] event in self?.wheel(event) }
        self.scroll = scroll
        dismantled = false
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(liveScrollBegan), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(windowClosed(_:)), name: NSWindow.willCloseNotification, object: nil)
        return scroll
    }

    // MARK: The app's own scrolls

    func scrollToBottom() {
        atBottom = true
        held = nil
        if width > 0 { cycle(.end) } else { pending = .end }
        scheduleReadings()
    }

    /// Puts row `id`'s top `offset` below the view's top (a place put back, a marker's jump).
    func scroll(to id: String, topAt offset: CGFloat) {
        atBottom = false
        let anchor = TranscriptAnchor.row(id: id, offset: -offset)
        if width > 0 { cycle(anchor) } else { pending = anchor }
        scheduleReadings()
    }

    /// A page key with the focus on the list itself: the view moves by the page (its
    /// height less what the scroll view keeps in view from the page before), at once, as
    /// a scroll of the person's.
    func page(up: Bool) {
        guard let clip, let scroll else { return }
        let page = max(clip.bounds.height - scroll.verticalPageScroll, clip.bounds.height / 2)
        let end = max(0, collection.frame.height - clip.bounds.height)
        let y = min(max(0, clip.bounds.minY + (up ? -page : page)), end).rounded()
        guard abs(y - clip.bounds.minY) >= 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// A place was asked for and the list has not had its width yet to go there.
    var isPlacePending: Bool { pending != nil }

    /// The row at the top of the view (the first whose bottom is below the view's top)
    /// and its top's distance from the view's top: the place a conversation keeps.
    func top() -> (id: String, offset: CGFloat)? {
        guard let clip, !rows.isEmpty else { return nil }
        let stack = layout.stack
        guard stack.count == count else { return nil }
        let y = clip.bounds.minY
        guard let first = stack.rows(from: y, to: y + 1).first else { return nil }
        let row = max(first, 1)
        guard row < count - 1 else { return nil }
        return (id(row), stack.top(row) - y)
    }

    // MARK: Content

    func update(
        conversation: Int, rows new: [TranscriptListRow], context newContext: TranscriptRowContext,
        environment newEnvironment: TranscriptRowEnvironment, head newHead: TranscriptEdgeRow, tail newTail: TranscriptEdgeRow,
        row: @escaping (TranscriptEntry) -> AnyView
    ) {
        // A row is handed its environment again when a value in it changed.
        let environmentChanged = !newEnvironment.draws(like: environment)
        environment = newEnvironment
        rowView = row
        let headChanged = newHead.key != head.key, tailChanged = newTail.key != tail.key
        head = newHead
        tail = newTail
        let contextChanged = newContext != context || environmentChanged
        let scaleChanged = newContext.textScale != context.textScale
        let conversationChanged = conversation != heights.conversation
        let old = rows
        let oldIDs = ids
        let newIDs = new.map(\.id)
        let changes = TranscriptRowChanges.between(old: oldIDs, new: newIDs) { old[$0] == new[$1] }
        if changes.isEmpty, !contextChanged, !headChanged, !tailChanged, !conversationChanged {
            // Nothing of this conversation changed: nothing is measured, committed or moved.
            // Only the first and last rows' views are handed their content again (the
            // caller builds them from the model).
            refresh(Self.headID)
            refresh(Self.tailID)
            return
        }
        var passNeeded = false
        cycle {
            self.rows = new
            self.ids = newIDs
            self.context = newContext
            if conversationChanged {
                self.heights.setConversation(conversation)
                self.heights.setWidth(self.width)
                self.heights.row(Self.headID, gap: 0)
                self.heights.row(Self.tailID, gap: 0)
                for row in new { self.heights.row(row.id, gap: row.gap) }
                self.pass.stop()
                self.held = nil
                passNeeded = true
            }
            if scaleChanged, self.heights.setScale(newContext.textScale) { passNeeded = true }
            if let replaced = changes.replaced {
                self.index = Dictionary(newIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                if !replaced.old.isEmpty {
                    self.heights.keepOnly(Set(newIDs).union([Self.headID, Self.tailID]))
                }
                for position in replaced.new { self.heights.row(newIDs[position], gap: new[position].gap) }
                // The rows the stretch pushed along are the same rows at other positions.
                self.replaced = TranscriptRowChanges.Replaced(
                    old: (replaced.old.lowerBound + 1)..<(replaced.old.upperBound + 1),
                    new: (replaced.new.lowerBound + 1)..<(replaced.new.upperBound + 1))
                passNeeded = true
            }
            let shift = newIDs.count - oldIDs.count
            for position in changes.changed {
                let id = newIDs[position]
                let was = old[position < (changes.replaced?.new.lowerBound ?? .max) ? position : position - shift]
                self.heights.row(id, gap: new[position].gap)
                if was.entry != new[position].entry || was.extras != new[position].extras {
                    self.heights.contentChanged(id)
                }
                if !self.refresh(id) {
                    self.pass.changed(id)
                    passNeeded = true
                }
            }
            if headChanged { self.heights.contentChanged(Self.headID) }
            if tailChanged { self.heights.contentChanged(Self.tailID) }
            if contextChanged {
                for (id, _) in self.liveCells() { self.refresh(id) }
            } else {
                self.refresh(Self.headID)
                self.refresh(Self.tailID)
            }
        }
        if passNeeded { startPass() }
        scheduleReadings()
    }

    /// The row's SwiftUI view: the row in the reading column, as tall as its content asks.
    /// A live row reports its content's size when it changes by itself (a fold opening,
    /// an image loading, the model), with the ticket it was built for.
    private func content(_ row: Int, live: Bool, width given: CGFloat? = nil) -> AnyView {
        let id = id(row)
        let width = given ?? self.width
        let inner: AnyView
        if row == 0 {
            inner = head.view
        } else if row == count - 1 {
            inner = tail.view
        } else {
            inner = AnyView(rowView(rows[row - 1].entry).padding(.top, rows[row - 1].gap))
        }
        let scale = context.textScale
        let column = ConversationColumn.width(available: width, sideInset: ConversationView.sideInset, scale: scale)
        let sized = inner
            .frame(maxWidth: ConversationColumn.maxWidth(scale: scale), alignment: .leading)
            .padding(.horizontal, ConversationView.sideInset)
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
        let reporting: AnyView
        if live, let ticket = heights.ticket(id) {
            reporting = AnyView(sized.onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] size in
                self?.report(ticket, size)
            })
        } else {
            reporting = AnyView(sized)
        }
        return AnyView(
            reporting
                .ignoresSafeArea()
                // A view that comes to show another row starts afresh: nothing of the last
                // row's own state (a fold, a hover) carries over.
                .id(id)
                .environment(\.conversationColumn, column)
                .environment(\.highlightedMessage, context.highlighted)
                .environment(\.textScale, scale)
                .environment(\.transcriptMeasuring, !live)
                .modifier(RowEnvironment(environment: environment)))
    }

    /// The rows that have a view now, by id.
    private func liveCells() -> [(id: String, cell: TranscriptRowCell)] {
        collection.visibleItems().compactMap { item in
            (item.view as? TranscriptRowCell).flatMap { $0.rowID.isEmpty ? nil : ($0.rowID, $0) }
        }
    }

    private func liveCell(_ id: String) -> TranscriptRowCell? {
        for item in collection.visibleItems() {
            if let cell = item.view as? TranscriptRowCell, cell.rowID == id { return cell }
        }
        return nil
    }

    /// Hands a live row's view its content again; false when the row has no view now.
    @discardableResult
    private func refresh(_ id: String) -> Bool {
        guard let cell = liveCell(id), let row = row(of: id) else { return false }
        cell.controller.rootView = content(row, live: true)
        return true
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: TranscriptRowItem.reuse, for: indexPath)
        if let cell = item.view as? TranscriptRowCell, indexPath.item < count {
            cell.rowID = id(indexPath.item)
            cell.controller.rootView = content(indexPath.item, live: true)
            cell.fit()
        }
        return item
    }

    /// A row's view that left the list (scrolled out, or its row went) draws nothing and
    /// reports nothing until it is given another row.
    func collectionView(
        _ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
        forRepresentedObjectAt indexPath: IndexPath
    ) {
        guard let cell = item.view as? TranscriptRowCell else { return }
        cell.rowID = ""
        cell.controller.rootView = AnyView(EmptyView())
    }

    // MARK: Heights

    private func isMeasured(_ row: Int) -> Bool {
        row >= 0 && row < count && heights.measured(id(row)) != nil
    }

    /// A row's height as the list has it: its measure at this width, or what stands in for it.
    private func height(_ row: Int) -> CGFloat {
        let id = id(row)
        if let measured = heights.measured(id) { return measured }
        if let last = heights.standIn(id) { return last }
        let guess = max(1, guess(row))
        heights.seed(id, standIn: guess)
        return guess
    }

    private func currentStack() -> TranscriptStack {
        TranscriptStack(heights: (0..<count).map { height($0) })
    }

    /// Measures a row at this width and keeps it: its own view when it has one (a fold it
    /// has open is its own), else the off-screen sizing view.
    @discardableResult
    private func measure(_ row: Int) -> CGFloat {
        let id = id(row)
        guard let ticket = heights.ticket(id) else { return 1 }
        let offered = CGSize(width: width, height: 100_000)
        let size: CGSize
        if let cell = liveCell(id) {
            size = cell.controller.sizeThatFits(in: offered)
        } else {
            sizing.rootView = content(row, live: false)
            size = sizing.sizeThatFits(in: offered)
        }
        let height = max(1, size.height.rounded(.up))
        heights.keep(height, for: ticket)
        counts.measures += 1
        Self.measuresTotal += 1
        return height
    }

    private var readingWidth: CGFloat {
        ConversationColumn.width(available: width, sideInset: ConversationView.sideInset, scale: context.textScale)
    }

    /// For a row never measured at any width, from its kind and its text. Asked once for
    /// a row and kept (`TranscriptHeights.seed`), so the same on every pass.
    private func guess(_ row: Int) -> CGFloat {
        if row == 0 { return ConversationView.topInset }
        if row == count - 1 { return 37 }
        let gap = rows[row - 1].gap
        let scale = context.textScale
        let line = 23 * scale
        let column = readingWidth
        switch rows[row - 1].entry {
        case .toolRun: return gap + 33 * scale
        case .item(let item):
            switch item {
            case .assistantText(_, let text, _):
                return gap + Self.textHeight(text, width: column * ConversationColumn.replyShare, scale: scale)
            case .userText(let user):
                let bubble = ConversationColumn.bubbleMaxWidth(column: column) - 28
                let lines = Self.wrapped(user.text.utf16.count, width: bubble, scale: scale)
                return gap + CGFloat(lines) * line + 20 + UserBubble.hoverRowHeight(scale: scale) + 4
            case .tool: return gap + 33 * scale
            case .turnMarker: return gap + 20 * scale
            default: return gap + 48
            }
        }
    }

    private static func wrapped(_ characters: Int, width: CGFloat, scale: CGFloat) -> Int {
        let perLine = max(10, Int(width / (7.0 * scale)))
        return max(1, (characters + perLine - 1) / perLine)
    }

    /// A reply's height from its text: paragraphs, list items, heads and fenced code.
    static func textHeight(_ text: String, width: CGFloat, scale: CGFloat) -> CGFloat {
        let line = 23 * scale
        var height: CGFloat = 0
        var inCode = false
        var blocks = 0
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("```") {
                inCode.toggle()
                if inCode { height += 24 * scale + 10; blocks += 1 }
                continue
            }
            if inCode { height += 19 * scale; continue }
            if text.isEmpty { continue }
            blocks += 1
            if text.hasPrefix("#") {
                height += 26 * scale + 10
            } else if text.hasPrefix("- ") || text.hasPrefix("* ") {
                height += CGFloat(wrapped(text.utf16.count, width: width - 28, scale: scale)) * line + 6
            } else {
                height += CGFloat(wrapped(text.utf16.count, width: width, scale: scale)) * line + 10
            }
        }
        return max(line, height - (blocks > 0 ? 10 : 0))
    }

    /// A live row's view says how large its content is laid out. Taken in at the next
    /// turn of the run loop, and dropped when what it was built for has changed since.
    private func report(_ ticket: TranscriptMeasureTicket, _ size: CGSize) {
        reported[ticket.id] = (ticket, size)
        guard !reportScheduled else { return }
        reportScheduled = true
        DispatchQueue.main.async { [weak self] in self?.takeReports() }
    }

    private func takeReports() {
        reportScheduled = false
        let reports = reported
        reported = [:]
        guard width > 0, !dismantled else { return }
        var taken = false
        for (id, report) in reports {
            guard heights.isCurrent(report.ticket), abs(report.size.width - width) < 1, liveCell(id) != nil else { continue }
            let height = max(1, report.size.height.rounded(.up))
            if heights.measured(id) != height {
                heights.keep(height, for: report.ticket)
                taken = true
            }
        }
        if taken {
            cycle()
            scheduleReadings()
        }
    }

    // MARK: The cycle

    private func currentAnchor() -> TranscriptAnchor? {
        guard let clip, layout.stack.count == count else { return nil }
        return TranscriptAnchor.at(top: clip.bounds.minY, viewHeight: clip.bounds.height, in: layout.stack) { self.id($0) }
    }

    /// One input, one cycle. The anchor is taken as the view is now; `change` invalidates
    /// (rows, a width, measures taken in); the rows the view will show are measured; the
    /// geometry is committed once (each row's frame and its hosted view's with it); the
    /// anchor is put back. When nothing changed, nothing is committed and the view is not moved.
    private func cycle(_ asked: TranscriptAnchor? = nil, _ change: () -> Void = {}) {
        // A change made outside a cycle (before the list has its width, or from inside
        // another cycle) is taken in whole by the next one: the collection reads its rows afresh.
        guard !inCycle, width > 0, let clip, let scroll else {
            change()
            replaced = nil
            readsAfresh = true
            return
        }
        inCycle = true
        let countBefore = count
        var anchor = asked ?? pending ?? (atBottom ? .end : (held ?? currentAnchor() ?? .end))
        pending = nil
        let before = (0..<min(count, layout.stack.count)).map { id($0) }

        change()
        anchor = anchor.carried(from: before) { self.row(of: $0) != nil }

        // Measure what the view will show, and every row that has a view.
        var stack = currentStack()
        let viewHeight = clip.bounds.height
        while true {
            var measured = TranscriptCover.measure(
                anchor: anchor, stack: &stack, viewHeight: viewHeight, margin: Self.margin,
                row: { self.row(of: $0) }, isMeasured: { self.isMeasured($0) }, measure: { self.measure($0) })
            for (id, _) in liveCells() {
                if let row = row(of: id), !isMeasured(row) {
                    stack.set(row, height: measure(row))
                    measured.insert(row)
                }
            }
            if measured.isEmpty { break }
        }

        // Commit the geometry, once.
        let replaced = self.replaced
        self.replaced = nil
        if replaced != nil || readsAfresh || stack != layout.stack || layout.width != width {
            layout.stack = stack
            layout.width = width
            let known = collection.numberOfSections > 0 ? collection.numberOfItems(inSection: 0) : -1
            if readsAfresh || (replaced == nil && known != count) || (replaced != nil && known != countBefore) {
                collection.reloadData()
            } else if let replaced {
                collection.performBatchUpdates({
                    collection.deleteItems(at: Set(replaced.old.map { IndexPath(item: $0, section: 0) }))
                    collection.insertItems(at: Set(replaced.new.map { IndexPath(item: $0, section: 0) }))
                }, completionHandler: nil)
            }
            readsAfresh = false
            layout.invalidateLayout()
            // The collection takes the rows' frames in now, each hosted view with its row,
            // so its own frame is the document's height before the anchor is put back.
            collection.layoutSubtreeIfNeeded()
            let size = NSSize(width: width, height: stack.height)
            if collection.frame.size != size { collection.setFrameSize(size) }
            counts.commits += 1
        }

        // Put the anchor back.
        let placed = anchor.resolved(in: stack, viewHeight: viewHeight) { self.row(of: $0) }
        if abs(clip.bounds.minY - placed.top) >= 0.5 {
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: placed.top))
            scroll.reflectScrolledClipView(clip)
            counts.moves += 1
        }
        held = atBottom ? nil : placed.anchor
        lastClipSize = clip.bounds.size
        lastTop = clip.bounds.minY
        inCycle = false
    }

    private func isAtBottom() -> Bool {
        guard let clip else { return true }
        return ConversationScrollMemory.isAtBottom(
            offset: clip.bounds.minY, visible: clip.bounds.height, content: collection.frame.height)
    }

    @objc private func scrolled() {
        // The cycle's own move of the view is not a scroll of the person's.
        guard !inCycle, width > 0, let clip else { return }
        // The view changed size (the composer grew, the column narrowed): `resized` has it.
        guard clip.bounds.size == lastClipSize else { return }
        // Not the list's own move: the person's (or AppKit keeping the view inside the document).
        atBottom = isAtBottom()
        held = nil
        cycle(anchor(afterScrollFrom: lastTop, to: clip.bounds.minY, viewHeight: clip.bounds.height))
        // The next change takes the place afresh, from the row at the top.
        held = nil
        scheduleReadings()
    }

    /// The anchor for a scroll the person made. What was on screen before the scroll
    /// moves by exactly what the scroll moved it: the place is counted from a row that
    /// was on screen (and so was measured), and rows that come into view unmeasured take
    /// their real heights without moving it. A Page Up or Page Down is such a scroll. A
    /// move of more than the view's height (the scroll bar's knob dragged far) has nothing
    /// on screen to count from: the view goes where the scroll put it in the document as
    /// it stood, and the row it landed on keeps its place.
    private func anchor(afterScrollFrom old: CGFloat, to new: CGFloat, viewHeight: CGFloat) -> TranscriptAnchor? {
        let stack = layout.stack
        guard stack.count == count, abs(new - old) <= viewHeight else { return currentAnchor() }
        // Up: from the row the view's top was in. Down: the row the view's top is in now
        // was on screen before.
        let from = max(0, new < old ? old : new)
        guard let row = stack.rows(from: from, to: from + 1).first else { return currentAnchor() }
        return .row(id: id(row), offset: new - stack.top(row))
    }

    @objc private func resized() {
        guard let clip else { return }
        let now = clip.bounds.width
        guard now > 0 else { return }
        if abs(now - width) >= 0.5 {
            // Every line wraps again: each row stands in at its last height until it is
            // measured at this width (the rows in view now, the rest by the pass); a
            // width seen before has its heights still.
            width = now
            cycle {
                self.heights.setWidth(now)
                for (id, _) in self.liveCells() { self.refresh(id) }
            }
            startPass()
        } else {
            cycle()
        }
        lastClipSize = clip.bounds.size
        scheduleReadings()
    }

    // MARK: The scroll's phase

    private var liveScroll = false
    private var plainWheels = 0

    private func setPhase(_ now: ScrollPhaseName) {
        guard now != phase else { return }
        phase = now
        onPhase(now)
    }

    /// The phase is told once when the conversation is first shown (`idle`), as SwiftUI's
    /// scroll view told it on v0.28.2: a recording starts with it.
    private var toldFirstPhase = false

    private func tellFirstPhase() {
        guard !toldFirstPhase else { return }
        toldFirstPhase = true
        onPhase(phase)
    }

    @objc private func liveScrollBegan() {
        liveScroll = true
        setPhase(.interacting)
    }

    @objc private func liveScrollEnded() {
        liveScroll = false
        setPhase(.idle)
    }

    /// A wheel over the transcript, as the person-input monitor sees it, before it
    /// scrolls. A gesture's own phases are the live scroll's (the notices above); its
    /// momentum is told from them here. A plain wheel (a mouse) has no live scroll: it is
    /// the person's for the turn of the run loop it scrolls in.
    private func wheel(_ event: NSEvent) {
        if !event.momentumPhase.isEmpty {
            if liveScroll, !event.momentumPhase.contains(.ended), !event.momentumPhase.contains(.cancelled) {
                setPhase(.decelerating)
            }
            return
        }
        guard event.phase.isEmpty, !liveScroll else { return }
        plainWheels += 1
        let mine = plainWheels
        setPhase(.interacting)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.plainWheels == mine, !self.liveScroll else { return }
            self.setPhase(.idle)
        }
    }

    // MARK: The measuring pass

    private var isShown: Bool { !dismantled && !closed && scroll?.window != nil }

    /// Starts the pass over the rows not measured at this width, when there are any and
    /// the conversation is shown.
    private func startPass() {
        guard width > 0, isShown else { return }
        guard (0..<count).contains(where: { !isMeasured($0) }) else { return }
        pass.start(
            conversation: heights.conversation, width: heights.width, scale: heights.scale, rows: count, now: Self.now)
        schedulePass()
    }

    private func schedulePass() {
        guard !passScheduled, pass.isRunning else { return }
        passScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in self?.slice() }
    }

    /// One slice of the pass: rows are measured for a few milliseconds, then taken in by
    /// one cycle. It waits while the person scrolls, and does
    /// nothing for a conversation that is not shown.
    private func slice() {
        passScheduled = false
        guard pass.isRunning else { return }
        guard let owner = pass.owner, pass.accepts(owner), owner.conversation == heights.conversation,
              owner.width == heights.width, owner.scale == heights.scale, isShown
        else {
            pass.stop()
            return
        }
        let now = Self.now
        if personScrolling {
            schedulePass()
            return
        }
        let deadline = now + Self.passSliceMs / 1000
        cycle {
            while Self.now < deadline,
                  let row = self.pass.next(
                      rows: self.count, row: { self.row(of: $0) }, isMeasured: { self.isMeasured($0) }, now: Self.now)
            {
                self.measure(row)
            }
        }
        if pass.isRunning {
            schedulePass()
        } else if let seconds = pass.lastDuration {
            ScrollTrace.note("settled chat=\(heights.conversation) rows=\(count) width=\(heights.width) ms=\(Int(seconds * 1000))")
        }
        scheduleReadings()
    }

    /// The conversation is hidden or switched away from: its pass stops.
    func hidden() {
        dismantled = true
        pass.stop()
    }

    func windowChanged() {
        if scroll?.window == nil {
            pass.stop()
        } else {
            closed = false
            startPass()
        }
    }

    /// A conversation whose window closed measures nothing more.
    @objc private func windowClosed(_ note: Notification) {
        if let window = note.object as? NSWindow, window === scroll?.window {
            closed = true
            pass.stop()
        }
    }

    // MARK: Assistive clients

    private var standIns: [String: TranscriptRowStandIn] = [:]

    /// What a row says first, for a client that cannot ask its view.
    private func spokenSummary(_ row: Int) -> String {
        switch rows[row - 1].entry {
        case .toolRun(_, let steps): return ToolRunPresentation.title(kind: .any, running: false, count: steps.count)
        case .item(let item):
            switch item {
            case .assistantText(_, let text, _): return String(text.prefix(300))
            case .userText(let user): return String(user.text.prefix(300))
            case .tool(let tool): return tool.tool
            default: return ""
            }
        }
    }

    /// Every row in reading order: a built row's own hosted view, else its stand-in.
    fileprivate func accessibilityRows(parent: NSView) -> [Any] {
        var out: [Any] = []
        out.reserveCapacity(count)
        let live = Dictionary(liveCells().map { ($0.id, $0.cell) }, uniquingKeysWith: { first, _ in first })
        if standIns.count > rows.count { standIns = standIns.filter { index[$0.key] != nil } }
        for row in 0..<count {
            let id = id(row)
            if let cell = live[id] {
                out.append(cell.controller.view)
            } else if row > 0, row < count - 1 {
                let standIn = standIns[id] ?? {
                    let made = TranscriptRowStandIn()
                    made.list = self
                    made.rowID = id
                    made.setAccessibilityRole(.group)
                    standIns[id] = made
                    return made
                }()
                standIn.setAccessibilityParent(parent)
                standIn.setAccessibilityLabel(spokenSummary(row))
                out.append(standIn)
            }
        }
        return out
    }

    fileprivate func screenFrame(ofRow id: String) -> NSRect {
        guard let row = row(of: id), layout.stack.count == count, let window = collection.window else { return .zero }
        return window.convertToScreen(collection.convert(layout.stack.rect(row, width: width), to: nil))
    }

    /// Brings a row into view for an assistive client and tells it the row is there now.
    fileprivate func reveal(_ id: String) {
        guard row(of: id) != nil else { return }
        scroll(to: id, topAt: ConversationView.topInset)
        collection.layoutSubtreeIfNeeded()
        if let cell = liveCell(id) {
            NSAccessibility.post(element: cell.controller.view, notification: .layoutChanged)
        }
    }

    // MARK: Readings

    /// A reading for the rest of the app (the rows in view, the markers): handed over at
    /// the next turn of the run loop, never inside the cycle that caused it. A cycle can
    /// run inside a SwiftUI view update (`updateNSView`, a layout pass), where publishing
    /// is not allowed.
    private func scheduleReadings() {
        guard !readScheduled else { return }
        readScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.readScheduled = false
            guard !self.dismantled, let clip = self.clip else { return }
            self.tellFirstPhase()
            // While the collection has a layout to do, its rows are not yet where the view
            // now is: the rows are noted by the reading that follows that layout.
            if !self.collection.needsLayout { self.noteFrames() }
            self.onRead(TranscriptReading(
                offset: clip.bounds.minY, content: self.collection.frame.height, visible: clip.bounds.height,
                width: clip.bounds.width, atEnd: self.isAtBottom(), scrolling: self.personScrolling))
        }
    }

    fileprivate func laidOut() {
        guard !dismantled, width > 0 else { return }
        scheduleReadings()
    }

    /// The rows drawn in the visible area, each where its view is: for the markers, the
    /// scroll trace and the blank-space watch. A row is noted because its view is in the
    /// window there, never because the list means it to be: a row the list places in view
    /// that has no view is exactly what the watch is there to see.
    private func noteFrames() {
        guard let frames, let clip else { return }
        let visible = clip.bounds
        var now: Set<String> = []
        var tail: CGRect?
        for (id, cell) in liveCells() where cell.window != nil && !cell.isHiddenOrHasHiddenAncestor {
            let rect = cell.frame
            guard rect.maxY > visible.minY, rect.minY < visible.maxY else { continue }
            let inView = CGRect(x: rect.minX, y: rect.minY - visible.minY, width: rect.width, height: rect.height)
            if id == Self.tailID {
                tail = inView
            } else if id != Self.headID {
                frames.note(inView, id: id)
                now.insert(id)
            }
        }
        for id in noted.subtracting(now) { frames.forget(id) }
        noted = now
        // What is drawn under the rows (cards, the working line, the bottom marker): the last row.
        if let tail { frames.noteOther(tail, id: "tail") } else { frames.forgetOther("tail") }
    }

    // MARK: For the tests

    /// Rows the measuring pass has still to go through.
    var passLeft: Int { pass.left }

    /// Each row that has a view: its frame in the document and its hosted view's frame in it.
    var builtRows: [(id: String, item: CGRect, hosted: CGRect)] {
        liveCells().map { ($0.id, $0.cell.frame, $0.cell.controller.view.frame) }
    }

    /// Rows the layout places in view that have no view: none, once a cycle has run.
    var rowsInViewWithoutAView: [String] {
        guard let clip, layout.stack.count == count else { return [] }
        let built = Set(liveCells().map(\.id))
        return layout.stack.rows(from: clip.bounds.minY, to: clip.bounds.maxY).map { id($0) }.filter { !built.contains($0) }
    }

    /// The view the list builds for a row, at a width: for a measure made apart from the
    /// list's own. Nothing kept is read to build it.
    func rowView(_ id: String, width: CGFloat) -> AnyView? {
        row(of: id).map { content($0, live: false, width: width) }
    }

    /// Each row's height as the list has it now, by id (the first and last rows left out).
    var rowHeights: [String: CGFloat] {
        guard layout.stack.count == count else { return [:] }
        var out: [String: CGFloat] = [:]
        for row in 1..<(count - 1) { out[id(row)] = layout.stack.height(row) }
        return out
    }
}
