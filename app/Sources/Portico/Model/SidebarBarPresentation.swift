import Foundation

// The narrow bar a closed sidebar leaves (v0.33, PORT-109; Bill's design,
// Pen row CD): a mark for Main and each open thread, a context meter, the
// lower section's mark, Settings and the avatar. Resting the pointer on it
// slides the full sidebar out over the chat (`SidebarSlideOut`). The parts
// here are pure, so the marks and the hover's timing are tested without a
// window.

/// One conversation on the bar (CD3): Main's shows the first letter of the
/// agent's name, a thread's its number.
struct SidebarBarMark: Equatable, Identifiable {
    enum State: Equatable {
        case idle, working, needsYou

        var word: String {
            switch self {
            case .idle: "idle"
            case .working: "working"
            case .needsYou: "needs you"
            }
        }
    }

    let chat: Int
    /// 0 for Main, a thread's slot: what a click switches to.
    let slot: Int
    /// "B" for Bill, "1" for Thread 1.
    let glyph: String
    /// The conversation on screen: filled, with the accent bar at the
    /// window's edge. Only one mark has it.
    let isCurrent: Bool
    let state: State
    /// The hover's line: "Thread 2 · Onboarding copy · needs you · context 61%".
    let help: String
    /// What VoiceOver reads: "Thread 2, Onboarding copy, needs you".
    let spoken: String

    var id: Int { chat }
}

enum SidebarBarPresentation {
    /// The bar's width (CD3: "48 pt wide, under the toolbar").
    static let width: CGFloat = 48
    /// The marks: 32-point squares, 6 apart.
    static let markSide: CGFloat = 32
    static let markGap: CGFloat = 6
    /// The context meter: 6 by 56, filling from the bottom.
    static let meterSize = CGSize(width: 6, height: 56)
    /// A low value keeps a fill this tall, so 3% still reads (spec 7a).
    static let meterMinimumFill: CGFloat = 4
    /// The accent bar beside the mark the person is in.
    static let accentBarSize = CGSize(width: 3, height: 22)
    /// The spinner and the hourglass at a mark's corner.
    static let cornerSign: CGFloat = 10

    /// Main's letter: the first of the agent's name ("B" for Bill), "M"
    /// when the deployment gives no real name.
    static func mainGlyph(agentName: String?) -> String {
        MainLabel.make(agentName: agentName).name?.first.map { String($0).uppercased() } ?? "M"
    }

    /// The marks in the sidebar's order: Main, then the open threads by
    /// slot. `threads` is the sidebar's own list, so the mark that is
    /// current is the row the open sidebar draws as its card.
    static func marks(
        threads: ThreadsPresentation, agentName: String?, context: (Int) -> Double?, now: Date = Date()
    ) -> [SidebarBarMark] {
        threads.rows(now: now, agentName: agentName).map { row in
            let state: SidebarBarMark.State
            switch row.status {
            case .needsYou: state = .needsYou
            case .working: state = .working
            case .newReply, .lastReply, .none: state = .idle
            }
            // A thread: its number, then its name. Main: "Bill (Main)", then the session's title.
            let name = row.isThread ? row.number ?? row.label : row.label
            let about = row.isThread ? (row.number == nil ? nil : row.label) : row.title
            let newReply = row.status == .newReply ? "new reply" : nil
            let percent = context(row.chat).map { "context \(Int($0.rounded()))%" }
            return SidebarBarMark(
                chat: row.chat, slot: row.slot,
                glyph: row.isThread ? "\(row.slot)" : mainGlyph(agentName: agentName),
                isCurrent: row.isOpen, state: state,
                help: [name, about, newReply ?? state.word, percent].compactMap { $0 }.joined(separator: " · "),
                spoken: [name, about, newReply ?? (state == .idle ? nil : state.word)].compactMap { $0 }.joined(separator: ", "))
        }
    }

    /// How tall the meter's fill is, of `meterSize.height`: in proportion,
    /// never under `meterMinimumFill`.
    static func meterFill(percent: Double) -> CGFloat {
        let share = CGFloat(min(max(percent, 0), 100) / 100)
        return max(meterMinimumFill, (meterSize.height * share).rounded())
    }
}

extension AppModel {
    /// Focus (V3) is on for the chat shown and its viewer is up: the
    /// window is the conversation and the viewer alone.
    var layoutFocused: Bool {
        guard let chat = shownChat else { return false }
        return isFocused(chat: chat) && viewerColumnShown
    }

    /// The narrow bar is drawn: the sidebar is closed, there is a session
    /// for it to show, and focus has not taken the window (focus hides the
    /// bar as it hides the sidebar).
    var sidebarBarShown: Bool {
        !sidebarVisible && !awaitingFirstSession && !layoutFocused
    }

