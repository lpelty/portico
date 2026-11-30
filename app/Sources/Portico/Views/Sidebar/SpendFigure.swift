import SwiftUI

/// v0.30: the month-to-date spend in the sidebar's footer, between the name
/// and the gear. A click opens the breakdown. Nothing is drawn unless the
/// person turned it on (Settings › General › Spend; off by default) and the
/// gateway has recorded any spend.
struct SpendFigure: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: Settings
    @State private var shown = false

    /// Whether the footer draws the figure: the setting is on and there is something to show.
    static func visible(setting: Bool, summary: SpendSummary?) -> Bool {
        setting && summary?.hasLedger == true
    }

    var body: some View {
        if let summary = model.spend, Self.visible(setting: settings.spendShown, summary: summary) {
            let spend = SpendPresentation(summary, chat: model.selected)
            Button { shown.toggle() } label: {
                Text(spend.figure)
                    .scaledFont(12, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(Self.color(spend.level, plain: Theme.text2))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .frame(height: 24)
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

    static func color(_ level: SpendPresentation.Level, plain: Color) -> Color {
        switch level {
        case .plain: plain
        case .warning: Theme.wait
        case .over: Theme.deny
        }
    }
}

/// The breakdown: the month against the first threshold, today and this
/// chat, one row per model, and where the rates came from.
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
            HStack(alignment: .firstTextBaseline) {
                Text("Today \(spend.today)")
                    .scaledFont(12)
                    .monospacedDigit()
                    .foregroundStyle(Theme.text2)
                Spacer(minLength: 12)
                if let chat = spend.thisChat {
                    Text("This chat \(chat)")
                        .scaledFont(12)
                        .monospacedDigit()
                        .foregroundStyle(Theme.text2)
                }
            }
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
            Rectangle().fill(Theme.border).frame(height: 1)
            Text(spend.footnote)
                .scaledFont(11)
                .foregroundStyle(Theme.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}
