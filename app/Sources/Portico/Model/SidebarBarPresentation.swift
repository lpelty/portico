import Foundation

// The narrow bar a closed sidebar leaves (v0.33, PORT-109; Bill's design,
// Pen row CE, and CD3 for the conversation buttons' states): a button for
// Main and each open thread, New thread, the context meter between two
// rules, History, Files, Settings and the avatar. Hover lights a button
// and names it; a click acts; nothing opens under the pointer. History and
// Files open as callouts beside the bar (`SidebarBarCallouts`). The parts
// here are pure, so they are tested without a window.

/// One conversation on the bar (CD3): Main's shows the first letter of the
/// agent's name, a thread's its number.
struct SidebarBarMark: Equatable, Identifiable {
    enum State: Equatable {
        case idle, working, needsYou, newReply

        /// What VoiceOver adds to the name; nothing when idle.
        var word: String? {
            switch self {
            case .idle: nil
            case .working: "working"
            case .needsYou: "needs you"
            case .newReply: "new reply"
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
    /// The tooltip: the name and what it is about, "Thread 2 · Onboarding
    /// copy". State and context are on the bar, not in it (spec 11).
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
    /// The new-reply dot at the same corner: the sidebar's own, 7 points.
    static let newReplyDot: CGFloat = 7
    /// A callout sits this far right of the bar's edge (CE2, CE3), so it never covers the bar.
    static let calloutGap: CGFloat = 6
    /// The Files callout (CE3): 320 wide; its height follows the window,
    /// this far under the toolbar and this far above the window's foot.
    static let filesCalloutWidth: CGFloat = 320
    /// The History list's own width (`HistoryPopover`).
    static let historyCalloutWidth: CGFloat = 340

    /// Where an open callout's right edge is, from the window's left: the
    /// bar, its line, the gap and the callout's width.
    static func calloutRight(_ kind: SidebarBarCallouts.Kind) -> CGFloat {
        width + 1 + calloutGap + (kind == .history ? historyCalloutWidth : filesCalloutWidth)
    }

    /// The open callout reaches the viewer divider's grip, which starts
    /// `gripLeading` from the window's left (focus, where the conversation
    /// is narrow). Out of reach, or with nothing open, the grip stays.
    static func calloutCovers(_ open: SidebarBarCallouts.Kind?, gripLeading: CGFloat) -> Bool {
        guard let open else { return false }
        return calloutRight(open) > gripLeading
    }
    static let filesCalloutTop: CGFloat = 78
    static let filesCalloutBottom: CGFloat = 55
    /// The History callout's top sits this far above its button's (CE2).
    static let historyCalloutRise: CGFloat = 16
    /// A tooltip sits this far right of its button: clear of the bar.
    static let tipGap: CGFloat = 14

    static let newThreadLabel = "New thread"
    static let historyLabel = "History"
    static let filesLabel = "Files"
    static let settingsLabel = "Settings"

    /// The Files callout's height in the room under the toolbar.
    static func filesCalloutHeight(room: CGFloat) -> CGFloat {
        max(0, room - filesCalloutTop - filesCalloutBottom)
    }

    /// Where the History callout's top goes: by its button, and wholly inside the room.
    static func historyCalloutTop(button: CGFloat, height: CGFloat, room: CGFloat) -> CGFloat {
        max(8, min(button - historyCalloutRise, room - height - 8))
    }

    /// Main's letter: the first of the agent's name ("B" for Bill), "M"
    /// when the deployment gives no real name.
    static func mainGlyph(agentName: String?) -> String {
        MainLabel.make(agentName: agentName).name?.first.map { String($0).uppercased() } ?? "M"
    }

    /// The marks in the sidebar's order: Main, then the open threads by
    /// slot. `threads` is the sidebar's own list, so the mark that is
    /// current is the row the open sidebar draws as its card.
    static func marks(threads: ThreadsPresentation, agentName: String?, now: Date = Date()) -> [SidebarBarMark] {
        threads.rows(now: now, agentName: agentName).map { row in
            let state: SidebarBarMark.State
            switch row.status {
            case .needsYou: state = .needsYou
            case .working: state = .working
            case .newReply: state = .newReply
            case .lastReply, .none: state = .idle
            }
            // A thread: its number, then its name. Main: "Bill (Main)", then the session's title.
            let name = row.isThread ? row.number ?? row.label : row.label
            let about = row.isThread ? (row.number == nil ? nil : row.label) : row.title
            return SidebarBarMark(
                chat: row.chat, slot: row.slot,
                glyph: row.isThread ? "\(row.slot)" : mainGlyph(agentName: agentName),
                isCurrent: row.isOpen, state: state,
                help: [name, about].compactMap { $0 }.joined(separator: " · "),
                spoken: [name, about, state.word].compactMap { $0 }.joined(separator: ", "))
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

    /// The narrow bar is drawn whenever the sidebar is closed and there is
    /// a session for it to show: in Focus too, which closes the sidebar
    /// (Larry, 2026-12-05: "the mini bar should always be visible when the
    /// left panel is minimized").
    var sidebarBarShown: Bool {
        !sidebarVisible && !awaitingFirstSession
    }

    /// The bar's conversation marks. One live session at a time gives Main
    /// and its threads; a gateway that lists many chats has no Main, so
    /// the bar carries no marks there.
    func sidebarBarMarks(now: Date = Date()) -> [SidebarBarMark] {
        guard isSinglePresentation else { return [] }
        return SidebarBarPresentation.marks(threads: sidebarThreads, agentName: hello?.brand.agentName, now: now)
    }

    /// New thread is on the bar where the sidebar has its row.
    var sidebarBarShowsNewThread: Bool { isSinglePresentation && canOpenThread }

    /// At the thread limit the plus is grey and a click does nothing (spec
    /// 13); so too while one is opening, or with no connection.
    var sidebarBarNewThreadEnabled: Bool {
        connection == .connected && openingThread == nil && !threads.atLimit
    }

    /// The plus's tooltip: its name, or why it is grey at the limit.
    var sidebarBarNewThreadHelp: String {
        threads.atLimit ? NewThreadRow.limitSentence(limit: threads.limit) : SidebarBarPresentation.newThreadLabel
    }

    /// History is on the bar where the sidebar has its History row.
    var sidebarBarShowsHistory: Bool {
        isSinglePresentation && HistoryPresentation(sessions: earlierSessions, query: "").showsRow
    }

    /// The chat the bar's meter measures: the one whose mark is current.
    var sidebarBarContextChat: Int? {
        isSinglePresentation ? sidebarCard?.chat : shownChat
    }
}

/// The bar's two callouts (row CE): History and Files open beside the bar
/// on a click, one at a time. Nothing opens on hover.
@MainActor
final class SidebarBarCallouts: ObservableObject {
    enum Kind: Hashable { case history, files }

    @Published private(set) var open: Kind?

    /// A click on a callout's button: it opens, the other one closes; a
    /// second click on the open one's button closes it.
    func toggle(_ kind: Kind) {
        open = open == kind ? nil : kind
    }

    /// Something chosen in it, Escape, a click outside, another bar button.
    func close() {
        if open != nil { open = nil }
    }
}
