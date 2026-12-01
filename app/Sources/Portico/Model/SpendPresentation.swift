import Foundation

/// v0.30.1: everything the sidebar's spend figure and its callout show, read
/// from one `spend.summary` that a source has reported. Pure, so the copy
/// and the number formats are tested without a view.
struct SpendPresentation: Equatable {
    /// How the month stands against the thresholds the source handed over.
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
    let rows: [Row]
    /// The source's line about its prices; `nil` when it sent none.
    let note: String?
    /// "Worked out Nov 30 at 11:59 AM", in the Mac's own time; `nil` when the instant cannot be read.
    let workedOut: String?
    /// What VoiceOver says for the footer's figure.
    let spoken: String

    init(_ summary: SpendSummary, locale: Locale = .current, timeZone: TimeZone = .current) {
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
        let month = summary.month.flatMap { Self.monthName($0, locale: locale) }
        title = month.map { "Spend · \($0)" } ?? "Spend this month"
        totalLine = first.map { "\(Self.dollars(summary.total)) of \(Self.threshold($0))" } ?? Self.dollars(summary.total)
        today = Self.dollars(summary.today)
        // Rows are the source's, in its order; two may share a name, so the place is the id.
        rows = summary.models.enumerated().map { index, row in
            Row(id: String(index), name: row.name, tokens: "\(Self.tokens(row.tokens)) tokens", dollars: Self.dollars(row.dollars))
        }
        let text = summary.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        note = text.isEmpty ? nil : text
        workedOut = summary.asOf.flatMap { Self.localTime($0, locale: locale, timeZone: timeZone) }.map { "Worked out \($0)" }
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

    /// "Nov 30 at 11:59 AM" from "2026-11-30T16:59:30Z", in `timeZone`; `nil` when the text is not an instant.
    static func localTime(_ instant: String, locale: Locale, timeZone: TimeZone) -> String? {
        guard let date = ISO8601DateFormatter().date(from: instant) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return formatter.string(from: date)
    }
}
