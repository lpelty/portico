import AppKit
import SwiftUI

/// The narrow bar a closed sidebar leaves (v0.33, PORT-109; Pen row CE, and
/// CD3 for the conversation buttons' states): under the toolbar, at the
/// window's left edge. Top to bottom: a button for Main and each open
/// thread, New thread, the context meter between two rules, History, Files,
/// and at the foot Settings and the avatar. Hover lights a button and names
/// it beside the bar; a click acts; nothing opens under the pointer.
struct SidebarBar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var callouts: SidebarBarCallouts
    @Environment(\.openSettings) private var openSettings
    @State private var probe = PointerProbe.Holder()
    @State private var events = SidebarBarClicks()

    var body: some View {
        TimelineView(.everyMinute) { context in
            let marks = model.sidebarBarMarks(now: context.date)
            // A very short window: the meter gives way first, the buttons never (spec 26).
            ViewThatFits(in: .vertical) {
                column(marks: marks, meter: true)
                column(marks: marks, meter: false)
            }
        }
        .frame(width: SidebarBarPresentation.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebar)
        .background(PointerProbe(holder: probe))
        .onChange(of: callouts.open) { _, open in
            if open != nil {
                events.start(callouts: callouts, bar: probe)
            } else {
                events.stop()
            }
        }
        .onDisappear {
            events.stop()
            callouts.close()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    private func column(marks: [SidebarBarMark], meter: Bool) -> some View {
        let measured = meter ? model.sidebarBarContextChat : nil
        let percent = measured.flatMap { model.contextPercent(for: $0) }
        let compactPercent = percent == nil ? nil : measured.flatMap { model.contextCompactPercent(for: $0) }
        let hasTop = !marks.isEmpty || model.sidebarBarShowsNewThread
        return VStack(spacing: 0) {
            VStack(spacing: SidebarBarPresentation.markGap) {
                ForEach(marks) { mark in
                    ConversationMark(mark: mark) {
                        callouts.close()
                        model.switchToConversation(slot: mark.slot)
                    }
                }
                if model.sidebarBarShowsNewThread {
                    BarIconButton(
                        symbol: "plus", label: SidebarBarPresentation.newThreadLabel, help: model.sidebarBarNewThreadHelp,
                        enabled: model.sidebarBarNewThreadEnabled
                    ) {
                        callouts.close()
                        model.newThread()
                    }
                }
            }
            .padding(.top, 12)
            // The two rules fence the meter off from the plus above and History below (spec 4).
            if hasTop {
                rule.padding(.top, 7)
            }
            if measured != nil {
                BarContextMeter(percent: percent, compactPercent: compactPercent)
                    .padding(.top, 13)
                rule.padding(.top, 10)
            }
            VStack(spacing: SidebarBarPresentation.markGap) {
                if model.sidebarBarShowsHistory {
                    BarIconButton(
                        symbol: "clock.arrow.circlepath", label: SidebarBarPresentation.historyLabel,
                        help: SidebarBarPresentation.historyLabel, pressed: callouts.open == .history
                    ) {
                        callouts.toggle(.history)
                    }
                    .anchorPreference(key: SidebarBarCalloutAnchors.self, value: .bounds) { [.history: $0] }
                }
                if model.filesChat != nil {
                    BarIconButton(
                        symbol: "folder", label: SidebarBarPresentation.filesLabel,
                        help: SidebarBarPresentation.filesLabel, pressed: callouts.open == .files
                    ) {
                        callouts.toggle(.files)
                    }
                    .anchorPreference(key: SidebarBarCalloutAnchors.self, value: .bounds) { [.files: $0] }
                }
            }
            .padding(.top, 6)
            Spacer(minLength: 12)
            BarIconButton(
                symbol: "gearshape", label: SidebarBarPresentation.settingsLabel, help: SidebarBarPresentation.settingsLabel
            ) {
                callouts.close()
                openSettings()
            }
            PersonMark(person: PersonName(), side: 28)
                .padding(.top, 6)
                .padding(.bottom, 14)
        }
        .frame(width: SidebarBarPresentation.width)
    }

    private var rule: some View {
        Rectangle().fill(Theme.border)
            .frame(width: 24, height: 1)
            .accessibilityHidden(true)
    }
}

/// A conversation's button (CD3): a 32-point square, outlined when idle,
/// filled with the accent bar at the window's edge when it is the one on
/// screen, amber when it needs the person; the spinner, the hourglass or
/// the new-reply dot at its top-right corner.
private struct ConversationMark: View {
    let mark: SidebarBarMark
    let action: () -> Void
    @EnvironmentObject private var model: AppModel

    private var needsYou: Bool { mark.state == .needsYou }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 7, style: .continuous) }

    var body: some View {
        Button(action: action) {
            Text(mark.glyph)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(needsYou ? Theme.wait : mark.isCurrent ? Theme.text : Theme.text2)
                .frame(width: SidebarBarPresentation.markSide, height: SidebarBarPresentation.markSide)
                .background(needsYou ? Theme.waitSoft : mark.isCurrent ? Theme.selected : .clear, in: shape)
                .overlay { if !needsYou { shape.strokeBorder(mark.isCurrent ? Theme.borderStrong : Theme.border, lineWidth: 1) } }
                .contentShape(shape)
        }
        .buttonStyle(HoverButtonStyle(shape: AnyShape(shape)))
        .overlay(alignment: .topTrailing) { cornerSign }
        .tip(mark.help, beside: SidebarBarPresentation.tipGap, keepsOwnHint: true)
        // The accent bar sits at the window's edge, in the bar's left margin.
        .frame(width: SidebarBarPresentation.width)
        .overlay(alignment: .leading) {
            if mark.isCurrent {
                UnevenRoundedRectangle(bottomTrailingRadius: 2, topTrailingRadius: 2, style: .continuous)
                    .fill(model.brand.accent ?? Theme.accent)
                    .frame(
                        width: SidebarBarPresentation.accentBarSize.width,
                        height: SidebarBarPresentation.accentBarSize.height)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mark.spoken)
        .accessibilityAddTraits(mark.isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) { action() }
    }

    /// The open sidebar's own signs, small, on a disc of the bar's colour
    /// so the button's edge does not run through them.
    @ViewBuilder
    private var cornerSign: some View {
        let side = SidebarBarPresentation.cornerSign
        switch mark.state {
        case .working:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.8)
                .frame(width: side, height: side)
                .background(Theme.sidebar, in: Circle().inset(by: -2))
                .offset(x: 3, y: -3)
                .accessibilityHidden(true)
        case .needsYou:
            Image(systemName: "hourglass")
                .font(Theme.iconFont(side))
                .foregroundStyle(Theme.wait)
                .frame(width: side, height: side)
                .background(Theme.sidebar, in: Circle().inset(by: -2))
                .offset(x: 3, y: -3)
                .accessibilityHidden(true)
        case .newReply:
            // The sidebar's accent dot (spec 7; Bill's call, open question 1).
            Circle()
                .fill(model.brand.accent ?? Theme.accent)
                .frame(width: SidebarBarPresentation.newReplyDot, height: SidebarBarPresentation.newReplyDot)
                .background(Theme.sidebar, in: Circle().inset(by: -2))
                .offset(x: 2, y: -2)
                .accessibilityHidden(true)
        case .idle:
            EmptyView()
        }
    }
}

