import AppKit

@testable import Portico

/// PORT-37: what the hosted transcript tests ask the transcript beyond what a person
/// sees: the list's own account of its measuring pass and its kept heights.
@MainActor
enum TranscriptProbe {
    static func list(_ scroll: NSScrollView) -> TranscriptListController? {
        (scroll as? TranscriptScrollView)?.list
    }

    /// Rows the measuring pass has still to go through; nil when the transcript has no pass.
    static func passLeft(_ scroll: NSScrollView) -> Int? { list(scroll)?.passLeft }

    /// Each row's height as the transcript has it now (measured or standing in), by id;
    /// nil when the transcript keeps none.
    static func rowHeights(_ scroll: NSScrollView) -> [String: CGFloat]? { list(scroll)?.rowHeights }

    /// Row measures made by every transcript since the process started.
    static var measuresTotal: Int? { TranscriptListController.measuresTotal }

    /// Row measures made by the shown transcript.
    static func measures(_ scroll: NSScrollView) -> Int? { list(scroll)?.counts.measures }

    /// Waits until the transcript under `view` has measured every row (its measuring pass
    /// has nothing left). After an open or at a new width the rows not yet seen are measured
    /// over a second or more; until then the document's height and the view's offset in it
    /// change though nothing on screen moves. A test that reads either number, or a replay
    /// whose invariants compare them, starts from a transcript that has finished.
    @discardableResult
    static func waitUntilMeasured(under view: NSView, limit: Double = 30) -> Bool {
        func find(_ view: NSView) -> TranscriptScrollView? {
            if let scroll = view as? TranscriptScrollView { return scroll }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        let began = Date()
        while Date().timeIntervalSince(began) < limit {
            // Found again each turn: another conversation may be shown by now.
            if let list = find(view)?.list, list.passLeft == 0 { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return false
    }
}
