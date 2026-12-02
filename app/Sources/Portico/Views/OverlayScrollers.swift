import AppKit
import ObjectiveC

/// v0.22 item 21: thin overlay scroll bars in every scroll view the app
/// draws (SwiftUI's `ScrollView` and `List` are `NSScrollView`s too), even
/// when the system setting "Show scroll bars" is Always.
///
/// Every `NSScrollView` takes its style from `NSScroller.preferredScrollerStyle`
/// when it is made and again whenever the system preference changes, so
/// answering `.overlay` there, once at launch, is the one place that covers
/// them all, including ones made later in popovers, sheets and Settings.
/// The web views draw their own (viewer.css); since v0.31 the rest draw the
/// same bar (`ThinScroller`).
enum OverlayScrollers {
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed else { return }
        let selector = #selector(getter: NSScroller.preferredScrollerStyle)
        guard let method = class_getClassMethod(NSScroller.self, selector) else { return }
        let overlay: @convention(block) (AnyObject) -> Int = { _ in NSScroller.Style.overlay.rawValue }
        method_setImplementation(method, imp_implementationWithBlock(overlay))
        adoptThinScrollers()
        installed = true
    }

    /// v0.31 (PORT-97): every scroll view draws the app's one scroll bar
    /// (`ThinScroller`). A scroll view makes its scrollers when it is told
    /// it has them, and SwiftUI makes its scroll views itself, so the bar is
    /// swapped in right after each of those two calls, for all of them.
    private static func adoptThinScrollers() {
        for selector in [#selector(setter: NSScrollView.hasVerticalScroller), #selector(setter: NSScrollView.hasHorizontalScroller)] {
            guard let method = class_getInstanceMethod(NSScrollView.self, selector) else { continue }
            typealias Setter = @convention(c) (NSScrollView, Selector, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
            let adopting: @convention(block) (NSScrollView, Bool) -> Void = { view, has in
                original(view, selector, has)
                if has { ThinScroller.adopt(in: view) }
            }
            method_setImplementation(method, imp_implementationWithBlock(adopting))
        }
    }
}
