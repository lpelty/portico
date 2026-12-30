import Foundation

// The Board (v0.36, Bill's spec 2026-12-23, screens DA1 to DA5 and DB1):
// every piece of work a conversation handed off, and the agents on it.
// The gateway observes; this file holds what it sent and works out the
// words and the groupings the screens draw. Nothing here decides a state.
// v0.38 adds work no conversation starts (DA2a): the Scheduled column, a
// run's card with Answer, and the runs that left the Board earlier.

/// The Board as the gateway last sent it.
struct BoardState: Equatable {
    /// In the order the gateway first named each.
    private(set) var tasks: [BoardTaskRow] = []
    /// A `board.snapshot` has arrived on this connection: until then
    /// nothing is known, and nothing is drawn as current.
    private(set) var received = false
    /// The view the deployment opens first: `tasks` or `agents`.
    private(set) var deploymentView = "tasks"
    /// v0.38: the scheduled work waiting to run, in the gateway's order.
    private(set) var jobs: [BoardJobRow] = []
    /// A `board.schedule` has arrived on this connection. A gateway
    /// without `board.v2`, or one no deployment has reported a schedule to,
    /// never sends one, and the Board has no Scheduled column.
    private(set) var scheduleKnown = false
    /// v0.38: the runs that left the Board, newest first, as far back as was asked for.
    private(set) var earlier: [BoardEarlierRow] = []
    /// The gateway has older ones than these.
    private(set) var earlierMore = false
    /// The last page's cursor, sent back as it came for the next page.
    private(set) var earlierCursor: String?
    /// A first page has arrived: an empty list is then known to be empty.
    private(set) var earlierLoaded = false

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

    /// The schedule, whole: it replaces what was held.
    mutating func replaceSchedule(_ jobs: [BoardJobRow]) {
        self.jobs = jobs
        scheduleKnown = true
    }

    /// One more page of earlier runs, older than those held.
    mutating func addEarlier(_ page: BoardHistory) {
        earlier += page.runs
        earlierCursor = page.cursor
        // Without a cursor there is no way to ask for the next page.
        earlierMore = page.more && page.cursor != nil
        earlierLoaded = true
    }

    /// The earlier list is out of date (runs just left the Board): it is asked for again.
    mutating func forgetEarlier() {
        earlier = []
        earlierMore = false
        earlierCursor = nil
        earlierLoaded = false
    }

    /// The connection went: what is held may no longer be so.
    mutating func lost() {
        tasks = []
        received = false
        jobs = []
        scheduleKnown = false
        forgetEarlier()
    }

    func task(_ id: String) -> BoardTaskRow? { tasks.first { $0.id == id } }
}

/// v0.38: the gateway refused an Answer for `task`, and why.
struct BoardAnswerRefusal: Equatable {
    let task: String
    let message: String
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
        case .scheduled: "Work that runs on a schedule. Each card says when it runs next."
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
    /// The headline shows only when every column is empty, Scheduled included.
    static func showsHeadline(_ tasks: [BoardTaskRow], jobs: [BoardJobRow] = []) -> Bool {
        jobs.isEmpty && Column.allCases.allSatisfy { cards($0, in: tasks).isEmpty }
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
        /// In the order drawn (rule 6, without To do). Scheduled holds
        /// jobs, not tasks: `cards` has none for it.
        case needsYou, working, scheduled, finished
        var id: String { rawValue }

        var title: String {
            switch self {
            case .needsYou: "Needs you"
            case .working: "Working"
            case .scheduled: "Scheduled"
            case .finished: "Finished"
            }
        }
    }

    /// The columns drawn (v0.38): Scheduled only where the gateway sent a
    /// schedule. An older gateway never does, and the Board is as it was.
    static func columns(scheduleKnown: Bool) -> [Column] {
        Column.allCases.filter { $0 != .scheduled || scheduleKnown }
    }

    /// Narrow, the sections that start folded (rule 32).
    static let sectionsStartFolded: Set<Column> = [.scheduled, .finished]

    /// How many finished cards show before "N earlier" (rule 11).
    static let finishedShown = 8

