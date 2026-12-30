import Foundation

/// v0.37 (`mcp.signin.v1`): a card in the conversation saying servers need a sign-in.
/// A stamped event of `chat`. Sent again, whole, with the same `card` whenever a row
/// changes; with `dismissed` the card goes.
struct McpSignin: Codable, Equatable, Sendable {
    static let messageType = "mcp.signin"
    /// On both sides: the app is sent the card, the gateway takes its two requests.
    static let capability = "mcp.signin.v1"

    struct Server: Codable, Equatable, Sendable, Identifiable {
        /// A state this app does not know reads as still needing the sign-in.
        enum State: String, Sendable {
            case needsAuth = "needs_auth"
            case signingIn = "signing_in"
            case signedIn = "signed_in"
            case failed
        }

        var name: String
        var title: String
        var state: String

        var id: String { name }
        var shown: State { State(rawValue: state) ?? .needsAuth }
    }

    var chat: Int
    var card: String
    var servers: [Server]
    /// Servers that need a sign-in beyond the rows.
    var more: Int? = nil
    /// The tool call that failed for want of the sign-in: the card sits under it.
    var afterTool: String? = nil
    var dismissed: Bool? = nil
    var id: String? = nil
    var seq: Int? = nil
    var ts: String = ProtocolClock.now()

    enum CodingKeys: String, CodingKey {
        case chat, card, servers, more, dismissed, id, seq, ts
        case afterTool = "after_tool"
    }

    var envelope: Envelope { Envelope(chat: chat, id: id, seq: seq) }
}

/// Stop a sign-in that is waiting on the browser.
struct McpSignInCancel: Codable, Equatable, Sendable {
    static let messageType = "mcp.sign_in_cancel"
    var name: String
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}

/// The person closed the sign-in card `card`.
struct McpSigninDismiss: Codable, Equatable, Sendable {
    static let messageType = "mcp.signin_dismiss"
    var card: String
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}
