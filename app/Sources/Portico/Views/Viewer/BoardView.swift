import SwiftUI

// The Board in the viewer column (v0.36; Bill's screens DA2a, DA3, DA4,
// DA5 and DB1, read without Scheduled, To do and Answer, which come with
// v0.37 and v0.38). Everything drawn here is `BoardPresentation`'s reading
// of the gateway's rows; nothing here decides a state. Nothing is dragged:
// cards move when something happens (rule 13).

/// The viewer column while the Board is the place: its header, then the
/// task board, the agents view, or one task opened.
struct BoardViewer: View {
    let chat: Int?
    @EnvironmentObject private var model: AppModel
    @State private var headerWidth: CGFloat = 0
    /// The task Back came from, for Forward.
    @State private var forwardTask: String?
    /// The card or row the keyboard is on.
    @State private var selection: String?
    @FocusState private var focused: Bool

    private var openTask: BoardTaskRow? {
        guard model.boardKnown, let id = model.boardTaskOpen else { return nil }
        return model.board.task(id)
    }

    var body: some View {
        VStack(spacing: 0) {
            BoardHeader(chat: chat, task: openTask, width: headerWidth, forwardTask: forwardTask, back: back, forward: forward)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidth = $0 }
            Rectangle().fill(Theme.border).frame(height: 1)
            GeometryReader { geometry in
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    content(wide: BoardPresentation.isWide(geometry.size.width), now: timeline.date)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .background(Theme.panel)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(phases: [.down, .repeat]) { press in handle(press) }
        .onChange(of: model.boardTaskOpen) { selection = nil }
        .onChange(of: model.boardView) { selection = nil }
        .confirmationDialog(
            stopAllTask.map(BoardPresentation.stopAllQuestion) ?? "",
            isPresented: Binding(get: { stopAllTask != nil }, set: { if !$0 { model.boardStopAllAsking = nil } }),
            titleVisibility: .visible
        ) {
            Button("Stop all", role: .destructive) {
                if let task = stopAllTask { model.stopBoardTask(task.id, confirmed: true) }
            }
            Button("Cancel", role: .cancel) { model.boardStopAllAsking = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(BoardPresentation.title)
    }

    private var stopAllTask: BoardTaskRow? { model.boardStopAllAsking.flatMap { model.board.task($0) } }

    @ViewBuilder
    private func content(wide: Bool, now: Date) -> some View {
        if !model.boardKnown {
            BoardNotice(title: BoardPresentation.cannotSee, detail: BoardPresentation.cannotSeeDetail, symbol: "bolt.horizontal.circle")
        } else if let task = openTask {
            BoardTaskPage(task: task, wide: wide, now: now, selection: focused ? selection : nil)
        } else if model.boardTasks.isEmpty {
            // v0.37 (PORT-159): the empty Board keeps its columns, each saying what lands there.
            BoardTasksView(tasks: [], wide: wide, now: now, selection: nil)
        } else if model.boardView == .agents {
            BoardAgentsView(tasks: model.boardTasks, wide: wide, now: now, selection: focused ? selection : nil)
        } else {
            BoardTasksView(tasks: model.boardTasks, wide: wide, now: now, selection: focused ? selection : nil)
        }
    }

    private func back() {
        guard let open = model.boardTaskOpen else { return }
        forwardTask = open
        model.showBoardTask(nil)
    }

    private func forward() {
        guard let task = forwardTask, model.board.task(task) != nil else { return }
        forwardTask = nil
        model.showBoardTask(task)
    }

    // MARK: the keyboard (done-when 16)

    /// What the arrows move through, in the order drawn.
    private var order: [String] {
        guard model.boardKnown else { return [] }
        if let task = openTask {
            return BoardPresentation.groups(task).flatMap { $0.agents.map(\.id) }
        }
        if model.boardView == .agents {
            return BoardPresentation.AgentColumn.allCases.flatMap { column in
                BoardPresentation.agentGroups(column, in: model.boardTasks).flatMap { group in group.agents.map { "\(group.task.id)|\($0.id)" } }
            }
        }
        return BoardPresentation.Column.allCases.flatMap { BoardPresentation.cards($0, in: model.boardTasks).map(\.id) }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .upArrow, .leftArrow:
            selection = BoardPresentation.step(from: selection, by: -1, in: order)
            return .handled
        case .downArrow, .rightArrow:
            selection = BoardPresentation.step(from: selection, by: 1, in: order)
            return .handled
        case .return:
            guard let selection else { return .ignored }
            if openTask == nil {
                // An agent's card names its task before the bar.
                model.showBoardTask(String(selection.split(separator: "|").first ?? Substring(selection)))
            }
            return .handled
        case .escape:
            guard openTask != nil else { return .ignored }
            back()
            return .handled
        case .delete, .deleteForward:
            guard let task = openTask else { return .ignored }
            if press.modifiers.contains(.shift) {
                if BoardPresentation.canStopAll(task) { model.stopBoardTask(task.id, confirmed: false) }
            } else if let selection, task.agents.first(where: { $0.id == selection })?.canStop == true {
                model.stopBoardAgent(task: task.id, agent: selection)
            }
            return .handled
        default:
            return .ignored
        }
    }
}

// MARK: - the header

/// Back and Forward, "Board" (and the open task's name), the Tasks /
/// Agents switch, the one-line summary, then the task's buttons, the
/// viewer's wide button and its X (rules 12, 20, 25 and 34).
private struct BoardHeader: View {
    let chat: Int?
    let task: BoardTaskRow?
    let width: CGFloat
    let forwardTask: String?
    let back: () -> Void
    let forward: () -> Void
    @EnvironmentObject private var model: AppModel

    /// Buttons keep their words while there is room; then icons (rule 34).
    private var labelled: Bool { width >= 620 }
    private var summaryShown: Bool { width >= 560 }

    var body: some View {
        HStack(spacing: 8) {
            ViewerNavButtons(
                back: task == nil ? nil : "Back to the board",
                forward: forwardName.map { "Forward to \($0)" },
                reload: nil, onBack: back, onForward: forward)
            title
            if task == nil, model.boardKnown, !model.boardTasks.isEmpty {
                BoardViewSwitch()
            }
            Spacer(minLength: 8)
            if let task {
                taskButtons(task)
            } else if model.boardKnown {
                summary
            }
            if let chat { ViewerFocusButton(chat: chat) }
            ViewerCloseButton(help: "Back to Work (⌘0)", label: "Close the board") { model.closeBoard() }
        }
        .padding(.horizontal, 16)
        .frame(height: Theme.toolbarHeight)
    }

    private var forwardName: String? {
        guard task == nil, let id = forwardTask else { return nil }
        return model.board.task(id)?.name
    }

    @ViewBuilder
    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: BoardPresentation.icon)
                .font(Theme.iconFont(13))
                .foregroundStyle(Theme.text2)
            if let task {
                Button(action: back) {
                    Text(BoardPresentation.title).scaledFont(13).foregroundStyle(Theme.text2)
                }
                .buttonStyle(.hoverText)
                .accessibilityLabel("Back to the board")
                Image(systemName: "chevron.right").font(Theme.iconFont(9, weight: .semibold)).foregroundStyle(Theme.text3)
                Text(task.name)
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .tip(task.name)
            } else {
                Text(BoardPresentation.title)
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
            }
        }
        .layoutPriority(1)
    }

    @ViewBuilder
    private var summary: some View {
        let tasks = model.boardTasks
        let counts = BoardPresentation.Summary(tasks)
        if !summaryShown {
            if let need = counts.needYouLine {
                Text(need).scaledFont(12).foregroundStyle(Theme.wait).lineLimit(1)
            }
        } else if model.boardView == .agents {
            if let line = BoardPresentation.agentsLine(tasks) {
                Text(line).scaledFont(12).foregroundStyle(Theme.text3).lineLimit(1)
            }
        } else {
            Text(counts.line ?? BoardPresentation.nothingRunningSummary).scaledFont(12).foregroundStyle(Theme.text3).lineLimit(1)
        }
    }

    @ViewBuilder
    private func taskButtons(_ task: BoardTaskRow) -> some View {
        if model.canOpenConversation(of: task) {
            ViewerHeaderButton(
                title: "Open conversation", icon: .symbol("bubble.left"), labelled: labelled,
                help: task.ownerClosed ? "Show \(model.boardOwner(task)) in History" : "Go to \(model.boardOwner(task))"
            ) { model.openConversation(of: task) }
        }
        if BoardPresentation.canStopAll(task) {
            BoardStopAllButton(labelled: labelled) { model.stopBoardTask(task.id, confirmed: false) }
        }
    }
}

