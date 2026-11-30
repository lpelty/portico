import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-37: what the hosted transcript tests share: the real `ConversationView` in a
/// borderless window over `TranscriptSample`, moved by the events a person's hand makes,
/// and read as the person sees it (the reply at the top of the view, the document's
/// height, the distance to the end).
@MainActor
class TranscriptHostedTestCase: XCTestCase {
    var defaults: UserDefaults!

    /// The text scale the hosted conversation is drawn at (the app's settings give it).
    final class Scale: ObservableObject {
        @Published var value: CGFloat = 1
    }

    final class Hosted {
        let window: NSWindow
        let host: NSView
        let model: AppModel
        let scale: Scale
        private weak var found: NSScrollView?

        init(window: NSWindow, host: NSView, model: AppModel, scale: Scale) {
            self.window = window
            self.host = host
            self.model = model
            self.scale = scale
        }

        /// The window closes and its views go with it, as a closed window's do in the app.
        @MainActor func close() {
            window.contentView = nil
            window.close()
        }

        /// The shown conversation's scroll view (another one after a switch of chats).
        @MainActor var scroll: NSScrollView {
            if let found, found.window != nil { return found }
            let now = TranscriptHostedTestCase.transcriptScroll(in: host)
            found = now
            return now ?? NSScrollView()
        }
    }

    private struct Selected: View {
        @EnvironmentObject var model: AppModel
        @ObservedObject var scale: Scale

        var body: some View {
            if let chat = model.selected {
                ConversationView(chat: chat).id(chat).environment(\.textScale, scale.value)
            }
        }
    }

    static let height: CGFloat = 800

    func sample(
        turns: Int, chats: [Int] = [3], openWorkflow: Int? = nil, longRun: Int? = nil, image: (turn: Int, path: String)? = nil
    ) throws -> AppModel {
        let suite = "portico-transcript-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { [defaults] in defaults?.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: Settings(defaults: defaults))
        TranscriptSample.fill(model, chats: chats, turns: turns, openWorkflow: openWorkflow, longRun: longRun, image: image)
        // The open tool runs are kept app-wide: each test starts and ends with none.
        let folds = ToolRunFolds.shared
        for key in folds.open { folds.toggle(key) }
        addTeardownBlock { @MainActor in for key in folds.open { folds.toggle(key) } }
        return model
    }

    /// Hosts the model's selected conversation. `wait` is how long the run loop turns
    /// before the test goes on: 0.4 s shows the rows in view and leaves the rest unmeasured.
    func host(
        _ model: AppModel, width: CGFloat, wait: Double = 0.4, settings given: Portico.Settings? = nil, reader: ReadAloud? = nil
    ) throws -> Hosted {
        _ = NSApplication.shared
        let settings = given ?? Settings(defaults: defaults)
        let scale = Scale()
        let host = NSHostingView(rootView:
            Selected(scale: scale)
                .environmentObject(model)
                .environmentObject(settings)
                .environmentObject(reader ?? ReadAloud(settings: settings))
                .environmentObject(Dictation(settings: settings)))
        let frame = NSRect(x: 0, y: 0, width: width, height: Self.height)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        spin(wait)
        let hosted = Hosted(window: window, host: host, model: model, scale: scale)
        _ = try XCTUnwrap(Self.transcriptScroll(in: host), "the transcript's scroll view")
        return hosted
    }

    func spin(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    /// The tall scroll view: the transcript (the composer's editor scrolls too).
    static func transcriptScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 2000 { return scroll }
        for sub in view.subviews { if let found = transcriptScroll(in: sub) { return found } }
        return nil
    }

