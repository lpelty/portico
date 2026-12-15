import Foundation

/// `idle.state` (v0.35): whether long conversations are summarized while
/// idle, as Claude Code's own settings have it. Sent after `hello`, after
/// each `idle.settings`, and when it changes outside the app. `problem` is
/// one line saying why the switch was not saved.
struct IdleState: Codable, Equatable, Sendable {
    static let messageType = "idle.state"
    /// On both sides: the gateway takes `idle.settings`, the app reads `idle.state`.
    static let capability = "idle.v1"

    var enabled: Bool
    var problem: String? = nil
    var id: String? = nil
    var ts: String = ProtocolClock.now()

    var envelope: Envelope { Envelope(chat: nil, id: id, seq: nil) }
}

/// `idle.settings` (v0.35): the person moved the switch. Answered by `idle.state`.
struct IdleSettings: Codable, Equatable, Sendable {
    static let messageType = "idle.settings"
    var enabled: Bool
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}