/// Stop all (DA3): outlined in the deny colour. It asks first (rule 26).
private struct BoardStopAllButton: View {
    let labelled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "stop")
                    .font(Theme.iconFont(ViewerHeader.iconSize, weight: ViewerHeader.iconWeight))
                    .frame(width: ViewerHeader.glyphSide, height: ViewerHeader.glyphSide)
                if labelled { Text("Stop all").scaledFont(12) }
            }
            .foregroundStyle(Theme.deny)
            .padding(.horizontal, labelled ? 9 : 5)
            .frame(minWidth: ViewerHeader.buttonHeight, minHeight: ViewerHeader.buttonHeight, maxHeight: ViewerHeader.buttonHeight)
            .background(Theme.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.deny, lineWidth: 1))
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .tip("Stop every agent on this task (⇧⌫)")
        .accessibilityLabel("Stop all")
    }
}

/// Tasks / Agents (rule 27). The person's choice is remembered (rule 31).
private struct BoardViewSwitch: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 2) {
            segment("Tasks", .tasks)
            segment("Agents", .agents)
        }
        .padding(2)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Board view")
    }

    private func segment(_ title: String, _ view: BoardViewKind) -> some View {
        let on = model.boardView == view
        return Button { model.setBoardView(view) } label: {
            Text(title)
                .scaledFont(12, weight: on ? .semibold : .regular)
                .foregroundStyle(on ? Theme.text : Theme.text2)
                .padding(.horizontal, 10)
                .frame(height: 20)
                .background(on ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - shared pieces

extension View {
    /// A card's text that changes while the card is on screen: always the room of two rows,
    /// so the card keeps its height and the cards beneath it stay where they are (v0.36.1).
    func boardCardRows() -> some View { lineLimit(2, reservesSpace: true) }
}

/// The empty board, and the board that cannot know (DB1; rules 41, done-when 13 and 14).
private struct BoardNotice: View {
    let title: String
    let detail: String
    let symbol: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(Theme.iconFont(22))
                .foregroundStyle(Theme.text3)
                .padding(.bottom, 4)
            Text(title).scaledFont(15, weight: .semibold).foregroundStyle(Theme.text)
            Text(detail)
                .scaledFont(12.5)
                .foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// A state's mark: the glyph and its colour.
private struct BoardMark: View {
    let mark: BoardPresentation.Mark
    var size: CGFloat = 11

    var body: some View {
        Image(systemName: mark.symbol)
            .font(Theme.iconFont(size, weight: .medium))
            .foregroundStyle(Self.colour(mark))
            .frame(width: size + 3, height: size + 3)
            .accessibilityHidden(true)
    }

    static func colour(_ mark: BoardPresentation.Mark) -> Color {
        switch mark {
        case .needsYou: Theme.wait
        case .working: Theme.working
        case .done: Theme.working
        case .failed: Theme.deny
        case .stopped: Theme.text3
        case .ended: Theme.text2  // the secondary text colour, never red (rule 38)
        }
    }
}

/// A column's or a section's heading: its dot, name and count.
private struct BoardHeading: View {
    let title: String
    let count: Int
    var dot: Color? = nil
    var coloured = false

    var body: some View {
        HStack(spacing: 6) {
            if let dot { Circle().fill(dot).frame(width: 6, height: 6) }
            Text(title).scaledFont(12, weight: .semibold).foregroundStyle(coloured ? Theme.wait : Theme.text)
            Text("\(count)").scaledFont(12).foregroundStyle(Theme.text3)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(count)")
    }
}

/// The accent line that opens a folded remainder: "12 earlier", "22 more".
private struct BoardMoreLink: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).scaledFont(12).foregroundStyle(Theme.accent).contentShape(Rectangle())
        }
        .buttonStyle(.hoverText)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }
}

private func columnDot(_ column: BoardPresentation.Column) -> Color? {
    switch column {
    case .needsYou: Theme.wait
    case .working: Theme.working
    case .finished: nil
    }
}

// MARK: - the task board (DA2a wide, DA5 narrow)

private struct BoardTasksView: View {
    let tasks: [BoardTaskRow]
    let wide: Bool
    let now: Date
    let selection: String?
    @EnvironmentObject private var model: AppModel
    @State private var allFinished = false
    /// Narrow: Finished starts folded (rule 32).
    @State private var folded: Set<BoardPresentation.Column> = [.finished]

    var body: some View {
        if wide {
            VStack(alignment: .leading, spacing: 12) {
                if BoardPresentation.showsHeadline(tasks) { headline.padding(.horizontal, 8) }
                HStack(alignment: .top, spacing: 12) {
                    ForEach(BoardPresentation.Column.allCases) { column in
                        let count = cards(column).count
                        VStack(alignment: .leading, spacing: 8) {
                            BoardHeading(
                                title: column.title, count: count, dot: dot(column, count: count),
                                coloured: BoardPresentation.nameColoured(column, count: count)
                            )
                            .padding(.horizontal, 4)
                            .padding(.top, 2)
                            if count == 0 { emptyLine(column) }
                            ScrollView {
                                VStack(alignment: .leading, spacing: 8) { cardList(column) }
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .background(Theme.window, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.border, lineWidth: 1))
                    }
                }
            }
            .padding(14)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if BoardPresentation.showsHeadline(tasks) { headline }
                    ForEach(BoardPresentation.Column.allCases) { column in
                        let count = cards(column).count
                        let isFolded = BoardPresentation.sectionFolded(column, folded: folded, count: count)
                        VStack(alignment: .leading, spacing: 8) {
                            BoardSectionHeader(
                                title: column.title, count: count, dot: dot(column, count: count),
                                coloured: BoardPresentation.nameColoured(column, count: count), folded: isFolded
                            ) { folded.formSymmetricDifference([column]) }
                            if count == 0 {
                                emptyLine(column).padding(.leading, 14)
                            } else if !isFolded {
                                cardList(column)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    /// "Nothing is running", and what the Board is for, above the columns while all are empty.
    private var headline: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(BoardPresentation.nothingRunning).scaledFont(15, weight: .semibold).foregroundStyle(Theme.text)
            Text(BoardPresentation.emptyDetail)
                .scaledFont(12.5)
                .foregroundStyle(Theme.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// What lands in a column, while it has no card. Plain words: never a card.
    private func emptyLine(_ column: BoardPresentation.Column) -> some View {
        Text(BoardPresentation.emptyLine(column, single: model.isSinglePresentation))
            .scaledFont(12)
            .foregroundStyle(Theme.text3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// At zero nothing is coloured: the dot is grey until the column has a card.
    private func dot(_ column: BoardPresentation.Column, count: Int) -> Color? {
        guard let colour = columnDot(column) else { return nil }
        return BoardPresentation.dotColoured(count: count) ? colour : Theme.text3
    }

    private func cards(_ column: BoardPresentation.Column) -> [BoardTaskRow] {
        BoardPresentation.cards(column, in: tasks)
    }

    @ViewBuilder
    private func cardList(_ column: BoardPresentation.Column) -> some View {
        let all = cards(column)
        let fold = column == .finished
            ? BoardPresentation.fold(all, limit: BoardPresentation.finishedShown, open: allFinished) : (shown: all, more: 0)
        ForEach(fold.shown) { task in
            BoardTaskCard(task: task, wide: wide, now: now, selected: selection == task.id)
        }
        if fold.more > 0 {
            BoardMoreLink(title: "\(fold.more) earlier") { allFinished = true }
        }
        if column == .finished, !all.isEmpty, wide {
            Text(BoardPresentation.clearsNote(single: model.isSinglePresentation))
                .scaledFont(11.5)
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 4)
        }
    }
}

/// A section's heading in the narrow list: it folds.
private struct BoardSectionHeader: View {
    let title: String
    let count: Int
    var dot: Color? = nil
    var coloured = false
    let folded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(Theme.iconFont(9, weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .frame(width: 12)
                BoardHeading(title: title, count: count, dot: dot, coloured: coloured)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tip(folded ? "Show \(title)" : "Hide \(title)")
        .accessibilityLabel("\(title), \(count), \(folded ? "folded" : "open")")
    }
}

/// One task's card (rule 7). Clicking it opens the task; a Needs you
/// card's own button goes to the conversation where the question waits
/// (rule 14a).
private struct BoardTaskCard: View {
    let task: BoardTaskRow
    let wide: Bool
    let now: Date
    let selected: Bool
    @EnvironmentObject private var model: AppModel

    private var needsYou: Bool { task.state == .needsYou }
    private var mark: BoardPresentation.Mark { BoardPresentation.mark(task) }

    var body: some View {
        // Two buttons side by side in one card, never one inside the other:
        // the card opens the task, and its own button goes to the conversation.
        VStack(alignment: .leading, spacing: 8) {
            Button { model.showBoardTask(task.id) } label: {
                Group {
                    if wide { tall } else { flat }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(task.name). \(BoardPresentation.line(task, brand: model.brand.name)). \(model.boardOwner(task))")
            .accessibilityHint("Opens the task")
            goToConversation
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(needsYou ? Theme.waitSoft : Theme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(selected ? Theme.accent : needsYou ? Theme.wait : .clear, lineWidth: selected ? 1.5 : 1))
    }

    private var name: some View {
        Text(task.name)
            .scaledFont(13, weight: .semibold)
            .foregroundStyle(task.state == .finished ? Theme.text2 : Theme.text)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            BoardMark(mark: mark)
            Text(BoardPresentation.line(task, brand: model.brand.name))
                .scaledFont(12)
                .foregroundStyle(mark == .needsYou ? Theme.wait : mark == .failed ? Theme.deny : Theme.text2)
                .boardCardRows()
                .multilineTextAlignment(.leading)
        }
    }

    private var owner: some View {
        HStack(spacing: 5) {
            Image(systemName: BoardPresentation.ownerIcon(task)).font(Theme.iconFont(10)).foregroundStyle(Theme.text3)
            Text(model.boardOwner(task)).scaledFont(11.5).foregroundStyle(Theme.text3).lineLimit(1)
        }
    }

    @ViewBuilder
    private var agents: some View {
        if let count = BoardPresentation.agentsCount(task) {
            HStack(spacing: 5) {
                Image(systemName: "person.2").font(Theme.iconFont(10)).foregroundStyle(Theme.text3)
                Text(count).scaledFont(11.5).foregroundStyle(Theme.text3).lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var time: some View {
        if let running = BoardPresentation.running(task, now: now) {
            Text(running).scaledFont(11.5).foregroundStyle(Theme.text3).lineLimit(1)
        }
    }

    @ViewBuilder
    private var goToConversation: some View {
        if needsYou, model.canOpenConversation(of: task) {
            Button { model.openConversation(of: task) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.turn.down.right").font(Theme.iconFont(10, weight: .semibold))
                    Text("Answer in \(model.boardOwner(task))").scaledFont(12, weight: .medium).lineLimit(1)
                }
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(model.brand.accent ?? Theme.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tip("The question is waiting in \(model.boardOwner(task))")
        }
    }

    /// The card in a column.
    private var tall: some View {
        VStack(alignment: .leading, spacing: 6) {
            name
            line
            HStack(spacing: 8) {
                owner
                Spacer(minLength: 4)
                if BoardPresentation.agentsCount(task) == nil { time }
            }
            if BoardPresentation.agentsCount(task) != nil {
                HStack(spacing: 8) {
                    agents
                    Spacer(minLength: 4)
                    time
                }
            }
        }
    }

    /// The card as a row of the narrow list (DA5).
    private var flat: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                name
                line
            }
            Spacer(minLength: 8)
            owner
            agents
            time
        }
    }
}

// MARK: - a task opened (DA3)

private struct BoardTaskPage: View {
    let task: BoardTaskRow
    let wide: Bool
    let now: Date
    let selection: String?
    @EnvironmentObject private var model: AppModel
    /// Groups the person folded or opened, against how each starts.
    @State private var flipped: Set<BoardPresentation.Group> = []
    /// Long groups the person asked to see whole.
    @State private var whole: Set<BoardPresentation.Group> = []

    private var showsModels: Bool { task.agents.contains { $0.model != nil } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                top
                tiles
                if let problem = model.boardStopProblem {
                    Text(problem).scaledFont(12).foregroundStyle(Theme.deny)
                }
                groups
            }
            .padding(wide ? 24 : 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var top: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.name).scaledFont(20, weight: .semibold).foregroundStyle(Theme.text)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                BoardMark(mark: BoardPresentation.mark(task))
                Text(BoardPresentation.stateLine(task, brand: model.brand.name)).scaledFont(13).foregroundStyle(Theme.text2)
            }
            Text(BoardPresentation.metaLine(task, owner: model.boardOwner(task), now: now))
                .scaledFont(12)
                .foregroundStyle(Theme.text3)
        }
    }

    private var tiles: some View {
        let all = BoardPresentation.tiles(task)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: wide ? 130 : 96), spacing: 10)], alignment: .leading, spacing: 10) {
            ForEach(all, id: \.group) { tile in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(tile.count)")
                        .scaledFont(18, weight: .semibold)
                        .foregroundStyle(tileColour(tile.group, tile.count))
                    Text(tile.group.title).scaledFont(11.5).foregroundStyle(Theme.text3).lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(tile.count) \(tile.group.title)")
            }
        }
    }

    private func tileColour(_ group: BoardPresentation.Group, _ count: Int) -> Color {
        guard count > 0 else { return Theme.text }
        switch group {
        case .needsYou: return Theme.wait
        case .working: return Theme.working
        case .failed: return Theme.deny
        case .finished, .stopped, .ended: return Theme.text
        }
    }

    private func isFolded(_ group: BoardPresentation.Group) -> Bool {
        group.startsFolded != flipped.contains(group)
    }

    private var groups: some View {
        VStack(spacing: 0) {
            ForEach(BoardPresentation.groups(task), id: \.group) { entry in
                groupHeader(entry.group, count: entry.agents.count)
                if !isFolded(entry.group) {
                    let fold = BoardPresentation.fold(entry.agents, limit: BoardPresentation.groupShown, open: whole.contains(entry.group))
                    ForEach(fold.shown) { agent in
                        Rectangle().fill(Theme.borderSubtle).frame(height: 1)
                        BoardAgentLine(
                            task: task, agent: agent, wide: wide, now: now, showsModel: showsModels, selected: selection == agent.id)
                    }
                    if fold.more > 0 {
                        Rectangle().fill(Theme.borderSubtle).frame(height: 1)
                        HStack {
                            BoardMoreLink(title: "\(fold.more) more \(entry.group.moreWord)") { whole.insert(entry.group) }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .background(Theme.window, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.border, lineWidth: 1))
    }

    private func groupHeader(_ group: BoardPresentation.Group, count: Int) -> some View {
        let folded = isFolded(group)
        return Button { flipped.formSymmetricDifference([group]) } label: {
            HStack(spacing: 8) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(Theme.iconFont(9, weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .frame(width: 12)
                Text(group.title)
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(group == .failed ? Theme.deny : group == .needsYou ? Theme.wait : Theme.text)
                Text("\(count)").scaledFont(12).foregroundStyle(Theme.text3)
                Spacer(minLength: 8)
                if folded { Text("Show").scaledFont(11.5).foregroundStyle(Theme.text3) }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .frame(maxWidth: .infinity)
            .background(Theme.surface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(group.title), \(count), \(folded ? "folded" : "open")")
    }
}

/// One agent or process on the opened task (rule 24): what it is doing,
/// its kind, its model where the engine named one, its time, and Stop.
/// No cost: the engine reports none, and none is shown as zero.
private struct BoardAgentLine: View {
    let task: BoardTaskRow
    let agent: BoardAgentRow
    let wide: Bool
    let now: Date
    let showsModel: Bool
    let selected: Bool
    @EnvironmentObject private var model: AppModel

    private var mark: BoardPresentation.Mark { BoardPresentation.mark(agent) }

    var body: some View {
        Group {
            if wide { row } else { stacked }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Theme.selected : .clear)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
        .accessibilityAction(named: "Stop") { if agent.canStop { model.stopBoardAgent(task: task.id, agent: agent.id) } }
    }

    private var spoken: String {
        var parts = [agent.description, BoardPresentation.kind(agent)]
        if let detail = BoardPresentation.detail(agent, brand: model.brand.name) { parts.append(detail) }
        if let time = BoardPresentation.time(agent, now: now) { parts.append(time) }
        return parts.joined(separator: ", ")
    }

    private var what: some View {
        Text(agent.description)
            .scaledFont(13)
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .truncationMode(.tail)
            .tip(agent.agentType.map { "\(agent.description) (\($0))" } ?? agent.description)
    }

    @ViewBuilder
    private var detail: some View {
        if let words = BoardPresentation.detail(agent, brand: model.brand.name), !words.isEmpty {
            Text(words)
                .scaledFont(12)
                .foregroundStyle(agent.state == .failed ? Theme.deny : Theme.text3)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func cell(_ text: String?, width: CGFloat) -> some View {
        Text(text ?? "")
            .scaledFont(12)
            .foregroundStyle(Theme.text3)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private var stop: some View {
        if agent.canStop {
            if model.isStopping(task: task.id, agent: agent.id) {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22).accessibilityLabel("Stopping")
            } else {
                Button { model.stopBoardAgent(task: task.id, agent: agent.id) } label: {
                    Image(systemName: "stop")
                        .font(Theme.iconFont(11, weight: .medium))
                        .foregroundStyle(Theme.text2)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover)
                .tip("Stop this one (⌫)")
                .accessibilityLabel("Stop \(agent.description)")
            }
        } else {
            Color.clear.frame(width: 22, height: 22)
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            BoardMark(mark: mark, size: 12)
            what.layoutPriority(1)
            Spacer(minLength: 8)
            detail
            cell(BoardPresentation.kind(agent), width: 96)
            if showsModel { cell(agent.model.map(BoardPresentation.modelName), width: 84) }
            cell(BoardPresentation.time(agent, now: now), width: 34)
            stop
        }
    }

    /// Narrow: a table row becomes two stacked lines (done-when 19).
    private var stacked: some View {
        HStack(alignment: .top, spacing: 10) {
            BoardMark(mark: mark, size: 12).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                what
                HStack(spacing: 6) {
                    Text(note).scaledFont(11.5).foregroundStyle(Theme.text3).lineLimit(1)
                    detail
                }
            }
            Spacer(minLength: 8)
            stop
        }
    }

    private var note: String {
        var parts = [BoardPresentation.kind(agent)]
        if let model = agent.model { parts.append(BoardPresentation.modelName(model)) }
        if let time = BoardPresentation.time(agent, now: now) { parts.append(time) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - the agents view (DA4)

private struct BoardAgentsView: View {
    let tasks: [BoardTaskRow]
    let wide: Bool
    let now: Date
    let selection: String?
    @EnvironmentObject private var model: AppModel
    /// "column|task" for each group folded to its header.
    @State private var folded: Set<String> = []
    /// Groups shown whole.
    @State private var whole: Set<String> = []
    /// Narrow: Finished starts folded, as on the task board.
    @State private var foldedColumns: Set<BoardPresentation.AgentColumn> = [.finished]

    var body: some View {
        if wide {
            HStack(alignment: .top, spacing: 10) {
                ForEach(BoardPresentation.AgentColumn.allCases) { column in
                    VStack(alignment: .leading, spacing: 8) {
                        heading(column).padding(.horizontal, 4).padding(.top, 2)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) { groups(column) }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(Theme.window, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.border, lineWidth: 1))
                }
            }
            .padding(14)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(BoardPresentation.AgentColumn.allCases) { column in
                        VStack(alignment: .leading, spacing: 6) {
                            BoardSectionHeader(
                                title: column.title, count: BoardPresentation.agentCount(column, in: tasks), dot: dot(column),
                                coloured: column == .needsYou, folded: foldedColumns.contains(column)
                            ) { foldedColumns.formSymmetricDifference([column]) }
                            if !foldedColumns.contains(column) { groups(column) }
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private func dot(_ column: BoardPresentation.AgentColumn) -> Color? {
        switch column {
        case .needsYou: Theme.wait
        case .working: Theme.working
        case .finished: nil
        case .stoppedOrFailed: Theme.deny
        }
    }

    private func heading(_ column: BoardPresentation.AgentColumn) -> some View {
        BoardHeading(
            title: column.title, count: BoardPresentation.agentCount(column, in: tasks), dot: dot(column), coloured: column == .needsYou)
    }

    @ViewBuilder
    private func groups(_ column: BoardPresentation.AgentColumn) -> some View {
        let all = BoardPresentation.agentGroups(column, in: tasks)
        ForEach(all) { group in
            let key = "\(column.rawValue)|\(group.task.id)"
            let isFolded = folded.contains(key)
            groupHeader(group, folded: isFolded) { folded.formSymmetricDifference([key]) }
            if !isFolded {
                let fold = BoardPresentation.fold(group.agents, limit: BoardPresentation.agentsShown, open: whole.contains(key))
                ForEach(fold.shown) { agent in
                    BoardAgentCard(
                        task: group.task, agent: agent, now: now, needsYou: column == .needsYou,
                        selected: selection == "\(group.task.id)|\(agent.id)")
                }
                if fold.more > 0 {
                    BoardMoreLink(title: "\(fold.more) more") { whole.insert(key) }
                }
            }
        }
        if column == .finished, !all.isEmpty {
            Text(BoardPresentation.clearsNote(single: model.isSinglePresentation))
                .scaledFont(11.5)
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 4)
                .padding(.top, 2)
        }
    }

    private func groupHeader(_ group: BoardPresentation.AgentGroup, folded: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(Theme.iconFont(8, weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .frame(width: 10)
                Text(group.task.name)
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(Theme.text2)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Text("\(group.agents.count)").scaledFont(11.5).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(group.task.name), \(group.agents.count), \(folded ? "folded" : "open")")
    }
}

/// One agent's small card in the agents view. Clicking it opens its task.
private struct BoardAgentCard: View {
    let task: BoardTaskRow
    let agent: BoardAgentRow
    let now: Date
    let needsYou: Bool
    let selected: Bool
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button { model.showBoardTask(task.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(BoardPresentation.agentCardTitle(agent))
                    .scaledFont(12.5)
                    .foregroundStyle(Theme.text)
                    .boardCardRows()
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    Text(BoardPresentation.agentCardNote(agent))
                        .scaledFont(11.5)
                        .foregroundStyle(needsYou ? Theme.wait : Theme.text3)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let time = BoardPresentation.time(agent, now: now) {
                        Text(time).scaledFont(11.5).foregroundStyle(Theme.text3).lineLimit(1)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(needsYou ? Theme.waitSoft : Theme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(selected ? Theme.accent : needsYou ? Theme.wait : .clear, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(agent.description), \(BoardPresentation.agentCardNote(agent)), on \(task.name)")
        .accessibilityHint("Opens its task")
    }
}
