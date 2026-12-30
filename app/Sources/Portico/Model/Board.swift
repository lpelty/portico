import Foundation

// The Board (v0.36, Bill's spec 2026-12-23, screens DA1 to DA5 and DB1):
// every piece of work a conversation handed off, and the agents on it.
// The gateway observes; this file holds what it sent and works out the
// words and the groupings the screens draw. Nothing here decides a state.

/// The Board as the gateway last sent it.
struct BoardState: Equatable {
    /// In the order the gateway first named each.
    private(set) var tasks: [BoardTaskRow] = []
    /// A `board.snapshot` has arrived on this connection: until then
    /// nothing is known, and nothing is drawn as current.
    private(set) var received = false
    /// The view the deployment opens first: `tasks` or `agents`.
    private(set) var deploymentView = "tasks"

    mutating func replace(with snapshot: BoardSnapshot) {
        tasks = snapshot.tasks
        deploymentView = snapshot.view
        received = true
    }

    /// One task as it stands now; one not seen before is new.
    mutating func apply(_ task: BoardTaskRow) {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[index] = task
        } else {
            tasks.append(task)
        }
    }

    mutating func remove(_ ids: [String]) {
        let gone = Set(ids)
        tasks.removeAll { gone.contains($0.id) }
    }

    /// The connection went: what is held may no longer be so.
    mutating func lost() {
        tasks = []
        received = false
    }

    func task(_ id: String) -> BoardTaskRow? { tasks.first { $0.id == id } }
}

/// The two views of the board (rule 27).
enum BoardViewKind: String, Equatable, Sendable {
    case tasks, agents
}

/// Everything the Board's screens say and how they group, worked out from
/// the rows. Pure: the clock, calendar and locale are passed in.
enum BoardPresentation {
    // MARK: - the switcher's row and the header's line (rules 2 and 12)

    static let title = "Board"
    /// Three columns, as the screens' mark.
    static let icon = "rectangle.split.3x1"

    struct Summary: Equatable {
        var needYou = 0
        var working = 0

        init(_ tasks: [BoardTaskRow]) {
            needYou = tasks.filter { $0.state == .needsYou }.count
            working = tasks.filter { $0.state == .working }.count
        }

        /// "2 need you · 3 working"; `nil` with neither.
        var line: String? {
            var parts: [String] = []
            if needYou > 0 { parts.append("\(needYou) \(needYou == 1 ? "needs" : "need") you") }
            if working > 0 { parts.append("\(working) working") }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        /// The narrow header keeps only this (rule 34).
        var needYouLine: String? { needYou > 0 ? "\(needYou) \(needYou == 1 ? "needs" : "need") you" : nil }
    }

    static let nothingRunning = "Nothing is running"
    static let emptyDetail = "Work an agent hands off in a conversation shows up here by itself."
    /// v0.37 (PORT-159): the header's summary with nothing to count.
    static let nothingRunningSummary = "Nothing running"

    /// The header's summary line. An empty Board says so whichever view was chosen:
    /// it draws the Tasks columns either way.
    static func headerSummary(_ tasks: [BoardTaskRow], agents: Bool) -> String? {
        if tasks.isEmpty { return nothingRunningSummary }
        return agents ? agentsLine(tasks) : (Summary(tasks).line ?? nothingRunningSummary)
    }

    /// v0.37: what lands in a column, shown under its name while it has no card.
    /// `single`: one conversation and its threads, where a new session in Main clears Finished.
    static func emptyLine(_ column: Column, single: Bool) -> String {
        switch column {
        case .needsYou: "Work that has stopped to ask you something: a question, or an OK before it goes on."
        case .working: "Work an agent has handed off, such as a batch of subagents or a long job in the background."
        case .finished:
            single
                ? "What is done, failed or stopped. It clears when you start a new session in Main."
                : "What is done, failed or stopped. It clears when its session ends."
        }
    }

    /// v0.37: at zero nothing is coloured. Only Needs you with a card has its name in the waiting colour.
    static func nameColoured(_ column: Column, count: Int) -> Bool { column == .needsYou && count > 0 }
    /// A column's dot keeps its colour only while the column has a card.
    static func dotColoured(count: Int) -> Bool { count > 0 }
    /// The headline shows only when every column is empty.
    static func showsHeadline(_ tasks: [BoardTaskRow]) -> Bool {
        Column.allCases.allSatisfy { cards($0, in: tasks).isEmpty }
    }
    /// Narrow: a section with nothing in it is always open, so its line shows.
    static func sectionFolded(_ column: Column, folded: Set<Column>, count: Int) -> Bool {
        count > 0 && folded.contains(column)
    }

