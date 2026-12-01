import SwiftUI

/// v0.30.1: the month's spend in the sidebar's footer, between the name and
/// the gear, as the deployment's source handed it over. A click opens the
/// breakdown. With Settings › General › Spend on and no source reporting,
/// a dash stands in its place; with the setting off (the default) nothing
/// is drawn.
struct SpendFigure: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: Settings
    @State private var shown = false

    /// What the footer draws.
    enum Shows: Equatable {
        case nothing
        /// The setting is on and no source has reported.
        case placeholder
        case figure
    }

    static let placeholder = "\u{2014}"
    static let placeholderTip = "No spend source is attached"

    /// `capable`: the gateway lists `spend.v1` (an older one sends no summary and has no setting).
    static func shows(setting: Bool, capable: Bool, summary: SpendSummary?) -> Shows {
        guard setting, capable else { return .nothing }
        return summary?.reported == true ? .figure : .placeholder
    }

    var body: some View {
        let capable = model.hello?.capabilities.contains(SpendSummary.capability) == true
        switch Self.shows(setting: settings.spendShown, capable: capable, summary: model.spend) {
        case .nothing:
            EmptyView()
        case .placeholder:
            Self.label(Self.placeholder, color: Theme.text2)
                .tip(Self.placeholderTip)
                .accessibilityLabel("Spend this month")
        case .figure:
            if let summary = model.spend {
                let spend = SpendPresentation(summary)
                Button { shown.toggle() } label: {
                    Self.label(spend.figure, color: Self.color(spend.level, plain: Theme.text2))
                        .background(shown ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover)
                .tip("Spend this month", keepsOwnHint: true)
                .accessibilityLabel(spend.spoken)
                .accessibilityHint("Shows the breakdown by model")
                .popover(isPresented: $shown, arrowEdge: .top) {
                    SpendCallout(spend: spend)
                        .popoverSurface()
                }
            }
        }
    }

    /// The figure's own type and box, for the figure and the dash alike.
    private static func label(_ text: String, color: Color) -> some View {
        Text(text)
            .scaledFont(12, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .frame(height: 24)
    }

    static func color(_ level: SpendPresentation.Level, plain: Color) -> Color {
        switch level {
        case .plain: plain
        case .warning: Theme.wait
        case .over: Theme.deny
        }
    }
}

/// The breakdown: the month against the first threshold, today, one row per
/// model, the source's note and when it worked the figures out.
struct SpendCallout: View {
    let spend: SpendPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(spend.title)
                    .scaledFont(13, weight: .medium)
                    .foregroundStyle(Theme.text)
                Spacer(minLength: 12)
                Text(spend.totalLine)
                    .scaledFont(13, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(SpendFigure.color(spend.level, plain: Theme.text))
            }
            Text("Today \(spend.today)")
                .scaledFont(12)
                .monospacedDigit()
                .foregroundStyle(Theme.text2)
            if !spend.rows.isEmpty {
                Rectangle().fill(Theme.border).frame(height: 1)
                VStack(spacing: 5) {
                    ForEach(spend.rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(row.name)
                                .scaledFont(12)
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(row.tokens)
                                .scaledFont(12)
                                .monospacedDigit()
                                .foregroundStyle(Theme.text2)
                                .fixedSize()
                            Text(row.dollars)
                                .scaledFont(12)
                                .monospacedDigit()
                                .foregroundStyle(Theme.text)
                                .frame(minWidth: 72, alignment: .trailing)
                                .fixedSize()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if spend.note != nil || spend.workedOut != nil {
                Rectangle().fill(Theme.border).frame(height: 1)
                ForEach([spend.note, spend.workedOut].compactMap { $0 }, id: \.self) { line in
                    Text(line)
                        .scaledFont(11)
                        .foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}
