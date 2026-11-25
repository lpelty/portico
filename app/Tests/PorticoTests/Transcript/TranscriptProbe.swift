import AppKit

@testable import Portico

/// PORT-37: what the hosted transcript tests ask the transcript beyond what a person
/// sees. On v0.28.2 the transcript is SwiftUI's lazy stack: it has no measuring pass and
/// keeps no heights, so every answer here is nil.
@MainActor
enum TranscriptProbe {
    /// Rows the measuring pass has still to measure; nil when the transcript has no pass.
    static func passLeft(_ scroll: NSScrollView) -> Int? { nil }

    /// Each row's height as the transcript has it now (measured or standing in), by id;
    /// nil when the transcript keeps none.
    static func rowHeights(_ scroll: NSScrollView) -> [String: CGFloat]? { nil }
}

extension TranscriptProbe {
    /// Row measures made by every transcript since the process started; nil without kept heights.
    static var measuresTotal: Int? { nil }

    /// Row measures made by the shown transcript; nil without kept heights.
    static func measures(_ scroll: NSScrollView) -> Int? { nil }
}
