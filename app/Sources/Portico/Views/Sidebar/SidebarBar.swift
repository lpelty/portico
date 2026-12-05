import AppKit
import SwiftUI

/// The narrow bar a closed sidebar leaves (v0.33, PORT-109; Pen row CD,
/// screens CD1 and CD3): under the toolbar, at the window's left edge. Top
/// to bottom: a mark for Main and each open thread, the context meter with
/// its figure, the lower section's mark, and at the foot Settings and the
/// avatar. Resting the pointer on it slides the sidebar out (`SidebarSlideOut`).
struct SidebarBar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var slideOut: SidebarSlideOut
    @Environment(\.openSettings) private var openSettings
    @State private var probe = PointerProbe.Holder()
    @State private var events = SlideOutEvents()

    static let filesLabel = "Files"

    var body: some View {
        TimelineView(.everyMinute) { context in
            let marks = model.sidebarBarMarks(now: context.date)
            // A very short window: the meter gives way first, the marks never (spec, open question 4).
            ViewThatFits(in: .vertical) {
                column(marks: marks, meter: true)
                column(marks: marks, meter: false)
            }
        }
        .frame(width: SidebarBarPresentation.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebar)
        .background(PointerProbe(holder: probe))
        .onHover { slideOut.pointer(overBar: $0) }
        .onAppear {
            slideOut.pointerIsOverBar = { [probe] in probe.containsPointer }
            // A name being typed, a popover (History) or a menu of the slide-out's keeps it out.
            slideOut.holdsOpen = { [model, probe] in
                model.renaming != nil
                    || RunLoop.main.currentMode == .eventTracking
                    || probe.view?.window?.childWindows?.contains { $0.isVisible && $0.className.contains("Popover") } == true
            }
        }
        .onChange(of: slideOut.shown) { _, shown in
            if shown {
                events.start(slideOut: slideOut, window: { [probe] in probe.view?.window }, renaming: { [model] in model.renaming != nil })
            } else {
                events.stop()
            }
        }
        .onDisappear {
            events.stop()
            slideOut.close()
            slideOut.pointer(overBar: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    private func column(marks: [SidebarBarMark], meter: Bool) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: SidebarBarPresentation.markGap) {
                ForEach(marks) { mark in
                    ConversationMark(mark: mark) {
                        slideOut.markClicked()
                        model.switchToConversation(slot: mark.slot)
                    }
                }
            }
            .padding(.top, 12)
            if meter, let chat = model.sidebarBarContextChat, let percent = model.contextPercent(for: chat) {
                BarContextMeter(percent: percent)
                    .padding(.top, 12)
            }
            if model.filesChat != nil {
                Rectangle().fill(Theme.border)
                    .frame(width: 24, height: 1)
                    .padding(.top, 12)
                    .padding(.bottom, 6)
                Button { slideOut.open() } label: {
                    Image(systemName: "folder")
                        .font(Theme.iconFont(15))
                        .foregroundStyle(Theme.text2)
                        .frame(width: SidebarBarPresentation.markSide, height: SidebarBarPresentation.markSide)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverButtonStyle(shape: AnyShape(RoundedRectangle(cornerRadius: 7, style: .continuous))))
                .tip(Self.filesLabel)
                .accessibilityLabel("Show \(Self.filesLabel)")
            }
            Spacer(minLength: 12)
            Button { openSettings() } label: {
                Image(systemName: "gearshape")
                    .font(Theme.iconFont(14))
                    .foregroundStyle(Theme.text2)
                    .frame(width: SidebarBarPresentation.markSide, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.hover)
            .tip("Settings")
            .accessibilityLabel("Settings")
            PersonMark(person: PersonName(), side: 28)
                .padding(.top, 8)
                .padding(.bottom, 14)
        }
        .frame(width: SidebarBarPresentation.width)
    }
}

