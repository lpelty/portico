import Foundation

/// v0.37 (`diagnostics.v1`): the diagnostics switch and the record, as Settings shows them.
/// The answer to every `diagnostics.*` request; pushed when a capture's command has finished.
struct DiagnosticsState: Codable, Equatable, Sendable {
    static let messageType = "diagnostics.state"
    /// On both sides: the gateway lists it in `hello`, the app declares it to be sent the state.
    static let capability = "diagnostics.v1"

    var on: Bool
    /// When recording was turned on; absent while off.
    var since: String? = nil
    /// What is kept on disk, not counting the switch and the README.
    var bytes: Int? = nil
    /// When the oldest kept file was made, and when the newest was last written.
    var first: String? = nil
    var last: String? = nil
    /// The size the record is kept under.
    var limitBytes: Int? = nil
    /// When the newest capture was taken.
    var lastCapture: String? = nil
    var id: String? = nil
    var ts: String = ProtocolClock.now()

    enum CodingKeys: String, CodingKey {
        case on, since, bytes, first, last, id, ts
        case limitBytes = "limit_bytes"
        case lastCapture = "last_capture"
    }

    var envelope: Envelope { Envelope(chat: nil, id: id, seq: nil) }
    /// `bytes`, absent read as nothing.
    var size: Int { bytes ?? 0 }
}

/// Read the switch and the record as they are on disk now.
struct DiagnosticsGet: Codable, Equatable, Sendable {
    static let messageType = "diagnostics.get"
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}

/// Turn recording on or off. Off keeps what was recorded.
struct DiagnosticsSet: Codable, Equatable, Sendable {
    static let messageType = "diagnostics.set"
    var on: Bool
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}

/// Delete everything recorded. Recording stays on if it was.
struct DiagnosticsDelete: Codable, Equatable, Sendable {
    static let messageType = "diagnostics.delete"
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}

/// The app has written the capture called `capture`; the gateway adds the deployment's part.
struct DiagnosticsCapture: Codable, Equatable, Sendable {
    static let messageType = "diagnostics.capture"
    var capture: String
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}