/// New thread, History, Files and Settings (spec 8): plain icons, not
/// outlined, so the conversation buttons stand apart. `pressed`: its
/// callout is open. Not `enabled`: grey, a click does nothing, and the
/// tooltip still says why.
private struct BarIconButton: View {
    let symbol: String
    let label: String
    let help: String
    var pressed = false
    var enabled = true
    let action: () -> Void

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 7, style: .continuous) }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.iconFont(15))
                .foregroundStyle(enabled ? (pressed ? Theme.text : Theme.text2) : Theme.text3)
                .frame(width: SidebarBarPresentation.markSide, height: SidebarBarPresentation.markSide)
                .background(pressed ? Theme.selected : .clear, in: shape)
                .contentShape(shape)
        }
        .buttonStyle(HoverButtonStyle(shape: AnyShape(shape)))
        .disabled(!enabled)
        .tip(help, beside: SidebarBarPresentation.tipGap)
        .accessibilityLabel(label)
        .accessibilityAddTraits(pressed ? .isSelected : [])
    }
}

/// The bar's upright context meter (CD3): 6 by 56, filling from the
/// bottom, the figure under it. A low value keeps a visible fill. v0.35:
/// a mark where summarizing happens, and both numbers in its tooltip.
struct BarContextMeter: View {
    let percent: Double?
    var compactPercent: Double? = nil

    var body: some View {
        let size = SidebarBarPresentation.meterSize
        VStack(spacing: 6) {
            ZStack(alignment: .bottom) {
                Capsule().fill(Theme.meterTrack)
                Capsule().fill(Theme.meterFill)
                    .frame(height: SidebarBarPresentation.meterFill(percent: percent))
            }
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .bottom) {
                if let mark = ContextMeterPresentation.mark(compactPercent: compactPercent, length: size.height) {
                    Rectangle().fill(Theme.text3)
                        .frame(width: Theme.meterMarkLength, height: Theme.meterMarkThickness)
                        .offset(y: Theme.meterMarkThickness / 2 - mark)
                }
            }
            Text(ContextMeterPresentation.figure(percent))
                .scaledFont(11, monospacedDigit: true)
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
                .fixedSize()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ContextMeterPresentation.spoken(percent))
        .tip(ContextMeterPresentation.tip(percent: percent, compactPercent: compactPercent), beside: SidebarBarPresentation.tipGap)
    }
}

