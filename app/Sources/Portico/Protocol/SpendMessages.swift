import Foundation

/// v0.30: one model's share of the month in `spend.summary`. `tokens` is
/// the four counts added up; `name` is the gateway's short name ("Opus 5.5").
struct SpendModelRow: Codable, Equatable, Sendable {
    var model: String
    var name: String
    var tokens: Int
    var input: Int
    var output: Int
    var cacheRead: Int
    var cacheWrite: Int
    var dollars: Double

    enum CodingKeys: String, CodingKey {
        case model, name, tokens, input, output, dollars
        case cacheRead = "cache_read"
        case cacheWrite = "cache_write"
    }
}

/// v0.30: what one chat has spent, over the gateway's whole ledger.
struct SpendChat: Codable, Equatable, Sendable {
    var chat: Int
    var dollars: Double
}

/// `spend.summary` (v0.30): what ran through the gateway this month, in
/// dollars. `month` is the gateway machine's local month ("2026-11");
/// `total`, `today` and `models` count from local midnight. Each replaces
/// the last. Not stamped: a reading, not history.
struct SpendSummary: Codable, Equatable, Sendable {
    static let messageType = "spend.summary"
    /// In the app's `hello.capabilities`; `spend.summary` goes only to such an app.
    static let capability = "spend.v1"

    /// Where the dollars came from: the deployment's `[spend] rates`, the
    /// engine's own figure (list price), or some of each.
    enum Rates: String, Codable, Equatable, Sendable {
        case list, configured, mixed
    }

    /// False until the gateway has recorded anything: the app shows no figure.
    var hasLedger: Bool
    var month: String
    var total: Double
    var today: Double
    var models: [SpendModelRow] = []
    var chats: [SpendChat] = []
    /// Up to two monthly dollar amounts, the lower first.
    var thresholds: [Double] = []
    var rates: Rates = .list
    /// Everything ran on a first-party sign-in with no API key: a subscription is what is billed.
    var plan: Bool = false
    var id: String? = nil
    var ts: String = ProtocolClock.now()

    enum CodingKeys: String, CodingKey {
        case month, total, today, models, chats, thresholds, rates, plan, id, ts
        case hasLedger = "has_ledger"
    }

    var envelope: Envelope { Envelope(chat: nil, id: id, seq: nil) }
}
