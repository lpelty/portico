import CoreGraphics
import Foundation

// v0.29 (PORT-37): the transcript keeps its rows' heights. This file is the part with no
// view in it: what a kept height is valid for, where the view is anchored, which work is
// stale, and whose the measuring pass is. `TranscriptList.swift` lays the rows out on it.

/// What a height was measured for: the conversation, the row, the row's content revision
/// and gap, the rows' width in whole points, and the text scale. A measure or a callback
/// carries one, and is dropped when any part differs from what the transcript is now.
struct TranscriptMeasureTicket: Equatable, Sendable {
    var conversation: Int
    var id: String
    var revision: Int
    var gap: CGFloat
    var width: Int
    var scale: CGFloat
}

/// Each row's measured height, by width, for its content as it is now.
///
/// A kept height is valid for the conversation's identity, the row's id, its content
/// revision, the rows' width (whole points), the text scale and the row's gap. The content
/// revision is a number the cache gives a row and changes whenever the row is said to have
/// changed (`contentChanged`): whoever holds the rows compares what each one draws, by
/// value, so a tool row's state or a run's count changes it as a longer text does.
/// A row whose revision or gap changed loses its measures at every width; a change of
/// text scale or of conversation drops them all.
///
/// A row not measured at this width has a stand-in: its last measured height at any
/// width or content, or nothing (the list then guesses from the row's kind and text). A
/// stand-in is fixed until the row is measured, so it is the same on every layout pass.
struct TranscriptHeights: Sendable {
    private struct Row: Sendable {
        var revision: Int
        var gap: CGFloat
        var byWidth: [Int: CGFloat] = [:]
        var last: CGFloat?
    }

    private(set) var conversation: Int
    private(set) var scale: CGFloat
    /// The rows' width the heights are asked at, in whole points.
    private(set) var width = 0
    private var rows: [String: Row] = [:]
    /// Revisions are never used twice, so a ticket for a row that went and came back under
    /// the same id is stale.
    private var lastRevision = 0

    init(conversation: Int, scale: CGFloat) {
        self.conversation = conversation
        self.scale = scale
    }

    private mutating func nextRevision() -> Int {
        lastRevision += 1
        return lastRevision
    }

    /// Another conversation's rows: nothing kept for the last one is valid.
    mutating func setConversation(_ conversation: Int) {
        guard conversation != self.conversation else { return }
        self.conversation = conversation
        rows = [:]
    }

    /// The text scale changed: every measure is dropped. The stand-ins stay.
    /// Returns whether it changed.
    @discardableResult
    mutating func setScale(_ scale: CGFloat) -> Bool {
        guard scale != self.scale else { return false }
        self.scale = scale
        for id in Array(rows.keys) {
            let revision = nextRevision()
            rows[id]?.byWidth = [:]
            rows[id]?.revision = revision
        }
        return true
    }

    /// The rows are `width` wide now. Measures at other widths are kept for coming back.
    mutating func setWidth(_ width: CGFloat) {
        self.width = Self.whole(width)
    }

    static func whole(_ width: CGFloat) -> Int { Int(width) }

    /// A row is in the transcript, with this gap above it. A new row gets a revision; a
    /// row whose gap changed loses its measures at every width.
    mutating func row(_ id: String, gap: CGFloat) {
        if var row = rows[id] {
            guard row.gap != gap else { return }
            row.gap = gap
            row.byWidth = [:]
            row.revision = nextRevision()
            rows[id] = row
        } else {
            let revision = nextRevision()
            rows[id] = Row(revision: revision, gap: gap)
        }
    }

    /// What the row draws changed: it loses its measures at every width.
    mutating func contentChanged(_ id: String) {
        guard rows[id] != nil else { return }
        let revision = nextRevision()
        rows[id]?.byWidth = [:]
        rows[id]?.revision = revision
    }