    /// The column's cards: the longest waiting first in Needs you, the
    /// newest first in Working and Finished.
    static func cards(_ column: Column, in tasks: [BoardTaskRow]) -> [BoardTaskRow] {
        switch column {
        case .needsYou: tasks.filter { $0.state == .needsYou }.sorted { $0.started < $1.started }
        case .working: tasks.filter { $0.state == .working }.sorted { $0.started > $1.started }
        case .scheduled: []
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
        // A run's owner is the agent it runs as, named by the deployment (v0.38).
        guard let chat = task.chat else { return task.owner ?? "" }
        if let thread = task.thread {
            return "Thread \(thread)" + (task.ownerClosed ? ", closed" : "")
        }
        if single { return mainName }
        let name = chatTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Conversation \(chat)"
        return name + (task.ownerClosed ? ", closed" : "")
    }

    static let mainName = "Main"
    static let mainIcon = "bubble.left"
    /// A purpose-built agent's mark (DA2a), on a run's card and a scheduled job's.
    static let agentIcon = "person.crop.square"

    static func ownerIcon(_ task: BoardTaskRow) -> String {
        if task.isRun { return ownerIcon(named: task.owner ?? "") }
        return task.thread == nil ? mainIcon : "arrow.triangle.branch"
    }

    /// The mark for an owner the deployment named: Main's own where it says Main.
    static func ownerIcon(named owner: String) -> String {
        owner.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(mainName) == .orderedSame ? mainIcon : agentIcon
    }

    // MARK: - scheduled work (rule 10, DA2a)

    /// When a job next runs (rule 10): the deployment's own words where it
    /// gave any, shown as given; else its time, as "Today 2:30 PM",
    /// "Tomorrow 8:00 AM", a weekday within a week, then the date. A time
    /// that has passed says "Was due" first: the job is still listed.
    static func whenLine(_ job: BoardJobRow, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if let words = words(job) { return words }
        guard let date = job.nextRunDate else { return "" }
        let time = SessionTime.clock(date, calendar: calendar, locale: locale)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let dated = "\(SessionTime.day(date, withYear: !sameYear, calendar: calendar, locale: locale)), \(time)"
        if date < now {
            switch days {
            case 0: return "Was due today \(time)"
            case -1: return "Was due yesterday \(time)"
            default: return "Was due \(dated)"
            }
        }
        switch days {
        case 0: return "Today \(time)"
        case 1: return "Tomorrow \(time)"
        case 2...6:
            let weekday = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).weekday(.wide)
            return "\(weekday.format(date)) \(time)"
        default: return dated
        }
    }

    /// The mark before it: a repeat for a schedule in words, a calendar for a single time.
    static func whenSymbol(_ job: BoardJobRow) -> String { words(job) == nil ? "calendar" : "repeat" }

    private static func words(_ job: BoardJobRow) -> String? {
        let said = job.when?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return said.isEmpty ? nil : said
    }

    // MARK: - answering a run's question (rule 14a)

    typealias AnswerChoice = BoardAnswer.Where

    /// Where Answer goes when the person just presses it: a new thread
    /// while a slot is free; nothing at the limit, where they must choose;
    /// Main where the deployment has no threads.
    static func answerDefault(threadsOpen: Int, limit: Int, threadsOn: Bool) -> AnswerChoice? {
        guard threadsOn else { return .main }
        return threadsOpen < limit ? .thread : nil
    }

    /// The Answer button's words, and each menu row's. Without a default it
    /// only opens the menu. `single`: there is a Main to name.
    static func answerTitle(_ choice: AnswerChoice?, single: Bool) -> String {
        switch choice {
        case .thread: "Answer in a new thread"
        case .main: single ? "Answer in \(mainName)" : "Answer in a conversation"
        case nil: "Answer"
        }
    }

    /// The Answer button's hover: where the question will open. With no
    /// choice, the menu's.
    static func answerTip(_ choice: AnswerChoice?, single: Bool) -> String {
        switch choice {
        case .thread: "The question opens in a new thread"
        case .main: single ? "The question opens in \(mainName)" : "The question opens in your newest conversation"
        case nil: "Choose where to answer"
        }
    }

    /// Under the card's line at the thread limit: why there is no default.
    static func answerAtLimit(limit: Int) -> String {
        let words = ["One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"]
        let number = (1...words.count).contains(limit) ? words[limit - 1] : "\(limit)"
        return "\(number) \(limit == 1 ? "thread is" : "threads are") open. Answer in \(mainName), or close a thread first."
    }

    /// One row of the Answer menu. At the thread limit the new thread's
    /// row is there and cannot be chosen.
    struct AnswerRow: Equatable, Identifiable {
        let choice: AnswerChoice
        let title: String
        let enabled: Bool
        var id: String { choice.rawValue }
    }

    /// What a card, and the opened task, offer for a run's question.
    enum AnswerOffer: Equatable {
        /// Nothing to answer from the Board.
        case none
        /// The question is in no conversation yet. `title` is the button's
        /// words; pressing it answers in `choice`, or with none only opens
        /// the menu. `menu` is empty where there is one place to answer in.
        /// `note` says why there is no default.
        case choose(title: String, choice: AnswerChoice?, menu: [AnswerRow], note: String?)
        /// The question waits in this conversation: the card goes there.
        case goTo(chat: Int)
    }

