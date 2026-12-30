import Foundation

// The Board's frames (v0.36, `board.v1`): every piece of work a
// conversation handed off, as the gateway observed it. The app draws these
// and decides nothing: every state here is the gateway's. v0.38 (`board.v2`)
// adds work no conversation starts: runs, the schedule, and earlier runs.

/// One agent or process on a task.
struct BoardAgentRow: Codable, Equatable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case agent, shell, monitor, workflow
        /// v0.38: a run outside any conversation, the one agent on its task.
        case run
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
    /// The conversation that owns it; `nil` for a run (v0.38), which no conversation owns.
    var chat: Int?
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
    // v0.38 (`board.v2`), a run's row. All of them are labels or the
    // gateway's own reading; on a conversation's task they are absent or false.
    /// The agent a run runs as, by the name the person knows.
    var owner: String? = nil
    /// The scheduled job this is a run of.
    var job: String? = nil
    /// That job's schedule in the deployment's own words.
    var when: String? = nil
    /// The open question's longer text; the question itself is `line`.
    var detail: String? = nil
    /// A question is open and is in no conversation yet: the card offers Answer.
    var canAnswer: Bool = false
    /// The conversation the question is in, once the person chose one.
    var askedIn: Int? = nil
    /// `board.stop` for this task would be accepted.
    var canStop: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, chat, name, state, started, thread, outcome, ended, line, asks, counts, models, agents
        case owner, job, when, detail
        case ownerClosed = "owner_closed"
        case endedWhy = "ended_why"
        case canAnswer = "can_answer"
        case askedIn = "asked_in"
        case canStop = "can_stop"
    }

    /// A run: work outside any conversation (v0.38).
    var isRun: Bool { chat == nil }

    init(
        id: String, chat: Int?, name: String, state: State, started: String, thread: Int? = nil,
        ownerClosed: Bool = false, outcome: Outcome? = nil, ended: String? = nil, line: String? = nil,
        asks: [String] = [], counts: [String: Int]? = nil, models: [String] = [], agents: [BoardAgentRow] = [],
        endedWhy: BoardAgentRow.EndedWhy? = nil, owner: String? = nil, job: String? = nil, when: String? = nil,
        detail: String? = nil, canAnswer: Bool = false, askedIn: Int? = nil, canStop: Bool = false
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
        self.owner = owner
        self.job = job
        self.when = when
        self.detail = detail
        self.canAnswer = canAnswer
        self.askedIn = askedIn
        self.canStop = canStop
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        chat = try c.decodeIfPresent(Int.self, forKey: .chat)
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
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        job = try c.decodeIfPresent(String.self, forKey: .job)
        when = try c.decodeIfPresent(String.self, forKey: .when)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        canAnswer = try c.decodeIfPresent(Bool.self, forKey: .canAnswer) ?? false
        askedIn = try c.decodeIfPresent(Int.self, forKey: .askedIn)
        canStop = try c.decodeIfPresent(Bool.self, forKey: .canStop) ?? false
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

// MARK: - v0.38 (`board.v2`): work outside a conversation

/// One scheduled job waiting to run. At least one of `nextRun` and `when`.
struct BoardJobRow: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    /// The agent that runs it, by the name the person knows.
    var owner: String
    /// When it next runs, a UTC instant, kept as it came.
    var nextRun: String? = nil
    /// The schedule in the deployment's own words, shown as given.
    var when: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, owner, when
        case nextRun = "next_run"
    }

    var nextRunDate: Date? { SessionTime.parse(nextRun) }
}

/// `board.schedule`: the scheduled work waiting to run, whole. It replaces
/// what the app holds. Only a gateway with `board.v2` sends one.
struct BoardSchedule: Codable, Equatable, Sendable {
    static let messageType = "board.schedule"
    /// On both sides: the app reads runs, the schedule and earlier; the
    /// gateway takes `board.answer` and `board.earlier`.
    static let capability = "board.v2"

    var jobs: [BoardJobRow]
    var ts: String = ProtocolClock.now()

    var envelope: Envelope { Envelope(chat: nil, id: nil, seq: nil) }
}

/// `board.answer`: the person will answer a run's question in a new thread
/// or in Main. Answered by the frames that follow (the run's `board.task`
/// naming the conversation in `asked_in`), or an `error` (`board.unknown`,
/// `board.no_question`, `thread.limit`, `threads.off`, `board.no_conversation`).
struct BoardAnswer: Codable, Equatable, Sendable {
    static let messageType = "board.answer"

    enum Where: String, Codable, Sendable {
        case thread, main
    }

    var task: String
    var `where`: Where
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}

/// `board.earlier`: one page of the runs that have left the Board, newest
/// first. `cursor` is the last `board.history`'s, sent back as it came.
struct BoardEarlier: Codable, Equatable, Sendable {
    static let messageType = "board.earlier"
    var cursor: String? = nil
    var id: String? = nil
    var ts: String = ProtocolClock.now()
}

/// One run that left the Board. A deployment may use a run's id again, so
/// `id` alone does not tell two rows apart: `key` does.
struct BoardEarlierRow: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var owner: String
    var outcome: BoardTaskRow.Outcome
    /// Why it failed, in a few words.
    var reason: String? = nil
    var started: String
    var ended: String

    var key: String { "\(id)|\(ended)" }
}

/// `board.history`: one page, in answer to `board.earlier`. With `more`,
/// `cursor` asks for the next; the app reads nothing from it.
struct BoardHistory: Codable, Equatable, Sendable {
    static let messageType = "board.history"
    var runs: [BoardEarlierRow]
    var more: Bool = false
    var cursor: String? = nil
    var id: String? = nil
    var ts: String = ProtocolClock.now()

    var envelope: Envelope { Envelope(chat: nil, id: id, seq: nil) }
}