/// A conversation's mark (CD3): a 32-point square, outlined when idle,
/// filled with the accent bar at the window's edge when it is the one on
/// screen, amber when it needs the person; the spinner or the hourglass at
/// its top-right corner.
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
        .tip(mark.help, keepsOwnHint: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mark.spoken)
        .accessibilityAddTraits(mark.isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) { action() }
    }

    /// The open sidebar's own signs, small (10 points), on a disc of the
    /// bar's colour so the mark's edge does not run through them.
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
        case .idle:
            EmptyView()
        }
    }
}

/// The bar's upright context meter (CD3): 6 by 56, filling from the
/// bottom, the figure under it. A low value keeps a visible fill.
struct BarContextMeter: View {
    let percent: Double

    var body: some View {
        let size = SidebarBarPresentation.meterSize
        VStack(spacing: 6) {
            ZStack(alignment: .bottom) {
                Capsule().fill(Theme.meterTrack)
                Capsule().fill(Theme.meterFill)
                    .frame(height: SidebarBarPresentation.meterFill(percent: percent))
            }
            .frame(width: size.width, height: size.height)
            Text("\(Int(percent.rounded()))%")
                .scaledFont(11, monospacedDigit: true)
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
                .fixedSize()
        }
        .tip("Context \(Int(percent.rounded()))%")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context \(Int(percent.rounded())) percent")
    }
}

/// The sidebar slid out over the chat (CD2): the same sidebar, 260 wide,
/// under the toolbar, with a shadow on its right edge. Nothing else moves.
struct SidebarSlideOutPanel: View {
    @EnvironmentObject private var slideOut: SidebarSlideOut
    @State private var probe = PointerProbe.Holder()

    var body: some View {
        SidebarContent()
            .frame(width: SidebarSlideOut.width)
            .frame(maxHeight: .infinity)
            .background(Theme.sidebar)
            .background(PointerProbe(holder: probe, name: "sidebar-slide-out"))
            .overlay(alignment: .trailing) {
                Rectangle().fill(Theme.border).frame(width: 1)
            }
            .compositingGroup()
            .shadow(color: Theme.shadowStrong, radius: 14, x: 8)
            .onHover { slideOut.pointer(overPanel: $0) }
            .onDisappear { slideOut.pointer(overPanel: false) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sidebar")
    }
}

/// While the slide-out is showing: Escape closes it and nothing else, and
/// a click elsewhere in the window closes it (spec 15 and 18). A monitor,
/// so the slide-out never has to take the keyboard from the composer.
@MainActor
final class SlideOutEvents {
    private var monitor: Any?

    /// `renaming`: a name is being typed in the slide-out, so Escape is the field's.
    func start(
        slideOut: SidebarSlideOut, window own: @escaping @MainActor () -> NSWindow?,
        renaming: @escaping @MainActor () -> Bool
    ) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { event in
            let window = event.window
            let isKey = event.type == .keyDown
            let escape = isKey && event.keyCode == 53
            let point = event.locationInWindow
            let consume = MainActor.assumeIsolated { () -> Bool in
                // Only the bar's own window: a menu or a popover of the slide-out's, or Settings, is left alone.
                guard slideOut.shown, let window, window === own(), let content = window.contentView else { return false }
                if isKey {
                    guard escape, !renaming() else { return false }
                    slideOut.close()
                    return true
                }
                if Self.isElsewhere(x: point.x, fromTop: content.bounds.height - point.y) { slideOut.close() }
                return false
            }
            return consume ? nil : event
        }
    }

    /// A click at this point of the window is outside the slide-out and
    /// the toolbar above it (the sidebar button pins; it does not dismiss).
    static func isElsewhere(x: CGFloat, fromTop: CGFloat) -> Bool {
        fromTop > Theme.toolbarHeight + 1 && x > SidebarSlideOut.width
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// An AppKit view behind the bar, to ask where the pointer really is.
struct PointerProbe: NSViewRepresentable {
    @MainActor
    final class Holder {
        weak var view: NSView?

        var containsPointer: Bool {
            guard let view, let window = view.window else { return false }
            return view.bounds.contains(view.convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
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