    static func answerOffer(_ task: BoardTaskRow, threadsOpen: Int, limit: Int, threadsOn: Bool, single: Bool) -> AnswerOffer {
        guard task.isRun, task.state == .needsYou else { return .none }
        if let chat = task.askedIn { return .goTo(chat: chat) }
        guard task.canAnswer else { return .none }
        let choice = answerDefault(threadsOpen: threadsOpen, limit: limit, threadsOn: threadsOn)
        guard threadsOn else { return .choose(title: answerTitle(choice, single: single), choice: choice, menu: [], note: nil) }
        let menu = [
            AnswerRow(choice: .thread, title: answerTitle(.thread, single: single), enabled: choice != nil),
            AnswerRow(choice: .main, title: answerTitle(.main, single: single), enabled: true),
        ]
        return .choose(
            title: answerTitle(choice, single: single), choice: choice, menu: menu,
            note: choice == nil ? answerAtLimit(limit: limit) : nil)
    }

    /// What a key does on a run's opened task: Return answers where the
    /// default is (or goes to the question); `menu` is the key that asks
    /// for the menu, which Return also opens when there is no default.
    enum AnswerKey: Equatable {
        case answer(AnswerChoice)
        case openMenu
        case goTo
    }

    static func answerKey(_ offer: AnswerOffer, menu wantsMenu: Bool) -> AnswerKey? {
        switch offer {
        case .none: return nil
        case .goTo: return wantsMenu ? nil : .goTo
        case .choose(_, let choice, let menu, _):
            if wantsMenu { return menu.isEmpty ? nil : .openMenu }
            if let choice { return .answer(choice) }
            return menu.isEmpty ? nil : .openMenu
        }
    }

    /// The menu's row the keyboard starts on: the first that can be chosen.
    static func answerMenuStart(_ rows: [AnswerRow]) -> Int { rows.firstIndex { $0.enabled } ?? 0 }

    /// The next row that can be chosen from `index` by `delta`; where there is none, `index`.
    static func answerMenuStep(from index: Int, by delta: Int, in rows: [AnswerRow]) -> Int {
        var next = index + delta
        while rows.indices.contains(next) {
            if rows[next].enabled { return next }
            next += delta
        }
        return index
    }

    // MARK: - earlier runs (rule 38)

    /// The link under Finished, and the page's name.
    static let earlierTitle = "Earlier runs"
    static let earlierEmpty = "No earlier runs"
    static let earlierEmptyDetail = "Scheduled work that has left Finished is kept here."
    static let earlierMore = "Show more"
    /// How many runs a page of earlier holds; the gateway's own figure.
    static let earlierPage = 20

    /// The link shows only where the gateway keeps earlier runs (`board.v2`).
    static func showsEarlierLink(runsOffered: Bool) -> Bool { runsOffered }

    static func mark(_ outcome: BoardTaskRow.Outcome) -> Mark {
        switch outcome {
        case .done: .done
        case .failed: .failed
        case .stopped: .stopped
        case .ended: .ended
        }
    }

