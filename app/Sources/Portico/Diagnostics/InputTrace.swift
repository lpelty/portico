import AppKit
import Foundation

/// v0.36.4 field diagnostic for a part of the window that stops answering:
/// while the diagnostics switch is on, one line in `trace.log` per press and
/// release of the mouse and per key press, saying which view the press landed
/// on, what holds the keyboard, and which other windows of the app sit over
/// that point. A release is missing where AppKit follows the mouse itself (a
/// press on one of its controls, a window drag, a menu): it takes those events
/// before a monitor sees them. With the model's lines (`turn`, `state`) beside them, a press
/// that did nothing can be set against what the conversation was doing.
/// It writes view and window class names, positions and flags: never a
/// character typed, a title or any text on screen.
///
/// v0.38 (PORT-167): a press that lands on the window's root view (nothing
/// in the window took it) also says what could explain that: whether the
/// shown conversation is enabled, every view under the point, and the parts
/// of the model that lay something over the window. A `layout` line says
/// each time the columns or the screen change.
@MainActor
enum InputTrace {
    /// The app's state for a line (`AppModel.inputTraceState`); set at launch.
    static var state: (() -> String)?
    /// The chat the window shows, for a root press's `enabled=`; set at launch.
    static var shown: (() -> Int?)?
    /// The model's part of a root press's line (`AppModel.inputTraceModel`); set at launch.
    static var model: (() -> String)?
    /// Per chat, the `isEnabled` SwiftUI last gave its transcript (`TranscriptList.updateNSView`).
    static var transcriptEnabled: [Int: Bool] = [:]
    /// The sidebar bar's open callout, as the main window last said: `none`, `history` or `files`.
    static var callout = "none"
    /// The layout as last noted, written or not: what the next `layout` line changes from.
    static var layout: Layout?
    /// At most this many views are named under a press; the rest are counted.
    nonisolated static let underCap = 12
    private static var monitor: Any?
    private static var screenObservers: [NSObjectProtocol] = []