    /// Only these rows are in the transcript now.
    mutating func keepOnly(_ ids: Set<String>) {
        guard rows.count != ids.count || rows.keys.contains(where: { !ids.contains($0) }) else { return }
        rows = rows.filter { ids.contains($0.key) }
    }

    /// The row's measured height at this width, for its content as it is now.
    func measured(_ id: String) -> CGFloat? {
        rows[id]?.byWidth[width]
    }

    /// What stands in for a row not measured at this width: its last measured height.
    func standIn(_ id: String) -> CGFloat? {
        rows[id]?.last
    }

    /// What stands in for a row never measured at any width: given once (the list's guess
    /// from the row's kind and text) and kept until the row is measured.
    mutating func seed(_ id: String, standIn: CGFloat) {
        if let row = rows[id], row.last == nil { rows[id]?.last = standIn }
    }

    /// What a measure of this row made now is for.
    func ticket(_ id: String) -> TranscriptMeasureTicket? {
        guard let row = rows[id] else { return nil }
        return TranscriptMeasureTicket(
            conversation: conversation, id: id, revision: row.revision, gap: row.gap, width: width, scale: scale)
    }

    /// Whether a ticket is for the row as it is now, at this width and scale.
    func isCurrent(_ ticket: TranscriptMeasureTicket) -> Bool {
        self.ticket(ticket.id) == ticket
    }

    /// Keeps a measure, unless what it was made for has changed since. Returns whether it was kept.
    @discardableResult
    mutating func keep(_ height: CGFloat, for ticket: TranscriptMeasureTicket) -> Bool {
        guard isCurrent(ticket) else { return false }
        rows[ticket.id]?.byWidth[ticket.width] = height
        rows[ticket.id]?.last = height
        return true
    }
}

// MARK: - The rows, compared

/// What changed between the rows the list holds and the rows it is handed.
struct TranscriptRowChanges: Equatable, Sendable {
    /// Rows that are still there whose content or gap differs, by position in the new rows.
    var changed: [Int] = []
    /// The one stretch that was taken out (`old`, positions in the old rows) and what
    /// stands there now (`new`, positions in the new rows). Rows added at the end are an
    /// empty `old` stretch at the end. The rows before and after it are the same rows.
    var replaced: Replaced?

    struct Replaced: Equatable, Sendable {
        var old: Range<Int>
        var new: Range<Int>
    }

    var isEmpty: Bool { changed.isEmpty && replaced == nil }

    /// `same(old, new)` says whether row `old` of the old rows and row `new` of the new
    /// draw the same thing with the same gap. Rows are matched by id from both ends;
    /// what is left in the middle was replaced.
    static func between(old: [String], new: [String], same: (Int, Int) -> Bool) -> TranscriptRowChanges {
        var changes = TranscriptRowChanges()
        let shortest = min(old.count, new.count)
        var prefix = 0
        while prefix < shortest, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shortest - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        if prefix + suffix < old.count || prefix + suffix < new.count {
            changes.replaced = Replaced(old: prefix..<(old.count - suffix), new: prefix..<(new.count - suffix))
        }
        for index in 0..<prefix where !same(index, index) { changes.changed.append(index) }
        let shift = new.count - old.count
        for index in (new.count - suffix)..<new.count where !same(index - shift, index) { changes.changed.append(index) }
        return changes
    }
}

// MARK: - Where the rows are

/// The rows stacked top to bottom: each row's top, and the document's height last.
struct TranscriptStack: Equatable, Sendable {
    private(set) var tops: [CGFloat] = [0]

    init() {}

    init(heights: [CGFloat]) {
        tops.reserveCapacity(heights.count + 1)
        var y: CGFloat = 0
        for height in heights {
            y += height
            tops.append(y)
        }
    }

    var count: Int { tops.count - 1 }
    var height: CGFloat { tops[tops.count - 1] }