    /// The bar's conversation marks. One live session at a time gives Main
    /// and its threads; a gateway that lists many chats has no Main, so
    /// the bar carries no marks there.
    func sidebarBarMarks(now: Date = Date()) -> [SidebarBarMark] {
        guard isSinglePresentation else { return [] }
        return SidebarBarPresentation.marks(
            threads: sidebarThreads, agentName: hello?.brand.agentName,
            context: { self.contextPercent(for: $0) }, now: now)
    }

    /// The chat the bar's meter measures: the one whose mark is current.
    var sidebarBarContextChat: Int? {
        isSinglePresentation ? sidebarCard?.chat : shownChat
    }
}

/// The slide-out's hover: when the full sidebar slides out over the chat
/// and when it goes back (spec part 2). The views report where the pointer
/// is; this decides. Timers come from `schedule`, so tests step them.
@MainActor
final class SidebarSlideOut: ObservableObject {
    /// The spec's starting numbers: a first setting, to be tuned in use.
    static let restBeforeOpening: TimeInterval = 0.15
    static let slideDuration: TimeInterval = 0.18
    static let leaveBeforeClosing: TimeInterval = 0.30
    /// The slid-out sidebar's width (spec 9).
    static let width: CGFloat = 260

    typealias Cancel = @MainActor () -> Void
    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Cancel

    @Published private(set) var shown = false

    /// Something of the slide-out's is still up (a menu, a popover, a name
    /// being typed): a timed close waits and asks again.
    var holdsOpen: @MainActor () -> Bool = { false }
    /// Where the pointer really is, asked when the slide-out goes: the
    /// slide-out lies over the bar, so the bar's own hover cannot say.
    /// `nil` falls back to the bar's last hover.
    var pointerIsOverBar: (@MainActor () -> Bool)?
    /// The same for the slide-out, asked before a timed close: a pointer
    /// that has not moved since the slide-out arrived under it has sent no
    /// hover, and is on it all the same.
    var pointerIsOverPanel: (@MainActor () -> Bool)?

    private let schedule: Schedule
    private var overBar = false
    private var overPanel = false
    private var overToolbar = false
    /// Opened by a click or a key, with the pointer not yet on it: it stays
    /// until the pointer has been on it and left, Escape, or a click elsewhere.
    private var held = false
    /// A mark was clicked: the hover does not open the slide-out until the
    /// pointer has left the bar and come back (spec 17).
    private var hoverSpent = false
    private var pendingOpen: Cancel?
    private var pendingClose: Cancel?

    init(schedule: @escaping Schedule = SidebarSlideOut.onMainQueue) {
        self.schedule = schedule
    }

    static let onMainQueue: Schedule = { delay, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    /// The pointer is on the slide-out, the bar, or (while it is out) the
    /// toolbar's left end, which is the way to the sidebar button (spec 14).
    private var inside: Bool { overBar || overPanel || (shown && overToolbar) }

    func pointer(overBar now: Bool) {
        overBar = now
        if !now { hoverSpent = false }
        pointerMoved()
    }

    func pointer(overPanel now: Bool) {
        overPanel = now
        if now { held = false }
        pointerMoved()
    }

    func pointer(overToolbar now: Bool) {
        overToolbar = now
        pointerMoved()
    }

    private func pointerMoved() {
        if inside {
            pendingClose?()
            pendingClose = nil
            if !shown, overBar, !hoverSpent, pendingOpen == nil {
                pendingOpen = schedule(Self.restBeforeOpening) { [weak self] in
                    guard let self else { return }
                    self.pendingOpen = nil
                    if self.overBar, !self.hoverSpent { self.shown = true }
                }
            }
        } else {
            pendingOpen?()
            pendingOpen = nil
            if shown, !held { closeAfterLeaving() }
        }
    }

    private func closeAfterLeaving() {
        guard pendingClose == nil else { return }
        pendingClose = schedule(Self.leaveBeforeClosing) { [weak self] in
            guard let self else { return }
            self.pendingClose = nil
            guard self.shown, !self.inside, !self.held else { return }
            if self.holdsOpen() || self.pointerIsOverPanel?() == true { self.closeAfterLeaving() } else { self.shown = false }
        }
    }

    /// A click on a conversation mark: it switches, and the slide-out does
    /// not open under the pointer that clicked.
    func markClicked() {
        pendingOpen?()
        pendingOpen = nil
        hoverSpent = true
    }

    /// The lower section's mark, by a click or a key: out at once.
    func open() {
        pendingOpen?()
        pendingOpen = nil
        pendingClose?()
        pendingClose = nil
        held = !overPanel
        shown = true
    }

    /// Escape, a conversation chosen, a click elsewhere, the sidebar pinned: gone at once.
    func close() {
        pendingOpen?()
        pendingOpen = nil
        pendingClose?()
        pendingClose = nil
        held = false
        // The pointer may still be on the bar: it must leave before a hover opens it again.
        hoverSpent = pointerIsOverBar?() ?? overBar
        shown = false
    }
}
