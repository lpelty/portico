import AppKit

/// The app's one scroll bar (v0.31, PORT-97): the viewer's, drawn by AppKit.
/// The viewer's pages draw theirs in CSS (`viewer.css`, `::-webkit-scrollbar`):
/// 10 points wide with a 3-point clear edge, so a 4-point rounded bar, the
/// border tone at rest and the muted text tone under the pointer, no track.
/// This is the same bar for every `NSScrollView` (the conversation, the
/// sidebar's lists, Settings): the same numbers and the same two tokens.
/// It stays an overlay scroll bar, so it never takes width from the content
/// and comes and goes as the Mac's own does.
final class ThinScroller: NSScroller {
    /// `::-webkit-scrollbar { width: 10px }`.
    static let width: CGFloat = 10
    /// `border: 3px solid transparent` on the thumb.
    static let edge: CGFloat = 3
    /// `min-height: 24px` on the thumb.
    static let minimumLength: CGFloat = 24
    /// `var(--rule)` and `var(--fg-muted)` (`ViewerTheme`).
    static let restToken = Theme.Token.border
    static let pointedToken = Theme.Token.text3

    private var pointed = false { didSet { if pointed != oldValue { needsLayout = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }
    private var tracking: NSTrackingArea?

    override class var isCompatibleWithOverlayScrollers: Bool { self == ThinScroller.self }

    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        width
    }

    /// The token the bar is drawn in now.
    var token: Theme.Token { pointed || pressed ? Self.pointedToken : Self.restToken }

    /// The bar's thickness: the slot less its clear edges.
    static let thickness = width - 2 * edge

    /// The bar for a knob AppKit has placed at `knob` in a scroller of
    /// `bounds`: `thickness` across, centred in the scroller, and along it the
    /// knob's own length less a clear edge at each end, never shorter than
    /// the minimum where the knob allows it.
    static func bar(for knob: NSRect, in bounds: NSRect, vertical: Bool) -> NSRect {
        let least = minimumLength - 2 * edge
        if vertical {
            let length = min(max(knob.height - 2 * edge, least), knob.height)
            return NSRect(x: bounds.midX - thickness / 2, y: knob.midY - length / 2, width: thickness, height: length)
        }
        let length = min(max(knob.width - 2 * edge, least), knob.width)
        return NSRect(x: knob.midX - length / 2, y: bounds.midY - thickness / 2, width: length, height: thickness)
    }

    private var isVertical: Bool { bounds.height >= bounds.width }

    // An overlay scroll bar is not drawn by `draw(_:)`: AppKit gives it
    // layers of its own (a track and a knob) and never asks the view. So the
    // bar is a layer too: AppKit's are masked out, and this one is laid where
    // the knob is, each time the scroll view moves it.
    private let barLayer = CALayer()

    override var doubleValue: Double { didSet { needsLayout = true } }
    override var knobProportion: CGFloat { didSet { needsLayout = true } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    /// Whether there is anything to scroll: no bar when the content fits.
    var showsBar: Bool { knobProportion < 1 && rect(for: .knob).height > 0 && rect(for: .knob).width > 0 }

    override func layout() {
        super.layout()
        wantsLayer = true
        guard let layer else { return }
        for sublayer in layer.sublayers ?? [] where sublayer !== barLayer {
            // AppKit's track and knob: kept (it moves and fades them), never seen.
            if sublayer.mask == nil { sublayer.mask = CALayer() }
        }
        if barLayer.superlayer !== layer { layer.addSublayer(barLayer) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bar = Self.bar(for: rect(for: .knob), in: bounds, vertical: isVertical)
        barLayer.isHidden = !showsBar
        barLayer.frame = bar
        barLayer.cornerRadius = min(bar.width, bar.height) / 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            barLayer.backgroundColor = Theme.nsColor(token).cgColor
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        pointed = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        pointed = false
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        defer { pressed = false }
        super.mouseDown(with: event)
    }

    /// Gives `scrollView` this bar in place of the Mac's own, on both axes.
    /// A scroller of another class (someone's own) is left alone.
    static func adopt(in scrollView: NSScrollView) {
        if let old = scrollView.verticalScroller, type(of: old) == NSScroller.self {
            scrollView.verticalScroller = replacement(for: old)
        }
        if let old = scrollView.horizontalScroller, type(of: old) == NSScroller.self {
            scrollView.horizontalScroller = replacement(for: old)
        }
    }

    private static func replacement(for old: NSScroller) -> ThinScroller {
        let new = ThinScroller(frame: old.frame)
        new.scrollerStyle = old.scrollerStyle
        new.knobStyle = old.knobStyle
        new.controlSize = old.controlSize
        new.doubleValue = old.doubleValue
        new.knobProportion = old.knobProportion
        return new
    }
}
