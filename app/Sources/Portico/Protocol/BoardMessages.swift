import Foundation

// The Board's frames (v0.36, `board.v1`): every piece of work a
// conversation handed off, as the gateway observed it. The app draws these
// and decides nothing: every state here is the gateway's.

/// One agent or process on a task.
struct BoardAgentRow: Codable, Equatable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case agent, shell, monitor, workflow
    }

    /// Observed by the gateway. `stopped` is only ever the person;
    /// `ended` is every other end that is not done or failed.
    enum State: String, Codable, Sendable, CaseIterable {
        case needsYou = "needs_you"
        case working, done, failed, stopped, ended
    }

    /// v0.37: why something `ended`, where the gateway saw it. A word this
    /// build does not know reads as no reason.
    enum EndedWhy: String, Codable, Sendable {
        case restart, engine
    }

    var id: String
    var kind: Kind
    var description: String
    var state: State
    var started: String
    var ended: String? = nil
    var agentType: String? = nil
    var step: String? = nil
    var model: String? = nil
    var parent: String? = nil
    var reason: String? = nil
    var canStop: Bool = false
    var endedWhy: EndedWhy? = nil

    enum CodingKeys: String, CodingKey {
        case id, kind, description, state, started, ended, step, model, parent, reason
        case agentType = "agent_type"
        case canStop = "can_stop"
        case endedWhy = "ended_why"
    }

    init(
        id: String, kind: Kind = .agent, description: String, state: State, started: String, ended: String? = nil,
        agentType: String? = nil, step: String? = nil, model: String? = nil, parent: String? = nil,
        reason: String? = nil, canStop: Bool = false, endedWhy: EndedWhy? = nil
    ) {
        self.id = id
        self.kind = kind
        self.description = description
        self.state = state
        self.started = started
        self.ended = ended
        self.agentType = agentType
        self.step = step
        self.model = model
        self.parent = parent
        self.reason = reason
        self.canStop = canStop
        self.endedWhy = endedWhy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        description = try c.decode(String.self, forKey: .description)
        state = try c.decode(State.self, forKey: .state)
        started = try c.decode(String.self, forKey: .started)
        ended = try c.decodeIfPresent(String.self, forKey: .ended)
        agentType = try c.decodeIfPresent(String.self, forKey: .agentType)
        step = try c.decodeIfPresent(String.self, forKey: .step)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        endedWhy = (try? c.decodeIfPresent(String.self, forKey: .endedWhy)).flatMap { $0 }.flatMap(EndedWhy.init(rawValue:))
        canStop = try c.decodeIfPresent(Bool.self, forKey: .canStop) ?? false
    }
}

/// One task on the Board: a piece of work a conversation handed off.
struct BoardTaskRow: Codable, Equatable, Sendable, Identifiable {
    enum State: String, Codable, Sendable {
        case needsYou = "needs_you"
        case working, finished
    }

    enum Outcome: String, Codable, Sendable {
        case done, failed, stopped, ended
    }

    var id: String
    /// The conversation that owns it.
    var chat: Int
    var name: String
    var state: State
    var started: String
    /// The owning thread's number; `nil` for Main. Kept after the thread closes.
    var thread: Int? = nil
    /// The owning conversation has ended; its number may be in use again.
    var ownerClosed: Bool = false
    var outcome: Outcome? = nil
    var ended: String? = nil
    /// v0.37: with outcome `ended`, why, where the gateway saw it.
    var endedWhy: BoardAgentRow.EndedWhy? = nil
    var line: String? = nil
    /// The open cards' ids, answered in the conversation.
    var asks: [String] = []
    /// Agents by state (the raw state words); states with none are left out.
    var counts: [String: Int] = [:]
    var models: [String] = []
    var agents: [BoardAgentRow] = []

    enum CodingKeys: String, CodingKey {
        case id, chat, name, state, started, thread, outcome, ended, line, asks, counts, models, agents
        case ownerClosed = "owner_closed"
        case endedWhy = "ended_why"
    }

    init(
        id: String, chat: Int, name: String, state: State, started: String, thread: Int? = nil,
        ownerClosed: Bool = false, outcome: Outcome? = nil, ended: String? = nil, line: String? = nil,
        asks: [String] = [], counts: [String: Int]? = nil, models: [String] = [], agents: [BoardAgentRow] = [],
        endedWhy: BoardAgentRow.EndedWhy? = nil
    ) {
        self.id = id
        self.chat = chat
        self.name = name
        self.state = state
        self.started = started
        self.thread = thread
        self.ownerClosed = ownerClosed
        self.outcome = outcome
        self.ended = ended
        self.line = line
        self.asks = asks
        self.counts = counts ?? Dictionary(agents.map { ($0.state.rawValue, 1) }, uniquingKeysWith: +)
        self.models = models
        self.agents = agents
        self.endedWhy = endedWhy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        chat = try c.decode(Int.self, forKey: .chat)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(State.self, forKey: .state)
        started = try c.decode(String.self, forKey: .started)
        thread = try c.decodeIfPresent(Int.self, forKey: .thread)
        ownerClosed = try c.decodeIfPresent(Bool.self, forKey: .ownerClosed) ?? false
        outcome = try c.decodeIfPresent(Outcome.self, forKey: .outcome)
        ended = try c.decodeIfPresent(String.self, forKey: .ended)
        endedWhy = (try? c.decodeIfPresent(String.self, forKey: .endedWhy)).flatMap { $0 }
            .flatMap(BoardAgentRow.EndedWhy.init(rawValue:))
        line = try c.decodeIfPresent(String.self, forKey: .line)
        asks = try c.decodeIfPresent([String].self, forKey: .asks) ?? []
        counts = try c.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? []
        agents = try c.decodeIfPresent([BoardAgentRow].self, forKey: .agents) ?? []
    }

    /// How many agents on it are in `state`.
    func count(_ state: BoardAgentRow.State) -> Int { counts[state.rawValue] ?? 0 }
}

/// `board.snapshot`: the whole Board after `hello`. It replaces what the app holds.
struct BoardSnapshot: Codable, Equatable, Sendable {
    static let messageType = "board.snapshot"
    /// On both sides: the app reads the board's frames, the gateway takes `board.stop`.
    static let capability = "board.v1"

    var tasks: [BoardTaskRow]
    /// The view the deployment opens first: `tasks` or `agents`.
    var view: String = "tasks"
    var ts: String = ProtocolClock.now()

    var envelope: Envelope { Envelope(chat: nil, id: nil, seq: nil) }
}

/// `board.task`: one task as it stands now, whole.
struct BoardTaskChanged: Codable, Equatable, Sendable {
    static let messageType = "board.task"
    var task: BoardTaskRow
    var ts: String = ProtocolClock.now()

    var envelope: Envelope { Envelope(chat: nil, id: nil, seq: nil) }
}

/// `board.cleared`: these tasks left the Board.
struct BoardCleared: Codable, Equatable, Sendable {
    static let messageType = "board.cleared"
    var tasks: [String]
    var ts: String = ProtocolClock.now()

    var envelope: Envelope { Envelope(chat: nil, id: nil, seq: nil) }
}

/// `board.stop`: stop one agent on a task, or with no `agent` every agent
/// on it. Answered by the `board.task` frames that follow, or an `error`
/// (`board.unknown`, `board.not_running`, `board.stop_failed`).
struct BoardStop: Codable, Equatable, Sendable {
    static let messageType = "board.stop"
    var task: String
    var agent: String? = nil
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}