    /// Every reply on screen (replies are text views starting "Answer"), top first: the
    /// start of its text and where its top sits against the view's top (negative: above).
    static func replies(in scroll: NSScrollView) -> [(text: String, dy: CGFloat)] {
        guard let document = scroll.documentView else { return [] }
        let visible = scroll.contentView.bounds
        var found: [(text: String, top: CGFloat)] = []
        func walk(_ view: NSView) {
            if let text = view as? NSTextView, !text.isHiddenOrHasHiddenAncestor, text.string.hasPrefix("Answer") {
                let frame = text.convert(text.bounds, to: document)
                if frame.maxY > visible.minY, frame.minY < visible.maxY {
                    found.append((String(text.string.prefix(12)), frame.minY))
                }
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(document)
        return found.sorted { $0.top < $1.top }.map { ($0.text, $0.top - visible.minY) }
    }

    /// The first reply that starts in view, and how far below the view's top.
    static func topText(in scroll: NSScrollView) -> (text: String, dy: CGFloat)? {
        replies(in: scroll).first { $0.dy >= 0 }
    }

    static func doc(_ hosted: Hosted) -> CGFloat { hosted.scroll.documentView?.frame.height ?? 0 }

    static func toEnd(_ hosted: Hosted) -> CGFloat { doc(hosted) - hosted.scroll.contentView.bounds.maxY }

    /// Waits until the measuring pass has nothing left (the list) and the height has held
    /// for `quiet` seconds. Returns when the height last changed and the heights seen each 50 ms.
    @discardableResult
    func settle(_ hosted: Hosted, quiet: Double = 1.0, limit: Double = 60) -> (seconds: Double, heights: [Int]) {
        let began = Date()
        var heights: [Int] = [Int(Self.doc(hosted))]
        var lastChange = Date()
        while Date().timeIntervalSince(began) < limit {
            spin(0.05)
            let now = Int(Self.doc(hosted))
            if now != heights.last { lastChange = Date() }
            heights.append(now)
            let left = TranscriptProbe.passLeft(hosted.scroll) ?? 0
            if left == 0, Date().timeIntervalSince(lastChange) >= quiet { break }
        }
        return (lastChange.timeIntervalSince(began), heights)
    }

    /// How long until the measuring pass has nothing left, sampled every 20 ms; nil when
    /// the transcript has no pass (v0.28.2) or it did not finish within `limit`.
    func passFinishes(_ hosted: Hosted, limit: Double) -> Double? {
        guard TranscriptProbe.passLeft(hosted.scroll) != nil else { return nil }
        let began = Date()
        while Date().timeIntervalSince(began) < limit {
            if TranscriptProbe.passLeft(hosted.scroll) == 0 { return Date().timeIntervalSince(began) }
            spin(0.02)
        }
        return nil
    }

    /// Times the main thread could not take a block: a thread posts one every 5 ms and the
    /// longest wait for it to run is the longest stall.
    final class Watchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var longest: Double = 0
        private var over: [Double] = []
        private var running = true

        func start() {
            Thread.detachNewThread { [self] in
                while isRunning {
                    let posted = DispatchTime.now().uptimeNanoseconds
                    let done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async {
                        let waited = Double(DispatchTime.now().uptimeNanoseconds - posted) / 1e6
                        self.lock.lock()
                        self.longest = max(self.longest, waited)
                        if waited > 100 { self.over.append(waited) }
                        self.lock.unlock()
                        done.signal()
                    }
                    _ = done.wait(timeout: .now() + 30)
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }

        private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

        func stop() -> (longestMs: Double, over100: [Double]) {
            lock.lock(); defer { lock.unlock() }
            running = false
            return (longest, over)
        }
    }

    struct Drag {
        var steps = 0
        var stepMs: [Double] = []
        var heights: [Int] = []
        /// Steps on which the row at the top was off screen, or more than 4 pt from where it was.
        var topLost = 0
        var worstTopDrift: CGFloat = 0
        /// Steps on which the end was more than 4 pt out of view.
        var endLost = 0
        var seconds = 0.0
        var stall = 0.0
        var over100: [Double] = []

        var summary: String {
            let sorted = stepMs.sorted()
            func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            return String(
                format: "steps=%d seconds=%.2f step ms median=%.1f p95=%.1f max=%.1f longestStall=%.0f ms stallsOver100=%d endLostSteps=%d topLostSteps=%d worstTopDrift=%.1f docMin=%d docMax=%d",
                steps, seconds, pct(0.5), pct(0.95), sorted.last ?? 0, stall, over100.count, endLost, topLost,
                Double(worstTopDrift), heights.min() ?? 0, heights.max() ?? 0)
        }
    }

    /// A person dragging the viewer divider: every 16 ms the transcript's width moves 1 to
    /// 8 pt, `from` down to `to` and back, `trips` times. `top`: the row that must stay
    /// at the top (scrolled up; `rowAtTheTop`); nil: the end must stay in view. `each`
    /// runs after every step.
    func drag(
        _ hosted: Hosted, from: CGFloat, to: CGFloat, trips: Int, top: (id: String, y: CGFloat)?,
        each: (Int) -> Void = { _ in }
    ) -> Drag {
        var result = Drag()
        let dog = Watchdog()
        dog.start()
        let began = Date()
        var width = from
        var seed: UInt64 = 42
        func step() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(1 + (seed >> 33) % 8)
        }
        func move(to target: CGFloat) {
            // A drag that has frozen is given up after a minute; its length says so.
            while width != target, Date().timeIntervalSince(began) < 60 {
                let stepBegan = Date()
                width = target < width ? max(target, width - step()) : min(target, width + step())
                hosted.host.setFrameSize(NSSize(width: width, height: Self.height))
                hosted.window.setContentSize(NSSize(width: width, height: Self.height))
                hosted.host.layoutSubtreeIfNeeded()
                hosted.window.displayIfNeeded()
                RunLoop.main.run(until: Date())
                result.stepMs.append(Date().timeIntervalSince(stepBegan) * 1000)
                result.steps += 1
                result.heights.append(Int(Self.doc(hosted)))
                if let top {
                    let drift = frame(top.id).map { abs($0.minY - top.y) } ?? .infinity
                    if drift > 4 { result.topLost += 1 }
                    if drift.isFinite { result.worstTopDrift = max(result.worstTopDrift, drift) }
                } else if Self.toEnd(hosted) > 4 {
                    result.endLost += 1
                }
                each(result.steps)
                let left = 0.016 - Date().timeIntervalSince(stepBegan)
                if left > 0 { RunLoop.main.run(until: Date().addingTimeInterval(left)) }
            }
        }
        for _ in 0..<trips {
            move(to: to)
            move(to: from)
        }
        result.seconds = Date().timeIntervalSince(began)
        let stalls = dog.stop()
        result.stall = stalls.longestMs
        result.over100 = stalls.over100
        return result
    }

    /// The person scrolls to `y`: the clip moves inside a live scroll, as a wheel, a
    /// trackpad or the scroll bar's knob moves it.
    func personScroll(_ hosted: Hosted, to y: CGFloat) {
        let scroll = hosted.scroll
        let clip = scroll.contentView
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y.rounded()))
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    /// The person scrolls up, a wheel at a time, until the view's top is at `fraction` of the document.
    func scrollUp(_ hosted: Hosted, toFraction fraction: CGFloat) {
        let scroll = hosted.scroll
        let clip = scroll.contentView
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for _ in 0..<400 where clip.bounds.origin.y > Self.doc(hosted) * fraction {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: max(0, clip.bounds.origin.y - 600)))
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            spin(0.02)
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        spin(0.3)
    }