    /// How and when an earlier run ended: today by the clock, else with its date.
    static func earlierLine(
        _ run: BoardEarlierRow, now: Date, calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        var text: String
        switch run.outcome {
        case .done: text = "Done"
        case .failed: text = "Failed"
        case .stopped: text = stoppedByYou
        case .ended: text = interrupted
        }
        if let date = SessionTime.parse(run.ended) {
            let time = SessionTime.clock(date, calendar: calendar, locale: locale)
            if calendar.isDate(date, inSameDayAs: now) {
                text += " \(time)"
            } else {
                let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
                text += " \(SessionTime.day(date, withYear: !sameYear, calendar: calendar, locale: locale)), \(time)"
            }
        }
        let why = run.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if run.outcome == .failed, !why.isEmpty { text += ": " + why }
        return text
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
        // A run of a scheduled job says on what schedule, in the deployment's words (rule 21).
        let schedule = task.when?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if task.isRun, !schedule.isEmpty { parts[0] += ", on a schedule: \(schedule)" }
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

    /// An agent's kind in a word (rule 24). A run is the purpose-built
    /// agent it runs as, by name: `task` is the run's own.
    static func kind(_ agent: BoardAgentRow, in task: BoardTaskRow? = nil) -> String {
        switch agent.kind {
        case .agent: "Subagent"
        case .workflow: "Workflow agent"
        case .shell: "Process"
        case .monitor: "Monitor"
        case .run: task?.owner.flatMap { $0.isEmpty ? nil : $0 } ?? "Run"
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
    static func canStopAll(_ task: BoardTaskRow) -> Bool { task.canStop || task.agents.contains { $0.canStop } }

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
    static func agentCardNote(_ agent: BoardAgentRow, in task: BoardTaskRow? = nil) -> String {
        agent.model.map(modelName) ?? kind(agent, in: task)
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

    /// v0.38: the gateway reports work outside a conversation (`board.v2`).
    var boardRunsOffered: Bool { boardOffered && hello?.capabilities.contains(BoardSchedule.capability) == true }

    /// The scheduled work waiting to run; nothing while the board cannot know.
    var boardJobs: [BoardJobRow] { boardKnown ? board.jobs : [] }

    /// The columns drawn: Scheduled only once the gateway has sent a schedule.
    var boardColumns: [BoardPresentation.Column] {
        BoardPresentation.columns(scheduleKnown: boardKnown && board.scheduleKnown)
    }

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
        boardEarlierOpen = false
        boardStopProblem = nil
        if viewerFocus == nil, let chat = shownChat {
            toggleFocus(chat: chat)
            boardBeganFocus = true
            boardFocusChats = [chat]
        }
    }

    /// Back to Work: the window is as it was before the Board.
    func closeBoard() {
        guard boardOpen else { return }
        hideBoard()
        boardTaskOpen = nil
        boardEarlierOpen = false
        boardStopAllAsking = nil
        if boardBeganFocus { endBoardFocus() }
        boardBeganFocus = false
    }

    /// Open a task's page, or with `nil` go back to the board (rule 20).
    func showBoardTask(_ id: String?) {
        boardTaskOpen = id
        boardStopProblem = nil
        if id != nil { boardEarlierOpen = false }
    }

    /// Tasks that left the Board: a page open on one goes back to the board.
    func boardTasksLeft(_ ids: [String]) {
        if let open = boardTaskOpen, ids.contains(open) { boardTaskOpen = nil }
        if let asking = boardStopAllAsking, ids.contains(asking) { boardStopAllAsking = nil }
        let gone = Set(ids)
        boardAnswersPending = boardAnswersPending.filter { !gone.contains($0.value.task) }
        if let refused = boardAnswerRefused, gone.contains(refused.task) { boardAnswerRefused = nil }
        // v0.38: the runs among them are now earlier ones, so the list held is out of date.
        guard boardRunsOffered else { return }
        board.forgetEarlier()
        boardEarlierAsked = nil
        if boardEarlierOpen { loadEarlier() }
    }

    /// Whether the conversation that owns `task` can be shown: it is in
    /// the list still (a closed thread's is in History).
    func canOpenConversation(of task: BoardTaskRow) -> Bool {
        // No conversation owns a run (rule 25).
        guard let chat = task.chat else { return false }
        return chats.contains { $0.chat == chat }
    }

    /// Go to the conversation that owns `task`: where its question waits
    /// (rule 14a), or a closed thread in History (rule 38). The Board
    /// stays where it is, as wide as it was.
    func openConversation(of task: BoardTaskRow) {
        guard canOpenConversation(of: task), let chat = task.chat else { return }
        showConversationBesideBoard(chat)
    }

    /// Show `chat` with the Board where it is, as wide as it was.
    private func showConversationBesideBoard(_ chat: Int) {
        let wide = layoutFocused
        closeDocumentView()
        if shownChat != chat { open(chat: chat) }
        if wide, viewerFocus == nil, let shown = shownChat {
            toggleFocus(chat: shown)
            if boardBeganFocus { boardFocusChats.insert(shown) }
        }
        // The question is answered there: the composer is ready to type in.
        requestComposerFocus()
    }

    // MARK: v0.38: a run's question (rule 14a)

    /// Where Answer goes when the person just presses it; `nil` at the thread limit.
    var boardAnswerDefault: BoardPresentation.AnswerChoice? {
        BoardPresentation.answerDefault(threadsOpen: threads.open.count, limit: threads.limit, threadsOn: threadsOn)
    }

    /// The thread limit is reached: Answer has no default, and the card says why.
    var boardAnswerAtLimit: Bool { threadsOn && boardAnswerDefault == nil }

    /// What `task`'s card and page offer for its question, as things stand in this window.
    func boardAnswerOffer(_ task: BoardTaskRow) -> BoardPresentation.AnswerOffer {
        let offer = BoardPresentation.answerOffer(
            task, threadsOpen: threads.open.count, limit: threads.limit, threadsOn: threadsOn, single: isSinglePresentation)
        // A conversation that is no longer listed cannot be gone to.
        if case .goTo = offer, boardQuestionChat(of: task) == nil { return .none }
        return offer
    }

    /// The conversation a run's question was put in, where it can be gone to.
    func boardQuestionChat(of task: BoardTaskRow) -> Int? {
        guard task.isRun, task.state == .needsYou, let chat = task.askedIn, chats.contains(where: { $0.chat == chat }) else { return nil }
        return chat
    }

    /// That conversation by the name the person knows: Main, or a thread by number.
    func boardConversationName(_ chat: Int) -> String {
        let summary = chats.first { $0.chat == chat }
        if let slot = summary?.thread?.slot { return "Thread \(slot)" }
        if isSinglePresentation { return BoardPresentation.mainName }
        return summary?.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Conversation \(chat)"
    }

    /// Go to the conversation a run's question is waiting in.
    func openBoardQuestion(of task: BoardTaskRow) {
        guard let chat = boardQuestionChat(of: task) else { return }
        showConversationBesideBoard(chat)
    }

    /// Answer a run's question in a new thread or in Main. The gateway
    /// puts the question there; the row that names the conversation then
    /// takes the person to it.
    func answerOnBoard(_ task: String, where choice: BoardPresentation.AnswerChoice) {
        guard boardKnown, board.task(task)?.canAnswer == true, !isAnsweringOnBoard(task) else { return }
        if boardAnswerRefused?.task == task { boardAnswerRefused = nil }
        let id = Self.requestId()
        boardAnswersPending[id] = BoardAnswer(task: task, where: choice, id: id)
        send(.boardAnswer(BoardAnswer(task: task, where: choice, id: id)))
    }

    /// An Answer for this task is out and the gateway has not said where the question is.
    func isAnsweringOnBoard(_ task: String) -> Bool {
        boardAnswersPending.values.contains { $0.task == task }
    }

    /// Why the gateway refused the last Answer for this task.
    func boardAnswerProblem(_ task: String) -> String? {
        boardAnswerRefused?.task == task ? boardAnswerRefused?.message : nil
    }

    // MARK: v0.38: earlier runs (rule 38)

    /// Open the page of runs that left the Board, or go back to the board.
    func showBoardEarlier(_ shown: Bool = true) {
        guard shown else { boardEarlierOpen = false; return }
        guard boardRunsOffered else { return }
        boardTaskOpen = nil
        boardEarlierOpen = true
        if !board.earlierLoaded { loadEarlier() }
    }

    /// Ask for the next page of earlier runs: the newest first, then older
    /// with the cursor the last page gave. One page is asked for at a time.
    func loadEarlier() {
        guard boardKnown, boardRunsOffered, boardEarlierAsked == nil else { return }
        guard !board.earlierLoaded || board.earlierMore else { return }
        let id = Self.requestId()
        boardEarlierAsked = id
        send(.boardEarlier(BoardEarlier(cursor: board.earlierCursor, id: id)))
    }

    /// A page arrived. Only the one this window asked for is added: its
    /// cursor is the one the next page is asked with.
    func boardHistoryArrived(_ page: BoardHistory) {
        guard let asked = boardEarlierAsked, page.id == asked else { return }
        boardEarlierAsked = nil
        board.addEarlier(page)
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
        // v0.38: an Answer is answered once the question is in a conversation
        // (or is no longer asked): this window's own Answer then goes there.
        guard !task.canAnswer else { return }
        let answered = boardAnswersPending.filter { $0.value.task == task.id }
        if boardAnswerRefused?.task == task.id { boardAnswerRefused = nil }
        guard !answered.isEmpty else { return }
        for id in answered.keys { boardAnswersPending[id] = nil }
        openBoardQuestion(of: task)
    }

    /// The gateway refused a stop: its reason shows on the task's page.
    func applyBoardError(_ error: ErrorMessage) {
        guard let id = error.id else { return }
        if boardStopsPending.removeValue(forKey: id) != nil { boardStopProblem = error.message }
        // v0.38: a refused Answer says why on its card; a refused page of earlier just ends its wait.
        if let answer = boardAnswersPending.removeValue(forKey: id) {
            boardAnswerRefused = BoardAnswerRefusal(task: answer.task, message: error.message)
        }
        if boardEarlierAsked == id { boardEarlierAsked = nil }
    }

    /// The connection went: the board no longer knows (rule 41).
    func boardLostGateway() {
        board.lost()
        boardStopsPending = [:]
        boardStopAllAsking = nil
        boardAnswersPending = [:]
        boardAnswerRefused = nil
        boardEarlierAsked = nil
    }
}
