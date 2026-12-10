import AppKit
import SwiftUI
import XCTest

@testable import Portico

/// PORT-112: the row under the message box's text is drawn at the fullest
/// form that fits; the Enter hint is whole or absent and the mode chip
/// keeps its label or is its icon. No label wraps or is cut mid-word.
@MainActor
final class ComposerControlsFitTests: XCTestCase {
    final class Seen { var forms: [ComposerControlsForm] = [] }

    /// The row's own parts, as `InputBar` lays them out, with Stop and Send both showing.
    private func row(_ form: ComposerControlsForm, seen: Seen) -> some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: InputBar.iconButtonSide, height: InputBar.iconButtonSide)
            ModeChip(mode: .auto, compact: form == .compact || form == .tight) { _ in }
            Spacer(minLength: 0)
            if form == .full {
                Text(InputBar.enterHint).scaledFont(11).lineLimit(1).fixedSize()
            }
            Color.clear.frame(width: InputBar.iconButtonSide, height: InputBar.iconButtonSide)
            Button {} label: { InputBar.stopLabel(icon: form == .tight) }
                .buttonStyle(PillButtonStyle(kind: .quiet, compact: form == .tight))
            Button {} label: { Text("Send").frame(height: form == .tight ? 16 : nil) }
                .buttonStyle(PillButtonStyle(kind: .primary(Theme.accent), compact: form == .tight))
        }
        .onAppear { seen.forms.append(form) }
    }

    private func width(_ form: ComposerControlsForm) -> CGFloat {
        NSHostingView(rootView: row(form, seen: Seen())).fittingSize.width
    }

    private func shown(at width: CGFloat) -> (form: ComposerControlsForm?, height: CGFloat) {
        let seen = Seen()
        let host = NSHostingView(rootView: ComposerControlsFit { self.row($0, seen: seen) }.frame(width: width))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 200), styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return (seen.forms.last, host.fittingSize.height)
    }

    func testTheRowIsTheFullestFormThatFits() {
        let full = width(.full), noHint = width(.noHint), compact = width(.compact), tight = width(.tight)
        XCTAssertGreaterThan(full, noHint)
        XCTAssertGreaterThan(noHint, compact)
        XCTAssertGreaterThan(compact, tight)
        XCTAssertEqual(shown(at: full + 40).form, .full)
        XCTAssertEqual(shown(at: full - 2).form, .noHint, "the hint goes whole; it is not cut")
        XCTAssertEqual(shown(at: noHint + 2).form, .noHint)
        XCTAssertEqual(shown(at: noHint - 2).form, .compact, "then the mode chip is its icon")
        XCTAssertEqual(shown(at: compact - 2).form, .tight, "then Stop is its icon")
        // Focus at its narrowest (320) less the conversation's side insets and the composer's padding.
        let narrowest = ColumnWidths.focusConversationMinimum - 2 * ConversationView.sideInset - 2 * 14
        XCTAssertLessThanOrEqual(tight, narrowest, "the narrowest form fits the narrowest column")
    }

    func testNoFormIsTallerThanOneLine() {
        let one = shown(at: 1200).height
        // Down to the narrowest form's own width: narrower than that no column gives it.
        for width in [width(.full) - 2, width(.noHint) - 2, width(.compact) - 2, width(.tight) + 1] {
            XCTAssertEqual(shown(at: width).height, one, accuracy: 0.5, "nothing wraps at \(width)")
        }
    }

    func testTheModeChipNeverWrapsItsLabel() {
        let chip = NSHostingView(rootView: ModeChip(mode: .auto) { _ in })
        let natural = chip.fittingSize
        let squeezed = NSHostingView(rootView: ModeChip(mode: .auto) { _ in }.frame(width: 30))
        XCTAssertLessThanOrEqual(squeezed.fittingSize.height, natural.height, "squeezed, it is still one line")
        let icon = NSHostingView(rootView: ModeChip(mode: .auto, compact: true) { _ in }).fittingSize
        XCTAssertLessThan(icon.width, natural.width - 10, "the icon form has no label")
        XCTAssertLessThanOrEqual(icon.height, natural.height)
    }
}