    /// The column's width eased over eight frames, as the viewer's slide animates it.
    func resize(_ hosted: Hosted, from: CGFloat, to: CGFloat) {
        for step in 1...8 {
            let width = (from + (to - from) * CGFloat(step) / 8).rounded()
            hosted.host.setFrameSize(NSSize(width: width, height: Self.height))
            hosted.window.setContentSize(NSSize(width: width, height: Self.height))
            spin(0.016)
        }
    }

    /// A wheel event as the app dispatches it, without gesture phases (a plain wheel mouse).
    func phaselessWheel(_ hosted: Hosted, pixels: Int32) throws {
        let scroll = hosted.scroll
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0))
        let inWindow = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        let screen = hosted.window.convertPoint(toScreen: inWindow)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        cg.location = CGPoint(x: screen.x, y: top - screen.y)
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        NSApp.sendEvent(event)
        scroll.scrollWheel(with: event)
    }

    /// A text view of the transcript that is on screen: the scroll keys go to the focus.
    static func visibleTextView(in scroll: NSScrollView) -> NSTextView? {
        guard let document = scroll.documentView else { return nil }
        let visible = scroll.contentView.bounds
        func walk(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, !text.isHiddenOrHasHiddenAncestor,
               text.convert(text.bounds, to: document).intersects(visible) { return text }
            for sub in view.subviews { if let found = walk(sub) { return found } }
            return nil
        }
        return walk(document)
    }

    /// A scroll key pressed in the transcript, as the app dispatches it (its event monitors
    /// see it), then handed to the first responder (the window is not key).
    func press(_ code: UInt16, _ character: String, in hosted: Hosted) throws {
        let focus = try XCTUnwrap(Self.visibleTextView(in: hosted.scroll), "a text view on screen to take the key")
        XCTAssertTrue(hosted.window.makeFirstResponder(focus))
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: hosted.window.windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
        NSApp.sendEvent(key)
        hosted.window.sendEvent(key)
    }

    func pageUp(_ hosted: Hosted) throws { try press(116, "\u{F72C}", in: hosted) }
    func pageDown(_ hosted: Hosted) throws { try press(121, "\u{F72D}", in: hosted) }

    /// Turns the conversation's own probe on: each row's frame in the view, by id.
    func probe() {
        ConversationProbe.enabled = true
        ConversationProbe.rows = [:]
        addTeardownBlock { @MainActor in
            ConversationProbe.enabled = false
            ConversationProbe.rows = [:]
        }
    }

    /// A row's frame in the view (its top against the view's top), while it is on screen.
    func frame(_ id: String, chat: Int = 3) -> CGRect? { ConversationProbe.rows[chat]?.frames[id] }

    /// The row at the top of the view and where its top is against the view's top: the
    /// first row that starts in the upper half of the view; with none (one long row fills
    /// it), the row the view's top is in. Needs `probe()`.
    func rowAtTheTop(_ hosted: Hosted, chat: Int = 3) -> (id: String, y: CGFloat)? {
        let frames = ConversationProbe.rows[chat]?.frames ?? [:]
        let half = hosted.scroll.contentView.bounds.height / 2
        if let starts = frames.filter({ $0.value.minY >= 0 && $0.value.minY < half }).min(by: { $0.value.minY < $1.value.minY }) {
            return (starts.key, starts.value.minY)
        }
        return frames.filter { $0.value.minY < 0 && $0.value.maxY > 0 }.min { $0.value.minY < $1.value.minY }
            .map { ($0.key, $0.value.minY) }
    }

    /// The id of the person's message of `turn`.
    func personMessage(turn: Int, in model: AppModel, chat: Int = 3) throws -> String {
        try XCTUnwrap((model.transcripts[chat] ?? []).first {
            if case .userText(let user) = $0 { user.turn == turn } else { false }
        }, "the person's message of turn \(turn)").id
    }

    /// The id of the reply that starts "Answer `turn`."
    func reply(turn: Int, in model: AppModel, chat: Int = 3) throws -> String {
        try XCTUnwrap((model.transcripts[chat] ?? []).first {
            if case .assistantText(_, let text, _) = $0 { text.hasPrefix("Answer \(turn).") } else { false }
        }, "the reply of turn \(turn)").id
    }

    /// Each built row whose frame or hosted view is not what a fresh measure says, and how many were checked.
    func builtRowMismatches(_ hosted: Hosted, _ when: String) throws -> (checked: Int, bad: [String]) {
        let scroll = hosted.scroll
        let list = try XCTUnwrap(TranscriptProbe.list(scroll), "the transcript's list")
        let width = scroll.contentView.bounds.width
        var bad: [String] = []
        let rows = list.builtRows
        // What v0.26.4's nudge was for: rows that should be on screen and are not drawn.
        scroll.documentView?.layoutSubtreeIfNeeded()
        for id in list.rowsInViewWithoutAView { bad.append("\(when): \(id) is in view and has no view") }
        for row in rows {
            guard let view = list.rowView(row.id, width: width) else {
                bad.append("\(when): \(row.id) has a view and no row")
                continue
            }
            let fresh = NSHostingController(rootView: view)
            fresh.sizingOptions = []
            let measured = fresh.sizeThatFits(in: CGSize(width: width, height: 1_000_000)).height.rounded(.up)
            if abs(row.item.height - measured) > 1 || abs(row.hosted.height - measured) > 1 || abs(row.hosted.width - row.item.width) > 1 {
                bad.append("\(when): \(row.id) row \(Int(row.item.height)) hosted \(Int(row.hosted.height)) fresh \(Int(measured))")
            }
        }
        return (rows.count, bad)
    }

    /// What an assistive client is given under `root`, depth first in the order children
    /// are given: each element with its role, label and value. SwiftUI builds its elements
    /// only once a client has said it is there (in a test, this attribute set in process)
    /// and has asked once, so the first walks are thrown away.
    func accessibilityElements(_ hosted: Hosted) -> [(element: AnyObject, role: String, label: String, value: String)] {
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApplication.shared.accessibilitySetValue(true, forAttribute: attribute)
        addTeardownBlock { @MainActor in NSApplication.shared.accessibilitySetValue(false, forAttribute: attribute) }
        func walk(_ root: Any, depth: Int, into found: inout [(element: AnyObject, role: String, label: String, value: String)]) {
            guard found.count < 20000, depth < 40 else { return }
            let object = root as AnyObject
            let value: String
            switch object.accessibilityValue?() as Any? {
            case let text as String: value = text
            case let text as NSAttributedString: value = text.string
            default: value = ""
            }
            found.append((
                object, (object.accessibilityRole?() as NSAccessibility.Role?)?.rawValue ?? "?",
                (object.accessibilityLabel?() as String?) ?? "", value))
            for child in (object.accessibilityChildren?() as [Any]?) ?? [] { walk(child, depth: depth + 1, into: &found) }
        }
        var found: [(element: AnyObject, role: String, label: String, value: String)] = []
        spin(0.3)
        walk(hosted.host, depth: 0, into: &found)
        spin(0.3)
        found = []
        walk(hosted.scroll, depth: 0, into: &found)
        spin(0.3)
        found = []
        walk(hosted.scroll, depth: 0, into: &found)
        return found
    }

    /// A PNG of the given pixel size, all magenta (a colour nothing in the app draws), in
    /// a folder that goes with the test.
    func png(width: Int, height: Int) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("portico-transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor(deviceRed: 1, green: 0, blue: 1, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        let url = folder.appendingPathComponent("photo.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return url.path
    }

    /// Whether the hosted conversation draws any of `png`'s magenta now: a picture from
    /// such a file has loaded and is on screen. Read from the window's own drawing.
    func drawsThePicture(_ hosted: Hosted) throws -> Bool {
        let view = hosted.host
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let layer = try XCTUnwrap(view.layer, "the hosted conversation draws in layers")
        let width = Int(view.bounds.width), height = Int(view.bounds.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let found: Bool = try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            layer.render(in: context)
            let bytes = buffer.bindMemory(to: UInt8.self)
            for pixel in stride(from: 0, to: width * height * 4, by: 4)
            where bytes[pixel] > 200 && bytes[pixel + 1] < 80 && bytes[pixel + 2] > 200 && bytes[pixel + 3] > 200 {
                return true
            }
            return false
        }
        return found
    }

    /// How many times a series of heights turns round (up then down, or down then up).
    static func reversals(_ heights: [Int]) -> Int {
        var direction = 0, turns = 0
        for (a, b) in zip(heights, heights.dropFirst()) where a != b {
            let now = b > a ? 1 : -1
            if direction != 0, now != direction { turns += 1 }
            direction = now
        }
        return turns
    }
}
