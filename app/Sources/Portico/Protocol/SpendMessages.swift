import Foundation

/// v0.30.1: one model's share of the month in `spend.summary`, as the
/// deployment's source worked it out. `name` is the row's label.
struct SpendModelRow: Codable, Equatable, Sendable {
    var name: String
    var tokens: Int
    var dollars: Double
}

/// `spend.summary` (v0.30.1): the month's spend as the deployment's own
/// source last handed it to the gateway. Portico meters nothing; it shows
/// this. Each replaces the last. Not stamped: a reading, not history.
struct SpendSummary: Codable, Equatable, Sendable {
    static let messageType = "spend.summary"
    /// In the app's `hello.capabilities`; `spend.summary` goes only to such an app.
    static let capability = "spend.v1"

    /// False: no source has posted since the gateway started, and the rest is empty.
    var reported: Bool
    /// The month the figures cover ("2026-11").
    var month: String? = nil
    var total: Double = 0
    var today: Double = 0
    var models: [SpendModelRow] = []
    /// None, one or two monthly dollar amounts, the lower first.
    var thresholds: [Double] = []
    /// The source's short line saying what the prices are.
    var note: String? = nil
    /// The instant the source worked this out, UTC ("2026-11-30T12:00:00Z").
    var asOf: String? = nil
    var id: String? = nil
    var ts: String = ProtocolClock.now()

    enum CodingKeys: String, CodingKey {
        case reported, month, total, today, models, thresholds, note, id, ts
        case asOf = "as_of"
    }

    var envelope: Envelope { Envelope(chat: nil, id: id, seq: nil) }
}

/// `spend.settings` (v0.30.1): whether Settings › General › Spend is on,
/// sent after `hello` and when it changes, so the deployment's source can
/// read it from the gateway. Answered by nothing.
struct SpendSettings: Codable, Equatable, Sendable {
    static let messageType = "spend.settings"
    var enabled: Bool
    var ts: String = ProtocolClock.now()
}