    /// Watches the app's own events and passes every one on unchanged.
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown]) { event in
            note(event)
            return event
        }
        // The main window moved to another screen, or the screens changed under it.
        for name in [NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification] {
            screenObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { noteScreen() }
            })
        }
    }

    static func noteEnabled(chat: Int, _ enabled: Bool) {
        if transcriptEnabled[chat] != enabled { transcriptEnabled[chat] = enabled }
    }

    // MARK: the layout

    /// What decides where the columns are: flags, the viewer fit's name and the screen's size.
    struct Layout: Equatable {
        var sidebar: Bool
        var viewer: Bool
        var focused: Bool
        var fit: String
        var screen: String
    }

    /// The main window drew with these columns. One line when anything differs from the last time.
    static func noteLayout(sidebar: Bool, viewer: Bool, focused: Bool, fit: String) {
        changeLayout(to: Layout(sidebar: sidebar, viewer: viewer, focused: focused, fit: fit, screen: screenNow()))
    }

    /// The screen may have changed: one line when it has. Nothing before the window first drew.
    static func noteScreen() {
        guard var next = layout else { return }
        next.screen = screenNow()
        changeLayout(to: next)
    }

    private static func changeLayout(to new: Layout) {
        let old = layout
        layout = new
        guard ScrollTrace.enabled, let line = layoutLine(old: old, new: new) else { return }
        ScrollTrace.note(line)
    }

    /// `layout sidebar=true>false viewer=false …`: every part, a changed one as `old>new`.
    /// Nil when nothing changed.
    nonisolated static func layoutLine(old: Layout?, new: Layout) -> String? {
        guard old != new else { return nil }
        func part<Value: Equatable>(_ name: String, _ value: KeyPath<Layout, Value>) -> String {
            guard let old, old[keyPath: value] != new[keyPath: value] else { return "\(name)=\(new[keyPath: value])" }
            return "\(name)=\(old[keyPath: value])>\(new[keyPath: value])"
        }
        return [
            "layout", part("sidebar", \.sidebar), part("viewer", \.viewer), part("focused", \.focused), part("fit", \.fit),
            part("screen", \.screen),
        ].joined(separator: " ")
    }

    /// The main window's screen as numbers: its size in points, its scale and where it starts.
    nonisolated static func screenName(frame: NSRect, scale: CGFloat) -> String {
        "\(Int(frame.width))x\(Int(frame.height))@\(Int(scale))+\(Int(frame.minX))+\(Int(frame.minY))"
    }

    private static func screenNow() -> String {
        let window = NSApp?.windows.first {
            $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) && $0.identifier?.rawValue.contains("Settings") != true
        }
        guard let screen = window?.screen else { return "none" }
        return screenName(frame: screen.frame, scale: screen.backingScaleFactor)
    }

    // MARK: presses and keys

    static func note(_ event: NSEvent) {
        guard ScrollTrace.enabled else { return }
        let window = event.window ?? NSApp.window(withWindowNumber: event.windowNumber)
        let state = state?() ?? ""
        switch event.type {
        case .leftMouseDown: ScrollTrace.note(mouseLine(kind: "down", window: window, point: event.locationInWindow, state: state))
        case .leftMouseUp: ScrollTrace.note(mouseLine(kind: "up", window: window, point: event.locationInWindow, state: state))
        case .rightMouseDown: ScrollTrace.note(mouseLine(kind: "right", window: window, point: event.locationInWindow, state: state))
        case .keyDown: ScrollTrace.note(keyLine(window: window, state: state))
        default: break
        }
    }

    /// `point` is in the window's coordinates, as an event gives it.
    static func mouseLine(kind: String, window: NSWindow?, point: NSPoint, state: String) -> String {
        guard let window else { return join("click \(kind) win=none", state) }
        // The content view's superview is the window's frame view, whose
        // coordinates are the window's: the hit test a real press gets.
        let root = window.contentView?.superview ?? window.contentView
        let hit = root?.hitTest(point)
        let onScreen = window.convertPoint(toScreen: point)
        var line = "click \(kind) \(describe(window)) x=\(Int(point.x)) y=\(Int(point.y)) hit=\(chain(hit)) "
            + "responder=\(name(window.firstResponder)) over=\(others(over: onScreen, besides: window))"
        // PORT-167: the press went to nothing in the window. Three things do that: what is
        // there is disabled, it does not take presses, or something unseen lies over it.
        if kind == "down", let content = window.contentView, hit === content {
            line += " \(rootHit(content: content, point: point))"
        }
        return join(line, state)
    }

    /// What a press on the window's root view adds: `enabled=`, `under=` and the model's part.
    private static func rootHit(content: NSView, point: NSPoint) -> String {
        let enabled = shown?().flatMap { transcriptEnabled[$0] }.map(String.init) ?? "unknown"
        return join("enabled=\(enabled) under=\(under(content, point: point))", model?() ?? "")
    }

    /// Every view inside `content` whose bounds hold `point` (in the window's coordinates),
    /// front to back, found by their frames alone: no hit test is asked, so a view that
    /// refuses presses is named too. Each with its class, alpha, whether it is hidden and
    /// its frame in the window. A hidden view is named and not looked into.
    static func under(_ content: NSView, point: NSPoint, cap: Int = underCap) -> String {
        var found: [String] = []
        var more = 0
        func visit(_ view: NSView) {
            for sub in view.subviews.reversed() where sub.bounds.contains(sub.convert(point, from: nil)) {
                if !sub.isHidden { visit(sub) }
                guard found.count < cap else {
                    more += 1
                    continue
                }
                let frame = sub.convert(sub.bounds, to: nil)
                found.append(
                    "\(name(sub))(a=\(String(format: "%.2f", sub.alphaValue)),hid=\(sub.isHidden),"
                        + "f=\(Int(frame.minX)):\(Int(frame.minY)):\(Int(frame.width)):\(Int(frame.height)))")
            }
        }
        visit(content)
        guard !found.isEmpty else { return "none" }
        return (found + (more > 0 ? ["+\(more)"] : [])).joined(separator: "|")
    }

    static func keyLine(window: NSWindow?, state: String) -> String {
        guard let window else { return join("keydown win=none", state) }
        return join("keydown \(describe(window)) responder=\(name(window.firstResponder))", state)
    }

    private static func join(_ line: String, _ state: String) -> String {
        state.isEmpty ? line : "\(line) \(state)"
    }

    private static func describe(_ window: NSWindow) -> String {
        "win=\(name(window)) key=\(window.isKeyWindow) main=\(window.isMainWindow) sheet=\(window.attachedSheet != nil) "
            + "modal=\(NSApp.modalWindow != nil) children=\(window.childWindows?.count ?? 0) "
            + "w=\(Int(window.frame.width)) h=\(Int(window.frame.height))"
    }

    private static func name(_ object: AnyObject?) -> String {
        guard let object else { return "none" }
        return typeName(String(describing: type(of: object)))
    }

    /// A class's name without what it is generic over: a hosting view's name
    /// carries its whole content type, with spaces and `<`, which the line's
    /// `key=value` form and the chain's separator cannot hold.
    nonisolated static func typeName(_ described: String) -> String {
        let base = described.prefix { $0 != "<" }
        return base.isEmpty ? "unnamed" : String(base).replacingOccurrences(of: " ", with: "")
    }

    /// The view hit and up to five of the views it sits in, innermost first.
    private static func chain(_ view: NSView?) -> String {
        guard var current = view else { return "none" }
        var names = [name(current)]
        while names.count < 6, let parent = current.superview {
            names.append(name(parent))
            current = parent
        }
        return names.joined(separator: "<")
    }

    /// The app's other visible windows whose frame holds the point: each one's
    /// class and level, with `!` after it when it takes the mouse itself
    /// (a window that ignores the mouse lets a press through and has none).
    private static func others(over point: NSPoint, besides window: NSWindow) -> String {
        let found = NSApp.windows
            .filter { $0 !== window && $0.isVisible && $0.frame.contains(point) }
            .map { "\(name($0))@\($0.level.rawValue)\($0.ignoresMouseEvents ? "" : "!")" }
        return found.isEmpty ? "none" : found.joined(separator: ",")
    }
}