    func top(_ row: Int) -> CGFloat { tops[row] }
    func height(_ row: Int) -> CGFloat { tops[row + 1] - tops[row] }

    func rect(_ row: Int, width: CGFloat) -> CGRect {
        guard row >= 0, row < count else { return .zero }
        return CGRect(x: 0, y: tops[row], width: width, height: tops[row + 1] - tops[row])
    }

    /// The rows that touch `minY..<maxY` (a binary search for the first).
    func rows(from minY: CGFloat, to maxY: CGFloat) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if tops[mid + 1] <= minY { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < count, tops[end] < maxY { end += 1 }
        return low..<end
    }

    /// Row `row` is `height` tall now; the rows after it move by the difference.
    mutating func set(_ row: Int, height: CGFloat) {
        let delta = height - self.height(row)
        guard delta != 0 else { return }
        for index in (row + 1)..<tops.count { tops[index] += delta }
    }
}

// MARK: - The anchor

/// What the view holds on to through a change: the end, or a row and a point against it.
enum TranscriptAnchor: Equatable, Sendable {
    /// The end of the transcript stays in view.
    case end
    /// The view's top is `offset` points below the top of row `id` (negative: the row
    /// starts that far below the view's top).
    case row(id: String, offset: CGFloat)

    /// How near the view's top a row must start to be the one held: in its upper half.
    /// A row that starts in view keeps its top where it is; with none (one long row
    /// fills the view), the row at the top keeps the point in it.
    static func at(top y: CGFloat, viewHeight: CGFloat, in stack: TranscriptStack, id: (Int) -> String) -> TranscriptAnchor? {
        let y = max(0, y)
        for row in stack.rows(from: y, to: y + max(1, viewHeight / 2)) where stack.top(row) >= y {
            return .row(id: id(row), offset: y - stack.top(row))
        }
        guard let row = stack.rows(from: y, to: y + 1).first else { return nil }
        return .row(id: id(row), offset: y - stack.top(row))
    }

    /// The anchor once the rows have changed. A row that is gone hands over to the next
    /// row below it that is still there, at its top; with none, to the end.
    /// `old` is the rows' order before the change.
    func carried(from old: [String], stillThere: (String) -> Bool) -> TranscriptAnchor {
        guard case .row(let id, _) = self, !stillThere(id) else { return self }
        guard let was = old.firstIndex(of: id) else { return .end }
        for next in old[(was + 1)...] where stillThere(next) { return .row(id: next, offset: 0) }
        return .end
    }

    /// Where the view's top goes for this anchor, and the anchor as it then is. A point
    /// inside a row that has become shorter than the point is deep is clamped to the
    /// row's height: the view's top goes to the row's end. The top is kept inside the
    /// document, and on whole points.
    func resolved(in stack: TranscriptStack, viewHeight: CGFloat, row: (String) -> Int?) -> (top: CGFloat, anchor: TranscriptAnchor) {
        let end = max(0, stack.height - viewHeight)
        switch self {
        case .end:
            return (end.rounded(), .end)
        case .row(let id, let offset):
            guard let index = row(id) else { return (end.rounded(), .end) }
            let inside = offset > 0 ? min(offset, stack.height(index)) : offset
            let y = min(max(0, stack.top(index) + inside), end).rounded()
            return (y, .row(id: id, offset: inside))
        }
    }
}

// MARK: - Which rows must be measured before the view is placed

