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
@MainActor
enum InputTrace {
    /// The app's state for a line (`AppModel.inputTraceState`); set at launch.
    static var state: (() -> String)?
    private static var monitor: Any?

    /// Watches the app's own events and passes every one on unchanged.
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown]) { event in
            note(event)
            return event
        }
    }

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
        return join(
            "click \(kind) \(describe(window)) x=\(Int(point.x)) y=\(Int(point.y)) hit=\(chain(hit)) "
                + "responder=\(name(window.firstResponder)) over=\(others(over: onScreen, besides: window))",
            state)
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
}
