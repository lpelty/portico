import AppKit
import SwiftUI

/// What a double-click on a Mac window's title bar does (v0.31, PORT-96).
/// The main window has no system title bar (`.hiddenTitleBar`), so the
/// header does by hand what macOS does for a titled window: it reads the
/// person's own choice in System Settings › Desktop & Dock, "Double-click a
/// window's title bar to", and does that.
enum TitleBarDoubleClick: Equatable {
    case zoom, minimize, nothing

    /// The global default macOS keeps that choice in.
    static let settingKey = "AppleActionOnDoubleClick"

    /// The action for the setting's stored value. "Maximize" is Zoom and
    /// "Fill" (macOS 15) has no call an app can make, so both zoom; so does
    /// a Mac where the setting was never touched, which is macOS's default.
    static func action(forSetting value: String?) -> TitleBarDoubleClick {
        switch value {
        case "Minimize": .minimize
        case "None": .nothing
        default: .zoom
        }
    }

    /// The person's choice now: read at each double-click, so a change in
    /// System Settings needs no restart.
    static var current: TitleBarDoubleClick {
        action(forSetting: UserDefaults.standard.string(forKey: settingKey))
    }

    /// Does it to `window`. Zoom toggles: a second one brings back the size
    /// and place the window had. A full-screen window is left alone, as a
    /// titled window's is.
    @MainActor
    func perform(on window: NSWindow?) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        switch self {
        case .zoom: window.zoom(nil)
        case .minimize: window.miniaturize(nil)
        case .nothing: break
        }
    }
}

/// The AppKit view behind the header's empty stretches. It does the two
/// things a title bar does with the mouse: a press drags the window, and a
/// double-click does what the Mac's setting says. It is AppKit, like the
/// viewer divider's grip, so which clicks it gets is the view order's to
/// say: a control drawn over it takes its own clicks and this never sees
/// them.
final class TitleBarStandInView: NSView {
    /// The double-click's action; the Mac's setting, read at the click.
    var action: () -> TitleBarDoubleClick = { TitleBarDoubleClick.current }
    /// Moves the window with the press that began on it.
    var drag: (NSWindow, NSEvent) -> Void = { window, event in window.performDrag(with: event) }

    /// The drag is begun here, by hand; AppKit's own would swallow the clicks.
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            action().perform(on: window)
        } else {
            drag(window, event)
        }
    }
}

private struct TitleBarStandIn: NSViewRepresentable {
    func makeNSView(context: Context) -> TitleBarStandInView { TitleBarStandInView() }
    func updateNSView(_ view: TitleBarStandInView, context: Context) {}
}

extension View {
    /// The header's empty stretches stand in for the title bar: drag to
    /// move the window, double-click for the title bar's action (see
    /// `TitleBarDoubleClick`). The stand-in sits behind the content, so the
    /// header's controls keep their clicks.
    func standsInForTitleBar() -> some View { background(TitleBarStandIn()) }
}