/// The rows the view will show, and a margin round them, for an anchor: found by
/// measuring outward from the anchor until nothing in reach is unmeasured, so the place
/// is exact when it is first shown. Nothing is laid out or scrolled while this runs; the
/// list commits once, after it.
enum TranscriptCover {
    /// Measures (through `measure`, which returns the row's height) every row within
    /// `margin` of the view that `isMeasured` says is not, and keeps `stack` up to date.
    /// Returns the rows it measured.
    @discardableResult
    static func measure(
        anchor: TranscriptAnchor, stack: inout TranscriptStack, viewHeight: CGFloat, margin: CGFloat,
        row: (String) -> Int?, isMeasured: (Int) -> Bool, measure: (Int) -> CGFloat
    ) -> IndexSet {
        var measured = IndexSet()
        // The anchored row first: every other row's place is counted from it.
        if case .row(let id, _) = anchor, let index = row(id), !isMeasured(index) {
            stack.set(index, height: measure(index))
            measured.insert(index)
        }
        while true {
            let top = anchor.resolved(in: stack, viewHeight: viewHeight, row: row).top
            let reach = stack.rows(from: top - margin, to: top + viewHeight + margin)
            // Nearest the anchor first: from the end upward, or from the anchored row outward.
            var next: Int?
            switch anchor {
            case .end:
                next = reach.reversed().first { !isMeasured($0) && !measured.contains($0) }
            case .row(let id, _):
                let centre = row(id) ?? reach.lowerBound
                next = reach.filter { !isMeasured($0) && !measured.contains($0) }.min { abs($0 - centre) < abs($1 - centre) }
            }
            guard let index = next else { return measured }
            stack.set(index, height: measure(index))
            measured.insert(index)
        }
    }
}

// MARK: - The measuring pass

/// The pass that measures the rows not yet seen, a little at a time while the app is
/// idle. It belongs to one shown conversation at one width and text scale: a slice
/// scheduled for another owner does nothing, and the pass stops when its conversation is
/// hidden, switched away from, or its window closes.
struct TranscriptPass: Sendable {
    struct Owner: Equatable, Sendable {
        var conversation: Int
        var width: Int
        var scale: CGFloat
        /// Counts the times the pass was started or stopped, so a slice scheduled before
        /// a stop does nothing after a start at the same width.
        var generation: Int
    }

    private(set) var owner: Owner?
    /// Walks from the end to the start; -1 when it has been through every row.
    private var cursor = -1
    /// Rows whose content changed while they had no view: measured first.
    private var dirty: [String] = []
    private var generation = 0
    /// When the pass began, and how long the last one took (for the diagnostics).
    private(set) var began: TimeInterval?
    private(set) var lastDuration: TimeInterval?

    var isRunning: Bool { owner != nil }

    /// Rows the pass may still have to measure (an upper bound: it skips measured ones).
    var left: Int { owner == nil ? 0 : cursor + 1 + dirty.count }

    /// Starts over for these rows. A pass already running for the same conversation,
    /// width and scale goes on from the end again (rows were added or changed).
    mutating func start(conversation: Int, width: Int, scale: CGFloat, rows: Int, now: TimeInterval) {
        generation += 1
        if owner == nil { began = now }
        owner = Owner(conversation: conversation, width: width, scale: scale, generation: generation)
        cursor = rows - 1
    }

    /// The conversation is hidden, switched away from, or its window closed.
    mutating func stop() {
        generation += 1
        owner = nil
        cursor = -1
        dirty = []
        began = nil
    }

    /// A row changed while it had no view.
    mutating func changed(_ id: String) {
        if !dirty.contains(id) { dirty.append(id) }
    }

    /// Whether a slice scheduled for `scheduled` may run now.
    func accepts(_ scheduled: Owner) -> Bool {
        owner != nil && owner == scheduled
    }

    /// The next row to measure, or nil when there is none: the pass has then finished.
    mutating func next(rows: Int, row: (String) -> Int?, isMeasured: (Int) -> Bool, now: TimeInterval) -> Int? {
        guard owner != nil else { return nil }
        while let id = dirty.first {
            dirty.removeFirst()
            if let index = row(id), !isMeasured(index) { return index }
        }
        while cursor >= 0 {
            let index = cursor
            cursor -= 1
            if index < rows, !isMeasured(index) { return index }
        }
        if let began { lastDuration = now - began }
        owner = nil
        began = nil
        return nil
    }
}
