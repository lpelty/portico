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
}
