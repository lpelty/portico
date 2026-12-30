import SwiftUI

/// The single-session sidebar's upper part, frames "S1 · Session card +
/// earlier" and "S2 · The nudge": THIS SESSION (the live session's card,
/// which carries the nudge when it holds work from an earlier day), then the
/// History row (v0.15, AN2), which opens the ended sessions in a popover.
///
/// With threads on (v0.16 §9.6, AP4/AP5) the section is CONVERSATIONS: one
/// flat list, Main and each open thread, where the row you're in is the
/// open card. With threads off it is the shipped single-session card.
struct SessionSidebar: View {
    @EnvironmentObject private var model: AppModel

    static func sectionLabel(threadsOn: Bool) -> String { threadsOn ? "Conversations" : "This session" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarSectionLabel(Self.sectionLabel(threadsOn: model.threadsOn))
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 8)
            if model.threadsOn, !model.sidebarThreads.rows(now: Date()).isEmpty {
                ConversationList()
                    .padding(.horizontal, 8)
            } else if let card = model.sidebarCard {
                SessionCard(summary: card)
                    .padding(.horizontal, 8)
            } else {
                Text("No session yet. Say something to start one.")
                    .scaledFont(12)
                    .foregroundStyle(Theme.text3)
                    .padding(.horizontal, 16)
            }
            earlier
        }
        .alert(closeQuestion, isPresented: closeConfirm) {
            Button("Close", role: .destructive) { model.confirmCloseThread() }
            Button("Cancel", role: .cancel) { model.closingThread = nil }
        }
    }

    /// "Thread 2 is still working. Close it anyway?" (`closingThread`).
    private var closeQuestion: String {
        ThreadsPresentation.closeQuestion(
            label: model.closingThread.flatMap { model.summary(of: $0) }.map(ThreadName.shown) ?? "This thread")
    }

    private var closeConfirm: Binding<Bool> {
        Binding(get: { model.closingThread != nil }, set: { if !$0 { model.closingThread = nil } })
    }

    // MARK: HISTORY

    @ViewBuilder
    private var earlier: some View {
        let history = HistoryPresentation(sessions: model.earlierSessions, query: "")
        if history.showsRow {
            HistoryRow(count: history.rowCount)
                .padding(.horizontal, 8)
                .padding(.top, 14)
        }
    }
}

/// One ended session: number, title, logged check / not-logged amber dot /
/// nothing when unknown, and when it ended. A click opens it read-only.
/// Plain until hovered (v0.6, Y2): no box at rest, the hover tint, and
/// when selected the tint with a brighter, medium-weight title. No focus
/// ring: a clicked row must not keep the system's outline.
struct EarlierRow: View {
    let summary: ChatSummary
    let selected: Bool
    let action: () -> Void
    @EnvironmentObject private var model: AppModel

    /// The title's colour and weight: brighter and medium when selected.
    static func titleStyle(selected: Bool, untitled: Bool) -> (color: Color, weight: Font.Weight) {
        // Drawn only in the History popover: its faint text is `text2` (v0.15 §5.7).
        if untitled { return (Theme.text2, selected ? .medium : .regular) }
        return selected ? (Theme.text, .medium) : (Theme.text2, .regular)
    }