/// Where the History and Files buttons are, for the callout beside each.
struct SidebarBarCalloutAnchors: PreferenceKey {
    static let defaultValue: [SidebarBarCallouts.Kind: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [SidebarBarCallouts.Kind: Anchor<CGRect>], nextValue: () -> [SidebarBarCallouts.Kind: Anchor<CGRect>]
    ) {
        value.merge(nextValue()) { $1 }
    }
}

/// The open callout (CE2, CE3), over the conversation, beside the bar and
/// never over it. History is today's History list, by its button. Files is
/// the sidebar's Files section in a tall panel whose height follows the
/// window; it scrolls inside.
struct SidebarBarCalloutLayer: View {
    let anchors: [SidebarBarCallouts.Kind: Anchor<CGRect>]
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var callouts: SidebarBarCallouts
    @State private var historyHeight: CGFloat = 0

    /// The callout's left edge: past the bar and its line.
    static let left = SidebarBarPresentation.width + 1 + SidebarBarPresentation.calloutGap

    var body: some View {
        GeometryReader { proxy in
            if model.sidebarBarShown {
                switch callouts.open {
                case .history:
                    if let anchor = anchors[.history] {
                        HistoryPopover { callouts.close() }
                            .environment(\.inPopover, true)
                            .barCallout(PopoverPresentation.background)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { historyHeight = $0 }
                            .offset(
                                x: Self.left,
                                y: SidebarBarPresentation.historyCalloutTop(
                                    button: proxy[anchor].minY, height: historyHeight, room: proxy.size.height))
                    }
                case .files:
                    if let chat = model.filesChat {
                        FilesView(chat: chat)
                            .id(chat)
                            .frame(
                                width: SidebarBarPresentation.filesCalloutWidth,
                                height: SidebarBarPresentation.filesCalloutHeight(room: proxy.size.height))
                            .barCallout(Theme.sidebar)
                            .offset(x: Self.left, y: SidebarBarPresentation.filesCalloutTop)
                    }
                case nil:
                    EmptyView()
                }
            }
        }
    }
}

private extension View {
    /// A callout's surface: solid (History on its popover's colour, Files
    /// on the sidebar's, which its lists are drawn on), with a line and a
    /// shadow. Named so a test, and a click outside, can find it.
    func barCallout(_ fill: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return self
            .background(fill)
            .background(PointerProbe(holder: PointerProbe.Holder(), name: SidebarBarClicks.calloutName))
            .clipShape(shape)
            .overlay { shape.strokeBorder(Theme.border, lineWidth: 1) }
            .compositingGroup()
            .shadow(color: Theme.shadowStrong, radius: 14, y: 6)
            .accessibilityElement(children: .contain)
    }
}

/// While a callout is open, a click outside it and outside the bar closes
/// it (spec 20); the click still does what it would have done. A bar
/// button closes it itself and does its own job. Escape is not taken here:
/// it closes the callout only when nothing else used it (`MainWindow`'s
/// `onExitCommand`, History's own, and the composer's through `unusedEscape`).
@MainActor
final class SidebarBarClicks {
    static let calloutName = "sidebar-bar-callout"
    private var monitor: Any?

    func start(callouts: SidebarBarCallouts, bar: PointerProbe.Holder) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            let window = event.window
            let point = event.locationInWindow
            MainActor.assumeIsolated {
                // Only the bar's own window: a menu of the callout's, or Settings, is left alone.
                guard callouts.open != nil, let view = bar.view, let window, window === view.window,
                      let content = window.contentView else { return }
                if Self.isOutside(point, bar: view, in: content) { callouts.close() }
            }
            return event
        }
    }

    /// A point of the window that is on neither the bar nor the open callout.
    static func isOutside(_ point: NSPoint, bar: NSView, in content: NSView) -> Bool {
        if bar.convert(bar.bounds, to: nil).contains(point) { return false }
        if let callout = find(calloutName, in: content), callout.convert(callout.bounds, to: nil).contains(point) {
            return false
        }
        return true
    }

    private static func find(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == name { return view }
        for sub in view.subviews { if let found = find(name, in: sub) { return found } }
        return nil
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

private struct UnusedEscapeKey: EnvironmentKey {
    static var defaultValue: (@MainActor () -> Bool)? { nil }
}

extension EnvironmentValues {
    /// What an Escape the composer has no use for does (no command list
    /// open, nothing being composed): true when it was used. The composer's
    /// text view does not always pass that Escape on to the window.
    var unusedEscape: (@MainActor () -> Bool)? {
        get { self[UnusedEscapeKey.self] }
        set { self[UnusedEscapeKey.self] = newValue }
    }
}

/// An AppKit view behind a part of the window, to find where it is.
struct PointerProbe: NSViewRepresentable {
    @MainActor
    final class Holder {
        weak var view: NSView?
    }

    let holder: Holder
    /// Names the view, so a test can find the part it sits behind.
    var name = "sidebar-bar"

    func makeNSView(context: Context) -> NSView {
        let view = ProbeView()
        view.identifier = NSUserInterfaceItemIdentifier(name)
        holder.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { holder.view = view }

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
