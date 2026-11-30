import Foundation

/// v0.30: everything the sidebar's spend figure and its callout show, worked
/// out from one `spend.summary`. Pure, so the copy and the number formats
/// are tested without a view.
struct SpendPresentation: Equatable {
    /// How the month stands against the deployment's thresholds.
    enum Level: Equatable {
        /// Under the first threshold, or no thresholds.
        case plain
        /// At or past the first.
        case warning
        /// At or past the second.
        case over
    }

    struct Row: Equatable, Identifiable {
        var id: String
        var name: String
        /// "41.2M tokens".
        var tokens: String
        var dollars: String
    }

    /// The footer's figure: "$412.80"; from 1,000 up, whole dollars ("$1,240").
    let figure: String
    let level: Level
    /// "Spend · November".
    let title: String
    /// "$412.80 of $2,200", or the total alone with no threshold.
    let totalLine: String
    let today: String
    /// The shown chat's spend this month; `nil` when it has none.
    let thisChat: String?
    let rows: [Row]
    let footnote: String
    /// What VoiceOver says for the footer's figure.
    let spoken: String

    init(_ summary: SpendSummary, chat: Int?, locale: Locale = .current) {
        figure = Self.figure(summary.total)
        let first = summary.thresholds.first
        let second = summary.thresholds.count > 1 ? summary.thresholds[1] : nil
        if let second, summary.total >= second {
            level = .over
        } else if let first, summary.total >= first {
            level = .warning
        } else {
            level = .plain
        }
        let month = Self.monthName(summary.month, locale: locale)
        title = month.map { "Spend · \($0)" } ?? "Spend this month"
        totalLine = first.map { "\(Self.dollars(summary.total)) of \(Self.threshold($0))" } ?? Self.dollars(summary.total)
        today = Self.dollars(summary.today)
        thisChat = chat.flatMap { number in summary.chats.first { $0.chat == number } }.map { Self.dollars($0.dollars) }
        rows = summary.models.map {
            Row(id: $0.model, name: $0.name, tokens: "\(Self.tokens($0.tokens)) tokens", dollars: Self.dollars($0.dollars))
        }
        footnote = Self.footnote(rates: summary.rates, plan: summary.plan)
        spoken = "Spend this month: \(Self.dollars(summary.total))"
    }

    // MARK: - formats

    private static func grouped(_ value: Double, decimals: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.minimumFractionDigits = decimals
        formatter.maximumFractionDigits = decimals
        formatter.roundingMode = .halfUp
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimals)f", value)
    }

    /// Dollars and cents with thousands separators: "$1,310.20".
    static func dollars(_ value: Double) -> String {
        "$" + grouped(max(value, 0), decimals: 2)
    }

    /// The footer's short form: cents under $1,000, whole dollars from there.
    static func figure(_ value: Double) -> String {
        let amount = max(value, 0)
        // 999.995 and up shows as "$1,000", never "$1000.00".
        return amount < 999.995 ? "$" + grouped(amount, decimals: 2) : "$" + grouped(amount, decimals: 0)
    }

    /// A threshold as the deployment wrote it: "$2,200", or "$2,200.50".
    static func threshold(_ value: Double) -> String {
        value == value.rounded() ? "$" + grouped(value, decimals: 0) : dollars(value)
    }

    /// 950 -> "950", 9_800 -> "9.8K", 41_200_000 -> "41.2M", 1_300_000_000 -> "1.3B".
    static func tokens(_ count: Int) -> String {
        let n = Double(max(count, 0))
        func short(_ value: Double, _ unit: String) -> String {
            let text = String(format: "%.1f", value)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + unit
        }
        // Each unit takes over where the one below would round up to 1000.
        if n < 1_000 { return String(Int(n)) }
        if n < 999_950 { return short(n / 1_000, "K") }
        if n < 999_950_000 { return short(n / 1_000_000, "M") }
        return short(n / 1_000_000_000, "B")
    }

    /// "November" from "2026-11", in `locale`; `nil` when the text is not a month.
    static func monthName(_ month: String, locale: Locale) -> String? {
        let parts = month.split(separator: "-")
        guard parts.count == 2, let number = Int(parts[1]), (1...12).contains(number) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar.standaloneMonthSymbols[number - 1]
    }

    static func footnote(rates: SpendSummary.Rates, plan: Bool) -> String {
        var text: String
        switch rates {
        case .configured: text = "Rates: from this deployment's config."
        case .list: text = "Rates: list price. An estimate."
        case .mixed: text = "Rates: this deployment's config where set, list price elsewhere. An estimate."
        }
        if plan {
            text += " On a Claude subscription the plan is what is billed, not this figure."
        }
        return text + " Covers what ran through this app on this Mac."
    }
}