extension AppModel {
    /// What the window is showing, for a click's line: ids and flags only.
    var inputTraceState: String {
        let shown = shownChat.map(String.init) ?? "none"
        let word = chats.first { $0.chat == shownChat }?.state.rawValue.replacingOccurrences(of: " ", with: "-") ?? "none"
        let link: String =
            switch connection {
            case .disconnected: "disconnected"
            case .connecting: "connecting"
            case .connected: "connected"
            case .failed: "failed"
            }
        return "shown=\(shown) state=\(word) board=\(boardOpen) page=\(windowPageOpen) doc=\(documentMode) "
            + "sidebar=\(sidebarShown) link=\(link)"
    }

    /// For a press on the window's root view (PORT-167): what could lie over the
    /// conversation or hold it. Chat numbers and flags only, with no space in it.
    func inputTraceModel(callout: String) -> String {
        let kept = keptFocus.isEmpty ? "none" : keptFocus.sorted().map(String.init).joined(separator: "+")
        let chat = shownChat
        return "model=focus:\(viewerFocus.map { String($0.chat) } ?? "none"),kept:\(kept),boardFocus:\(boardBeganFocus),"
            + "spaceViewer:\(spaceViewerShown),drop:\(showsDropHighlight),quickOpen:\(quickOpenShown),callout:\(callout),"
            + "app:\(chat.map { viewerApp[$0] != nil } ?? false),renewing:\(chat.map { renewing[$0] != nil } ?? false)"
    }
}