    var body: some View {
        let shown = SessionPresentation(summary: summary)
        let title = Self.titleStyle(selected: selected, untitled: shown.historyTitle == nil)
        Button(action: action) {
            HStack(spacing: 10) {
                Text("\(summary.shown)")
                    .scaledFont(13, monospacedDigit: true)
                    .foregroundStyle(Theme.text2)
                    .frame(minWidth: 18, alignment: .leading)
                if model.renaming == summary.chat {
                    // v0.28 (ZK3): a History row renames the same way.
                    RenameField(chat: summary.chat, initial: shown.title ?? "", weight: .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(shown.historyTitle ?? "Untitled")
                        .scaledFont(13, weight: title.weight)
                        .foregroundStyle(title.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                loggedMark
                if let when = SessionTime.parse(summary.ended ?? summary.created) {
                    CompactTime(date: when)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(shape: AnyShape(RoundedRectangle(cornerRadius: 6, style: .continuous))))
        .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .focusEffectDisabled()
        .contextMenu {
            Button("Rename…") { model.renaming = summary.chat }
                .disabled(model.connection != .connected)
        }
        .tip(summary.logged == true ? "Logged" : summary.logged == false ? "Not logged" : "")
    }

    @ViewBuilder
    private var loggedMark: some View {
        switch summary.logged {
        case true?:
            Image(systemName: "checkmark")
                .font(Theme.iconFont(10, weight: .semibold))
                .foregroundStyle(Theme.text3)
        case false?:
            Circle().fill(Theme.wait).frame(width: 6, height: 6)
        case nil:
            EmptyView()
        }
    }
}

/// The live session's card (S1, v0.4's W1): its commands, Log session
/// (disabled with the reason when the deployment cannot log, X2) and
/// New; or the nudge (S2; v0.35, CF2) when the person comes back to work
/// from an earlier day that is not logged: the sentence, primary "Log and
/// start new", "Log session" beside it, "Not now" under them.
///
/// While something else has the main column (an earlier session, the
/// welcome, the document view) the card itself is a button to the live
/// session (v0.6, Y2): the hand and a stronger edge on hover, help "Go
/// back to Session M". Its own buttons keep their clicks, and the row
/// that holds them never passes a click to the card, even on a disabled
/// button (Log session or New while a log is out): only the rest of the
/// card opens the live session. VoiceOver reads it as "Show Session M" or
/// "Go back to Session M", a button only while it opens the session.
///
/// With threads on (§9.6) it is the open row of the conversation list:
/// the row's icon, name ("Main", "Thread 1") and subtitle, on the rows'
/// left edge; the two buttons share the row when they fit, else stack.
struct SessionCard: View {
    let summary: ChatSummary
    @EnvironmentObject private var model: AppModel
    @State private var hovering = false

    private var chat: Int { summary.chat }
    /// Drawn as the conversation list's open row (threads on, §9.6).
    private var listed: Bool { model.threadsOn }

    /// The card's name: "Main" or a thread's name in the conversation list
    /// (v0.28: the name, not "Thread 1"); with threads off, the shipped "Session N".
    static func title(summary: ChatSummary, threadsOn: Bool, agentName: String? = nil) -> String {
        if summary.thread != nil { return ThreadName.shown(summary) }
        return threadsOn ? MainLabel.make(agentName: agentName).text : SessionPresentation(summary: summary).number
    }
    /// A thread's card (v0.16, AM3): Log session and Close thread, never New.
    private var info: ThreadInfo? { summary.thread }
    private var nudging: Bool { info == nil && model.shouldNudge(chat: chat) }
    private var renewing: Bool { model.isRenewing(chat: chat) }
    private var logging: Bool { model.isLogging(chat: chat) }
    private var pending: Bool { model.isSessionCommandPending(chat: chat) }
    private var canLog: Bool { model.canLog }
    private var canLogSession: Bool { model.canLogSession(chat: chat) }
    private var renewLabel: String { canLog ? "Log and start new" : "Start new" }

    static let newSessionLabel = "New session"

    /// The card opens the live session now.
    private var opensLive: Bool { model.cardOpensLiveSession(live: chat) }
    /// An earlier session is open: the card is the way back (Y2's hint).
    private var goesBack: Bool { opensLive && model.selected.map { model.isEnded(chat: $0) } == true }
    private var cardHelp: String {
        guard opensLive else { return "" }
        let name = Self.title(summary: summary, threadsOn: listed, agentName: model.hello?.brand.agentName)
        return goesBack ? "Go back to \(name)" : "Show \(name)"
    }

    var body: some View {
        card
            .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .onTapGesture { if opensLive { model.openLiveSession(chat) } }
            .onHover { hovering = $0 }
            .pointerStyle(opensLive && hovering ? .link : nil)
            .tip(cardHelp)
            .modifier(OpensLiveAccessibility(label: opensLive ? cardHelp : nil) { model.openLiveSession(chat) })
    }

    /// The card as a button to VoiceOver, labelled and activated, only
    /// while a click on it opens the live session.
    private struct OpensLiveAccessibility: ViewModifier {
        let label: String?
        let action: () -> Void

        func body(content: Content) -> some View {
            if let label {
                content
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(.default) { action() }
            } else {
                content
            }
        }
    }

    private var card: some View {
        let shown = SessionPresentation(summary: summary)
        return VStack(alignment: .leading, spacing: 10) {
            if listed {
                listedTitleRow
            } else {
                HStack(spacing: 8) {
                    Circle().fill(stateColor).frame(width: 7, height: 7)
                    Text(info?.label ?? shown.number)
                        .scaledFont(14, weight: .semibold)
                        .foregroundStyle(Theme.text)
                    Spacer(minLength: 0)
                    if let start = SessionTime.parse(summary.created) {
                        // Re-reads the clock each minute so the age moves.
                        TimelineView(.everyMinute) { context in
                            Text(SessionTime.age(since: start, now: context.date))
                                .scaledFont(12, monospacedDigit: true)
                                .foregroundStyle(Theme.text3)
                        }
                    }
                }
                if !nudging {
                    // Re-read each minute so "Started 12 min ago" moves (v0.7 decision 1).
                    TimelineView(.everyMinute) { context in
                        Text(shown.startedLine(now: context.date))
                            .scaledFont(12)
                            .foregroundStyle(Theme.text2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            if nudging {
                Text(nudgeSentence)
                    .scaledFont(13)
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            contextRow
            buttons
                // The buttons' row takes its own clicks: a disabled button
                // (or the gap between two) does nothing, not open the session.
                .contentShape(Rectangle())
                .onTapGesture {}
            if info != nil {
                threadFootnote
            } else if goesBack && !nudging {
                Text("Click to go back to it")
                    .scaledFont(11)
                    .foregroundStyle(Theme.text3)
            } else if !nudging && model.canRenew(chat: chat) {
                Text(hint)
                    .scaledFont(11)
                    .foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // In the list the card's content sits on the rows' left edge (§9.6).
        .padding(.horizontal, listed ? ConversationList.rowInset : 12)
        .padding(.vertical, listed ? 10 : 12)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay {
            if opensLive && hovering {
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .fill(Theme.hoverTint)
                    .allowsHitTesting(false)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .stroke(opensLive && hovering ? Theme.borderStrong : Theme.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        // In the list (§9.6) the open card is the conversation you're in.
        .accessibilityAddTraits(listed ? .isSelected : [])
    }

    /// The open row's first line (§9.6): the icon, the name over its
    /// subtitle ("Session 4 · started 1:30 PM", a thread's title), and the
    /// spinner while it works, else the session's age.
    private var listedTitleRow: some View {
        HStack(spacing: 8) {
            ConversationIcon(isThread: info != nil)
            VStack(alignment: .leading, spacing: 1) {
                let name = SessionPresentation(summary: summary).title ?? ""
                if model.renaming == chat, info != nil {
                    // v0.28 (ZK2): the thread's name as a field.
                    RenameField(chat: chat, initial: name, weight: .semibold)
                    Text(RenameField.hint).scaledFont(11).foregroundStyle(Theme.text2).lineLimit(1)
                } else {
                    ConversationName(
                        label: Self.title(summary: summary, threadsOn: true, agentName: model.hello?.brand.agentName),
                        mainName: info == nil ? MainLabel.make(agentName: model.hello?.brand.agentName).name : nil,
                        weight: .semibold
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    if model.renaming == chat {
                        // Main: its session title is what is renamed.
                        RenameField(chat: chat, initial: name, weight: .regular)
                    } else if let subtitle = listedSubtitle {
                        Text(subtitle)
                            .scaledFont(11)
                            .foregroundStyle(Theme.text2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { model.renaming = chat }
            .contextMenu { ConversationNameMenu(chat: chat, isThread: info != nil) }
            .tip(info == nil ? "" : "\(ThreadName.shown(summary)) · \(info?.label ?? "")")
            Spacer(minLength: 0)
            if summary.state == .working {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Working")
            } else if let start = SessionTime.parse(summary.created) {
                TimelineView(.everyMinute) { context in
                    Text(SessionTime.age(since: start, now: context.date))
                        .scaledFont(11, monospacedDigit: true)
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
    }

    /// Main's "Session 4 · started 1:30 PM"; a thread's number (v0.28: its
    /// name is the first line), "Thread 1 · nothing sent yet" before a message.
    private var listedSubtitle: String? {
        info == nil
            ? ThreadsPresentation.mainSubtitle(summary, open: true, calendar: .current, locale: .current)
            : ThreadName.numberLine(summary)
    }

    /// The line under the buttons: what they do, and, when Log session is
    /// off, why (X2; v0.11 item 65).
    private var hint: String {
        AppModel.sessionCardHint(canLogSession: canLogSession, offReason: model.logSessionOffReason(chat: chat))
    }

    /// The frame's sentence, naming the day the work is from.
    private var nudgeSentence: String {
        NudgePresentation.sentence(workSince: summary.workSince, canLog: canLog)
    }

    /// Always there (v0.35.4): with no reading, an empty track and a dash.
    private var contextRow: some View {
        let percent = model.contextPercent(for: chat)
        let compactions = model.compactions(for: chat)
        let mark = percent == nil ? nil : model.contextCompactPercent(for: chat)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(compactions > 0 ? "Context · summarized \(compactions)×" : "Context")
                    .scaledFont(12)
                    .foregroundStyle(Theme.text3)
                Spacer(minLength: 0)
                Text(ContextMeterPresentation.figure(percent))
                    .scaledFont(12, monospacedDigit: true)
                    .foregroundStyle(Theme.text2)
            }
            ContextMeter(percent: percent, compactPercent: mark)
        }
        .contentShape(Rectangle())
        .tip(ContextMeterPresentation.tip(percent: percent, compactPercent: mark))
    }

    @ViewBuilder
    private var buttons: some View {
        if info != nil {
            threadButtons
        } else if model.canRenew(chat: chat) {
            if nudging {
                VStack(alignment: .leading, spacing: 8) {
                    // Both labels keep their width: side by side when they fit, else stacked.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { nudgeButtons }
                        VStack(alignment: .leading, spacing: 6) { nudgeButtons }
                    }
                    Button("Not now") { model.dismissNudge(chat: chat) }
                        .buttonStyle(.hoverText)
                        .scaledFont(13)
                        .foregroundStyle(Theme.text2)
                }
                .disabled(pending || model.connection != .connected)
            } else if listed {
                // §9.6: both labels keep their width; they share the row
                // when they fit it, else stack, as a thread's do.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        logSessionButton
                        newButton(keepsWidth: true)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        logSessionButton
                        newButton(keepsWidth: true)
                    }
                }
                .disabled(pending || model.connection != .connected)
            } else {
                HStack(spacing: 8) {
                    logSessionButton
                    newButton(keepsWidth: false)
                }
                .disabled(pending || model.connection != .connected)
            }
        }
    }

    /// The nudge's offers: "Log and start new", and, where there is a log step, "Log session".
    @ViewBuilder
    private var nudgeButtons: some View {
        Button(action: renew) { renewButtonLabel.lineLimit(1).fixedSize() }
            .buttonStyle(PillButtonStyle(kind: .primary(model.brand.accent ?? Theme.accent), compact: listed))
        if canLog {
            Button { model.logSession(chat: chat) } label: { Text("Log session").lineLimit(1).fixedSize() }
                .buttonStyle(PillButtonStyle(kind: .quiet, compact: listed))
                .disabled(!canLogSession)
                .tip(model.logSessionOffReason(chat: chat) ?? Self.logSessionTip)
        }
    }

    private static let logSessionTip =
        "Save what this session did, so the next one can pick up where it left off. The session goes on."

    /// The gap between a button's symbol and its words: tighter in the
    /// list, so Log session and Close thread share a 260-pt sidebar's row.
    private var labelGap: CGFloat { listed ? 4 : 6 }

    /// New: in the shipped card it gives way to Log session; in the list
    /// it keeps its width so the pair can stack instead (§9.6).
    private func newButton(keepsWidth: Bool) -> some View {
        Button { model.requestNew(chat: chat) } label: {
            HStack(spacing: labelGap) {
                if renewing {
                    ProgressView().controlSize(.mini)
                    Text("Starting…")
                } else {
                    Image(systemName: "plus")
                    // v0.28 (ZL3): not to be mistaken for New thread, two rows below.
                    Text(Self.newSessionLabel)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: keepsWidth, vertical: false)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PillButtonStyle(kind: .quiet, compact: keepsWidth))
        .tip("End this session and start the next")
    }

    /// Log session: shown even when it cannot log (disabled, the hint
    /// says why), so a missing log step is visible, not a mystery.
    private var logSessionButton: some View {
        Button { model.logSession(chat: chat) } label: {
            HStack(spacing: labelGap) {
                if logging {
                    ProgressView().controlSize(.mini)
                    Text("Logging…")
                } else {
                    Image(systemName: "square.and.pencil")
                    Text("Log session")
                }
            }
            .lineLimit(1)
            // Never "Log ses…": the label keeps its width, New gives way.
            .fixedSize()
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PillButtonStyle(kind: canLogSession ? .primary(model.brand.accent ?? Theme.accent) : .quiet, compact: listed))
        .disabled(!canLogSession)
        .tip(model.logSessionOffReason(chat: chat) ?? Self.logSessionTip)
    }

    /// A thread's Log session and Close thread (§2.5). Both labels keep
    /// their width (never "Close th…"), so the two share the row only when
    /// they fit it; otherwise they stack (§9.1). Two fixed-width labels in
    /// one row were wider than the 260-pt sidebar, and the card, wider
    /// than its column, pushed the sidebar's top section off its margin.
    private var threadButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                logSessionButton
                closeThreadButton
            }
            VStack(alignment: .leading, spacing: 6) {
                logSessionButton
                closeThreadButton
            }
        }
        .disabled(pending || model.connection != .connected)
    }

    private var closeThreadButton: some View {
        Button { model.requestCloseThread(chat: chat) } label: {
            HStack(spacing: labelGap) {
                if closing {
                    ProgressView().controlSize(.mini)
                    Text("Closing…")
                } else {
                    // A small ×, as drawn (AP4): the pair then shares the row at 100%.
                    Image(systemName: "xmark")
                        .font(Theme.iconFont(10, weight: .medium))
                    Text("Close thread")
                }
            }
            .lineLimit(1)
            .fixedSize()
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PillButtonStyle(kind: .quiet, compact: true))
        .tip(model.closeLogs(chat: chat)
            ? "Close this thread; its summary goes to History"
            : "Close this thread; it is already logged, so nothing more is written")
        .disabled(closing)
    }

    /// The thread is being closed (its `thread.close`, or a Close and start).
    private var closing: Bool { model.isClosing(chat: chat) }

    /// "Close writes a summary to History"; after a refused close, why, and
    /// "Close without logging" when the log step could not start.
    @ViewBuilder
    private var threadFootnote: some View {
        if let failure = model.closeFailures[chat] {
            CloseFailureLine(chat: chat, failure: failure)
        } else {
            Text(Self.closeLine(logs: model.closeLogs(chat: chat)))
                .scaledFont(11)
                .foregroundStyle(Theme.text3)
        }
    }

    /// The line under a thread's buttons: what Close will do now (v0.26.6).
    static func closeLine(logs: Bool) -> String {
        logs ? "Close writes a summary to History" : "Already logged: Close just closes the thread"
    }

    private var renewButtonLabel: some View {
        HStack(spacing: 6) {
            if renewing {
                ProgressView().controlSize(.mini)
                Text(canLog ? "Logging…" : "Starting…")
            } else {
                // No symbol (CF2): the label and Log session share the card's row.
                Text(renewLabel)
            }
        }
    }

    private func renew() {
        model.renew(chat: chat)
    }

    private var stateColor: Color {
        switch summary.state {
        case .idle: Theme.working
        case .working: Theme.working
        case .waitingOnYou: Theme.wait
        case .stopped: Theme.stopped
        }
    }
}

/// The card's thin context meter: a track, a fill to `percent` and, v0.35,
/// a mark where summarizing happens. One colour at every level.
struct ContextMeter: View {
    let percent: Double?
    var compactPercent: Double? = nil

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.meterTrack)
                Capsule().fill(Theme.meterFill)
                    .frame(width: ContextMeterPresentation.fill(
                        percent: percent, length: proxy.size.width, minimum: Theme.meterHeight))
                if let mark = ContextMeterPresentation.mark(compactPercent: compactPercent, length: proxy.size.width) {
                    Rectangle().fill(Theme.text3)
                        .frame(width: Theme.meterMarkThickness, height: Theme.meterMarkLength)
                        .position(x: mark, y: proxy.size.height / 2)
                }
            }
        }
        .frame(height: Theme.meterHeight)
        .accessibilityLabel(ContextMeterPresentation.spoken(percent))
    }
}

/// A compact time in a trailing column (v0.7 decision 1): re-read each
/// minute so "12 min ago" moves, with the full date and time as its tooltip.
struct CompactTime: View {
    let date: Date
    @Environment(\.inPopover) private var inPopover

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(SessionTime.compact(date, now: context.date))
                .scaledFont(11, monospacedDigit: true)
                .foregroundStyle(Theme.faintText(inPopover: inPopover))
                .lineLimit(1)
                .fixedSize()
                .tip(SessionTime.tooltip(date))
        }
    }
}