    /// Rule 41: the board says so plainly and shows nothing as current.
    static let cannotSee = "Cannot see the agents"
    static let cannotSeeDetail = "The gateway cannot be reached. The board fills in again when it is back."

    /// Whether the board can be believed right now.
    static func known(connected: Bool, received: Bool) -> Bool { connected && received }

    /// The switcher row's second line.
    static func switcherDetail(_ tasks: [BoardTaskRow], known: Bool) -> String {
        guard known else { return cannotSee }
        return Summary(tasks).line ?? nothingRunning
    }

    /// The agents view's header: "49 agents · 3 processes".
    static func agentsLine(_ tasks: [BoardTaskRow]) -> String? {
        let all = tasks.flatMap(\.agents)
        let processes = all.filter { $0.kind == .shell || $0.kind == .monitor }.count
        let agents = all.count - processes
        var parts: [String] = []
        if agents > 0 { parts.append(count(agents, "agent")) }
        if processes > 0 { parts.append(count(processes, "process", plural: "processes")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func count(_ n: Int, _ word: String, plural: String? = nil) -> String {
        "\(n) \(n == 1 ? word : plural ?? word + "s")"
    }

    /// Which view shows: the person's last choice, else the deployment's, else tasks (rule 31).
    static func view(chosen: String?, deployment: String) -> BoardViewKind {
        BoardViewKind(rawValue: chosen ?? deployment) ?? .tasks
    }

    // MARK: - the task board (rules 6 to 11)

    enum Column: String, CaseIterable, Identifiable {
        case needsYou, working, finished
        var id: String { rawValue }

        var title: String {
            switch self {
            case .needsYou: "Needs you"
            case .working: "Working"
            case .finished: "Finished"
            }
        }
    }

    /// How many finished cards show before "N earlier" (rule 11).
    static let finishedShown = 8

    /// The column's cards: the longest waiting first in Needs you, the
    /// newest first in Working and Finished.
    static func cards(_ column: Column, in tasks: [BoardTaskRow]) -> [BoardTaskRow] {
        switch column {
        case .needsYou: tasks.filter { $0.state == .needsYou }.sorted { $0.started < $1.started }
        case .working: tasks.filter { $0.state == .working }.sorted { $0.started > $1.started }
        case .finished: tasks.filter { $0.state == .finished }.sorted { ($0.ended ?? $0.started) > ($1.ended ?? $1.started) }
        }
    }

    /// The first `limit` of `items` and how many are left out.
    static func fold<T>(_ items: [T], limit: Int, open: Bool) -> (shown: [T], more: Int) {
        guard !open, items.count > limit else { return (items, 0) }
        return (Array(items.prefix(limit)), items.count - limit)
    }

    /// Who has it (rule 7): Main, a thread by number, and "closed" once
    /// that thread is gone, so the card is not taken for a newer thread's.
    /// `chatTitle` names a conversation where there is no Main.
    static func owner(_ task: BoardTaskRow, single: Bool, chatTitle: String? = nil) -> String {
        if let thread = task.thread {
            return "Thread \(thread)" + (task.ownerClosed ? ", closed" : "")
        }
        if single { return "Main" }
        let name = chatTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Conversation \(task.chat)"
        return name + (task.ownerClosed ? ", closed" : "")
    }

    static func ownerIcon(_ task: BoardTaskRow) -> String {
        task.thread == nil ? "bubble.left" : "arrow.triangle.branch"
    }

    /// "38 agents" on a card: only for work in progress (rule 7).
    static func agentsCount(_ task: BoardTaskRow) -> String? {
        guard task.state != .finished, !task.agents.isEmpty else { return nil }
        return count(task.agents.count, "agent")
    }

    /// How long it has run, for work in progress.
    static func running(_ task: BoardTaskRow, now: Date) -> String? {
        guard task.state != .finished, let start = SessionTime.parse(task.started) else { return nil }
        return SessionTime.age(since: start, now: now)
    }

    enum Mark: Equatable {
        case needsYou, working, done, failed, stopped, ended

        var symbol: String {
            switch self {
            case .needsYou: "hourglass"
            case .working: "sparkle"
            case .done: "checkmark"
            case .failed: "exclamationmark.triangle"
            case .stopped: "stop"
            case .ended: "powerplug"  // the plug out of its socket (rule 38)
            }
        }
    }

    static func mark(_ task: BoardTaskRow) -> Mark {
        switch task.state {
        case .needsYou: .needsYou
        case .working: .working
        case .finished:
            switch task.outcome {
            case .failed: .failed
            case .stopped: .stopped
            case .ended: .ended
            case .done, nil: .done
            }
        }
    }

    static func mark(_ agent: BoardAgentRow) -> Mark {
        switch agent.state {
        case .needsYou: .needsYou
        case .working: .working
        case .done: .done
        case .failed: .failed
        case .stopped: .stopped
        case .ended: .ended
        }
    }

    /// The card's one line (rules 7, 9 and 11): what is asked, what is
    /// happening, or how and when it ended. The words after the colon are
    /// the agent's or the engine's, shown as given.
    static func line(
        _ task: BoardTaskRow, brand: String = BrandPresentation.defaultName, calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let said = task.line?.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = (said?.isEmpty == false) ? said : nil
        switch mark(task) {
        case .needsYou: return words ?? "Needs you"
        case .working: return words ?? "Working"
        case .done: return ended("Done", task.ended, nil, calendar, locale)
        case .failed: return ended("Failed", task.ended, words, calendar, locale)
        case .stopped: return ended(stoppedByYou, task.ended, nil, calendar, locale)
        case .ended: return ended(interrupted, task.ended, interruptedWhy(task.endedWhy, brand: brand), calendar, locale)
        }
    }

    static let stoppedByYou = "Stopped by you"
    /// The fourth outcome (v0.37, rules 36 to 38): it ended without the
    /// person stopping it and without finishing, because what ran it went
    /// away. Never red, and never "Stopped by you".
    static let interrupted = "Interrupted"

    /// Why, where the gateway saw it (rule 37); nothing when it did not.
    /// `brand` is the app's name as the deployment gives it.
    static func interruptedWhy(_ why: BoardAgentRow.EndedWhy?, brand: String = BrandPresentation.defaultName) -> String? {
        switch why {
        case .restart: "\(brand) restarted"
        case .engine: "its conversation quit unexpectedly"
        case nil: nil
        }
    }

    private static func ended(_ word: String, _ stamp: String?, _ why: String?, _ calendar: Calendar, _ locale: Locale) -> String {
        var text = word
        if let date = SessionTime.parse(stamp) { text += " " + SessionTime.clock(date, calendar: calendar, locale: locale) }
        if let why { text += ": " + why }
        return text
    }

    // MARK: - a task opened (rules 21 to 24)

    /// "Working · reading 212 new responses".
    static func stateLine(
        _ task: BoardTaskRow, brand: String = BrandPresentation.defaultName, calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        switch task.state {
        case .needsYou: return "Needs you · " + line(task, brand: brand, calendar: calendar, locale: locale)
        case .working:
            let said = task.line?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return said.isEmpty ? "Working" : "Working · " + said
        case .finished: return line(task, brand: brand, calendar: calendar, locale: locale)
        }
    }

    /// "Started by Thread 1 · running 6 m · claude-haiku-5-5 × 36". Models
    /// only where the gateway named any; cost is not reported, so none.
    static func metaLine(_ task: BoardTaskRow, owner: String, now: Date) -> String {
        var parts = ["Started by \(owner)"]
        if let running = running(task, now: now) {
            parts.append("running \(running)")
        } else if let start = SessionTime.parse(task.started), let end = SessionTime.parse(task.ended) {
            parts.append("ran \(SessionTime.age(since: start, now: end).replacingOccurrences(of: "now", with: "under a minute"))")
        }
        let named = task.agents.compactMap(\.model)
        if !named.isEmpty {
            var order: [String] = []
            var counts: [String: Int] = [:]
            for model in named {
                if counts[model] == nil { order.append(model) }
                counts[model, default: 0] += 1
            }
            parts.append(order.map { "\(modelName($0)) × \(counts[$0] ?? 0)" }.joined(separator: ", "))
        }
        return parts.joined(separator: " · ")
    }

    /// "claude-haiku-5-5" reads "Haiku 5.5"; anything else is shown as given.
    static func modelName(_ id: String) -> String {
        var rest = id
        if let range = rest.range(of: "claude-") { rest = String(rest[range.upperBound...]) } else { return id }
        if let bracket = rest.firstIndex(of: "[") { rest = String(rest[..<bracket]) }
        var parts = rest.split(separator: "-").map(String.init)
        // A trailing date stamp is not part of the name.
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        guard let family = parts.first, !family.isEmpty, Int(family) == nil else { return id }
        let numbers = parts.dropFirst()
        guard numbers.allSatisfy({ Int($0) != nil }) else { return id }
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return numbers.isEmpty ? name : name + " " + numbers.joined(separator: ".")
    }

    /// The opened task's groups, trouble first (rule 23).
    enum Group: String, CaseIterable, Identifiable {
        // Interrupted is its own group after Failed (rule 39).
        case needsYou, failed, ended, working, stopped, finished
        var id: String { rawValue }

        var title: String {
            switch self {
            case .needsYou: "Need you"
            case .failed: "Failed"
            case .working: "Working"
            case .stopped: BoardPresentation.stoppedByYou
            case .ended: BoardPresentation.interrupted
            case .finished: "Finished"
            }
        }

        /// The word after "N more".
        var moreWord: String {
            switch self {
            case .needsYou: "waiting"
            case .failed: "failed"
            case .working: "working"
            case .stopped: "stopped"
            case .ended: "interrupted"
            case .finished: "finished"
            }
        }

        /// Finished starts folded; Stopped by you starts open, since it is
        /// how the person sees that a stop worked (rule 23).
        var startsFolded: Bool { self == .finished }

        /// A count tile always there, or only once it has something (rule 22).
        var tileAlways: Bool {
            switch self {
            case .needsYou, .working, .finished, .failed: true
            case .stopped, .ended: false
            }
        }

        init(_ state: BoardAgentRow.State) {
            switch state {
            case .needsYou: self = .needsYou
            case .failed: self = .failed
            case .working: self = .working
            case .stopped: self = .stopped
            case .ended: self = .ended
            case .done: self = .finished
            }
        }
    }

    /// How many rows of a long group show before "N more" (rule 23).
    static let groupShown = 6

    /// The agents of `task` in `group`, in the order they started.
    static func agents(_ group: Group, in task: BoardTaskRow) -> [BoardAgentRow] {
        task.agents.filter { Group($0.state) == group }
    }

    /// The count tiles, in the order drawn (DA3; no Queued: the engine holds no queue).
    static func tiles(_ task: BoardTaskRow) -> [(group: Group, count: Int)] {
        let order: [Group] = [.needsYou, .working, .finished, .failed, .ended, .stopped]
        return order.compactMap { group in
            let n = agents(group, in: task).count
            return group.tileAlways || n > 0 ? (group, n) : nil
        }
    }

    /// The groups with anyone in them, trouble first.
    static func groups(_ task: BoardTaskRow) -> [(group: Group, agents: [BoardAgentRow])] {
        Group.allCases.compactMap { group in
            let members = agents(group, in: task)
            return members.isEmpty ? nil : (group, members)
        }
    }

    /// An agent's kind in a word (rule 24).
    static func kind(_ agent: BoardAgentRow) -> String {
        switch agent.kind {
        case .agent: "Subagent"
        case .workflow: "Workflow agent"
        case .shell: "Process"
        case .monitor: "Monitor"
        }
    }

    /// How long an agent has run, or ran.
    static func time(_ agent: BoardAgentRow, now: Date) -> String? {
        guard let start = SessionTime.parse(agent.started) else { return nil }
        return SessionTime.age(since: start, now: SessionTime.parse(agent.ended) ?? now)
    }

    /// An agent's line: what it is doing while it works, why it failed.
    static func detail(_ agent: BoardAgentRow, brand: String = BrandPresentation.defaultName) -> String? {
        switch agent.state {
        case .failed: agent.reason
        case .working, .needsYou: agent.step
        case .ended: interruptedWhy(agent.endedWhy, brand: brand)
        case .done, .stopped: nil
        }
    }

    /// Whether Stop all is offered: something on the task can still be stopped.
    static func canStopAll(_ task: BoardTaskRow) -> Bool { task.agents.contains { $0.canStop } }

    /// Stop all asks first (rule 26).
    static func stopAllQuestion(_ task: BoardTaskRow) -> String {
        let open = task.agents.filter { $0.state == .working || $0.state == .needsYou }.count
        return "Stop \(open == 1 ? "the agent" : "all \(open) agents") on \u{201C}\(task.name)\u{201D}? What they have done so far stays."
    }

    // MARK: - the agents view (rules 28 and 29)

    enum AgentColumn: String, CaseIterable, Identifiable {
        case needsYou, working, finished, stoppedOrFailed
        var id: String { rawValue }

        var title: String {
            switch self {
            case .needsYou: "Needs you"
            case .working: "Working"
            case .finished: "Finished"
            case .stoppedOrFailed: "Stopped or failed"
            }
        }

        init(_ state: BoardAgentRow.State) {
            switch state {
            case .needsYou: self = .needsYou
            case .working: self = .working
            case .done: self = .finished
            case .failed, .stopped, .ended: self = .stoppedOrFailed
            }
        }
    }

    struct AgentGroup: Equatable, Identifiable {
        let task: BoardTaskRow
        let agents: [BoardAgentRow]
        var id: String { task.id }
    }

    /// How many of a group's agents show before "N more" (rule 29).
    static let agentsShown = 3

    /// `column`'s agents under their tasks, in the board's order.
    static func agentGroups(_ column: AgentColumn, in tasks: [BoardTaskRow]) -> [AgentGroup] {
        tasks.compactMap { task in
            let members = task.agents.filter { AgentColumn($0.state) == column }
            return members.isEmpty ? nil : AgentGroup(task: task, agents: members)
        }
    }

    static func agentCount(_ column: AgentColumn, in tasks: [BoardTaskRow]) -> Int {
        tasks.reduce(0) { $0 + $1.agents.filter { AgentColumn($0.state) == column }.count }
    }

    /// An agent card's second line: its model where named, else its kind.
    static func agentCardNote(_ agent: BoardAgentRow) -> String {
        agent.model.map(modelName) ?? kind(agent)
    }

    /// An agent card's words: what it needs or why it stopped, with what it is.
    static func agentCardTitle(_ agent: BoardAgentRow) -> String {
        switch agent.state {
        case .failed: agent.reason.map { "\(agent.description): \($0)" } ?? agent.description
        case .stopped: "\(agent.description): \(stoppedByYou.lowercased())"
        case .ended: "\(agent.description): \(interrupted.lowercased())"
        case .needsYou, .working, .done: agent.description
        }
    }

    /// Under the Finished columns: when they clear (rule 38). A single
    /// presentation is the one with a Main session; elsewhere each
    /// conversation is its own session.
    static func clearsNote(single: Bool) -> String {
        single ? "Clears when you close the Main session" : "Clears when its session ends"
    }

    // MARK: - width (rules 32 and 33)

    /// Below this the columns become sections of one list.
    static let columnsMinWidth: CGFloat = 720

    static func isWide(_ width: CGFloat) -> Bool { width >= columnsMinWidth }

    // MARK: - the keyboard (done-when 16)

    /// The next card from `current` by `delta` in `order`; the first when none is chosen.
    static func step(from current: String?, by delta: Int, in order: [String]) -> String? {
        guard !order.isEmpty else { return nil }
        guard let current, let index = order.firstIndex(of: current) else { return delta < 0 ? order.last : order.first }
        return order[min(max(index + delta, 0), order.count - 1)]
    }
}

// MARK: - the model

extension AppModel {
    /// The gateway offers the Board. Where it does not (an older gateway,
    /// or `[board] enabled = false`), nothing in the app mentions it (rule 5).
    var boardOffered: Bool { hello?.capabilities.contains(BoardSnapshot.capability) == true }

    /// The board can be believed: connected, and its snapshot has arrived.
    var boardKnown: Bool { BoardPresentation.known(connected: connection == .connected, received: board.received) }

    /// What the board draws: nothing while it cannot know (rule 41).
    var boardTasks: [BoardTaskRow] { boardKnown ? board.tasks : [] }

    var boardView: BoardViewKind {
        BoardPresentation.view(chosen: settings.boardView, deployment: board.deploymentView)
    }

    /// The views watch this model; the choice is kept in the settings, which they do not watch.
    func setBoardView(_ view: BoardViewKind) {
        objectWillChange.send()
        settings.boardView = view.rawValue
    }

    /// A window page owns the viewer column: a space, or the Board.
    var windowPageOpen: Bool { openSpace != nil || boardOpen }

    /// Choose Board in the switcher: the viewer shows it, wide (rule 3).
    func openBoard() {
        guard boardOffered else { return }
        if openSpace != nil { setOpenSpace(nil) }
        showBoard()
        boardTaskOpen = nil
        boardStopProblem = nil
        if viewerFocus == nil, let chat = shownChat {
            toggleFocus(chat: chat)
            boardBeganFocus = true
        }
    }

    /// Back to Work: the window is as it was before the Board.
    func closeBoard() {
        guard boardOpen else { return }
        hideBoard()
        boardTaskOpen = nil
        boardStopAllAsking = nil
        if boardBeganFocus { endFocus() }
        boardBeganFocus = false
    }

    /// Open a task's page, or with `nil` go back to the board (rule 20).
    func showBoardTask(_ id: String?) {
        boardTaskOpen = id
        boardStopProblem = nil
    }

    /// Tasks that left the Board: a page open on one goes back to the board.
    func boardTasksLeft(_ ids: [String]) {
        if let open = boardTaskOpen, ids.contains(open) { boardTaskOpen = nil }
        if let asking = boardStopAllAsking, ids.contains(asking) { boardStopAllAsking = nil }
    }

    /// Whether the conversation that owns `task` can be shown: it is in
    /// the list still (a closed thread's is in History).
    func canOpenConversation(of task: BoardTaskRow) -> Bool {
        chats.contains { $0.chat == task.chat }
    }

    /// Go to the conversation that owns `task`: where its question waits
    /// (rule 14a), or a closed thread in History (rule 38). The Board
    /// stays where it is, as wide as it was.
    func openConversation(of task: BoardTaskRow) {
        guard canOpenConversation(of: task) else { return }
        let wide = layoutFocused
        closeDocumentView()
        if shownChat != task.chat { open(chat: task.chat) }
        if wide, viewerFocus == nil, let chat = shownChat { toggleFocus(chat: chat) }
        // The question is answered there: the composer is ready to type in.
        requestComposerFocus()
    }

    /// Who has `task`, as its card says.
    func boardOwner(_ task: BoardTaskRow) -> String {
        BoardPresentation.owner(
            task, single: isSinglePresentation, chatTitle: chats.first { $0.chat == task.chat }?.title)
    }

    /// Stop one agent. It does not ask (rule 26).
    func stopBoardAgent(task: String, agent: String) {
        sendBoardStop(BoardStop(task: task, agent: agent, id: Self.requestId()))
    }

    /// Stop all: `confirmed` once the person has said yes (rule 26).
    func stopBoardTask(_ task: String, confirmed: Bool) {
        guard confirmed else { boardStopAllAsking = task; return }
        boardStopAllAsking = nil
        sendBoardStop(BoardStop(task: task, id: Self.requestId()))
    }

    private func sendBoardStop(_ stop: BoardStop) {
        guard boardKnown else { return }
        boardStopProblem = nil
        if let id = stop.id { boardStopsPending[id] = stop }
        send(.boardStop(stop))
    }

    /// A stop for this agent (or for its whole task) is out and unanswered.
    func isStopping(task: String, agent: String) -> Bool {
        boardStopsPending.values.contains { $0.task == task && ($0.agent == nil || $0.agent == agent) }
    }

    /// A task's row arrived: a stop is answered once what it named can no longer be stopped.
    func boardTaskArrived(_ task: BoardTaskRow) {
        let stoppable = Set(task.agents.filter(\.canStop).map(\.id))
        boardStopsPending = boardStopsPending.filter { _, stop in
            guard stop.task == task.id else { return true }
            if let agent = stop.agent { return stoppable.contains(agent) }
            return !stoppable.isEmpty
        }
    }

    /// The gateway refused a stop: its reason shows on the task's page.
    func applyBoardError(_ error: ErrorMessage) {
        guard let id = error.id, boardStopsPending.removeValue(forKey: id) != nil else { return }
        boardStopProblem = error.message
    }

    /// The connection went: the board no longer knows (rule 41).
    func boardLostGateway() {
        board.lost()
        boardStopsPending = [:]
        boardStopAllAsking = nil
    }
}
