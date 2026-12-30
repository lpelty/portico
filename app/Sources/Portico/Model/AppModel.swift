import AppKit
import Combine
import Foundation
import os

// MARK: - Transcript items

/// One finished-or-running tool call, folded to a row: the tool, what it
/// touched, and (once finished) whether it went well and what came back.
struct ToolRow: Equatable, Sendable, Identifiable {
    var toolUseId: String
    var turn: Int
    var tool: String
    var summary: String
    var input: [String: JSONValue]
    var finished: Bool = false
    var ok: Bool? = nil
    /// The finish summary (a line count, an error) — distinct from `summary`,
    /// which stays what the start said.
    var result: String? = nil
    /// What became of this use's permission (v0.3): drawn at the row's end.
    var permission: PermissionOutcome? = nil
    /// The person's note on a decline, drawn under the row.
    var note: String? = nil
    /// The gateway cancelled this use's permission card before anyone
    /// answered it (its reason): the row says so instead of an outcome.
    var unanswered: String? = nil
    /// When the use last moved: its start's `ts`, then its finish's (v0.4:
    /// "Changed this session" shows when a file last changed).
    var at: String? = nil
    /// An answered question's choices by question text (v0.16,
    /// `tool.finished`'s `answers`, live and replayed).
    var answers: [String: QuestionAnswer]? = nil

    var id: String { toolUseId }
}

/// A turn ended. Kept in the model; the conversation draws a note only
/// under a stopped or failed turn (v0.4: no rule between turns).
struct TurnMarker: Equatable, Sendable {
    var turn: Int
    var outcome: Outcome
    /// v0.22.1: why a failed turn failed, in words for the person, when the
    /// gateway's refusal is one that says so (`explainingCodes`); the line
    /// shows it instead of the generic one.
    var reason: String? = nil
    /// v0.25: `turn.finished.reason` (`signin.expired`), the gateway's word for why the turn ended.
    var finishReason: String? = nil
    /// v0.25: the turn is paused on an expired sign-in (`signin.wait`); it stays
    /// so after the turn carries on (ruling 15), until Don't wait or `stopped`.
    var signinPaused: Bool = false

    /// The refusals whose message is for the person and belongs on the
    /// failed turn (v0.22.1: the chat's folder no longer exists).
    static let explainingCodes: Set<String> = ["chat.folder_missing"]
}

/// What the conversation pane renders, oldest first.
extension UserText {
    /// What tells one sent message from another in a transcript: its words,
    /// its files, and where it came in (two image-only messages, or the same
    /// words with different files, are different rows).
    var userKey: String {
        "\(text)\u{1F}\((attachments ?? []).joined(separator: "\u{1E}"))\u{1F}\(seq.map(String.init) ?? "")\u{1F}\(ts)"
    }
}

enum TranscriptItem: Equatable, Sendable, Identifiable {
    case userText(UserText)
    /// v0.25: `at` is the time of the frame that started the reply, when it is a real one (`MessageTime.shown`).
    case assistantText(id: String, text: String, at: String? = nil)
    case tool(ToolRow)
    case card(CardAsk)
    case turnMarker(TurnMarker)
    /// The engine summarized earlier conversation to make room (`chat.compacted`).
    case compacted(id: String, trigger: String)
    /// A quiet line from the gateway (`chat.notice`), e.g. an unknown command.
    case notice(id: String, text: String)
    /// v0.31 (PORT-98): the documents a turn made (`chat.notice` `files.created`),
    /// each name a link that opens it in the viewer.
    case filesCreated(id: String, files: [NoticeFile])
    /// Where the agent started subagents or a workflow (v0.10 decisions 1
    /// and 3): "Started 3 agents" while the turn runs, then the folded record.
    case agents(AgentGroup)
    /// v0.25: "Continued after sign-in", at the time the turn carried on (`signin.wait` `current`).
    case signinContinued(id: String, at: String)
    /// v0.37: servers need a sign-in (`mcp.signin`); the card's id tells one from another.
    case mcpSignin(McpSignin)

    var id: String {
        switch self {
        case .userText(let u): "user:\(u.turn):\(u.userKey.hashValue)"
        case .assistantText(let id, _, _): "assistant:\(id)"
        case .tool(let row): "tool:\(row.toolUseId)"
        case .card(let card): "card:\(card.id)"
        case .turnMarker(let marker): "turn:\(marker.turn)"
        case .compacted(let id, _): "compacted:\(id)"
        case .notice(let id, _): "notice:\(id)"
        case .filesCreated(let id, _): "created:\(id)"
        case .agents(let group): "agents:\(group.id)"
        case .signinContinued(let id, _): "signin:\(id)"
        case .mcpSignin(let card): "mcpsignin:\(card.card)"
        }
    }

    /// Whether `other` has this item's `id`, without building either string
    /// (v0.26.4 Ruling 14: the diagnostics recording compares every item on a
    /// change). Keep it in step with `id`; a user message compares its key's
    /// parts, not their hash, so it may answer no where the ids collide.
    func hasSameID(as other: TranscriptItem) -> Bool {
        switch self {
        case .userText(let a):
            guard case .userText(let b) = other else { return false }
            return a.turn == b.turn && a.text == b.text && a.attachments == b.attachments && a.seq == b.seq && a.ts == b.ts
        case .assistantText(let a, _, _):
            guard case .assistantText(let b, _, _) = other else { return false }
            return a == b
        case .tool(let a):
            guard case .tool(let b) = other else { return false }
            return a.toolUseId == b.toolUseId
        case .card(let a):
            guard case .card(let b) = other else { return false }
            return a.id == b.id
        case .turnMarker(let a):
            guard case .turnMarker(let b) = other else { return false }
            return a.turn == b.turn
        case .compacted(let a, _):
            guard case .compacted(let b, _) = other else { return false }
            return a == b
        case .notice(let a, _):
            guard case .notice(let b, _) = other else { return false }
            return a == b
        case .filesCreated(let a, _):
            guard case .filesCreated(let b, _) = other else { return false }
            return a == b
        case .agents(let a):
            guard case .agents(let b) = other else { return false }
            return a.id == b.id
        case .signinContinued(let a, _):
            guard case .signinContinued(let b, _) = other else { return false }
            return a == b
        case .mcpSignin(let a):
            guard case .mcpSignin(let b) = other else { return false }
            return a.card == b.card
        }
    }
}

/// Where a card stands from the app's side: still waiting, answered from
/// this app, or cancelled by the gateway (with the reason it gave).
enum CardStatus: Equatable, Sendable {
    case open
    case answered
    case cancelled(String)
}

// MARK: - AppModel

/// Where a conversation was left (v0.16 §5): at its bottom, or scrolled up
/// with `topItem` at the top of the view, its top `topOffset` points from
/// the view's top (negative: above it). Each conversation keeps its own.
struct ConversationPlace: Equatable {
    var atBottom: Bool
    var topItem: String?
    var topOffset: CGFloat = 0
}

/// The app's state and the one reducer for gateway messages.
///
/// Every frame from the gateway goes through `apply`; everything the app
/// wants to send goes out through `outbound`, which the connection layer
/// sets to the socket and a test sets to an array. The reconnect policy
/// (`handleHello`, sequence watermarks) lives here too, next to the state
/// it protects.
@MainActor
final class AppModel: ObservableObject {
    /// The gateway's latest `hello`; `nil` until the first attach.
    @Published private(set) var hello: HelloServer?
    /// The sidebar, exactly as the gateway last listed it.
    @Published private(set) var chats: [ChatSummary] = []
    /// The chat shown in the conversation pane. Showing another puts its own
    /// layout up: Focus if it was left in Focus, else the ordinary one (PORT-111).
    @Published var selected: Int? {
        didSet {
            // v0.28 (PORT-77): a new thread left without a message goes away.
            if let left = oldValue, left != selected { discardIfUnused(chat: left) }
            focusFollowsSelection()
            if selected != nil { conversationShown = true }
            if let selected, selected == heldViewer { applyViewerRestore(chat: selected) }
            if let selected { noteThreadSeen(chat: selected) }
            releaseHeldDeploymentMessages()
            teamCatchUp()
        }
    }
    /// The first `chat.list` of this run has arrived (v0.6). Until then the
    /// main column draws nothing rather than a welcome that may change
    /// (`MainScreen`). A reconnect does not reset it.
    @Published private(set) var chatsListed = false
    /// The number the gateway will give the next new session (v0.11,
    /// `chat.list`'s `next_chat`); `nil` from an older gateway.
    @Published private(set) var nextChat: Int?
    /// v0.37: the number the next new session will show, when the deployment numbers its sessions.
    @Published private(set) var nextSession: Int?
    /// A conversation has been shown in this run (v0.6): from then on, no
    /// selection means the live session, not the welcome.
    private(set) var conversationShown = false
    /// Per chat, what the conversation pane renders.
    @Published private(set) var transcripts: [Int: [TranscriptItem]] = [:]
    /// Per chat, where its conversation was left (v0.16 §5). Not published:
    /// only a conversation appearing reads it.
    private(set) var scrollPlaces: [Int: ConversationPlace] = [:]

    /// Where `chat`'s conversation was left, if it was shown before.
    func place(of chat: Int) -> ConversationPlace? { scrollPlaces[chat] }

    /// `chat`'s conversation is left at `place`.
    func notePlace(_ place: ConversationPlace, chat: Int) { scrollPlaces[chat] = place }
    /// v0.26 (PORT-12): a conversation marker was clicked: the conversation
    /// on screen scrolls to that message (`ConversationView`).
    @Published private(set) var markerJump: MarkerJumpRequest?
    /// Per chat, the person's message briefly highlighted after a marker's jump.
    @Published var highlightedMessage: [Int: String] = [:]

    func jumpToMessage(_ id: String, chat: Int) {
        markerJump = MarkerJumpRequest(chat: chat, id: id, serial: (markerJump?.serial ?? 0) + 1)
    }
    /// Per chat, the cards still waiting for an answer, in arrival order.
    @Published private(set) var openCards: [Int: [CardAsk]] = [:]
    /// Per chat, every artifact reported, oldest first, one per id.
    @Published private(set) var artifacts: [Int: [Artifact]] = [:]
    /// Per chat, the artifact the viewer shows: the last one that
    /// auto-opened or that the person picked from the history.
    @Published private(set) var current: [Int: Artifact] = [:] {
        didSet { historyFollowsCurrent(oldValue) }
    }
    /// v0.34 (PORT-99): each conversation's viewer has its own Back and
    /// Forward list. Not kept across a restart.
    @Published private(set) var viewerHistory: [Int: ViewerHistory] = [:]
    /// Set while Back or Forward changes what the viewer shows: that move
    /// is along the list, not a new entry on it.
    private var steppingHistory = false
    private var viewerScrollNow: [Int: Double] = [:]
    /// What the shown pane is asked to do after a Back, a Forward or a
    /// Reload; `serial` tells requests apart.
    struct ViewerPaneRequest: Equatable {
        enum Kind: Equatable {
            /// Show this entry's page (the document itself with no address), scrolled as it was left.
            case page(address: URL?, file: URL?, scroll: Double?)
            case reload
            case stop
        }
        var serial: Int
        var kind: Kind
    }
    @Published private(set) var viewerPaneRequest: [Int: ViewerPaneRequest] = [:]
    private var viewerPaneRequests = 0
    /// Bumped by Reload: a pane that is not a web page is made again from the file.
    @Published private(set) var viewerReloads: [Int: Int] = [:]
    /// Per chat, whether the person collapsed or opened the viewer column
    /// by hand. Unset, the column follows the chat: shown when something is
    /// set to show, hidden otherwise (`isViewerShown`). An auto-open
    /// or a pick from the history opens it again.
    @Published private(set) var viewerVisible: [Int: Bool] = [:]
    /// v0.31 (PORT-98): where to go back to from `from`, the artifact the
    /// viewer switched to by itself: the documents shown before it, newest
    /// last, and whether the viewer had nothing in it when the run of
    /// automatic opens began. Only meant while `from` is what the viewer shows.
    struct ViewerReturn: Equatable {
        static let limit = 8
        var from: String
        var places: [Artifact]
        var startedOnNothing: Bool
    }
    private(set) var viewerReturn: [Int: ViewerReturn] = [:]
    /// Whether the sidebar column (chats and files) is shown.
    @Published var sidebarVisible: Bool = true
    /// Focus (V3): the viewer has most of the window and the sidebar is
    /// hidden; holds what to put back. Not remembered across launches.
    @Published private(set) var viewerFocus: ViewerFocus?

    struct ViewerFocus: Equatable, Sendable {
        var chat: Int
        var sidebarWasVisible: Bool
    }
    /// PORT-111: the conversations that were in Focus when the person
    /// switched away from them. Each is in Focus again when shown again;
    /// leaving Focus by hand, or closing its viewer, takes it out. Not
    /// remembered across launches, as Focus is not.
    private(set) var keptFocus: Set<Int> = []
    /// Per chat, the last `status.set` line (or the last error's message).
    @Published private(set) var status: [Int: String] = [:]
    /// The last chat-less `status.set` line: lifecycle command output, "stopping".
    @Published private(set) var gatewayStatus: String?
    /// The last `error` frame, for the status strip.
    @Published private(set) var lastError: ErrorMessage?
    /// Whether the connection loop may start a gateway when it finds none.
    /// `true` until the person stops the gateway (menu, settings, or a quit
    /// with "stop everything"); Start puts it back.
    @Published private(set) var autoStartGateway: Bool = true
    /// Per chat, cards that were answered or cancelled: id → why (`answered`, or the cancel reason).
    @Published private(set) var closedCards: [Int: [String: String]] = [:]
    /// v0.38: the conversations in which the person answered a question no
    /// tool asked (a run's, put there by `board.answer`). Its card leaves no
    /// row; the gateway's line recording it follows. Such a thread is not unused.
    private(set) var answeredOwnQuestion: Set<Int> = []
    /// Per chat, whether `chat.live` has arrived since the last `chat.open`.
    @Published private(set) var live: Set<Int> = []
    /// The socket's state, for the status strip.
    @Published private(set) var connection: ConnectionState = .disconnected {
        didSet {
            if gaveUpConnecting { gaveUpBeforeList = true }
            // Settings' requests in flight end with the connection (v0.18 R-c25).
            switch connection {
            case .disconnected, .failed:
                endMcpRequests()
                endPluginRequests()
                endUpdateCheck()
                // v0.25: a wait the gateway may no longer have; it re-sends a running one on attach.
                clearSigninCards()
                // v0.36: the Board cannot know what is running now, and says so.
                boardLostGateway()
            case .connecting, .connected: break
            }
        }
    }
    /// The connection gave up before the first `chat.list`: the welcome
    /// keeps saying "Not connected" through each retry's `connecting`,
    /// rather than flipping to a blank column and back, until a list comes.
    @Published private(set) var gaveUpBeforeList = false
    /// The gateway's config file changed after it started (`hello.config_stale`,
    /// `config.stale`): Settings and the strip offer a restart.
    @Published private(set) var configStale = false
    /// A restart (stop, then start) is under way.
    @Published private(set) var restarting = false
    /// The version the deployment's update check found (`update.available`).
    @Published private(set) var updateVersion: String?
    /// A check the person asked for (v0.35.2): running, or the answer the services menu shows.
    @Published var updateCheck: UpdateCheckState?
    /// What the window says about updates: the question, or a menu bar check's answer.
    @Published var updateAlert: UpdateAlert?
    /// The team knowledge snapshot (`team.state`); nil until a gateway that has it sends one.
    @Published private(set) var teamState: TeamState?
    /// The arrival (`latest.id`) whose quiet strip line has left: a message was sent since it showed.
    @Published private(set) var teamQuietGone: String?
    /// Team lines that had no conversation to go to (none was shown); written when one is.
    var teamHeldNotices: [String] = []
    /// The Get whose result has not come: a second click meanwhile sends nothing.
    var teamGetPending: String?
    /// The share dialog, while it is open (v0.27, ZJ2).
    @Published var teamShare: TeamShareSession?
    /// v0.28 (PORT-82): the share cards of conversations, by the draft's id, as the gateway last said.
    @Published var teamShareCards: [String: TeamShareCard] = [:]
    /// The working state of each card still a draft (the note, the check, the choices).
    @Published var teamCardSessions: [String: TeamShareSession] = [:]
    /// Where the last arrival given a conversation line is kept; the tests give their own.
    var teamDefaults: UserDefaults = .standard
    /// Per chat, the attachment paths queued in the input bar: the Files
    /// pane and drag-and-drop add here; a send clears the chat's list.
    @Published private(set) var draftAttachments: [Int: [String]] = [:]
    /// Per chat, the text in the input bar's editor. Kept here rather than
    /// in the view so switching chats keeps a half-typed message, like the
    /// chips, and so a refused send can give the text back.
    @Published private(set) var drafts: [Int: String] = [:]
    /// The Files pane's cache: per chat, root and directory (the gateway's
    /// normalised relative path), the entries the last `files.list` gave.
    /// A directory is fetched when it is expanded, once, until a refresh.
    @Published private(set) var fileTree: [FilesKey: [Entry]] = [:]
    /// The Files tree's open folders (v0.22.1 item 25; v0.26.5), each by
    /// its absolute path, in the order they were opened. Kept here so
    /// switching tabs or chats and back shows the tree as it was left, and
    /// written to the settings so it is the same after a restart and in a
    /// later session that shows the same folder.
    @Published var openFolders: [String] = []
    /// The top-level folders folded in the Files tree, by absolute path (v0.28).
    @Published var foldedRoots: [String] = []
    /// The folders this person added to the Files pane, as the gateway named them (v0.19 §4.2; `files.roots`).
    @Published private(set) var extraRoots: [Root] = []
    /// Whether each extra folder was a directory at the last look (`refreshExtraFolderChecks`).
    @Published var extraFolderChecks: [String: Bool] = [:]
    /// Per directory, the gateway's refusal of its last `files.list`
    /// (`files.outside_root` for a link that leaves the root, say), shown
    /// in the directory's row instead of a listing; cleared when it is asked for again.
    @Published private(set) var fileListErrors: [FilesKey: String] = [:]
    /// Per chat, its subagents and workflows (v0.10): the tray, the
    /// workflow box and the record read it.
    @Published private(set) var agentActivity: [Int: AgentActivity] = [:]

    // MARK: v0.2 — sessions, context, files

    /// Per chat, the latest `context.usage`: the percent for the card and
    /// the strip, and the model's name for the strip.
    @Published private(set) var contextUsage: [Int: ContextUsage] = [:]
    /// v0.30.1: the latest `spend.summary`: what the deployment's spend source last
    /// handed the gateway, or that none has. `nil` until a gateway with `spend.v1` sends one.
    @Published private(set) var spend: SpendSummary?
    /// The model named by the most recent `context.usage` in any chat (its
    /// display name when the deployment gives one): the deployment's model
    /// does not change when a session is renewed.
    @Published private(set) var latestModel: String?
    /// Per chat, the models it can switch to and the one it runs on (v0.15,
    /// `models.v1`): the latest `models` frame, each replacing the last.
    @Published private(set) var models: [Int: Models] = [:]
    /// Per chat, the name of a model just chosen (v0.15): the strip shows it
    /// at once, until the next `context.usage` names the model itself.
    @Published private(set) var chosenModelName: [Int: String] = [:]
    /// The agent's commands and skills per folder, from `chat.commands`
    /// (v0.11 item 66), for the composer's slash list.
    @Published private(set) var commandsByFolder: [String: [AgentCommand]] = [:]
    /// The folder of the last `chat.commands` heard: its list stands in for
    /// a folder with none yet (the agent's commands rarely differ by folder).
    private var latestCommandsFolder: String?
    /// Per chat, the id of a `session.renew` the gateway has not answered:
    /// the card shows it busy and the composer waits.
    @Published var renewing: [Int: String] = [:]
    /// Per chat, the id of a `session.log` the gateway has not answered
    /// (v0.4): the card says "Logging…" and sends wait, as for a renewal.
    @Published var logging: [Int: String] = [:]
    /// The session whose New is asking "Log Session N first?" (W2).
    @Published var askingToLog: Int?

    // Threads (v0.16; read and acted on in Threads.swift).

    /// Main's thread proposals by id, as the gateway last said (`thread.proposal`).
    @Published private(set) var proposals: [String: ThreadProposal] = [:]
    /// The proposal whose `thread.start` is out: its card is dimmed until
    /// the gateway answers (the `started` proposal) or refuses (an `error`).
    @Published private(set) var startingProposal: String?
    /// That `thread.start`'s request id.
    private(set) var startingRequest: String?
    /// The thread that `thread.start` closes first (Close and start).
    @Published private(set) var startingClose: Int?
    /// The working thread whose close is asking "Close it anyway?".
    @Published var closingThread: Int?
    /// v0.28: the person's own `thread.start` (New thread) the gateway has not answered.
    @Published private(set) var openingThread: String?
    /// v0.28 (ZL3): New thread was clicked with every slot taken: the row shows the open threads to close one.
    @Published var newThreadLimitShown = false
    /// Counts the files the person chose to show (a Files row, Quick Open):
    /// the bar's Files callout closes on one (v0.33, spec 20).
    @Published private(set) var localShows = 0
    /// v0.28 (ZK2): the chat whose name is a field now (Rename…, or a double-click on the name).
    @Published var renaming: Int?
    /// Per thread, the id of a `thread.close` the gateway has not answered.
    @Published private(set) var closingThreads: [Int: String] = [:]
    /// Per thread, why its last close was refused (its log step could not
    /// start): the thread stays open and "Close without logging" is offered.
    @Published private(set) var closeFailures: [Int: CloseFailure] = [:]
    /// Proposals whose `thread.dismiss` is out, by proposal id, with the
    /// request id: Not now waits, so a double click sends one.
    @Published private(set) var dismissing: [String: String] = [:]
    /// Per thread, the calling cards put off with Later (card ids).
    @Published private(set) var dismissedCalls: [Int: Set<String>] = [:]
    /// Threads whose turn ended while you were elsewhere, not opened since
    /// (§9.3): the row's New reply dot and Main's done card. In memory only.
    @Published var newThreadReplies: Set<Int> = []
    /// Threads whose done card was dismissed (the dot stays).
    @Published var dismissedDone: Set<Int> = []
    /// The deployment's services from the latest `services.status`; `nil`
    /// until the first one on this connection ("Checking…").
    @Published var services: [Service]?
    /// Restarts sent and not yet answered by a `services.status`: service
    /// id → request id.
    @Published var restartingServices: [String: String] = [:]
    /// Per restarting service, how it was when Restart was pressed: only a
    /// status that moves it (to `checking`, or another state or detail)
    /// answers that restart.
    var restartBaselines: [String: Service] = [:]
    /// Per service, the id of its last `service.restart`, kept after a
    /// status ends the spinner: an `error` for it comes after that status.
    var lastRestartIds: [String: String] = [:]
    /// Per service, the gateway's reason its last restart failed (an
    /// `error` with its id), shown under the row until the next try.
    @Published var restartErrors: [String: String] = [:]
    /// The `services.restart_all` sent and not yet answered (v0.8 decision
    /// 4): its request id. The menu's Restart all services spins meanwhile.
    @Published var restartingAll: String?
    /// The id of the last `services.restart_all`, kept after the status that
    /// answers it ends the spinner: the gateway sends that status first and
    /// then, when the restart failed, the `error` carrying this id.
    var lastRestartAllId: String?
    /// The gateway's reason the last Restart all services failed (an
    /// `error` with its id), shown under it in the menu until the next try.
    @Published var restartAllError: String?
    /// The gateway or services action asking first (v0.8 decisions 3, 4).
    @Published var confirming: GatewayConfirmation?
    /// After a `chat.list`, gives up waiting for the first `services.status`
    /// (a gateway that sends none): the Gateway row alone, not "Checking…".
    var servicesFallback: Task<Void, Never>?
    /// How long `servicesFallback` waits.
    var servicesFallbackDelay: Duration = .seconds(5)
    /// v0.35: the chat whose nudge (S2) was raised when the person last came back to the app.
    @Published var nudgeRaised: Int?
    /// The app was opened or brought forward and the sessions have not been looked at since.
    var cameBack = true
    /// v0.35: the idle switch as the gateway last said it stands; `nil` until it has.
    @Published var idleState: IdleState?

    /// v0.36: the Board as the gateway last sent it.
    @Published var board = BoardState()
    /// The Board is what the viewer column shows (it belongs to the window, as a space does).
    @Published private(set) var boardOpen = false
    /// Where on the Board the person is: the board itself, or one task opened.
    @Published var boardTaskOpen: String?
    /// The task Stop all is asking about.
    @Published var boardStopAllAsking: String?
    /// Stops sent and not yet answered by the gateway: request id to what it was for.
    var boardStopsPending: [String: BoardStop] = [:]
    /// The last stop the gateway refused, in its words; cleared by the next stop.
    @Published var boardStopProblem: String?
    /// Opening the Board made the viewer wide: leaving it puts the window back.
    var boardBeganFocus = false
    /// The conversations that were shown wide beside the Board because it
    /// began Focus: none of them is remembered as in Focus once it closes.
    var boardFocusChats: Set<Int> = []
    /// v0.38: Answers sent for a run's question and not yet placed, by request id.
    @Published var boardAnswersPending: [String: BoardAnswer] = [:]
    /// The gateway's reason for refusing the last Answer, shown on that task's card.
    @Published var boardAnswerRefused: BoardAnswerRefusal?
    /// v0.38: the Board shows the runs that left it earlier (one level down, as a task is).
    @Published var boardEarlierOpen = false
    /// The request for a page of earlier runs that is out, if one is.
    @Published var boardEarlierAsked: String?
    /// The Files pane's switch (F1 Folder, F2 Bookmarks).
    @Published var filesTab: FilesTab = .folder
    /// The quick-open palette (F4) is showing.
    @Published var quickOpenShown = false
    /// The document view (F3) replaces the conversation and the viewer.
    @Published var documentMode = false
    /// The file the document view shows (absolute path).
    @Published var documentFile: String?
    /// The document view's text search: the query, the hits so far, and
    /// the `files.search` requests (one per root) still out.
    @Published var fileSearch: FileSearch?
    /// The tab to go back to when the document view closes.
    var filesTabBeforeDocument: FilesTab?

    enum FilesTab: String, Sendable { case folder, bookmarks, shared }

    /// One directory in one root of one chat's Files pane.
    struct FilesKey: Hashable, Sendable {
        var chat: Int
        var root: String
        var path: String
    }

    /// A `message.send` the gateway has not answered yet. The gateway
    /// echoes the person's words as `user.text` right after `turn.started`
    /// (the one bubble, live or replayed), so the app keeps the send only
    /// until that arrives — or until an `error` with the send's id refuses
    /// it, and the text and chips go back into the input bar.
    struct PendingSend: Equatable, Sendable {
        var id: String
        var text: String
        var attachments: [String]
        /// Whether the text and chips came out of the composer (a typed
        /// message) and go back there on a refusal. An action button's
        /// send never touched the composer, so a refusal restores nothing.
        var fromComposer: Bool = true
        /// Sent while the chat's `chat.open` was unanswered, on the same
        /// connection: the gateway answers in order, so that open's
        /// history cannot hold this send, and a replay keeps it in flight.
        var afterOpen: Bool = false
    }

    enum ConnectionState: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    // Settings (v0.18 §3.1; MCP servers acted on in McpServers.swift).

    /// The Settings tab shown; `/mcp` and `/plugin` choose one.
    @Published var settingsTab: SettingsTab = .general
    /// Settings › Labs's items from the gateway's hello (v0.25); `[]` when it sent none.
    @Published var labs: [LabItem] = []
    /// v0.25 §4: each chat's sign-in card, as the gateway's last `signin.wait` left it
    /// (`waiting`, or `current` for the moment "Signed in. Continuing…" shows).
    @Published var signinWaits: [Int: SigninWait] = [:]
    /// v0.25: when each chat's "Signed in. Continuing…" began; the card closes 1.5 s later.
    @Published var signinContinuing: [Int: Date] = [:]
    /// A save failed for a file no viewer shows (v0.20 fix round 2): the
    /// status line says so until it's opened or saved.
    @Published var editNotice: EditNotice?
    /// Asks to bring Settings forward: the main window calls SwiftUI's
    /// `openSettings` each time this changes.
    @Published var settingsOpenRequests = 0
    /// Counts each `/model` that asks the strip to open its model menu (v0.26.7).
    @Published var modelMenuRequests = 0
    /// Settings → MCP servers: the gateway's list and what is in flight.
    @Published var mcpServers = McpServersState()
    /// v0.37: the diagnostics switch and record as the gateway last said; `nil` before it has.
    @Published var diagnostics: DiagnosticsState?
    /// Save a copy: the zip made while Settings is open, a copy in the making, and a failure's words.
    @Published var diagnosticsSaved: URL?
    @Published var diagnosticsSaving = false
    @Published var diagnosticsSaveFailed: String?
    /// When this run last captured the app's state.
    @Published var lastCaptureAt: Date?
    /// Remove… asked first (ruling 11); `nil` when nothing is being asked.
    @Published var mcpRemoving: McpRemoveConfirmation?
    /// The Add sheet's request out, by id; `nil` when none.
    @Published var mcpAdding: String?
    /// Why the last Add was refused, shown in the sheet.
    @Published var mcpAddError: String?
    /// Counts Adds answered with the list: the sheet closes on a change.
    @Published var mcpAddFinished = 0
    /// Settings → Plugins (AR4; acted on in Plugins.swift).
    @Published var plugins = PluginsState()
    /// The Settings tabs on screen: a hello asks their lists again.
    var settingsTabsShowing: Set<SettingsTab> = []
    /// Plugins' Browse segment is on screen.
    var pluginsBrowseShowing = false

    // MCP Apps (v0.18 §2.3; read and acted on in MCPApps.swift).

    /// The app cards by the agent's call (`tool_use_id`), every chat's.
    @Published var apps: [String: AppState] = [:]
    /// Per chat, its live cards' ids (at most three; the newest last).
    @Published var liveApps: [Int: [String]] = [:]
    /// Frozen cards' last looks, in memory only (a restart shows the placeholder).
    @Published var appSnapshots: [String: NSImage] = [:]
    /// Per chat, the card whose page the viewer shows in place of the file view.
    @Published var viewerApp: [Int: String] = [:]
    /// The pages drawn (a card's, a viewer copy's) and their bridges.
    var appPages: [AppPageKey: MCPAppPage] = [:]
    var appBridges: [AppPageKey: MCPAppBridge] = [:]
    /// A page's `tools/call` out as `app.call_tool`, by request id.
    var pendingAppCalls: [String: (AppCallResult) -> Void] = [:]
    /// A page's `ui/message` out as `app.message`, oldest first.
    var pendingAppMessages: [PendingAppMessage] = []
    /// Per card, its `tools/call`s out, and when its last link opened.
    var appCallsInFlight: [String: Int] = [:]
    var appLinkTimes: [String: Date] = [:]
    /// The clock the link limit reads (a test sets it).
    var appClock: () -> Date = Date.init

    /// The last `seq` seen per chat, the watermark a reconnect asks for events since.
    private(set) var lastSeq: [Int: Int] = [:]

    /// Chats this app has opened in this run; each is re-opened on reattach.
    private(set) var openedChats: Set<Int> = []

    /// Where outbound frames go. The connection layer points this at the
    /// socket; before it is set (or when the socket is down) frames are
    /// dropped, and the next `hello` re-opens every chat anyway.
    var outbound: ((ClientMessage) -> Void)?

    /// Per chat, the `since` the last `chat.open` carried, so the matching
    /// `chat.history` knows whether to replace the transcript or append.
    private var pendingOpenSince: [Int: Int?] = [:]
    /// `chat.new` request ids whose reply should select the new chat.
    private var pendingNewChats: Set<String> = []
    /// Per `chat.new` request id, the first message to send once the
    /// gateway answers with the new chat (the start screen's Send).
    private var pendingStarts: [String: PendingStart] = [:]

    struct PendingStart: Equatable {
        var text: String
        var attachments: [String]
        var folder: URL
    }

    // MARK: - start screen state (no chat selected)

    /// What is typed on the start screen.
    @Published var startDraft: String = ""
    /// Files attached on the start screen, sent with the first message.
    @Published private(set) var startAttachments: [String] = []
    /// The permission mode the start screen's chip picked for the next
    /// session; applied with `session.mode` once the gateway makes it.
    @Published var startMode: PermissionMode?
    /// Per chat, when the running turn started (its `turn.started` stamp):
    /// the working line's elapsed time.
    @Published private(set) var turnStartedAt: [Int: Date] = [:]
    /// The folder the next chat starts in; `nil` means the default
    /// (`defaultStartFolder`). Set by the folder chip.
    @Published var chosenStartFolder: URL?
    /// Why the last start was refused (the gateway's message), shown under the composer.
    @Published private(set) var startError: String?
    /// Per chat, the turn the last delta belonged to, for coalescing (and the
    /// diagnostics recorder's turn for a reply, v0.26.4).
    private(set) var currentTurn: [Int: Int] = [:]
    /// Per chat and tool use, a permission outcome that arrived before the
    /// tool's row did (a card answered ahead of `tool.started`): drawn on
    /// the row when it starts.
    private var pendingOutcomes: [Int: [String: PermissionDecision]] = [:]

    /// A permission outcome with the note that went with it.
    struct PermissionDecision: Equatable, Sendable {
        var outcome: PermissionOutcome
        var note: String?
    }
    /// Per chat, the one send in flight (a second is refused `chat.busy`).
    private(set) var pendingSends: [Int: PendingSend] = [:]
    /// Reply directly (v0.16), per chat: the send that is the reply and the
    /// question it declines once the gateway has accepted that send.
    private(set) var pendingReplies: [Int: PendingReply] = [:]
    /// The chat whose composer has the keyboard focus, as the composer
    /// reports it: a card docking there leaves typed text alone (v0.16 fix).
    var focusedComposer: Int?
    /// Per chat, the messages the gateway holds for the agent's next step
    /// (v0.11, item 74), oldest first, as its last `chat.queue` listed them.
    @Published private(set) var queued: [Int: [QueuedMessage]] = [:]
    /// The artifact to put back in a chat's viewer when it is listed: the
    /// one showing when the app last quit (v0.6, `restoreViewerAtLaunch`).
    private var launchViewer: [Int: String] = [:]
    /// The launch's viewer rule has been applied (once per run).
    private var launchViewerDecided = false
    /// The session whose remembered viewer waits for its conversation
    /// (v0.8 decision 1): the welcome stands alone, and the artifact comes
    /// back when the person goes into the conversation.
    private(set) var heldViewer: Int?
    /// Per chat, the id of the artifact that was on screen when a replay
    /// from the beginning reset the list; put back when it is re-listed.
    private var restoreCurrent: [Int: String] = [:]
    /// A replay from the beginning is being applied: an artifact it shows
    /// again is not newer than what was remembered (`show`).
    private var replayingFromBeginning = false
    /// A `chat.history` is being applied (from the beginning or a catch-up):
    /// what it replays never moves the window's open space.
    private var replayingHistory = false
    /// The `files.list` requests in flight, by request id: the directory
    /// each asked for, so an expand asks once and the reply (or the error)
    /// lands on the directory as requested, whatever path the gateway
    /// echoes (a symlinked directory comes back under its resolved path).
    private(set) var pendingFileLists: [String: FilesKey] = [:]
    private var nextItemId = 0
    /// Ordering for status lines: per chat and chat-less, the strip shows
    /// whichever `status.set` (or error) came last.
    private var statusStamps: [Int: Int] = [:]
    private var gatewayStatusStamp = 0
    private var statusClock = 0
    /// Per chat, the relist of its folder waiting out `relistDelay` (v0.6).
    private var relistTasks: [Int: Task<Void, Never>] = [:]
    /// How long a write waits for the next before the folder is listed
    /// again: a turn of twenty edits lists it once.
    var relistDelay: Duration = .milliseconds(400)
    /// The connection loop's pause between attempts; `startGateway` cancels it.
    private var reconnectWait: Task<Void, Never>?
    /// Another window attached to this gateway and it closed this one
    /// (`error code=session.replaced`): the loop stops retrying, or the two
    /// windows would take the gateway from each other forever, until Start.
    private(set) var replacedElsewhere = false
    static let replacedCode = "session.replaced"
    static func replacedText(brand: String) -> String {
        "Another \(brand) window is using this gateway. Agent › Start brings it back here."
    }
    /// The loop's socket, while `run` is going; `stopGateway` closes it.
    private var client: GatewayClient?
    /// Whether `run` is going (the window is open).
    private var loopRunning = false

    /// The supervisor the app uses: set by `run`, and by the app at launch
    /// so Start works from the settings window before the main window's
    /// loop (or after it closed).
    weak var supervisor: GatewaySupervisor?

    /// The auto-open settings the reducer consults (spec §5.3), and the
    /// gateway address override a stop without a socket looks at.
    let settings: Settings

    /// The marks the agent has drawn in the viewer, per chat.
    let markStore = MarkStore()

    /// What the app says it is in `hello`; the app sets it at launch, and
    /// `run` again, so a stop without the loop's socket can attach too.
    var appVersion: String = "0.0.0-dev"

    init(settings: Settings = Settings()) {
        self.settings = settings
        // A remembered folder that is gone is dropped (v0.26.5).
        openFolders = settings.openFolders.filter { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        foldedRoots = settings.foldedRoots
        // A change to either viewer switch tells the gateway at once. The
        // publishers fire before the value lands, so send what they carry.
        viewerSwitchObserver = settings.$viewerAgentCanSee
            .combineLatest(settings.$viewerAgentChecksHTML)
            .dropFirst()
            .sink { [weak self] canSee, checks in
                MainActor.assumeIsolated { self?.sendViewerSettings(canSee: canSee, checks: checks) }
            }
        // v0.30.1: so does a change to the Spend switch.
        spendSwitchObserver = settings.$spendShown
            .dropFirst()
            .sink { [weak self] shown in
                MainActor.assumeIsolated { self?.sendSpendSettings(enabled: shown) }
            }
    }

    private var spendSwitchObserver: AnyCancellable?

    /// v0.30.1: tell the gateway whether the Spend switch is on, for the deployment's
    /// source to read. Only to a gateway that lists `spend.v1`.
    func sendSpendSettings(enabled: Bool? = nil) {
        guard hello?.capabilities.contains(SpendSummary.capability) == true else { return }
        send(.spendSettings(SpendSettings(enabled: enabled ?? settings.spendShown)))
    }

    /// v0.35: move the idle switch. Shown moved at once; `idle.state` says how it really stands.
    func setIdleSummaries(_ enabled: Bool) {
        guard hello?.capabilities.contains(IdleState.capability) == true else { return }
        idleState = IdleState(enabled: enabled)
        send(.idleSettings(IdleSettings(enabled: enabled, id: Self.requestId())))
    }

    // MARK: - viewer vision and spaces (v0.12)

    private var viewerSwitchObserver: AnyCancellable?

    /// The spaces from the latest `spaces.list`, in the gateway's order.
    @Published var spaces: [SpaceInfo] = []
    /// The space open in the viewer column, if any.
    @Published var openSpace: String?
    /// Where a `viewer.act` goes instead of `viewerAgent` (tests).
    var viewerActHandler: ((ViewerAct) -> Void)?
    /// Carries out the agent's `viewer.act` in the viewer on screen.
    private(set) lazy var viewerAgent = ViewerAgent(model: self)

    /// Act in the viewer and answer the gateway with one `viewer.result`.
    private func answerViewerAct(_ act: ViewerAct) {
        Task { [weak self] in
            guard let self else { return }
            let result = await self.viewerAgent.perform(act)
            self.send(.viewerResult(result))
        }
    }

    /// "Agent can see the viewer" as it stands: the person's choice, else the deployment's default, else on.
    var agentCanSee: Bool { settings.viewerAgentCanSee ?? hello?.viewerDefaults?.agentCanSee ?? true }

    /// "Agent checks HTML it creates": as above, and always off while the agent cannot see.
    var agentChecksHTML: Bool { agentCanSee && (settings.viewerAgentChecksHTML ?? hello?.viewerDefaults?.agentChecksHTML ?? true) }

    /// Whether a Properties block opens unfolded (v0.17 §3.7): the
    /// person's last choice, else the deployment's `[viewer] properties`,
    /// else folded.
    var propertiesOpen: Bool { settings.propertiesOpen ?? (hello?.viewerDefaults?.properties == "open") }

    /// Tell the gateway how the two switches stand. Only to a gateway that
    /// sent `viewer_defaults` (v0.12 on): an older one has no such message.
    func sendViewerSettings() {
        guard hello?.viewerDefaults != nil else { return }
        send(.viewerSettings(ViewerSettings(canSee: agentCanSee, checkHTML: agentChecksHTML)))
    }

    private func sendViewerSettings(canSee: Bool?, checks: Bool?) {
        guard let defaults = hello?.viewerDefaults else { return }
        let see = canSee ?? defaults.agentCanSee
        send(.viewerSettings(ViewerSettings(canSee: see, checkHTML: see && (checks ?? defaults.agentChecksHTML))))
    }

    /// The clock the dot and the "first seen" stamp read (tests set it).
    var now: () -> Date = Date.init
    /// Whether Portico is the active app (tests set it).
    var isAppActive: () -> Bool = { NSApplication.shared.isActive }
    /// Posts the "space updated" notification; `nil` where there is no
    /// notification centre (tests, a bare executable).
    var spaceNotifier: SpaceNotifying?
    /// The space the agent switched to (`artifact.space`) before its row had
    /// arrived in `spaces.list`.
    private var pendingOpenSpace: String?
    /// Whether the viewer column is showing while a space is open: the
    /// person can collapse it by hand, and opening a space shows it again.
    @Published private(set) var spaceViewerShown = true

    /// The space changed after the person last opened it (and after this app
    /// first saw it), and they want to know.
    func hasNew(_ id: String) -> Bool {
        guard settings.spacesNotify, let space = spaces.first(where: { $0.id == id }) else { return false }
        guard let updated = space.updatedDate else { return false }
        let since = max(settings.spacesLastOpened[id] ?? .distantPast, settings.spacesFirstSeen[id] ?? .distantPast)
        return updated > since
    }

    /// Show a space (or none, with `nil`); opening one clears its dot.
    /// Closing it leaves each chat's viewer as it was.
    func setOpenSpace(_ id: String?) {
        // v0.36: Work and a space both leave the Board.
        if boardOpen { closeBoard() }
        openSpace = id
        pendingOpenSpace = nil
        spaceScrollRequest = nil
        if id != nil { spaceViewerShown = true }
        // The file's own clock can run ahead of this one; opening it must still clear its dot.
        if let id { settings.spacesLastOpened[id] = max(now(), spaces.first { $0.id == id }?.updatedDate ?? .distantPast) }
    }

    /// v0.36: the Board takes the viewer column, as an opened space does.
    func showBoard() {
        boardOpen = true
        spaceViewerShown = true
    }

    func hideBoard() { boardOpen = false }

    /// The open space as a file for the viewer to draw, or `nil` with none open.
    var openSpaceArtifact: Artifact? {
        guard let id = openSpace, let space = spaces.first(where: { $0.id == id }) else { return nil }
        let media = Media(rawValue: space.media) ?? Media.of(path: space.location)
        return Artifact(
            id: Self.spaceArtifactPrefix + id, kind: .file, location: space.location, media: media,
            title: space.title, source: .text, open: true)
    }
    nonisolated static let spaceArtifactPrefix = "space:"

    /// What the viewer draws for `chat`: the open space (it belongs to the
    /// window, not a chat), else the chat's own current artifact.
    func shownArtifact(for chat: Int) -> Artifact? { openSpaceArtifact ?? current[chat] }

    /// The Refresh button: only when the gateway has a refresh command.
    /// Whether the viewer column is drawn: the shown chat's viewer, or an
    /// open space (it belongs to the window, so it shows with no chat too).
    var viewerColumnShown: Bool {
        guard !documentMode else { return false }
        if windowPageOpen { return spaceViewerShown }
        return shownChat.map { isViewerShown(for: $0) } ?? false
    }

    /// What reloads the open space's pane: the space and the `updated` the
    /// gateway last reported for it.
    var openSpaceContentKey: String? {
        guard let id = openSpace, let space = spaces.first(where: { $0.id == id }) else { return nil }
        return "\(id)|\(space.updated)"
    }

    var spacesCanRefresh: Bool { hello?.capabilities.contains(SpacesList.refreshCapability) == true }

    /// Apply a new `spaces.list`: stamp spaces seen for the first time,
    /// notify for the ones that changed, drop an open space that is gone.
    private func applySpaces(_ list: [SpaceInfo]) {
        let before = Dictionary(spaces.map { ($0.id, $0.updatedDate) }, uniquingKeysWith: { first, _ in first })
        let beforeUpdated = Dictionary(spaces.map { ($0.id, $0.updated) }, uniquingKeysWith: { first, _ in first })
        spaces = list
        // v0.22 (S5): a space whose file changed is done refreshing; and a
        // failure's words give way to the newer file (or go with the space).
        spaceRefreshing.apply(list)
        let latest = Dictionary(list.map { ($0.id, $0.updated) }, uniquingKeysWith: { first, _ in first })
        for id in spaceErrors.keys where latest[id] == nil || latest[id] != beforeUpdated[id] {
            spaceErrors[id] = nil
        }
        for space in list where settings.spacesFirstSeen[space.id] == nil {
            settings.spacesFirstSeen[space.id] = now()
        }
        if let pending = pendingOpenSpace {
            // The switch waits for its row once; a list without it drops it.
            if list.contains(where: { $0.id == pending }) { setOpenSpace(pending) } else { pendingOpenSpace = nil }
        }
        if let openSpace, !list.contains(where: { $0.id == openSpace }) { self.openSpace = nil }
        // The person is looking at it: what changed is not new to them.
        if let openSpace, isAppActive(), let updated = list.first(where: { $0.id == openSpace })?.updatedDate {
            settings.spacesLastOpened[openSpace] = max(now(), updated)
        }
        guard settings.spacesNotify, let notifier = spaceNotifier, !isAppActive() else { return }
        for space in list {
            guard let known = before[space.id], let was = known, let updated = space.updatedDate, updated > was else { continue }
            // v0.22 (S2): the page's `notice` words it; an empty one posts nothing.
            guard let notification = SpacesPresentation.notification(for: space) else { continue }
            notifier.post(space: space.id, title: space.title, body: notification.body, target: notification.target)
        }
    }

    // MARK: - v0.22: space actions, notices, fixed spaces, refreshing

    nonisolated static let spacesLog = Logger(subsystem: "Portico", category: "spaces")
    nonisolated static let dropLog = Logger(subsystem: "Portico", category: "drop")

    /// The open space's pane scrolls to `fragment` once (S2: a click on a
    /// worded notice). `serial` makes a second click a new request.
    struct SpaceScrollRequest: Equatable {
        let space: String
        let fragment: String
        let serial: Int
    }

    /// Set by `openSpace(_:scrollTo:)`; any other opening clears it, so the
    /// space does not jump on its next visit.
    @Published private(set) var spaceScrollRequest: SpaceScrollRequest?
    private var spaceScrollSerial = 0

    /// Open space `id` and, with a fragment, scroll its page there.
    func openSpace(_ id: String, scrollTo fragment: String?) {
        setOpenSpace(id)
        guard let fragment, !fragment.isEmpty else { return }
        spaceScrollSerial += 1
        spaceScrollRequest = SpaceScrollRequest(space: id, fragment: fragment, serial: spaceScrollSerial)
    }

    /// S5: the spaces reading as refreshing.
    @Published private(set) var spaceRefreshing = SpaceRefreshing()
    private var refreshingExpiry: Task<Void, Never>?

    /// The spinner and "Refreshing…": from a refresh sent until the file
    /// changes, it fails, or five minutes pass (read on `now`).
    func isRefreshing(_ id: String) -> Bool { spaceRefreshing.isRefreshing(id, now: now()) }

    /// The last refresh or action that failed, per space, in the gateway's
    /// words; the space's header shows it until the next request or a newer file.
    @Published private(set) var spaceErrors: [String: String] = [:]

    /// Refreshes and actions sent per space and not yet refused: an `error`
    /// echoing the space's id is theirs. (Rename and remove echo it too.)
    private var spaceRequestsInFlight: [String: Int] = [:]

    nonisolated static let noActCode = "space.no_act"

    /// The gateway names `spaces.act`: only then are `space-action:` links taken.
    var spacesCanAct: Bool { hello?.capabilities.contains(SpacesList.actCapability) == true }

    private func beginSpaceRequest(_ id: String) {
        spaceErrors[id] = nil
        spaceRequestsInFlight[id, default: 0] += 1
    }

    /// A refused or failed refresh or action: it ends the refreshing at once
    /// (an action's failure leaves a refresh alone), and its words show in
    /// the header. `space.no_act` is not shown: such links are ignored.
    /// Codes only `space.rename` and `space.remove` answer: not a refresh's or an action's.
    nonisolated static let renameOrRemoveCodes: Set<String> = [
        "space.invalid", "space.rename_failed", "space.remove_failed", "space.fixed",
    ]

    private func applySpaceError(_ error: ErrorMessage) {
        guard !Self.renameOrRemoveCodes.contains(error.code) else { return }
        guard let id = error.id, let count = spaceRequestsInFlight[id] else { return }
        spaceRequestsInFlight[id] = count > 1 ? count - 1 : nil
        // `protocol.invalid` on a space's id is a bad action or item: only `space.act` carries those.
        let fromAction = error.code == Self.noActCode || error.code.hasPrefix("space.act") || error.code == "protocol.invalid"
        if !fromAction { spaceRefreshing.end(id) }
        if error.code == Self.noActCode {
            Self.spacesLog.notice("space \(id, privacy: .public): the gateway has no act command; the link is ignored")
            return
        }
        spaceErrors[id] = error.message
    }

    /// S1: a `space-action:` link activated in space `space`'s page. Sent
    /// as `space.act` only to a gateway that names `spaces.act`, for a link
    /// that parses and a space still listed; anything else is a log line.
    func spaceActionLinkActivated(_ url: URL, space: String) {
        switch SpaceActionLink.parse(url) {
        case .notSpaceAction:
            return
        case .invalid(let why):
            Self.spacesLog.notice("space \(space, privacy: .public): action link ignored (\(why, privacy: .public))")
        case .action(let request):
            guard spacesCanAct else {
                Self.spacesLog.notice("space \(space, privacy: .public): action link ignored (the gateway has no spaces.act)")
                return
            }
            guard spaces.contains(where: { $0.id == space }) else {
                Self.spacesLog.notice("space \(space, privacy: .public): action link ignored (the space is not listed)")
                return
            }
            beginSpaceRequest(space)
            send(.spaceAct(SpaceAct(id: space, action: request.action, item: request.item)))
        }
    }

    // MARK: - v0.22 (S3): messages from the deployment

    /// Waiting above the open chat's message box; window-wide.
    @Published private(set) var deploymentMessages = DeploymentMessageQueue()

    /// A reply is streaming in the open chat: new messages wait for it.
    var replyStreaming: Bool {
        guard let chat = shownChat else { return false }
        return state(of: chat) == .working
    }

    /// The cards the dock draws, oldest first, and how many more wait.
    var dockedDeploymentMessages: (shown: [DeploymentMessage], more: Int) {
        deploymentMessages.visible(streaming: replyStreaming)
    }

    private func receiveDeploymentMessage(_ message: DeploymentMessage) {
        // A message not taken (its id already seen this run) posts nothing either.
        guard deploymentMessages.receive(message, streaming: replyStreaming),
              message.notify == true, let notifier = spaceNotifier else { return }
        let title = message.title.flatMap { $0.isEmpty ? nil : $0 } ?? brand.name
        notifier.postMessage(id: message.id, title: title, body: message.text)
    }

    /// Dock what was held once nothing streams in the open chat. Touches
    /// the published queue only when something is held.
    private func releaseHeldDeploymentMessages() {
        guard !deploymentMessages.held.isEmpty, !replyStreaming else { return }
        deploymentMessages.release()
    }

    /// Dismiss: the card is gone (spec §4 ruling); nobody is told.
    func dismissDeploymentMessage(_ id: String) {
        deploymentMessages.dismiss(id)
    }

    /// Open: the card's space, and the card is done. A space not listed
    /// (yet) leaves the card where it is.
    func openDeploymentMessage(_ id: String) {
        guard let message = deploymentMessages.message(id), let space = message.space,
              spaces.contains(where: { $0.id == space }) else { return }
        deploymentMessages.dismiss(id)
        setOpenSpace(space)
    }

    /// A pick of an ordinary file takes the viewer back to Work.
    private func leaveSpaceForFile() {
        if windowPageOpen, !replayingHistory { setOpenSpace(nil) }
    }

    /// ⌘0 is Work; ⌘1–⌘9 the nth space in the switcher's order. A number
    /// with no space behind it does nothing.
    func openSpaceAt(_ number: Int) {
        if number == 0 { setOpenSpace(nil); return }
        guard spaces.indices.contains(number - 1) else { return }
        setOpenSpace(spaces[number - 1].id)
    }

    /// Bumped to ask whichever composer is on screen to take focus.
    @Published private(set) var composerFocusRequests = 0

    /// Put the cursor in the composer on screen (v0.28: a new thread opens ready to type in).
    func requestComposerFocus() { composerFocusRequests += 1 }

    /// The New space dialog is up (AO2).
    @Published var newSpaceShown = false

    /// "New space…": the dialog opens. Nothing in any composer changes.
    func beginNewSpace() {
        newSpaceShown = true
    }

    /// Why Create cannot send right now, in a line for the dialog; nil when
    /// it can. The dialog dims Create and shows this, so Create never looks
    /// live and then does nothing.
    func newSpaceBlockedReason() -> String? {
        if let main = liveSession?.chat {
            if isSending(chat: main) { return "Main is still sending your last message." }
            if isSessionCommandPending(chat: main) { return "Main is finishing a session step." }
            if !queuesWhileWorking, isBusy(chat: main) { return "Main is busy; try again when it finishes." }
            return nil
        }
        if isStarting { return "Starting your first session…" }
        if startFolder == nil { return "Pick a folder on the start screen first." }
        return nil
    }

    /// The dialog's Create: one ordinary message to Main, shown as sent
    /// (Main's draft untouched; queued if Main is working). The window
    /// leaves the document view and goes to Main when it is on a thread,
    /// an earlier session or the welcome. With no Main yet, the message
    /// starts the first session (Ruling 19). A send that cannot go now
    /// (another is still in flight, or there is no folder to start in)
    /// leaves the dialog open with its words.
    func createSpace(_ draft: NewSpaceDraft) {
        guard draft.canCreate, newSpaceBlockedReason() == nil else { return }
        let message = draft.message
        if let main = liveSession?.chat {
            guard !isSending(chat: main) else { return }
            newSpaceShown = false
            closeDocumentView()
            if selected != main { open(chat: main) }
            dispatch(chat: main, text: message, attachments: [], fromComposer: false)
        } else {
            guard startFolder != nil, !isStarting else { return }
            newSpaceShown = false
            closeDocumentView()
            startChat(text: message, fromComposer: false)
        }
    }

    /// v0.22 (S5): the space reads as refreshing from here (see `isRefreshing`).
    func refreshSpace(_ id: String) {
        beginSpaceRequest(id)
        send(.spaceRefresh(SpaceRefresh(id: id)))
        guard let space = spaces.first(where: { $0.id == id }) else { return }
        spaceRefreshing.begin(id, updated: space.updated, at: now())
        scheduleRefreshingExpiry()
    }

    /// Seconds from `now` until the earliest refreshing space's five minutes
    /// are up (0 when overdue); `nil` with nothing refreshing.
    var refreshingExpiryDelay: TimeInterval? {
        spaceRefreshing.nextDeadline.map { max(0, $0.timeIntervalSince(now())) }
    }

    /// Redraw when the earliest refreshing space's five minutes are up.
    private func scheduleRefreshingExpiry() {
        refreshingExpiry?.cancel()
        guard let delay = refreshingExpiryDelay else { return }
        refreshingExpiry = Task { [weak self] in
            // A moment past the deadline, so `expire` sees it as up.
            try? await Task.sleep(for: .seconds(delay + 0.5))
            guard !Task.isCancelled, let self else { return }
            self.spaceRefreshing.expire(now: self.now())
            if !self.spaceRefreshing.ids.isEmpty { self.scheduleRefreshingExpiry() }
        }
    }

    // A rename or remove echoes the space's id too; its own error codes are
    // told apart in `applySpaceError`, so a refresh in flight keeps its count.
    func renameSpace(_ id: String, to title: String) {
        send(.spaceRename(SpaceRename(id: id, title: title)))
    }

    func removeSpace(_ id: String) {
        send(.spaceRemove(SpaceRemove(id: id)))
    }

    // MARK: - hello and reattach

    /// Record a `hello` from the gateway and return what to send to catch up.
    ///
    /// Same epoch as last time: the gateway is the one we were talking to, so
    /// re-open every chat with `since` set to its watermark and the ring
    /// buffer fills the gap. A different epoch: the gateway restarted, its
    /// sequence numbers started over, and the ring is empty — drop every
    /// watermark and open from the beginning so the transcript is replayed
    /// exactly once (Review Focus 2).
    func handleHello(_ incoming: HelloServer) -> [ClientMessage] {
        guard incoming.protocol == protocolVersion else {
            // The connection layer refuses this before it gets here; the
            // reducer refuses it too so no path opens chats on a mismatch.
            connection = .failed(GatewayClient.protocolMismatchText(incoming.protocol))
            return []
        }
        if let previous = hello, previous.epoch != incoming.epoch {
            lastSeq = [:]
            // A restarted gateway never saw (or will never answer) a send in
            // flight; the replay from the beginning carries any turn that ran.
            pendingSends = [:]
            pendingReplies = [:]
            // Its queue went with it (v0.11); `chat.open` says what is held.
            queued = [:]
        }
        // A send still in flight went out before the opens below: their
        // replays may hold it (or the old connection lost it).
        for chat in Array(pendingSends.keys) { pendingSends[chat]?.afterOpen = false }
        hello = incoming
        teamReconnected()
        teamCardsReconnected()
        // A `chat.remove` out on the lost connection is unconfirmed: its images stay.
        pendingRemovals = [:]
        extraRoots = []
        var frames: [ClientMessage] = openedChats.sorted().map { chat in
            .chatOpen(ChatOpen(chat: chat, since: lastSeq[chat], id: Self.requestId()))
        }
        // The extra folders go before any listing is asked again: a listing of one of them is
        // refused until the gateway has the list.
        frames += extraFoldersFrames()
        refreshExtraFolderChecks()
        // A listing in flight when the socket went away was never answered
        // (or its answer was lost with the socket): ask for each directory
        // again, under a new id, so its row does not say "Listing…" until
        // a refresh.
        let unanswered = Set(pendingFileLists.values)
        pendingFileLists = [:]
        for key in unanswered.sorted(by: { ($0.chat, $0.root, $0.path) < ($1.chat, $1.root, $1.path) }) {
            frames.append(filesListRequest(for: key))
        }
        return frames
    }

    /// Remember that a chat has been opened, so a reattach re-opens it.
    func noteOpened(chat: Int) {
        openedChats.insert(chat)
    }

    /// Forget a chat (removed, or no longer shown).
    func noteClosed(chat: Int) {
        openedChats.remove(chat)
        lastSeq[chat] = nil
    }

    /// Advance a chat's watermark from a chat-scoped, sequenced event.
    /// Unsequenced events (a transcript replay) and re-sent frames with an
    /// older `seq` (open cards on `chat.open`) leave it alone.
    func noteSeq(of message: ServerMessage) {
        let envelope = message.envelope
        guard let chat = envelope.chat, let seq = envelope.seq else { return }
        if let seen = lastSeq[chat], seen >= seq { return }
        lastSeq[chat] = seq
    }

    func isLive(chat: Int) -> Bool { live.contains(chat) }

    func setConnection(_ state: ConnectionState) { connection = state }

    // MARK: - the reducer

    /// Apply one frame from the gateway.
    func apply(_ message: ServerMessage) {
        // v0.22 (S3): a reply that ended (or a chat that stopped) lets held messages dock.
        defer { releaseHeldDeploymentMessages() }
        switch message {
        case .hello(let hello):
            // Each gateway says afresh: a restarted one has read the config.
            configStale = hello.configStale ?? false
            // v0.24: `[voice] read_aloud` shows Read aloud in Settings; absent falls back to the app's flag.
            settings.deploymentReadAloud = hello.voice?.readAloud ?? false
            // v0.25: Labs; a Labs tab left with nothing in it falls back to General.
            labs = hello.labs ?? []
            // v0.26: ElevenLabs voices are part of Read aloud, so they need its item too.
            settings.elevenLabsAvailable = labs.contains { $0.key == LabItem.elevenLabsKey }
                && labs.contains { $0.key == LabItem.readAloudKey }
            if settingsTab == .labs && labItems.isEmpty { settingsTab = .general }
            // Services are checked afresh too: "Checking…" until it says.
            // A gateway older than v0.4 never will: the Gateway row alone.
            services = Self.gatewaySendsServices(hello.gatewayVersion) ? nil : []
            restartingServices = [:]
            restartBaselines = [:]
            lastRestartIds = [:]
            restartErrors = [:]
            restartingAll = nil
            lastRestartAllId = nil
            restartAllError = nil
            // A check this gateway was not asked for; why one was cut off stays for the menu to say.
            endUpdateCheck()
            // Settings' MCP servers are asked for afresh (v0.18).
            resetMcpServers()
            resetPlugins()
            // The models too (v0.15): the gateway sends its kept list for
            // each live session after hello, so nothing older outlives it.
            models = [:]
            chosenModelName = [:]
            servicesFallback?.cancel()
            servicesFallback = nil
            // A log or renewal sent on the old connection was never
            // answered (or its answer was lost with it); the `chat.list`
            // that follows says how each session is now.
            logging = [:]
            renewing = [:]
            // Likewise a thread start or close in flight (v0.16): the
            // proposals and `chat.list` that follow say how each stands.
            openingThread = nil
            newThreadLimitShown = false
            renaming = nil
            startingProposal = nil
            startingRequest = nil
            startingClose = nil
            closingThreads = [:]
            dismissing = [:]
            // v0.30: a gateway without the spend summary sends none to replace an earlier one's.
            if !hello.capabilities.contains(SpendSummary.capability) {
                spend = nil
            }
            if !hello.capabilities.contains(IdleState.capability) {
                idleState = nil
            }
            // v0.37: the switch as it stands, for the Help menu's tick before Settings is opened.
            if hello.capabilities.contains(DiagnosticsState.capability) {
                send(.diagnosticsGet(DiagnosticsGet(id: Self.requestId())))
            } else {
                diagnostics = nil
            }
            // v0.36: a gateway without the Board has none, and the Board is not a place to be.
            if !hello.capabilities.contains(BoardSnapshot.capability) {
                board = BoardState()
                if boardOpen { closeBoard() }
            }
            // A gateway without spaces has no list to trust: what an earlier
            // one sent is stale, and so is a space open from it.
            if !hello.capabilities.contains(SpacesList.capability) {
                spaces = []
                openSpace = nil
                pendingOpenSpace = nil
            }
            failPendingAppRequests()
            for frame in handleHello(hello) {
                if case .chatOpen(let open) = frame {
                    pendingOpenSince[open.chat] = open.since
                    live.remove(open.chat)
                }
                send(frame)
            }
            sendViewerSettings()
            sendSpendSettings()
            resumeSettingsLists()

        case .viewerAct(let act):
            if let viewerActHandler { viewerActHandler(act) } else { answerViewerAct(act) }

        case .spacesList(let list):
            applySpaces(list.spaces)

        case .deploymentMessage(let message):
            receiveDeploymentMessage(message)

        case .signinWait(let wait):
            receiveSigninWait(wait)

        case .chatList(let list):
            let wasLiveThread = selected.flatMap { shown in chats.first { $0.chat == shown } }
                .map { $0.thread != nil && $0.ended == nil } ?? false
            confirmRemovals(listed: list.chats)
            chats = list.chats
            nextChat = list.nextChat
            nextSession = list.nextSession
            chatsListed = true
            gaveUpBeforeList = false
            if let selected, !list.chats.contains(where: { $0.chat == selected }) {
                self.selected = nil
            }
            for chat in Array(openedChats) where !list.chats.contains(where: { $0.chat == chat }) {
                forget(chat: chat)
            }
            openLiveSessionIfNeeded()
            returnToMainIfShownThreadEnded(wasLiveThread: wasLiveThread)
            proposals = proposals.filter { proposal in list.chats.contains { $0.chat == proposal.value.chat } }
            settleStartingProposal()
            loadLiveThreads()
            awaitServicesStatus()
            considerNudge()

        case .chatState(let state):
            if let index = chats.firstIndex(where: { $0.chat == state.chat }) {
                chats[index].state = state.state
                if let mode = state.mode { chats[index].mode = mode }
                if let unlogged = state.unlogged {
                    chats[index].unlogged = unlogged
                    // v0.35: sent beside it; absent with it there means no work since the log.
                    chats[index].workSince = state.workSince
                }
            }
            ScrollTrace.note("state chat=\(state.chat) \(state.state.rawValue.replacingOccurrences(of: " ", with: "-"))")
            if state.state == .stopped { stopOpenWork(chat: state.chat) }
            // v0.35: work began: the nudge waits for the next return.
            if state.state != .idle, nudgeRaised == state.chat { nudgeRaised = nil }
            if let id = state.id, pendingNewChats.remove(id) != nil {
                // The new session runs in what the start screen's chip
                // showed: the pick, else the deployment's mode. Should the
                // gateway have started it in another, say so now.
                let wanted = startModeShown
                startMode = nil
                if let mode = state.mode, wanted != mode {
                    send(.sessionMode(SessionMode(chat: state.chat, mode: wanted, id: Self.requestId())))
                }
                open(chat: state.chat)
                if let start = pendingStarts.removeValue(forKey: id) {
                    dispatch(chat: state.chat, text: start.text, attachments: start.attachments, fromComposer: true)
                }
            }
            if let id = state.id { noteThreadAnswer(id: id, chat: state.chat) }
            noteSeq(of: message)

        case .threadProposal(let proposal):
            proposals[proposal.proposal] = proposal
            if proposal.state != .pending { dismissing[proposal.proposal] = nil }
            settleStartingProposal()

        case .chatHistory(let history):
            applyHistory(history)

        case .chatQueued(let accepted):
            noteAppMessageTaken(chat: accepted.chat, id: accepted.id, echo: false)
            // Held for the agent's next step (v0.11): the send is answered;
            // the card comes with the `chat.queue` that follows.
            if let id = accepted.id, pendingSends[accepted.chat]?.id == id {
                pendingSends[accepted.chat] = nil
            }
            // Reply directly: the reply is held, so now the question is declined.
            if let id = accepted.id, let reply = pendingReplies[accepted.chat], reply.send == id {
                pendingReplies[accepted.chat] = nil
                answerCard(.declining(chat: accepted.chat, id: reply.card, .replied))
            }

        case .chatQueue(let list):
            queued[list.chat] = list.items.isEmpty ? nil : list.items
            // Stop gave them back (v0.11, Larry 10-30): into the composer, to send again or delete.
            if let returned = list.returned, !returned.isEmpty {
                putBack(returned, chat: list.chat)
            }

        case .chatLive(let liveMarker):
            live.insert(liveMarker.chat)
            pendingOpenSince[liveMarker.chat] = nil
            noteSeq(of: message)

        case .artifactCreated(let created):
            // Stored artifacts re-sent on chat.open carry no seq and arrive once each.
            applyEvent(message, to: created.chat)
            noteSeq(of: message)

        case .filesRoots(let roots):
            let now = roots.roots.filter(\.isExtra)
            // A name that now points elsewhere, or is gone, must not keep the old folder's listing.
            let kept = Dictionary(now.map { ($0.name, $0.path) }, uniquingKeysWith: { _, last in last })
            let stale = Set(extraRoots.filter { kept[$0.name] != $0.path }.map(\.name))
            if !stale.isEmpty {
                fileTree = fileTree.filter { !stale.contains($0.key.root) }
                fileListErrors = fileListErrors.filter { !stale.contains($0.key.root) }
                pendingFileLists = pendingFileLists.filter { !stale.contains($0.value.root) }
            }
            extraRoots = now

        case .filesList(let list):
            // A direct answer (`id`, no seq) to the Files pane's request,
            // filed under the directory that was asked for: the gateway
            // echoes the path it resolved, which for a symlinked directory
            // is the target's, and the tree's rows are the names as listed.
            // A reply to a request no longer waited for (a refresh dropped
            // it) is stale and goes nowhere.
            if let id = list.id, let key = pendingFileLists.removeValue(forKey: id) {
                fileTree[key] = list.entries
                fileListErrors[key] = nil
                forgetFolders(under: key, notIn: list.entries)
            } else if list.id == nil, let chat = list.chat {
                fileTree[FilesKey(chat: chat, root: list.root, path: list.path)] = list.entries
            }

        case .statusSet(let status):
            if let chat = status.chat {
                setStatus(status.text, for: chat)
            } else {
                gatewayStatus = status.text
                gatewayStatusStamp = nextStatusStamp()
            }
            noteSeq(of: message)

        case .contextUsage(let usage):
            contextUsage[usage.chat] = usage
            chosenModelName[usage.chat] = nil
            if let name = usage.displayModel { latestModel = name }
            noteSeq(of: message)

        case .spendSummary(let summary):
            spend = summary

        case .idleState(let state):
            idleState = state

        case .boardSnapshot(let snapshot):
            board.replace(with: snapshot)

        case .boardTask(let changed):
            board.apply(changed.task)
            boardTaskArrived(changed.task)

        case .boardCleared(let cleared):
            board.remove(cleared.tasks)
            boardTasksLeft(cleared.tasks)

        case .boardSchedule(let schedule):
            board.replaceSchedule(schedule.jobs)

        case .boardHistory(let page):
            boardHistoryArrived(page)

        case .models(let list):
            // A switch (the current choice changed): the strip names the
            // choice now rather than the old model until the next reply.
            if let before = models[list.chat], before.current != list.current {
                chosenModelName[list.chat] = ModelMenuPresentation.label(for: list.current, in: list.choices)
            }
            models[list.chat] = list

        case .chatCommands(let commands):
            let folder = Self.commandsKey(commands.folder)
            commandsByFolder[folder] = commands.commands
            latestCommandsFolder = folder

        case .sessionRenewed(let renewed):
            applyRenewed(renewed)

        case .sessionLogged(let logged):
            applyLogged(logged)

        case .servicesStatus(let status):
            servicesFallback?.cancel()
            servicesFallback = nil
            applyServicesStatus(status)

        case .filesResults(let results):
            applySearchResults(results)

        case .configStale:
            configStale = true

        case .updateAvailable(let update):
            updateVersion = update.version

        case .updateChecked(let checked):
            updateVersion = checked.version
            finishUpdateCheck(id: checked.id, checked.version == nil ? .upToDate : .found)

        case .teamState(let state):
            teamState = state
            teamStateArrived(state)

        case .teamResult(let result):
            if !teamShareResultArrived(result), !teamCardResultArrived(result) { teamResultArrived(result) }

        case .teamShareDraft(let draft):
            teamShareDraftArrived(draft)
            teamCardDraftArrived(draft)

        case .teamShareCard(let card):
            teamShareCardArrived(card)

        case .error(let error):
            // A refused `chat.remove` keeps the chat's images (v0.19 §8.2).
            if let id = error.id { pendingRemovals[id] = nil }
            lastError = error
            teamShareErrorArrived(error)
            teamCardErrorArrived(error)
            applySpaceError(error)
            applyBoardError(error)
            applyAppRefusal(error)
            applyMcpError(error)
            applyPluginsError(error)
            if error.code == Self.replacedCode { replacedElsewhere = true }
            // A refused renew: the card is no longer busy; the status line
            // (below) carries the gateway's reason like any other error.
            if let id = error.id, let chat = renewing.first(where: { $0.value == id })?.key {
                renewing[chat] = nil
            }
            // A refused log or restart: likewise no longer pending.
            if let id = error.id, let chat = logging.first(where: { $0.value == id })?.key {
                logging[chat] = nil
            }
            // A refused or failed row restart: the row says why (v0.8), even
            // when a status already ended its spinner.
            if let id = error.id, let service = lastRestartIds.first(where: { $0.value == id })?.key {
                restartingServices[service] = nil
                restartBaselines[service] = nil
                lastRestartIds[service] = nil
                restartErrors[service] = error.message
            }
            // A failed Restart all services (v0.8 decision 4): the menu says
            // why. The gateway's status comes first and ends the spinner, so
            // the error is matched against the last request, not the pending one.
            if let id = error.id, id == lastRestartAllId {
                restartingAll = nil
                lastRestartAllId = nil
                restartAllError = error.message
            }
            finishUpdateCheck(id: error.id, .failed(error.message))
            if let id = error.id { noteThreadRefusal(id: id, code: error.code, message: error.message) }
            if let id = error.id, fileSearch?.pending[id] != nil {
                fileSearch?.pending[id] = nil
            }
            // A refused start: the chat was never made, so the words and
            // files go back on the start screen with the gateway's reason.
            if let id = error.id, let start = pendingStarts.removeValue(forKey: id) {
                pendingNewChats.remove(id)
                startDraft = startDraft.isEmpty ? start.text : start.text + "\n" + startDraft
                startAttachments = start.attachments + startAttachments.filter { !start.attachments.contains($0) }
                startError = error.message
            }
            if let chat = error.chat {
                // v0.22.1: a refusal that explains a failed turn goes on that
                // turn's line; anything else, or with no such turn, to the status line.
                // v0.26.6: a relist asks again for an open folder whose listing was refused; the
                // same refusal again is already on the folder's row and is not said a second time.
                let listing = error.id.flatMap { pendingFileLists[$0] }
                let repeated = listing.map { fileListErrors[$0] == error.message } ?? false
                if !repeated, !explainFailedTurn(error, chat: chat) {
                    setStatus(error.message, for: chat)
                }
                if let id = error.id, let pending = pendingSends[chat], pending.id == id {
                    restore(pending, to: chat)
                }
                // A refused reply declines nothing: the question stays docked.
                if let id = error.id, pendingReplies[chat]?.send == id {
                    pendingReplies[chat] = nil
                }
            }
            // A refused listing: the directory is no longer pending (so it
            // can be asked for again) and its row shows the refusal in place
            // of its earlier listing. The refusal is kept (v0.26.6): a relist
            // asks for an open folder again, so one made again is shown; one
            // that is gone is forgotten when its parent's listing lacks it.
            if let id = error.id, let key = pendingFileLists.removeValue(forKey: id) {
                fileListErrors[key] = error.message
                fileTree[key] = nil
            }

        case .appCallResult(let result):
            applyAppCallResult(result)

        case .mcpServers(let list):
            applyMcpServers(list)

        case .diagnosticsState(let state):
            applyDiagnostics(state)

        case .pluginsState(let state):
            applyPluginsState(state)

        case .pluginsDetails(let details):
            applyPluginsDetails(details)

        case .pluginsOptions(let options):
            applyPluginsOptions(options)

        case .appOpen, .appResult, .appCancelled:
            // Not sequenced (no seq): applied as they come, live or replayed.
            guard let chat = message.envelope.chat else { return }
            applyEvent(message, to: chat)

        case .turnStarted, .userText, .textDelta, .toolStarted, .toolFinished, .turnFinished, .cardAsk, .cardAnswered, .cardCancel,
            .chatCompacted, .chatNotice, .mcpSignin, .agentStarted, .agentProgress, .agentFinished, .workflowStarted, .workflowPhase,
            .workflowFinished:
            guard let chat = message.envelope.chat else { return }
            // A sequenced event we already hold (a re-sent card, a ring
            // overlap) is not applied twice; the card case de-duplicates by
            // id as well, for frames that arrive without a seq.
            if let seq = message.envelope.seq, let seen = lastSeq[chat], seq <= seen, !isCard(message) {
                return
            }
            applyEvent(message, to: chat)
            noteSeq(of: message)
            // v0.36.4: with the clicks in the trace, what the conversation was doing.
            if case .turnStarted(let started) = message {
                ScrollTrace.note("turn chat=\(chat) started turn=\(started.turn)")
            } else if case .turnFinished(let finished) = message {
                ScrollTrace.note("turn chat=\(chat) finished turn=\(finished.turn) outcome=\(finished.outcome.rawValue)")
            }
            // A turn that ended in an error before the agent said or did
            // anything (its engine could not start) is not a reply (v0.7).
            if case .turnFinished(let finished) = message,
                finished.outcome != .error || turnHadAgentOutput(chat: chat, turn: finished.turn)
            {
                noteLastReply(chat: chat, at: finished.ts)
                noteThreadTurnFinished(chat: chat, outcome: finished.outcome)
            }
            if FolderRelist.triggers(message, tool: { toolName(chat: chat, toolUseId: $0) }) {
                scheduleRelist(chat: chat)
            }
        }
    }

    /// A live turn finished: the session's last reply is now (the welcome's
    /// line), without waiting for the next `chat.list`. Only live frames:
    /// a replay's `ts` is the time of the replay.
    private func noteLastReply(chat: Int, at ts: String) {
        guard let index = chats.firstIndex(where: { $0.chat == chat }) else { return }
        chats[index].lastReply = ts
    }

    /// Whether the transcript holds anything from the agent (text, a tool,
    /// a card) between turn `turn`'s echo and its finish marker.
    func turnHadAgentOutput(chat: Int, turn: Int) -> Bool {
        let items = transcripts[chat] ?? []
        var index = items.endIndex
        if case .turnMarker(let marker)? = items.last, marker.turn == turn { index -= 1 }
        while index > items.startIndex {
            index -= 1
            switch items[index] {
            case .assistantText, .card, .agents: return true
            case .tool(let row): if row.turn == turn { return true }
            case .userText(let user): if user.turn == turn { return false }
            case .turnMarker: return false
            case .compacted, .notice, .filesCreated, .signinContinued, .mcpSignin: continue
            }
        }
        return false
    }

    /// The tool a row started with, by its use id.
    func toolName(chat: Int, toolUseId: String) -> String? {
        guard let index = Self.toolIndex(toolUseId, in: transcripts[chat] ?? []),
            case .tool(let row) = transcripts[chat]?[index]
        else {
            // A subagent's step (v0.10): its rows live with the agent.
            return agentActivity[chat]?.agents.lazy.flatMap(\.rows).last { $0.toolUseId == toolUseId }?.tool
        }
        return row.tool
    }

    private func isCard(_ message: ServerMessage) -> Bool {
        if case .cardAsk = message { return true }
        if case .cardCancel = message { return true }
        return false
    }

    /// `chat.history`: a replay from the beginning replaces the transcript;
    /// a catch-up (`since` was sent) appends what the ring held after the
    /// watermark. `truncated` on a catch-up means the gap could not be
    /// filled: refetch from the beginning. `truncated` on a reply to an
    /// open from the beginning is as good as it gets (the ring wrapped and
    /// there is no transcript): apply it, asking again would only loop.
    private func applyHistory(_ history: ChatHistory) {
        let chat = history.chat
        let since: Int? = pendingOpenSince[chat] ?? nil
        if history.truncated, since != nil {
            lastSeq[chat] = nil
            pendingOpenSince[chat] = .some(nil)
            send(.chatOpen(ChatOpen(chat: chat, since: nil, id: Self.requestId())))
            return
        }
        let fromBeginning = since == nil || history.events.contains { $0.envelope.seq == nil }
        let kept = pendingSends[chat].flatMap { $0.afterOpen ? $0 : nil }
        if fromBeginning {
            transcripts[chat] = []
            openCards[chat] = []
            // Files the person opened from the Files pane are this app's
            // alone: the gateway never lists them, so they stay.
            // A file being edited stays on screen (v0.20): a reconnect's
            // replay must not throw the person out of Edit.
            let editing = current[chat].map { EditSessions.shared.isEditing(location: $0.location) } ?? false
            artifacts[chat] = (artifacts[chat] ?? []).filter { Self.isLocal($0) || (editing && $0.id == current[chat]?.id) }
            // The stored artifacts follow as open=false; the one on screen
            // comes back if it is still among them (`applyEvent`), and
            // nothing else pops open on a replay.
            if let shown = current[chat], !Self.isLocal(shown), !editing {
                restoreCurrent[chat] = shown.id
                current[chat] = nil
            }
            closedCards[chat] = [:]
            agentActivity[chat] = nil
            currentTurn[chat] = nil
            turnStartedAt[chat] = nil
            pendingOutcomes[chat] = nil
            lastSeq[chat] = nil
            // The replay is the whole truth of the chat: its `user.text` is
            // the bubble for any send that ran; a send the gateway never saw is gone.
            pendingSends[chat] = nil
        }
        replayingFromBeginning = fromBeginning
        replayingHistory = true
        defer {
            replayingFromBeginning = false
            replayingHistory = false
        }
        for event in history.events {
            if let seq = event.envelope.seq, let seen = lastSeq[chat], seq <= seen { continue }
            applyEvent(event, to: chat)
            noteSeq(of: event)
        }
        // Except a send made while this open was out (the welcome's first
        // message at launch): the gateway answered the open first, so the
        // replay's `user.text`s are older turns; the send's own echo, or
        // its refusal, is still to come.
        if let kept { pendingSends[chat] = kept }
    }

    /// v0.25 §3: whether a message's time is real. A transcript replay's
    /// events (in `chat.history`, unstamped) carry real times only from a
    /// gateway that lists `history.times.v1` (ruling 6); a ring event (stamped)
    /// and a live one always do.
    private func trustedTime(_ ts: String, noTime: Bool?, seq: Int?) -> Date? {
        MessageTime.shown(ts, noTime: noTime, fromHistory: replayingHistory && seq == nil, gatewayTimes: gatewayTimes)
    }

    /// Whether the gateway stamps replayed history with the transcript's real times (`history.times.v1`).
    private var gatewayTimes: Bool { hello?.capabilities.contains(ChatHistory.timesCapability) == true }

    /// The per-event reducer shared by live frames and a history replay.
    private func applyEvent(_ event: ServerMessage, to chat: Int) {
        // A subagent's tool row is a step in its list, not the
        // conversation's (v0.10 decision 4).
        if case .toolStarted(let started) = event, started.agentId != nil {
            return applyAgentEvent(event, to: chat)
        }
        if case .toolFinished(let finished) = event, finished.agentId != nil {
            return applyAgentEvent(event, to: chat)
        }
        switch event {
        case .turnStarted, .userText, .turnFinished, .agentStarted, .agentProgress, .agentFinished,
            .workflowStarted, .workflowPhase, .workflowFinished:
            applyAgentEvent(event, to: chat)
        default: break
        }

        var items = transcripts[chat] ?? []
        defer { transcripts[chat] = items }

        switch event {
        case .turnStarted(let started):
            currentTurn[chat] = started.turn
            turnStartedAt[chat] = SessionTime.parse(started.ts) ?? Date()

        case .userText(var user):
            // The gateway's echo is the bubble, live or replayed; the send
            // that started this turn has been accepted and owes nothing more.
            currentTurn[chat] = user.turn
            // v0.25: a replayed time the app can't trust is not shown.
            if trustedTime(user.ts, noTime: user.noTime, seq: user.seq) == nil { user.noTime = true }
            items.append(.userText(user))
            pendingSends[chat] = nil
            if user.via != nil, !replayingHistory { noteAppMessageTaken(chat: chat, id: user.id, echo: true) }
            // The gateway records a session's title from its first message but
            // only says so in the next chat.list; take it from the echo now.
            if let index = chats.firstIndex(where: { $0.chat == chat }), chats[index].title == nil {
                chats[index].title = SessionPresentation.title(from: user.text)
            }

        case .textDelta(let delta):
            if case .assistantText(let id, let text, let at)? = items.last, currentTurn[chat] == delta.turn {
                items[items.count - 1] = .assistantText(id: id, text: text + delta.text, at: at)
            } else {
                currentTurn[chat] = delta.turn
                // v0.25: the reply's time is its first frame's, when it is a real one.
                let at = trustedTime(delta.ts, noTime: delta.noTime, seq: delta.seq) != nil ? delta.ts : nil
                items.append(.assistantText(id: Self.itemId(&nextItemId), text: delta.text, at: at))
            }

        case .toolStarted(let started):
            currentTurn[chat] = started.turn
            var row = ToolRow(
                toolUseId: started.toolUseId, turn: started.turn, tool: started.tool,
                summary: started.summary, input: started.input, at: started.ts)
            if let decision = pendingOutcomes[chat]?.removeValue(forKey: row.toolUseId) {
                row.permission = decision.outcome
                row.note = decision.note
            }
            if let index = items.lastIndex(where: { if case .tool(let r) = $0 { return r.toolUseId == row.toolUseId } else { return false } }) {
                // A re-sent start keeps what was already drawn on the row.
                if case .tool(let old) = items[index] {
                    row.permission = row.permission ?? old.permission
                    row.note = row.note ?? old.note
                    row.unanswered = old.unanswered
                    row.at = old.at ?? row.at
                }
                items[index] = .tool(row)
            } else {
                items.append(.tool(row))
            }

        case .toolFinished(let finished):
            // v0.31 (PORT-98): a step of the agent's is where a temporary copy is removed.
            if !replayingHistory { returnFromVanished(chat: chat) }
            if let index = items.lastIndex(where: { if case .tool(let r) = $0 { return r.toolUseId == finished.toolUseId } else { return false } }),
                case .tool(var row) = items[index]
            {
                row.finished = true
                row.ok = finished.ok
                row.result = finished.summary
                row.at = finished.ts
                if let permission = finished.permission {
                    row.permission = permission
                    row.note = finished.note ?? row.note
                }
                row.answers = finished.answers ?? row.answers
                items[index] = .tool(row)
            } else {
                // The start fell off the ring; show the finish rather than lose it.
                items.append(.tool(ToolRow(
                    toolUseId: finished.toolUseId, turn: finished.turn, tool: "tool", summary: finished.summary,
                    input: [:], finished: true, ok: finished.ok, result: finished.summary,
                    permission: finished.permission, note: finished.note, at: finished.ts, answers: finished.answers)))
            }

        case .turnFinished(let finished):
            if !replayingHistory { returnFromVanished(chat: chat) }
            // v0.25: a wait already running for this turn (re-sent before its history) keeps it paused.
            let paused = finished.reason == SigninPresentation.expiredReason
                && signinWaits[chat].map { $0.turn == finished.turn && $0.state == .waiting } == true
            items.append(.turnMarker(TurnMarker(
                turn: finished.turn, outcome: finished.outcome, finishReason: finished.reason, signinPaused: paused)))
            if currentTurn[chat] == finished.turn { currentTurn[chat] = nil }
            turnStartedAt[chat] = nil

        case .cardAsk(let card):
            var open = openCards[chat] ?? []
            if open.contains(where: { $0.id == card.id }) { break }
            // The gateway sends a card only while it holds it open, and
            // re-sends every open card on chat.open. A card this app marked
            // answered that comes back can only mean the answer never
            // reached the gateway (a send is fire-and-forget, and the
            // gateway forgets a card the moment it accepts an answer): the
            // card is open again, pinned again, for the person to answer
            // once more. A cancel is the gateway's own word and stands.
            if let why = closedCards[chat]?[card.id], why != Self.answeredMarker { break }
            closedCards[chat]?[card.id] = nil
            open.append(card)
            openCards[chat] = open
            // V1: a permission card is one unit with its tool row — docked
            // above the composer while open, its outcome drawn on the row
            // after. v0.16: a question card too, docked, its record drawn on
            // its `AskUserQuestion` row. Neither leaves a copy of its own in
            // the transcript; a form keeps its inline record.
            if card.kind == .form {
                let inline = TranscriptItem.card(card)
                if !items.contains(where: { $0.id == inline.id }) {
                    items.append(inline)
                }
            }

        case .cardAnswered(let answered):
            // The gateway accepted an answer (ours, or one given before a
            // relaunch and now replayed): the card is closed either way.
            let asked = openCards[chat]?.first { $0.id == answered.id }
            closeCard(chat: chat, id: answered.id, why: Self.answeredMarker)
            if let outcome = answered.outcome, let toolUseId = answered.toolUseId ?? asked?.toolUseId {
                record(PermissionDecision(outcome: outcome, note: answered.note), on: toolUseId, in: &items, chat: chat)
            }

        case .cardCancel(let cancel):
            let asked = openCards[chat]?.first { $0.id == cancel.id }
            let reason = cancel.reason ?? "cancelled"
            closeCard(chat: chat, id: cancel.id, why: reason)
            if asked?.kind == .permission, let toolUseId = asked?.toolUseId,
                let index = Self.toolIndex(toolUseId, in: items), case .tool(var row) = items[index], row.permission == nil
            {
                row.unanswered = reason
                items[index] = .tool(row)
            }

        case .artifactCreated(let created):
            let artifact = created.artifact
            if let space = artifact.space {
                // Talking about a space switches to it; it is never opened as a
                // file. A replay of the chat's past does not.
                if artifact.open, !replayingHistory {
                    if spaces.contains(where: { $0.id == space }) { setOpenSpace(space) } else { pendingOpenSpace = space }
                }
                break
            }
            var list = artifacts[chat] ?? []
            if let index = list.firstIndex(where: { $0.id == artifact.id }) {
                list[index] = artifact
            } else {
                list.append(artifact)
            }
            artifacts[chat] = list
            // Auto-open (spec §5.3): the gateway marks exactly the artifact
            // that may open (`open`), and the settings say whether this app
            // lets it, overall and per kind. Non-viewable kinds never pass
            // `shouldAutoOpen`, whatever `open` says.
            if artifact.open && settings.shouldAutoOpen(media: artifact.media.rawValue) {
                // v0.31 (PORT-98): what was shown before is remembered, so the
                // viewer can go back if this file is removed.
                let place = replayingHistory ? nil : placeBefore(artifact, in: chat)
                show(artifact, in: chat)
                viewerReturn[chat] = place
            } else if launchViewer[chat] == artifact.id {
                // The artifact that was showing when the app quit (v0.6).
                current[chat] = artifact
                viewerVisible[chat] = true
            } else if restoreCurrent[chat] == artifact.id {
                current[chat] = artifact
            }
            if restoreCurrent[chat] == artifact.id { restoreCurrent[chat] = nil }
            if launchViewer[chat] == artifact.id { launchViewer[chat] = nil }

        case .appOpen, .appResult, .appCancelled:
            applyApp(event, chat: chat, items: items)

        case .chatCompacted(let compacted):
            items.append(.compacted(id: Self.itemId(&nextItemId), trigger: compacted.trigger))

        case .chatNotice(let notice) where notice.kind == ChatNotice.signinContinued:
            // v0.26 (review L5): the continue's note, live, from the ring or from a replayed
            // transcript; at most one per turn (the live path may have drawn it on `current`).
            if !Self.hasSigninNoteSinceLastReply(items) {
                items.append(.signinContinued(id: "\(chat):\(notice.ts):\(items.count)", at: notice.ts))
            }

        case .chatNotice(let notice) where notice.kind == ChatNotice.filesCreated && notice.files?.isEmpty == false:
            // v0.31 (PORT-98): the documents the turn made, each a link.
            items.append(.filesCreated(id: Self.itemId(&nextItemId), files: notice.files ?? []))

        case .chatNotice(let notice):
            items.append(.notice(id: Self.itemId(&nextItemId), text: notice.text))

        case .mcpSignin(let card):
            Self.place(card, in: &items)

        case .agentStarted(let started):
            guard started.workflowId == nil else {
                // An agent of a workflow joins the workflow's row, made
                // here when the agent came before the workflow's start.
                if let workflowId = started.workflowId, !Self.hasWorkflowRow(workflowId, in: items) {
                    items.append(.agents(AgentGroup(
                        id: Self.itemId(&nextItemId), turn: started.turn, agentIds: [], workflowId: workflowId)))
                }
                break
            }
            // A background command or Monitor (v0.21) is in the tray; its
            // own Bash or Monitor row stands in the conversation.
            if started.task != nil { break }
            let hidden = agentActivity[chat]?.startingToolUses ?? []
            if items.contains(where: { if case .agents(let g) = $0 { g.agentIds.contains(started.id) } else { false } }) {
                break
            }
            // Agents started together share one row: the last row of this
            // turn's, with only their own (hidden) starting tool rows after it.
            var index = items.endIndex
            while index > items.startIndex {
                index -= 1
                if case .tool(let row) = items[index], hidden.contains(row.toolUseId) { continue }
                break
            }
            if index >= items.startIndex, index < items.endIndex, case .agents(var group) = items[index],
                group.workflowId == nil, group.turn == started.turn
            {
                group.agentIds.append(started.id)
                items[index] = .agents(group)
            } else {
                items.append(.agents(AgentGroup(id: Self.itemId(&nextItemId), turn: started.turn, agentIds: [started.id])))
            }

        case .workflowStarted(let started):
            if !Self.hasWorkflowRow(started.id, in: items) {
                let turn = agentActivity[chat]?.workflow(started.id)?.turn ?? currentTurn[chat] ?? 0
                items.append(.agents(AgentGroup(id: Self.itemId(&nextItemId), turn: turn, agentIds: [], workflowId: started.id)))
            }

        case .agentProgress, .agentFinished, .workflowPhase, .workflowFinished:
            break

        case .hello, .chatList, .chatState, .chatHistory, .chatLive, .filesList, .filesRoots, .statusSet, .error,
            .contextUsage, .spendSummary, .idleState, .boardSnapshot, .boardTask, .boardCleared, .boardSchedule, .boardHistory, .sessionRenewed, .filesResults, .configStale, .updateAvailable, .updateChecked, .sessionLogged, .servicesStatus,
            .chatQueued, .chatQueue, .chatCommands, .viewerAct, .spacesList, .models, .threadProposal, .appCallResult, .mcpServers, .diagnosticsState,
            .pluginsState, .pluginsDetails, .pluginsOptions, .deploymentMessage, .signinWait, .teamState, .teamResult, .teamShareDraft, .teamShareCard:
            break
        }
    }

    /// v0.37: a sign-in card as the gateway now has it. A card already there is replaced where
    /// it stands; a dismissed one goes; a new one sits directly under the tool call that failed
    /// for want of the sign-in, else at the end.
    static func place(_ card: McpSignin, in items: inout [TranscriptItem]) {
        let held = items.firstIndex { if case .mcpSignin(let c) = $0 { c.card == card.card } else { false } }
        if card.dismissed == true {
            if let held { items.remove(at: held) }
            return
        }
        if let held {
            items[held] = .mcpSignin(card)
            return
        }
        if let tool = card.afterTool,
           let call = items.lastIndex(where: { if case .tool(let row) = $0 { row.toolUseId == tool } else { false } }) {
            items.insert(.mcpSignin(card), at: call + 1)
        } else {
            items.append(.mcpSignin(card))
        }
    }

    /// The cross on a sign-in card: it goes at once, before the gateway answers.
    func removeSigninCard(_ card: String, chat: Int) {
        transcripts[chat]?.removeAll { if case .mcpSignin(let c) = $0 { c.card == card } else { false } }
    }

    private static func hasWorkflowRow(_ workflowId: String, in items: [TranscriptItem]) -> Bool {
        items.contains { if case .agents(let g) = $0 { g.workflowId == workflowId } else { false } }
    }

    // MARK: - agents and workflows (v0.10)

    /// The chat stopped or its session ended: its background work went
    /// with the engine (v0.10 backstop).
    func stopOpenWork(chat: Int) {
        agentActivity[chat]?.stopOpenWork()
    }

    /// Feed a frame to the chat's agent activity.
    private func applyAgentEvent(_ event: ServerMessage, to chat: Int) {
        var activity = agentActivity[chat] ?? AgentActivity()
        activity.apply(event)
        agentActivity[chat] = activity
    }

    /// Whether the conversation draws an item: a finished turn's marker is
    /// not (v0.4), nor the tool row that started agents, which the
    /// "Started N agents" row stands for (v0.10 decision 1).
    func isDrawn(_ item: TranscriptItem, in chat: Int) -> Bool {
        guard TurnMarkerView.isDrawn(item) else { return false }
        // v0.28: Cancel removes a share card, and its tool row with it.
        if case .tool(let row) = item, isCancelledShare(toolUse: row.toolUseId) { return false }
        if case .tool(let row) = item, let activity = agentActivity[chat] {
            return !activity.startingToolUses.contains(row.toolUseId)
        }
        return true
    }

    /// Fold or open the tray by hand (AF2's chevron).
    func setTrayCollapsed(_ collapsed: Bool, chat: Int) {
        agentActivity[chat]?.trayCollapsed = collapsed
    }

    /// Fold or open the workflow box by hand (AF3's chevron).
    func setBoxCollapsed(_ collapsed: Bool, chat: Int) {
        agentActivity[chat]?.boxCollapsed = collapsed
    }

    static func toolIndex(_ toolUseId: String, in items: [TranscriptItem]) -> Int? {
        items.lastIndex { if case .tool(let row) = $0 { row.toolUseId == toolUseId } else { false } }
    }

    /// Draw a permission outcome on its tool row, or hold it for the row
    /// when the row has not started yet.
    private func record(_ decision: PermissionDecision, on toolUseId: String, in items: inout [TranscriptItem], chat: Int) {
        if let index = Self.toolIndex(toolUseId, in: items), case .tool(var row) = items[index] {
            row.permission = decision.outcome
            row.note = decision.note ?? (decision.outcome == .declined ? row.note : nil)
            row.unanswered = nil
            items[index] = .tool(row)
        } else {
            pendingOutcomes[chat, default: [:]][toolUseId] = decision
        }
    }

    /// Take a card out of the open set and record why. Called on
    /// `card.answered` and `card.cancel`, and by `answerCard` as soon as an
    /// answer is sent (the gateway's `card.answered` then confirms).
    func closeCard(chat: Int, id: String, why: String) {
        openCards[chat] = (openCards[chat] ?? []).filter { $0.id != id }
        var closed = closedCards[chat] ?? [:]
        closed[id] = why
        closedCards[chat] = closed
    }

    // MARK: - cards

    /// The `closedCards` reason that means "answered from this app".
    static let answeredMarker = "answered"

    /// The cards pinned above the input: the chat's open forms, oldest
    /// first. Questions and permission cards dock instead (`dockedCard`).
    func pinnedCards(for chat: Int) -> [CardAsk] {
        (openCards[chat] ?? []).filter { $0.kind == .form }
    }

    /// The card docked above the composer (v0.16, AO1): the chat's oldest
    /// open question or permission card. One at a time; the next docks
    /// when it is answered.
    func dockedCard(for chat: Int) -> CardAsk? {
        openCards[chat]?.first { $0.kind != .form }
    }

    /// The docked card when it is a question: a send from the composer
    /// then replies directly (§3.3).
    func dockedQuestion(for chat: Int) -> CardAsk? {
        dockedCard(for: chat).flatMap { $0.kind == .question ? $0 : nil }
    }

    /// How the transcript's inline copy of a card reads: open while the
    /// gateway waits, `answered` once this app answered, `cancelled` with
    /// the gateway's reason after a `card.cancel`.
    func cardStatus(chat: Int, id: String) -> CardStatus {
        guard let why = closedCards[chat]?[id] else { return .open }
        return why == Self.answeredMarker ? .answered : .cancelled(why)
    }

    /// Send a card's answer and unpin it. A card that is not open (answered
    /// already, cancelled, never seen) gets nothing: the gateway would only
    /// refuse it as `card.stale`, and there is nothing to show for it.
    func answerCard(_ answer: CardAnswer) {
        guard let card = openCards[answer.chat]?.first(where: { $0.id == answer.id }) else { return }
        send(.cardAnswer(answer))
        closeCard(chat: answer.chat, id: answer.id, why: Self.answeredMarker)
        if card.kind == .question, card.toolUseId == nil, answer.answer["answers"] != nil {
            answeredOwnQuestion.insert(answer.chat)
        }
        // The row shows the answer at once; the gateway's `card.answered`
        // (and the tool's finish) confirm it.
        if card.kind == .permission, let toolUseId = card.toolUseId, let decision = Self.decision(for: answer) {
            var items = transcripts[answer.chat] ?? []
            record(decision, on: toolUseId, in: &items, chat: answer.chat)
            transcripts[answer.chat] = items
        }
    }

    /// What a permission answer comes to on the tool row.
    static func decision(for answer: CardAnswer) -> PermissionDecision? {
        guard case .string(let word)? = answer.answer["decision"] else { return nil }
        if word == "deny" { return PermissionDecision(outcome: .declined, note: answer.note) }
        guard word == "allow" else { return nil }
        return PermissionDecision(outcome: answer.scope == .chat || answer.scope == .always ? .session : .once)
    }

    /// The open permission card that asks about this tool use, if any:
    /// its row reads "waiting for your OK" while it is open.
    func permissionCard(chat: Int, toolUseId: String) -> CardAsk? {
        openCards[chat]?.first { $0.kind == .permission && $0.toolUseId == toolUseId }
    }

    // MARK: - permission mode (V2)

    /// The session's permission mode as the gateway last said; `nil` from
    /// a gateway that does not speak modes (the chip is not shown).
    func mode(of chat: Int) -> PermissionMode? {
        summary(of: chat)?.mode
    }

    /// What the start screen's chip shows, and what the new session runs
    /// in: the pick, else the mode the deployment starts sessions in
    /// (`hello.permission_mode`), else the protocol's default. Never a mode
    /// some other session happened to report.
    var startModeShown: PermissionMode {
        startMode ?? hello?.permissionMode ?? .auto
    }

    /// Change the session's mode: `session.mode`, answered with a
    /// `chat.state` carrying the mode, which is what the chip then shows.
    func setMode(_ mode: PermissionMode, for chat: Int) {
        guard mode != self.mode(of: chat) else { return }
        send(.sessionMode(SessionMode(chat: chat, mode: mode, id: Self.requestId())))
    }

    /// Switch the session's model (v0.15): `model.set`, answered with a
    /// `models` carrying the new `current` (and a `chat.notice` "Model: …"),
    /// or an error, which the chat's status line shows like any other
    /// refusal. Choosing the model it already runs on sends nothing.
    func setModel(_ value: String?, chat: Int) {
        if let known = models[chat],
            (known.current ?? Models.defaultValue) == (value ?? Models.defaultValue)
        {
            return
        }
        send(.modelSet(ModelSet(chat: chat, value: value, id: Self.requestId())))
    }

    /// The strip's model menu for `chat`: the gateway's list, dimmed
    /// while a reply runs or a send waits, plain text for an ended
    /// session or a gateway without `models.v1`.
    func modelMenu(for chat: Int) -> ModelMenuPresentation {
        let list = models[chat]
        return ModelMenuPresentation(
            choices: list?.choices ?? [], current: list?.current,
            busy: isBusy(chat: chat) || isSending(chat: chat),
            live: !isEnded(chat: chat), hasCapability: offers(Models.capability),
            connected: connection == .connected)
    }

    // MARK: - working line (V2)

    /// What the working line says the agent is doing: the running tool
    /// (`Write Q3-synthesis.md`, its path relative to the chat's folder),
    /// else `Thinking`.
    func activity(for chat: Int) -> String {
        let folder = summary(of: chat)?.folder
        for item in (transcripts[chat] ?? []).reversed() {
            if case .tool(let row) = item, !row.finished {
                let what = ToolRowView.display(row.summary, in: folder)
                return what.isEmpty ? row.tool : "\(row.tool) \(what)"
            }
            if case .turnMarker = item { break }
            if case .userText = item { break }
        }
        return "Thinking"
    }

    /// The working line shows while a turn runs and nothing waits on the person.
    func showsWorkingLine(chat: Int) -> Bool {
        state(of: chat) == .working
    }

    /// `0:48`, `12:05`, `1:02:09`: how long the turn has run.
    nonisolated static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // MARK: - viewer

    /// Put an artifact in the viewer, make sure the column is showing, and
    /// tell the gateway (`artifact.opened`, telemetry only). Used by the
    /// auto-open rule and by a pick from the history list.
    ///
    /// Outside a replay from the beginning, what it shows is newer than
    /// anything remembered (v0.10 decision 6): the restore held for the
    /// welcome, the artifact remembered at quit, and the one a replay put
    /// aside are all dropped, so none of them can come back over it.
    func show(_ artifact: Artifact, in chat: Int) {
        if !replayingFromBeginning { supersedeRemembered(in: chat) }
        leaveSpaceForFile()
        closeAppInViewer(chat: chat)
        current[chat] = artifact
        viewerVisible[chat] = true
        send(.artifactOpened(ArtifactOpened(chat: chat, artifactId: artifact.id, id: Self.requestId())))
    }

    /// v0.31 (PORT-98): the places to go back to once the viewer shows
    /// `artifact` by itself. What is showing now joins the documents shown
    /// before it, newest last, unless it is the same file under another id
    /// (the agent rewrote the open document: the place has not changed).
    /// The list carries on only while the viewer still shows what the last
    /// automatic open put there; anything the person opened starts it anew.
    private func placeBefore(_ artifact: Artifact, in chat: Int) -> ViewerReturn {
        let before = current[chat]
        var place = viewerReturn[chat].flatMap { $0.from == before?.id ? $0 : nil }
            ?? ViewerReturn(from: artifact.id, places: [], startedOnNothing: before == nil)
        place.from = artifact.id
        if let before, before.location != artifact.location {
            place.places.removeAll { $0.location == before.location }
            place.places.append(before)
            if place.places.count > ViewerReturn.limit { place.places.removeFirst(place.places.count - ViewerReturn.limit) }
        }
        return place
    }

    /// v0.31 (PORT-98): the file the viewer went to by itself is gone (a
    /// temporary copy the agent removed): go back to the newest document
    /// shown before it that is still on disk, and say nothing; the column
    /// stays open or collapsed as it is. With nothing open before, the
    /// viewer closes (and focus ends, as on every close). Only for a file the viewer
    /// switched to automatically and still shows: a file the person opened
    /// that then disappears keeps its "isn't on disk" page, and so does the
    /// viewer when every earlier document is gone too. Asked when a step
    /// of the agent's finishes and when its turn ends.
    func returnFromVanished(chat: Int) {
        guard let place = viewerReturn[chat] else { return }
        guard let shown = current[chat], shown.id == place.from else {
            viewerReturn[chat] = nil
            return
        }
        guard ArtifactPresentation(artifact: shown).isMissing else { return }
        viewerReturn[chat] = nil
        if let back = place.places.last(where: { !ArtifactPresentation(artifact: $0).isMissing }) {
            // Only the document changes. Whether the column is open or
            // collapsed is the person's, and stays as it is now.
            // v0.34: the list steps back to it; the removed file stays an
            // entry Back and Forward pass over.
            if viewerHistory[chat]?.stepBack(toLocation: back.location) == true {
                steppingHistory = true
                defer { steppingHistory = false }
                current[chat] = back
            } else {
                current[chat] = back
            }
        } else if place.startedOnNothing && place.places.isEmpty {
            current[chat] = nil
            viewerVisible[chat] = false
            dropFocus(chat: chat)
        }
    }

    // MARK: - Back, Forward and Reload (v0.34, PORT-99)

    /// A new document in `chat`'s viewer joins its list. A move along the
    /// list does not, and neither does the viewer being emptied.
    private func historyFollowsCurrent(_ old: [Int: Artifact]) {
        guard !steppingHistory else { return }
        for (chat, artifact) in current where old[chat] != artifact {
            settleScroll(chat: chat)
            viewerHistory[chat, default: ViewerHistory()].visit(artifact)
            // A request made for the document before is not this one's.
            if viewerPaneRequest[chat] != nil { viewerPaneRequest[chat] = nil }
        }
        for chat in old.keys where current[chat] == nil { settleScroll(chat: chat) }
    }

    /// A link inside the shown page went to `address` (`file`: the local
    /// file it shows, if it is one).
    func viewerFollowed(_ address: URL?, file: URL?, chat: Int) {
        settleScroll(chat: chat)
        viewerHistory[chat]?.follow(address, file: file)
    }

    /// The pane's own load of its document landed: whatever made it load
    /// (the pane made again, the agent showing or rewriting the document, a
    /// re-read), the viewer shows the document. A list still on a page a
    /// link went to records the document as a new place.
    func viewerPaneLanded(chat: Int) {
        guard viewerHistory[chat]?.current?.address != nil else { return }
        // The scroll last reported may be that page's or the document's
        // (it reports while it loads): it is kept for neither. The link's
        // page keeps the scroll its entry already had.
        viewerScrollNow[chat] = nil
        viewerHistory[chat]?.follow(nil, file: nil)
    }

    /// The shown page's scroll, as its pane reports it. Kept aside (a
    /// scroll must not redraw the app) until the viewer leaves the page.
    func viewerScrolled(to y: Double, chat: Int) {
        viewerScrollNow[chat] = y
    }

    /// The page the viewer is leaving keeps the scroll it was last seen at.
    private func settleScroll(chat: Int) {
        guard let y = viewerScrollNow.removeValue(forKey: chat) else { return }
        viewerHistory[chat]?.note(scroll: y)
    }

    /// The shown pane took the request: a pane made later must not take it again.
    func viewerPaneTook(_ serial: Int, chat: Int) {
        if viewerPaneRequest[chat]?.serial == serial { viewerPaneRequest[chat] = nil }
    }

    /// Where Back (`-1`) or Forward (`+1`) would go, or `nil` with nowhere to go.
    func viewerStepTarget(_ step: Int, chat: Int) -> ViewerHistory.Entry? {
        guard let history = viewerHistory[chat], let target = history.target(step) else { return nil }
        return history.entries[target]
    }

    /// The hover on Back and Forward: "Back to trail-detail.html".
    func viewerStepHelp(_ step: Int, chat: Int) -> String {
        let word = step < 0 ? "Back" : "Forward"
        return viewerStepTarget(step, chat: chat).map { "\(word) to \($0.name)" } ?? word
    }

    /// Back or Forward from the header. `false` with nowhere to go. A document comes back as it was
    /// left; a document the person opens this way always opens.
    @discardableResult
    func viewerStep(_ step: Int, chat: Int) -> Bool {
        settleScroll(chat: chat)
        guard var history = viewerHistory[chat], let from = history.current, let index = history.target(step),
              let entry = history.go(to: index)
        else { return false }
        viewerHistory[chat] = history
        if entry.artifact.location != from.artifact.location || current[chat]?.location != entry.artifact.location {
            steppingHistory = true
            defer { steppingHistory = false }
            supersedeRemembered(in: chat)
            leaveSpaceForFile()
            closeAppInViewer(chat: chat)
            current[chat] = entry.artifact
            viewerVisible[chat] = true
        }
        askPane(.page(address: entry.address, file: entry.file, scroll: entry.scroll), chat: chat)
        return true
    }

    /// Reload: the document as it is now. It adds nothing to the list.
    func viewerReload(chat: Int) {
        viewerReloads[chat, default: 0] += 1
        askPane(.reload, chat: chat)
    }

    /// Stop a web page that is still loading (Reload is Stop meanwhile).
    func viewerStopLoading(chat: Int) {
        askPane(.stop, chat: chat)
    }

    private func askPane(_ kind: ViewerPaneRequest.Kind, chat: Int) {
        viewerPaneRequests += 1
        viewerPaneRequest[chat] = ViewerPaneRequest(serial: viewerPaneRequests, kind: kind)
    }

    /// Something newer is in `chat`'s viewer: nothing remembered may
    /// replace it when it is listed again.
    private func supersedeRemembered(in chat: Int) {
        launchViewer[chat] = nil
        restoreCurrent[chat] = nil
        if heldViewer == chat { heldViewer = nil }
    }

    /// At launch, the viewer of the session the window opens on comes back
    /// only if it was showing an artifact when the app quit, on that
    /// artifact (`ViewerRestore`); otherwise it starts closed, rather than
    /// open on nothing. Once per run, before the chat's events arrive.
    ///
    /// The welcome is shown on its own (v0.8 decision 1): the viewer stays
    /// closed while it shows, and the restore is held until the session's
    /// conversation is (View Session N, a send from the welcome, or picking
    /// the session), when `selected` becomes the chat.
    func restoreViewerAtLaunch(chat: Int) {
        guard !launchViewerDecided else { return }
        launchViewerDecided = true
        viewerVisible[chat] = false
        guard ViewerRestore.artifact(saved: settings.viewerAtQuit, chat: chat) != nil else { return }
        if selected == chat {
            applyViewerRestore(chat: chat)
        } else {
            heldViewer = chat
        }
    }

    /// Put the remembered artifact back in `chat`'s viewer: at once when it
    /// is already listed (the welcome loaded the session's events), else
    /// when it is (`launchViewer`).
    private func applyViewerRestore(chat: Int) {
        heldViewer = nil
        guard let id = ViewerRestore.artifact(saved: settings.viewerAtQuit, chat: chat) else { return }
        if id.hasPrefix(Self.localArtifactPrefix) {
            // A file opened from the Files pane: the gateway never lists
            // it, so it is opened again here, if it is still there.
            let path = String(id.dropFirst(Self.localArtifactPrefix.count))
            if path.hasPrefix("https://") || path.hasPrefix("http://") {
                openLink(path, chat: chat)
            } else if FileManager.default.fileExists(atPath: path) {
                openArtifact(file: path, in: chat)
            }
        } else if let listed = artifacts[chat]?.first(where: { $0.id == id }) {
            current[chat] = listed
            viewerVisible[chat] = true
        } else {
            launchViewer[chat] = id
        }
    }

    /// What the viewer shows now, worth reopening at the next launch: an
    /// artifact in the shown chat's open viewer; `nil` when it is closed
    /// or empty, or the document view has the window.
    var viewerToRemember: SavedViewer? {
        guard !documentMode, let chat = shownChat, isViewerShown(for: chat), let artifact = current[chat] else { return nil }
        return SavedViewer(chat: chat, artifact: artifact.id)
    }

    /// Called as the app quits: remember what the viewer shows (or that it
    /// shows nothing) for the next launch; quitting from the welcome keeps
    /// what was remembered (v0.8 decision 1).
    func rememberViewerForNextLaunch() {
        settings.viewerAtQuit = ViewerRestore.toRemember(
            showing: viewerToRemember, saved: settings.viewerAtQuit, held: heldViewer != nil)
    }

    /// The chat's files for the "This session" list, newest first: one row
    /// per location, its newest showing (the gateway makes a new artifact
    /// for every show of a file).
    func history(for chat: Int) -> [Artifact] {
        var seen = Set<String>()
        return (artifacts[chat] ?? []).reversed().filter { seen.insert($0.location).inserted }
    }

    /// X (v0.17 §3.4, Larry's hand check 11-02): the viewer holds one file,
    /// so X clears it and closes the viewer. Opened again with the toolbar
    /// button, it is empty; every file stays in the list.
    func closeFile(in chat: Int) {
        closeAppInViewer(chat: chat)
        current[chat] = nil
        viewerVisible[chat] = false
        dropFocus(chat: chat)
    }

    /// The viewer column is there when the person opened it, or when an
    /// artifact is set to show and the person has not collapsed it. Stored
    /// artifacts alone (an earlier session's, a replay's, ones that did not
    /// auto-open) leave it closed rather than open on nothing (v0.6).
    func isViewerShown(for chat: Int) -> Bool {
        if windowPageOpen { return spaceViewerShown }
        return viewerVisible[chat] ?? (current[chat] != nil)
    }

    /// Open or collapse the viewer column for `chat` by hand. Collapsing
    /// it ends focus.
    func setViewer(visible: Bool, for chat: Int) {
        if windowPageOpen {
            spaceViewerShown = visible
        } else {
            viewerVisible[chat] = visible
        }
        if !visible { dropFocus(chat: chat) }
    }

    /// Focus is on for the chat shown.
    func isFocused(chat: Int) -> Bool { viewerFocus?.chat == chat }

    /// The Focus button (⌘⇧↩): hide the sidebar and give the viewer most of
    /// the window; again, put the sidebar back as it was. The remembered
    /// column widths are never touched, so they come back exactly.
    func toggleFocus(chat: Int) {
        if viewerFocus != nil {
            endFocus()
        } else {
            viewerFocus = ViewerFocus(chat: chat, sidebarWasVisible: sidebarVisible)
            sidebarVisible = false
            if windowPageOpen { spaceViewerShown = true } else { viewerVisible[chat] = true }
        }
    }

    /// The sidebar's button, menu item and shortcut. In focus the sidebar
    /// is hidden by the focus itself, so showing it leaves focus and opens
    /// the sidebar in one step (v0.26.5: it used to flip a flag the focused
    /// layout ignores, which moved the header and opened nothing).
    func toggleSidebar() {
        if viewerFocus != nil {
            viewerFocus = nil
            sidebarVisible = true
        } else {
            sidebarVisible.toggle()
        }
    }

    func endFocus() {
        guard let focus = viewerFocus else { return }
        viewerFocus = nil
        sidebarVisible = focus.sidebarWasVisible
    }

    /// The Board closed: the Focus it began ends whichever conversation is
    /// shown, and no conversation shown beside it comes back in Focus.
    func endBoardFocus() {
        keptFocus.subtract(boardFocusChats)
        boardFocusChats = []
        endFocus()
    }

    /// `chat`'s viewer went away: it is in Focus no longer, shown or not.
    private func dropFocus(chat: Int) {
        keptFocus.remove(chat)
        if viewerFocus?.chat == chat { endFocus() }
    }

    /// The shown conversation changed (PORT-111). The one left keeps its
    /// Focus for its return; the one shown is in Focus if it was left so
    /// and its viewer is still up, else the window is as it was before
    /// Focus. The sidebar's state from before Focus carries across.
    private func focusFollowsSelection() {
        let before = viewerFocus
        if let before {
            guard before.chat != selected else { return }
            keptFocus.insert(before.chat)
        }
        if let next = selected, keptFocus.contains(next), isViewerShown(for: next) {
            keptFocus.remove(next)
            viewerFocus = ViewerFocus(chat: next, sidebarWasVisible: before?.sidebarWasVisible ?? sidebarVisible)
            sidebarVisible = false
        } else if let before {
            viewerFocus = nil
            sidebarVisible = before.sidebarWasVisible
        }
    }

    /// The session list's heading (v0.17 §3.6): `This session` (or chat).
    var madeHereLabel: String {
        isSinglePresentation ? "This session" : "This chat"
    }

    // MARK: - sidebar actions

    /// Ask the gateway for a chat in `folder`; the reply selects it.
    /// Go to the start screen: no chat selected.
    func showStart() {
        selected = nil
    }

    /// The folder the start screen offers: the person's choice, else the
    /// folder the last chat started in (when it still exists), else the
    /// deployment's `default_folder`, else its first root. `nil` when there
    /// is nothing to offer.
    var startFolder: URL? {
        if isFolderLocked {
            if let folder = hello?.defaultFolder, Self.isDirectory(folder) { return URL(fileURLWithPath: folder) }
            if let root = hello?.roots.first, Self.isDirectory(root.path) { return URL(fileURLWithPath: root.path) }
            return nil
        }
        if let chosen = chosenStartFolder { return chosen }
        if let last = settings.lastFolder, Self.isDirectory(last) { return URL(fileURLWithPath: last) }
        if let folder = hello?.defaultFolder, Self.isDirectory(folder) { return URL(fileURLWithPath: folder) }
        if let root = hello?.roots.first, Self.isDirectory(root.path) { return URL(fileURLWithPath: root.path) }
        return nil
    }

    /// The deployment fixes "Works in" (v0.19 §4.1): no picking, and a saved folder is ignored.
    var isFolderLocked: Bool { hello?.lockFolder == true }

    /// Folders the chip's menu lists: the last one used and the deployment's roots, de-duplicated.
    var startFolderChoices: [URL] {
        var paths: [String] = []
        if let last = settings.lastFolder, Self.isDirectory(last) { paths.append(last) }
        for root in hello?.roots ?? [] where Self.isDirectory(root.path) && !paths.contains(root.path) {
            paths.append(root.path)
        }
        return paths.map { URL(fileURLWithPath: $0) }
    }

    /// A start is out and the gateway has not answered yet.
    var isStarting: Bool { !pendingStarts.isEmpty }

    /// Start a chat in the start folder and send `text` (with the start
    /// screen's attachments when `fromComposer`) as its first message, in
    /// one motion: `chat.new`, then on the reply `chat.open` and
    /// `message.send`. Nothing happens without a folder or with blank text.
    func startChat(text: String, fromComposer: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = fromComposer ? startAttachments : []
        guard !trimmed.isEmpty || !attachments.isEmpty, let folder = startFolder, !isStarting else { return }
        let id = Self.requestId()
        pendingNewChats.insert(id)
        pendingStarts[id] = PendingStart(text: trimmed, attachments: attachments, folder: folder)
        startError = nil
        if !isFolderLocked { settings.lastFolder = folder.path }
        chosenStartFolder = nil
        if fromComposer {
            startDraft = ""
            startAttachments = []
        }
        send(.chatNew(ChatNew(folder: folder.path, id: id)))
    }

    /// The welcome's Send while it continues the live session (Y1): show
    /// that session's conversation with the message in it, the welcome's
    /// files attached. `/new` and `/log` work as in the conversation. A
    /// message the session cannot take yet (a turn is running, or a send
    /// is in flight) waits in its composer instead of being lost. While the
    /// session is being logged or ended nothing goes: the welcome keeps it.
    func continueSession(chat: Int, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !startAttachments.isEmpty, !isSessionCommandPending(chat: chat) else { return }
        open(chat: chat)
        attach(startAttachments, to: chat)
        startAttachments = []
        startDraft = ""
        if isBusy(chat: chat) || isSending(chat: chat) {
            let typed = draft(for: chat)
            setDraft(typed.isEmpty ? trimmed : typed + "\n" + trimmed, for: chat)
        } else {
            sendMessage(chat: chat, text: trimmed)
        }
    }

    /// A suggestion on the welcome while it continues the live session:
    /// sent there, and its conversation shown.
    func continueSession(chat: Int, action text: String) {
        guard !isSessionCommandPending(chat: chat) else { return }
        open(chat: chat)
        sendAction(chat: chat, text: text)
    }

    /// Settings › Folder: the folder new sessions start in, from now on.
    func chooseStartFolder(_ folder: URL) {
        guard !isFolderLocked else { return }
        objectWillChange.send()
        settings.lastFolder = folder.path
        chosenStartFolder = nil
    }

    /// Queue files for the first message on the start screen.
    func attachToStart(_ paths: [String]) {
        for path in paths where !startAttachments.contains(path) {
            startAttachments.append(path)
        }
    }

    func detachFromStart(_ path: String) {
        startAttachments.removeAll { $0 == path }
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Show a chat and ask the gateway for its events: since our watermark
    /// for a chat this app opened before, from the beginning otherwise.
    ///
    /// `since` means "I hold everything up to here", which is true only of
    /// a chat opened in this run. The gateway sends every chat's frames to
    /// the attached app, opened or not, so a never-opened chat's watermark
    /// names a point mid-stream: opening from there would show the tail
    /// alone, and (`since` suppresses the transcript read) never the
    /// conversation before it.
    ///
    /// A chat whose `chat.open` is still unanswered (the launch's load of
    /// the live session) is only shown: a second open would carry `since`
    /// from a live frame that came first, its history would be read as a
    /// catch-up, and the beginning of the conversation would be lost.
    func open(chat: Int) {
        selected = chat
        guard !isLoading(chat: chat) else { return }
        load(chat: chat)
    }

    /// A `chat.open` for the chat is out and its `chat.live` has not come.
    func isLoading(chat: Int) -> Bool {
        pendingOpenSince.keys.contains(chat)
    }

    /// Ask for a chat's events without showing it (`open` shows it too):
    /// the welcome loads the live session it continues this way (v0.6).
    func load(chat: Int) {
        let since = openedChats.contains(chat) ? lastSeq[chat] : nil
        noteOpened(chat: chat)
        pendingOpenSince[chat] = since
        live.remove(chat)
        send(.chatOpen(ChatOpen(chat: chat, since: since, id: Self.requestId())))
    }

    func stop(chat: Int) {
        send(.chatStop(ChatStop(chat: chat, id: Self.requestId())))
    }

    /// Remove a chat: the gateway forgets it and the app drops its state.
    func remove(chat: Int) {
        let id = Self.requestId()
        pendingRemovals[id] = chat
        send(.chatRemove(ChatRemove(chat: chat, id: id)))
        forget(chat: chat)
    }

    /// `chat.remove`s sent and not yet answered, by request id (v0.19 §8.2).
    private var pendingRemovals: [String: Int] = [:]

    /// The gateway answers a `chat.remove` with a `chat.list` without the
    /// chat: only then do its pasted images go. A chat merely missing from
    /// a list (a partial list while the gateway restarts) keeps them.
    private func confirmRemovals(listed: [ChatSummary]) {
        for (id, chat) in pendingRemovals where !listed.contains(where: { $0.chat == chat }) {
            pendingRemovals[id] = nil
            // Off the main thread: a chat's folder can hold many images.
            if let home = attachmentsHome { Task.detached(priority: .utility) { PastedImages.remove(chat: chat, home: home) } }
        }
    }

    /// Set or clear (empty or `nil`) a chat's alias.
    func alias(chat: Int, _ alias: String?) {
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        send(.chatAlias(ChatAlias(chat: chat, alias: trimmed.isEmpty ? nil : trimmed, id: Self.requestId())))
    }

    // MARK: - conversation actions

    /// Send `text` (trimmed) with the chat's draft attachments as one
    /// `message.send`, then clear the draft. Blank text sends nothing: the
    /// gateway would have nothing to give the engine. The send is remembered
    /// until the gateway starts its turn (the user bubble) or refuses it
    /// (the text and chips come back).
    ///
    /// One send in flight per chat: while the last one is unanswered
    /// (`isSending`), another is not sent and the composer keeps what it
    /// has. The gateway would refuse it `chat.busy` anyway, but only after
    /// it has started the first turn — and between a send and its
    /// `turn.started` the engine may take seconds to start, with the state
    /// word still `idle`, so the state word alone cannot gate the composer.
    ///
    /// In single presentation, `/new` alone is not sent: it does what the
    /// card's New does (S1's "New starts fresh"), asking to log first
    /// when that would lose something (W2); `/log` alone logs the session
    /// without ending it, when the deployment can, and otherwise says why
    /// it cannot in a notice. `about` is the document
    /// view's open file, attached to the message along with the chips.
    func sendMessage(chat: Int, text: String, about: String? = nil) {
        // `/mcp` and `/plugin` open Settings; nothing is sent (v0.18 ruling 15).
        if runSettingsCommand(text) {
            drafts[chat] = nil
            return
        }
        // `/model` opens the strip's menu or switches; nothing is sent (v0.26.7).
        if runModelCommand(text, chat: chat) {
            drafts[chat] = nil
            return
        }
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if command == Self.renewCommand, canRenew(chat: chat) {
            guard !isSessionCommandPending(chat: chat) else { return }
            drafts[chat] = nil
            requestNew(chat: chat)
            return
        }
        if command == Self.logCommand, canLogSession(chat: chat) {
            guard !isSessionCommandPending(chat: chat) else { return }
            drafts[chat] = nil
            logSession(chat: chat)
            return
        }
        // `/log` where the session cannot be logged is not sent to the
        // agent as text: it gets the card's reason, as a notice.
        if command == Self.logCommand, let reason = logSessionOffReason(chat: chat) {
            drafts[chat] = nil
            appendNotice(reason, to: chat)
            return
        }
        // With a question docked, the send is the reply that declines it (v0.16 §3.3).
        if dockedQuestion(for: chat) != nil {
            replyDirectly(chat: chat, text: text, about: about)
            return
        }
        var attachments = draftAttachments[chat] ?? []
        if let about, !attachments.contains(about) { attachments.append(about) }
        dispatch(chat: chat, text: text, attachments: attachments, fromComposer: true)
    }

    /// Reply directly (v0.16 §3.3): a send from the composer while a
    /// question card is docked. The message goes first, as any send (the
    /// gateway queues it mid-turn); once the gateway accepts it
    /// (`chat.queued` with its id), the `replied` decline for the question.
    /// The gateway writes the reply into the turn right after the
    /// question's row, so the agent reads the decline and then the reply.
    /// A message that does not go (blank, another still out) or that the
    /// gateway refuses declines nothing: the card stays docked and the
    /// text goes back in the composer. With no question docked it is an
    /// ordinary send.
    func replyDirectly(chat: Int, text: String, about: String? = nil) {
        guard let question = dockedQuestion(for: chat) else {
            sendMessage(chat: chat, text: text, about: about)
            return
        }
        var attachments = draftAttachments[chat] ?? []
        if let about, !attachments.contains(about) { attachments.append(about) }
        guard dispatch(chat: chat, text: text, attachments: attachments, fromComposer: true),
            let send = pendingSends[chat]?.id
        else { return }
        pendingReplies[chat] = PendingReply(send: send, card: question.id)
    }

    /// A reply sent while a question was docked, waiting for the gateway to
    /// accept it before the question is declined.
    struct PendingReply: Equatable, Sendable {
        var send: String
        var card: String
    }

    /// The agent's commands for the slash list in `folder` (v0.11 item 66):
    /// that folder's last `chat.commands`, else the last one heard in any
    /// folder, else none.
    func agentCommands(folder: String?) -> [AgentCommand] {
        if let folder, let list = commandsByFolder[Self.commandsKey(folder)] { return list }
        return latestCommandsFolder.flatMap { commandsByFolder[$0] } ?? []
    }

    /// The agent's commands for a chat's composer: those of its folder.
    func agentCommands(chat: Int) -> [AgentCommand] {
        agentCommands(folder: summary(of: chat)?.folder)
    }

    /// The welcome's composer: the session it continues, else the folder
    /// a new session would start in.
    var startAgentCommands: [AgentCommand] {
        if let live = continuingSession { return agentCommands(chat: live) }
        return agentCommands(folder: startFolder?.path)
    }

    /// One spelling per folder: no trailing `/` (the root aside).
    private static func commandsKey(_ folder: String) -> String {
        folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
    }

    /// A notice the app itself puts in the transcript (not from the
    /// gateway, so a history replay from the beginning drops it).
    func appendNotice(_ text: String, to chat: Int) {
        var items = transcripts[chat] ?? []
        items.append(.notice(id: Self.itemId(&nextItemId), text: text))
        transcripts[chat] = items
    }

    /// Send an action button's text (`hello.actions`) on its own. The
    /// composer is not involved: whatever is typed stays typed, and the
    /// chips stay queued for the message they were attached to. Same
    /// one-in-flight rule as `sendMessage`.
    func sendAction(chat: Int, text: String) {
        dispatch(chat: chat, text: text, attachments: [], fromComposer: false)
    }

    /// Send a message; `false` when it did not go (blank, or another send still out).
    @discardableResult
    private func dispatch(chat: Int, text: String, attachments: [String], fromComposer: Bool) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // v0.19: a message may be attachments alone.
        guard !trimmed.isEmpty || !attachments.isEmpty, !isSending(chat: chat) else { return false }
        // Pasted images move from pending to the chat the message goes to (§8.2).
        let attachments = attachmentsHome.map { PastedImages.adopt(attachments, chat: chat, home: $0) } ?? attachments
        let id = Self.requestId()
        pendingSends[chat] = PendingSend(
            id: id, text: trimmed, attachments: attachments, fromComposer: fromComposer, afterOpen: isLoading(chat: chat))
        send(.messageSend(MessageSend(chat: chat, text: trimmed, attachments: attachments, id: id)))
        // v0.27: the quiet team line leaves when the next message is sent.
        teamQuietGone = teamState?.latest?.id
        if fromComposer {
            draftAttachments[chat] = nil
            drafts[chat] = nil
        }
        return true
    }

    /// Put a refused send back where it was composed. Text typed since the
    /// send stays, after the returned text; chips are re-added ahead of any
    /// attached since. An action's send was never in the composer: its
    /// refusal is forgotten (the status line carries the message).
    private func restore(_ pending: PendingSend, to chat: Int) {
        pendingSends[chat] = nil
        guard pending.fromComposer else { return }
        let typedSince = draft(for: chat)
        drafts[chat] = typedSince.isEmpty ? pending.text : pending.text + "\n" + typedSince
        let attachedSince = draftAttachments[chat] ?? []
        draftAttachments[chat] = nil
        attach(pending.attachments + attachedSince, to: chat)
    }

    /// The input bar's text for a chat (empty when nothing is typed).
    func draft(for chat: Int) -> String {
        drafts[chat] ?? ""
    }

    func setDraft(_ text: String, for chat: Int) {
        drafts[chat] = text.isEmpty ? nil : text
    }

    // MARK: - queued messages (v0.11, item 74)

    /// Whether a send while the agent works is queued rather than refused:
    /// the gateway listed `queue.v1` (so it queues for this app, which
    /// lists it too). An older gateway keeps the composer's Stop-only rule.
    var queuesWhileWorking: Bool {
        hello?.capabilities.contains(ChatQueue.capability) == true
    }

    /// The messages waiting for the agent's next step in `chat`, oldest first.
    func queuedMessages(chat: Int) -> [QueuedMessage] {
        queued[chat] ?? []
    }

    /// The card's line: "Queued — sends at Acme's next step".
    func queuedLine(chat: Int) -> String {
        "Queued — sends at \(hello?.brand.agentName ?? brand.name)'s next step"
    }

    /// Cancel: take the message back before it goes. Off the card at once;
    /// the gateway's `chat.queue` confirms, or `chat.not_queued` says it
    /// had already gone (the status line carries that).
    func cancelQueued(chat: Int, id: String) {
        let kept = queuedMessages(chat: chat).filter { $0.id != id }
        queued[chat] = kept.isEmpty ? nil : kept
        send(.chatUnqueue(ChatUnqueue(chat: chat, id: id)))
    }

    /// Edit: take the message back and put it in the composer (ahead of
    /// anything typed since, its files back as chips); sending it again
    /// queues it anew, at the end.
    func editQueued(chat: Int, id: String) {
        guard let item = queuedMessages(chat: chat).first(where: { $0.id == id }) else { return }
        cancelQueued(chat: chat, id: id)
        putBack([item], chat: chat)
    }

    /// Put taken-back messages in the composer, oldest first, ahead of
    /// anything typed since: their texts joined by blank lines, their files
    /// back as chips ahead of any attached since. Edit's one message and
    /// what a Stop returns (`chat.queue` `returned`, v0.11) both land here.
    func putBack(_ items: [QueuedMessage], chat: Int) {
        guard !items.isEmpty else { return }
        let text = items.map(\.text).joined(separator: "\n\n")
        let typedSince = draft(for: chat)
        drafts[chat] = typedSince.isEmpty ? text : text + "\n" + typedSince
        let attachedSince = draftAttachments[chat] ?? []
        draftAttachments[chat] = nil
        attach(items.flatMap(\.attachments) + attachedSince, to: chat)
    }

    /// Interrupt the running turn; the gateway answers with
    /// `turn.finished outcome=stopped` (nothing, when nothing is running).
    func stopTurn(chat: Int) {
        // The page's glow goes at once (v0.13 decision 2): Stop is the
        // composer's now, not the viewer header's.
        if viewerAgent.actingChat == chat { viewerAgent.stopActing() }
        send(.turnStop(TurnStop(chat: chat, id: Self.requestId())))
    }

    /// Queue attachment paths for the chat's next send, de-duplicated, in order.
    func attach(_ paths: [String], to chat: Int) {
        var list = draftAttachments[chat] ?? []
        for path in paths where !list.contains(path) {
            list.append(path)
        }
        draftAttachments[chat] = list
    }

    /// A drop over the conversation or its message box (v0.28, PORT-79):
    /// files on disk become the draft's attachments, and promised files once
    /// they have been written to the pending folder. Read from the drag's
    /// pasteboard, before this returns, as a drop on the message text is
    /// (`ComposerIntake`): see `DroppedFiles`. `false`: the drop held nothing
    /// to attach (text, a link), and is refused.
    @discardableResult
    func attachDropped(from pasteboard: NSPasteboard = NSPasteboard(name: .drag), to chat: Int) -> Bool {
        // What a drop held and what came of it: types only, never a name or a path.
        let held = (pasteboard.types ?? []).map(\.rawValue).joined(separator: ", ")
        // Kept: a promised file and dragged image data are attached after
        // this returns, through the intake, which nothing else holds.
        let intake = dropIntakes[chat] ?? makeIntake { [weak self] paths in self?.attach(paths, to: chat) }
        dropIntakes[chat] = intake
        let taken = intake.take(from: pasteboard, dropping: true)
        Self.dropLog.notice("drop: [\(held, privacy: .public)] -> \(taken ? "taken" : "refused")")
        return taken
    }

    /// Each chat's intake for drops over its conversation, kept for what is attached later.
    private var dropIntakes: [Int: ComposerIntake] = [:]

    func detach(_ path: String, from chat: Int) {
        draftAttachments[chat] = (draftAttachments[chat] ?? []).filter { $0 != path }
    }

    /// The app's home, where pasted images are kept (`PastedImages`, v0.19
    /// §8.2): the supervisor's, set at launch; tests set their own. The one
    /// resolver for saving, adopting and removing. `nil` (no supervisor):
    /// nothing is written or removed.
    var attachmentsHome: URL? {
        get { attachmentsHomeOverride ?? supervisor?.home.url }
        set { attachmentsHomeOverride = newValue }
    }
    private var attachmentsHomeOverride: URL?

    /// Write pasted image data to the pending folder and return its path.
    func savePastedImage(_ data: Data) throws -> String {
        guard let home = attachmentsHome else { throw PastedImages.Failure.noHome }
        return try PastedImages.save(data, home: home, now: Date())
    }

    /// A composer's intake (v0.19 §8.1): files dropped or pasted onto its
    /// text become attachments (`attach`); pasted image data is saved first.
    /// The composer keeps the one it makes.
    func makeIntake(attach: @escaping ([String]) -> Void) -> ComposerIntake {
        let intake = ComposerIntake(
            attach: attach,
            saveImage: { [weak self] data in
                guard let self else { throw PastedImages.Failure.noHome }
                return try self.savePastedImage(data)
            })
        // The transcode and the write happen off the main thread; the thumbnail
        // appears once the file is on disk, so a send never names a file not yet there.
        intake.saveImageTask = { [weak self] data in
            guard let home = self?.attachmentsHome else {
                return Task { throw PastedImages.Failure.noHome }
            }
            return Task.detached(priority: .userInitiated) { try PastedImages.save(data, home: home, now: Date()) }
        }
        intake.promiseFolder = { [weak self] in self?.attachmentsHome.map(PastedImages.pendingFolder(home:)) }
        intake.onDragOver = { [weak self] over in self?.dragOverText(over) }
        return intake
    }

    // MARK: - The drop highlight (v0.34, PORT-116, Bill's EX-038)

    /// The parts of the conversation that take a drop: the transcript and
    /// what is around it, the message box, and the box's own text.
    enum DropZone: Hashable {
        case conversation, bar, text
    }

    /// The parts a drag the app would take is over now. The conversation
    /// shows one border around all of them while any is set.
    @Published private(set) var dropZones: Set<DropZone> = []
    private var textDragExpiry: Task<Void, Never>?
    /// The text is told a drag is still over it several times a second; with
    /// no word for this long the drag is taken to have gone.
    static let textDragHold: Duration = .milliseconds(600)

    var showsDropHighlight: Bool { !dropZones.isEmpty }

    /// `types`: what the drag carries (the drag pasteboard's types). Only a
    /// drag the composer would take lights a part: dragged text or a link
    /// is offered to the same drop targets and refused at the drop.
    func setDropZone(_ zone: DropZone, _ over: Bool, types: [NSPasteboard.PasteboardType]? = nil) {
        let over = over && ComposerIntake.offers(types: types ?? NSPasteboard(name: .drag).types ?? [])
        if over {
            if !dropZones.contains(zone) { dropZones.insert(zone) }
        } else if dropZones.contains(zone) {
            dropZones.remove(zone)
        }
    }

    /// The text view says a drag is over it, or has left or dropped. Its
    /// leaving is not always said (the drag ends outside the app), so the
    /// mark also lapses by itself.
    func dragOverText(_ over: Bool) {
        textDragExpiry?.cancel()
        textDragExpiry = nil
        // The text view has already judged the drag by its types.
        setDropZone(.text, over, types: [.fileURL])
        guard over else { return }
        textDragExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.textDragHold)
            guard !Task.isCancelled else { return }
            self?.setDropZone(.text, false)
        }
    }

    /// The chat's state word as the sidebar last heard it.
    func state(of chat: Int) -> ChatStateWord? {
        chats.first { $0.chat == chat }?.state
    }

    /// A send the gateway has not answered yet (no `turn.started` and no
    /// refusal so far): the composer holds the next one until it is.
    func isSending(chat: Int) -> Bool {
        pendingSends[chat] != nil
    }

    /// A turn is running or a card is waiting: a send would be refused
    /// (`chat.busy`), so the input bar offers Stop instead.
    func isBusy(chat: Int) -> Bool {
        switch state(of: chat) {
        case .working, .waitingOnYou: true
        case .idle, .stopped, nil: false
        }
    }

    /// Drop a chat's state in memory. Its pasted images on disk stay
    /// unless the gateway confirms a `chat.remove` (`confirmRemovals`).
    private func forget(chat: Int) {
        noteClosed(chat: chat)
        forgetApps(chat: chat)
        draftAttachments[chat] = nil
        drafts[chat] = nil
        pendingSends[chat] = nil
        pendingReplies[chat] = nil
        queued[chat] = nil
        transcripts[chat] = nil
        openCards[chat] = nil
        answeredOwnQuestion.remove(chat)
        artifacts[chat] = nil
        current[chat] = nil
        viewerHistory[chat] = nil
        viewerPaneRequest[chat] = nil
        viewerReloads[chat] = nil
        viewerVisible[chat] = nil
        restoreCurrent[chat] = nil
        launchViewer[chat] = nil
        if heldViewer == chat { heldViewer = nil }
        relistTasks[chat]?.cancel()
        relistTasks[chat] = nil
        status[chat] = nil
        statusStamps[chat] = nil
        closedCards[chat] = nil
        pendingOutcomes[chat] = nil
        agentActivity[chat] = nil
        live.remove(chat)
        pendingOpenSince[chat] = nil
        currentTurn[chat] = nil
        fileTree = fileTree.filter { $0.key.chat != chat }
        fileListErrors = fileListErrors.filter { $0.key.chat != chat }
        pendingFileLists = pendingFileLists.filter { $0.value.chat != chat }
        contextUsage[chat] = nil
        turnStartedAt[chat] = nil
        renewing[chat] = nil
        logging[chat] = nil
        if askingToLog == chat { askingToLog = nil }
        proposals = proposals.filter { $0.value.chat != chat }
        if closingThread == chat { closingThread = nil }
        closingThreads[chat] = nil
        closeFailures[chat] = nil
        dismissedCalls[chat] = nil
        newThreadReplies.remove(chat)
        dismissedDone.remove(chat)
        if nudgeRaised == chat { nudgeRaised = nil }
        if selected == chat { selected = nil }
    }

    /// v0.22.1: puts an explaining refusal (`TurnMarker.explainingCodes`)
    /// on the chat's last turn when that turn failed and has no reason yet
    /// (the gateway ends the turn, then sends the refusal); whether it did.
    private func explainFailedTurn(_ error: ErrorMessage, chat: Int) -> Bool {
        guard TurnMarker.explainingCodes.contains(error.code), !error.message.isEmpty,
            var items = transcripts[chat],
            let index = items.lastIndex(where: { if case .turnMarker = $0 { true } else { false } }),
            case .turnMarker(var marker) = items[index], marker.outcome == .error, marker.reason == nil
        else { return false }
        marker.reason = error.message
        items[index] = .turnMarker(marker)
        transcripts[chat] = items
        return true
    }

    private func setStatus(_ text: String, for chat: Int) {
        status[chat] = text
        statusStamps[chat] = nextStatusStamp()
    }

    private func nextStatusStamp() -> Int {
        statusClock += 1
        return statusClock
    }

    /// The newest status line that concerns `chat`: its own `status.set`
    /// (or last error) or a chat-less one (a lifecycle command's output,
    /// "stopping"), whichever the gateway sent last. No chat: the chat-less one.
    func latestStatusLine(for chat: Int?) -> String? {
        guard let chat, let own = status[chat] else { return gatewayStatus }
        guard gatewayStatus != nil else { return own }
        return (statusStamps[chat] ?? 0) >= gatewayStatusStamp ? own : gatewayStatus
    }

    // MARK: - outbound

    func send(_ message: ClientMessage) {
        outbound?(message)
    }

    static func requestId() -> String {
        UUID().uuidString.lowercased()
    }

    /// Upsert one chat's record, keeping the list in chat order.
    func upsertSummary(_ summary: ChatSummary) {
        if let index = chats.firstIndex(where: { $0.chat == summary.chat }) {
            chats[index] = summary
        } else {
            chats.append(summary)
            chats.sort { $0.chat < $1.chat }
        }
    }

    private static func itemId(_ counter: inout Int) -> String {
        counter += 1
        return String(counter)
    }
}

// MARK: - Threads: what writes the thread state (v0.16)

/// The thread actions and reducer steps that write `AppModel`'s
/// `private(set)` thread state; the rest of threads is in Threads.swift.
extension AppModel {
    /// Start Thread N (or, with `closing`, Close and start at the limit).
    /// One start at a time, and only for a proposal still pending: a second
    /// click sends nothing (Review Focus 1). The window stays where it is:
    /// the thread works on its brief while the person carries on here.
    func startThread(_ proposal: ThreadProposal, closing: Int?) {
        guard threadsOn, startingProposal == nil, (proposals[proposal.proposal] ?? proposal).state == .pending else { return }
        let id = Self.requestId()
        startingProposal = proposal.proposal
        startingRequest = id
        startingClose = closing
        if let closing { closeFailures[closing] = nil }
        send(.threadStart(ThreadStart(chat: proposal.chat, proposal: proposal.proposal, close: closing, id: id)))
    }

    // MARK: v0.28: New thread, and names (PORT-77, PORT-80)

    /// The New thread row shows: threads on, and a gateway that opens one without a proposal.
    var canOpenThread: Bool { threadsOn && offers(ThreadStart.newCapability) && liveSession != nil }

    /// "Name it for me" is offered: the gateway writes names (`chat.retitle.v1`).
    var canNameForMe: Bool { offers(ChatRetitle.capability) }

    /// A thread the person opened that nothing was sent to: no name, no
    /// brief, nothing in its conversation, nothing typed or attached.
    func isUnusedThread(chat: Int) -> Bool {
        guard let summary = summary(of: chat), let info = summary.thread, summary.ended == nil else { return false }
        // v0.38: a thread opened to answer a run's question holds its card and nothing else yet;
        // once answered there, it holds that question and its answer.
        return info.brief.isEmpty && ThreadName.name(summary) == nil && summary.state != .working
            && (openCards[chat] ?? []).isEmpty && !answeredOwnQuestion.contains(chat)
            && (transcripts[chat] ?? []).isEmpty && draft(for: chat).isEmpty && (draftAttachments[chat] ?? []).isEmpty
            && !isSending(chat: chat)
    }

    /// New thread (the row, Control-T, File › New Thread): one click opens
    /// an empty thread and switches to it. In a new thread nothing was sent
    /// to, it is this one: the composer takes the cursor. With every slot
    /// taken the row shows the open threads, to close one first.
    func newThread() {
        guard canOpenThread, openingThread == nil, connection == .connected, let main = liveSession?.chat else { return }
        if let shown = shownChat, isUnusedThread(chat: shown) {
            requestComposerFocus()
            return
        }
        if threads.atLimit {
            newThreadLimitShown = true
            return
        }
        startOwnThread(main: main, closing: nil)
    }

    /// The limit list's Close (ZL3): that thread closes as Close thread
    /// closes it, and the new thread then opens.
    func closeForNewThread(chat: Int) {
        guard canOpenThread, openingThread == nil, let main = liveSession?.chat, thread(of: chat) != nil else { return }
        newThreadLimitShown = false
        startOwnThread(main: main, closing: chat)
    }

    private func startOwnThread(main: Int, closing: Int?) {
        let id = Self.requestId()
        openingThread = id
        startingClose = closing
        if let closing { closeFailures[closing] = nil }
        send(.threadStart(ThreadStart(chat: main, proposal: nil, close: closing, id: id)))
    }

    /// Switching out of a new thread nothing was sent to takes it away:
    /// it never stays in the list, uses up the limit or reaches History.
    func discardIfUnused(chat: Int) {
        guard offers(ThreadStart.newCapability), isUnusedThread(chat: chat), !isClosing(chat: chat) else { return }
        if renaming == chat { renaming = nil }
        send(.threadDiscard(ThreadDiscard(chat: chat, id: Self.requestId())))
    }

    /// Save a typed name (Return in the field). Empty goes back to the name the app writes.
    func rename(chat: Int, to name: String) {
        renaming = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let summary = summary(of: chat), trimmed != (SessionPresentation(summary: summary).title ?? "") else { return }
        alias(chat: chat, trimmed)
    }

    /// Name it for me: the gateway writes a fresh name from the conversation so far.
    func nameForMe(chat: Int) {
        guard canNameForMe, connection == .connected else { return }
        renaming = nil
        send(.chatRetitle(ChatRetitle(chat: chat, id: Self.requestId())))
    }

    /// "Not now": the gateway answers with the proposal `dismissed`. One
    /// at a time per proposal, so a double click sends one.
    func dismissProposal(_ proposal: ThreadProposal) {
        guard dismissing[proposal.proposal] == nil else { return }
        let id = Self.requestId()
        dismissing[proposal.proposal] = id
        send(.threadDismiss(ThreadDismiss(chat: proposal.chat, proposal: proposal.proposal, id: id)))
    }

    /// The start in flight is settled once its proposal is dismissed, or
    /// started with its thread listed: the card stays dimmed until it can
    /// name the thread (never a "Thread started" placeholder).
    private func settleStartingProposal() {
        guard let id = startingProposal, let proposal = proposals[id] else { return }
        let settled: Bool
        switch proposal.state {
        case .pending: settled = false
        case .dismissed: settled = true
        case .started: settled = proposal.thread.map { thread in chats.contains { $0.chat == thread } } ?? true
        }
        if settled {
            startingProposal = nil
            startingRequest = nil
            startingClose = nil
        }
    }

    /// `thread.close` for an open thread, with or without its log step;
    /// one close at a time per thread.
    func closeThread(chat: Int, log: Bool) {
        guard thread(of: chat) != nil, !isEnded(chat: chat), !isClosing(chat: chat) else { return }
        let id = Self.requestId()
        closingThreads[chat] = id
        closeFailures[chat] = nil
        send(.threadClose(ThreadClose(chat: chat, log: log, id: id)))
    }

    /// Later on a calling card: hidden from Main; the thread's row still says Needs you.
    func dismissCalling(_ card: CallingCard) {
        dismissedCalls[card.thread, default: []].insert(card.cardId)
    }

    /// A `chat.state` answering a request: a thread start's answer names
    /// the new thread, which is loaded (not shown: Ruling 6 as overridden,
    /// the selection stays); a close's answer ends its wait.
    func noteThreadAnswer(id: String, chat: Int) {
        if id == openingThread {
            // v0.28: the person's own thread is shown at once, the cursor in its composer.
            openingThread = nil
            startingClose = nil
            closeDocumentView()
            open(chat: chat)
            requestComposerFocus()
        }
        if id == startingRequest {
            startingRequest = nil
            startingClose = nil
            if !openedChats.contains(chat) && !isLoading(chat: chat) { load(chat: chat) }
        }
        if let closing = closingThreads.first(where: { $0.value == id })?.key {
            closingThreads[closing] = nil
        }
    }

    /// An `error` answering a request: a refused start un-dims its card
    /// (Review Focus 2) and Main's status line says why; a refused close
    /// keeps the thread open.
    func noteThreadRefusal(id: String, code: String, message: String) {
        if id == openingThread {
            openingThread = nil
            let failure = CloseFailure(code: code, message: message)
            if let closing = startingClose, failure.offersCloseWithoutLogging { closeFailures[closing] = failure }
            startingClose = nil
        }
        if id == startingRequest {
            startingProposal = nil
            startingRequest = nil
            // A Close and start whose close's log step could not start: the
            // thread stays open and offers Close without logging, as Close thread does.
            let failure = CloseFailure(code: code, message: message)
            if let closing = startingClose, failure.offersCloseWithoutLogging { closeFailures[closing] = failure }
            startingClose = nil
        }
        if let proposal = dismissing.first(where: { $0.value == id })?.key {
            dismissing[proposal] = nil
        }
        // A refused close: only a log step that could not start goes on the
        // red line (with Close without logging); any other refusal is said
        // on the thread's status line, as every error with a chat is.
        if let closing = closingThreads.first(where: { $0.value == id })?.key {
            closingThreads[closing] = nil
            let failure = CloseFailure(code: code, message: message)
            if failure.offersCloseWithoutLogging { closeFailures[closing] = failure }
        }
    }
}

// MARK: - The Files pane

extension AppModel {
    /// The root name the gateway gives every chat's own folder (spec §5.6).
    static let chatRoot = "chat"

    /// The prefix of an artifact this app made for a file opened from the
    /// Files pane. The gateway never hears of these, so a replay keeps them.
    static let localArtifactPrefix = "local:"

    static func isLocal(_ artifact: Artifact) -> Bool {
        artifact.id.hasPrefix(localArtifactPrefix)
    }

    /// The roots the Files pane offers a chat: its own folder first, as
    /// `chat`, then the deployment's roots from `hello`, in their order.
    func fileRoots(for chat: Int) -> [Root] {
        var roots: [Root] = []
        if let folder = chats.first(where: { $0.chat == chat })?.folder {
            roots.append(Root(name: Self.chatRoot, path: folder))
        }
        for root in hello?.roots ?? [] where root.name != Self.chatRoot {
            roots.append(root)
        }
        roots += extraRoots
        return roots
    }

    /// The roots to browse and list: `fileRoots` without the chat's own
    /// folder when a deployment root is that same folder, so it is not
    /// shown twice, or when the deployment hides it (v0.11, `[files]
    /// hide_session_folder`) and has roots of its own to show instead.
    /// Paths still resolve through `fileRoots`.
    func browsableRoots(for chat: Int) -> [Root] {
        let roots = fileRoots(for: chat)
        guard let own = roots.first(where: { $0.name == Self.chatRoot }) else { return roots }
        let others = roots.filter { $0.name != Self.chatRoot }
        // Only the deployment's own roots decide whether the session's folder
        // hides: a folder the person added never takes it away (v0.19).
        let deployment = others.filter { $0.extra != true }
        if hello?.hideSessionFolder == true, !deployment.isEmpty { return others }
        let ownPath = URL(fileURLWithPath: own.path).standardizedFileURL.path
        let shared = deployment.contains { URL(fileURLWithPath: $0.path).standardizedFileURL.path == ownPath }
        return shared ? others : roots
    }

    /// The absolute directory a root name stands for, or `nil` for a name
    /// neither the chat nor `hello` offers.
    func rootPath(root: String, chat: Int) -> String? {
        fileRoots(for: chat).first { $0.name == root }?.path
    }

    /// The absolute path of `name` inside `path` under `root`; `nil` when
    /// the root is unknown.
    func absolutePath(chat: Int, root: String, path: String, name: String) -> String? {
        guard let base = rootPath(root: root, chat: chat) else { return nil }
        var url = URL(fileURLWithPath: base)
        if !path.isEmpty { url.appendPathComponent(path) }
        url.appendPathComponent(name)
        return url.path
    }

    /// The gateway's relative path of `name` inside `path`: `/`-joined,
    /// as the gateway normalises it, so the reply lands on the same key.
    static func childPath(_ path: String, _ name: String) -> String {
        path.isEmpty ? name : path + "/" + name
    }

    /// What the last `files.list` gave for a directory; `nil` until asked.
    func fileEntries(chat: Int, root: String, path: String) -> [Entry]? {
        fileTree[FilesKey(chat: chat, root: root, path: path)]
    }

    /// The gateway's refusal of the directory's last listing, if it was
    /// refused; `nil` while it is listed, pending, or not asked for yet.
    func fileListError(chat: Int, root: String, path: String) -> String? {
        fileListErrors[FilesKey(chat: chat, root: root, path: path)]
    }

    /// Ask the gateway for a directory's entries, once: a directory already
    /// listed, or with a request in flight, is not asked again (a refresh
    /// clears both). A refused directory may be asked for again.
    func listFiles(chat: Int, root: String, path: String) {
        let key = FilesKey(chat: chat, root: root, path: path)
        guard fileTree[key] == nil, !pendingFileLists.values.contains(key) else { return }
        fileListErrors[key] = nil
        send(filesListRequest(for: key))
    }

    /// A `files.list` for the directory, remembered as pending under its id.
    private func filesListRequest(for key: FilesKey) -> ClientMessage {
        let id = Self.requestId()
        pendingFileLists[id] = key
        return .filesList(FilesListRequest(root: key.root, path: key.path, chat: key.chat, id: id))
    }

    /// Ask for a listed directory again; its rows stay drawn until the answer (v0.26.6).
    func listAgain(_ key: FilesKey) {
        send(filesListRequest(for: key))
    }

    /// Drop the chat's tree so every expanded directory is listed afresh.
    func refreshFiles(chat: Int) {
        fileTree = fileTree.filter { $0.key.chat != chat }
        fileListErrors = fileListErrors.filter { $0.key.chat != chat }
        pendingFileLists = pendingFileLists.filter { $0.value.chat != chat }
    }

    /// A directory's fresh listing: every folder remembered under it that the listing
    /// no longer holds is forgotten, with all below it (its listing, its refusal, a
    /// request still out), so a folder that is gone is not asked for again (v0.26.6).
    private func forgetFolders(under key: FilesKey, notIn entries: [Entry]) {
        let kept = Set(entries.filter(\.dir).map(\.name))
        let prefix = key.path.isEmpty ? "" : key.path + "/"
        func gone(_ other: FilesKey) -> Bool {
            guard other.chat == key.chat, other.root == key.root, other.path != key.path, other.path.hasPrefix(prefix),
                let child = other.path.dropFirst(prefix.count).split(separator: "/").first
            else { return false }
            return !kept.contains(String(child))
        }
        guard fileTree.keys.contains(where: gone) || fileListErrors.keys.contains(where: gone)
            || pendingFileLists.values.contains(where: gone)
        else { return }
        fileTree = fileTree.filter { !gone($0.key) }
        fileListErrors = fileListErrors.filter { !gone($0.key) }
        pendingFileLists = pendingFileLists.filter { !gone($0.value) }
    }

    /// A write finished or a turn ended in `chat` (`FolderRelist`): list
    /// its folder again shortly, once for a burst of writes.
    func scheduleRelist(chat: Int) {
        guard offers("files") else { return }
        relistTasks[chat]?.cancel()
        let delay = relistDelay
        relistTasks[chat] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.relistTasks[chat] = nil
            self?.relistSessionFolder(chat: chat)
        }
    }

    /// List again the directories the Files pane shows for the chat, in
    /// every root, so a folder or file the agent made appears without the
    /// refresh button: each root's top level and the folders open now,
    /// those whose last listing was refused among them. The old entries
    /// stay drawn until the new ones come (no "Listing…" flash). A listed
    /// folder that is closed now is not asked for; its listing is kept
    /// (v0.26.6), so the filter and quick open still find its files, and
    /// it is asked for again when it is opened (`toggleFolder`). A chat whose files are not
    /// on screen forgets all its listings; they are asked for when it is
    /// shown.
    ///
    /// A directory whose listing is still out is asked for again: that
    /// listing may have been read before the write (each request has its
    /// own id, and the later answer lands last).
    func relistSessionFolder(chat: Int) {
        // Every root (v0.26.5): the agent makes folders and files in the
        // vault and in other folders too, not only in the session's own.
        let keys = Set(fileTree.keys.filter { $0.chat == chat }).union(fileListErrors.keys.filter { $0.chat == chat })
        guard filesChat == chat else {
            for key in keys {
                fileTree[key] = nil
                fileListErrors[key] = nil
            }
            return
        }
        for key in keys.sorted(by: { ($0.root, $0.path) < ($1.root, $1.path) }) {
            if key.path.isEmpty || isFolderOpen(chat: chat, root: key.root, path: key.path) {
                send(filesListRequest(for: key))
            }
        }
    }

    /// Show a file from the Files pane in the viewer, as a local artifact:
    /// no gateway round trip, the media from the extension the way the
    /// gateway maps it, listed once in the chat's history, and the viewer
    /// column brought back if it was collapsed.
    /// v0.20 §2.7: the person saved `path` in the viewer's editor in
    /// `chat`'s viewer; the gateway tells the agent with the next message.
    /// Nothing is sent to a gateway without `files.edited.v1`.
    func fileEdited(path: String, chat: Int?) {
        guard let chat, offers(FilesEdited.capability) else { return }
        send(.filesEdited(FilesEdited(chat: chat, path: path)))
    }

    /// A file whose edits couldn't be saved when quitting, brought where
    /// the person sees it (v0.20): its chat, out of a space or the document
    /// view, the viewer open on it (Edit comes back with its session).
    func showEditedFile(path: String, chat: Int?) {
        if documentMode { closeDocumentView() }
        if editNotice?.path == path { editNotice = nil }
        guard let target = chat ?? shownChat else { return }
        if selected != target { selected = target }
        leaveSpaceForFile()
        viewerVisible[target] = true
        if current[target]?.location != path { openArtifact(file: path, in: target) }
    }

    func openArtifact(file path: String, in chat: Int) {
        let id = Self.localArtifactPrefix + path
        let artifact = Artifact(
            id: id, kind: .file, location: path, media: Media.of(path: path),
            title: URL(fileURLWithPath: path).lastPathComponent, source: .text, open: true)
        // Opened again, it moves to the end: the list is newest first, each
        // file at its newest showing (v0.17 ruling 7).
        var list = artifacts[chat] ?? []
        list.removeAll { $0.id == id }
        list.append(artifact)
        artifacts[chat] = list
        showLocal(artifact, in: chat)
    }

    /// The viewer column shows `chat`'s viewer (an app's copy): out of an open space, as a file would.
    func showViewerForApp(chat: Int) {
        leaveSpaceForFile()
        viewerVisible[chat] = true
    }

    /// The app's copy closed with no file under it: the viewer closes too.
    func hideViewerAfterApp(chat: Int) {
        viewerVisible[chat] = false
        dropFocus(chat: chat)
    }

    /// The page's `ui/open-link` (v0.18, ruling 37): an http(s) address opens in
    /// the chat's viewer as a web page, the way a `show_in_viewer` of one shows,
    /// with no round trip (the gateway's look/act rules apply as ever). Any
    /// other address is refused.
    @discardableResult
    func openLink(_ address: String, chat: Int) -> Bool {
        guard Self.isWebAddress(address), let url = URL(string: address) else { return false }
        let id = Self.localArtifactPrefix + url.absoluteString
        let artifact = Artifact(
            id: id, kind: .url, location: url.absoluteString, media: .url,
            title: url.host ?? url.absoluteString, source: .tool, open: true)
        var list = artifacts[chat] ?? []
        list.removeAll { $0.id == id }
        list.append(artifact)
        artifacts[chat] = list
        showLocal(artifact, in: chat)
        return true
    }

    /// An http(s) address with a host.
    static func isWebAddress(_ address: String) -> Bool {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "http") && url.host?.isEmpty == false
    }

    /// Show an artifact only this app knows (a file from the Files pane, a
    /// page's link): no gateway round trip; it takes the viewer from an app.
    func showLocal(_ artifact: Artifact, in chat: Int) {
        localShows &+= 1
        supersedeRemembered(in: chat)
        leaveSpaceForFile()
        closeAppInViewer(chat: chat)
        current[chat] = artifact
        viewerVisible[chat] = true
    }
}

/// When the Files tree lists the session's folder again on its own (v0.6):
/// a write-like tool finished, or a turn ended (a command may have made
/// files too). Live frames only; a replay changes nothing on disk.
enum FolderRelist {
    /// The engine's tools that write files.
    /// `Bash` is here since v0.26.5: a command makes folders and files too,
    /// and the turn's end can be minutes away.
    static let writeTools: Set<String> = ["Write", "Edit", "MultiEdit", "NotebookEdit", "Bash"]

    /// Whether `message` may have changed what the folder holds; `tool`
    /// names the tool a use started with.
    static func triggers(_ message: ServerMessage, tool: (String) -> String?) -> Bool {
        switch message {
        case .turnFinished: true
        case .toolFinished(let finished): tool(finished.toolUseId).map(writeTools.contains) ?? false
        default: false
        }
    }
}

extension Media {
    /// The media kind the gateway would give a path, by extension
    /// (`artifacts.MEDIA_BY_EXTENSION`); anything else is `other`.
    static func of(path: String) -> Media {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "md", "markdown": .markdown
        case "png", "jpg", "jpeg", "gif", "webp", "svg": .image
        case "html", "htm": .html
        case "pdf": .pdf
        case let ext where textExtensions.contains(ext): .text
        default: .other
        }
    }

    /// Plain text and code, `text` like `.txt` (`artifacts.TEXT_EXTENSIONS`;
    /// keep the two lists the same). The viewer draws them monospaced, and
    /// `csv`/`tsv` as a table when they parse.
    static let textExtensions: Set<String> = [
        "txt", "log", "csv", "tsv",
        "json", "jsonl", "yaml", "yml", "toml", "ini", "cfg", "conf", "xml", "plist",
        "py", "js", "mjs", "cjs", "jsx", "ts", "tsx", "swift", "rb", "go", "rs",
        "java", "kt", "c", "h", "cpp", "hpp", "m", "cs", "php", "pl", "lua", "r",
        "sh", "bash", "zsh", "fish", "css", "scss", "sql", "diff", "patch",
    ]
}

// MARK: - The connection loop

extension AppModel {
    /// Attach to the gateway and keep attached: find one (or start one),
    /// connect, feed every frame to `apply`, and when the socket drops wait
    /// a moment and do it again. `hello` on each connect re-opens the chats
    /// this app had open, with `since` where the gateway is the same one.
    ///
    /// Runs until the task is cancelled (the window closed).
    func run(supervisor: GatewaySupervisor, settings: Settings, appVersion: String) async {
        let client = GatewayClient()
        self.client = client
        self.supervisor = supervisor
        self.appVersion = appVersion
        loopRunning = true
        outbound = { message in
            Task { try? await client.send(message) }
        }
        defer {
            outbound = nil
            loopRunning = false
            self.client = nil
            Task { await client.disconnect() }
        }
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            supervisor.tokenOverride = Self.tokenOverride(settings.tokenFile)
            connection = .connecting
            guard let endpoint = await endpoint(supervisor: supervisor, settings: settings) else {
                // Nothing to attach to. With automatic start off this is
                // the quiet state after Stop, not a failure.
                connection = autoStartGateway ? .failed(supervisor.statusText) : .disconnected
                await pause(backoff)
                backoff = min(backoff * 2, .seconds(10))
                continue
            }
            do {
                let hello = try await client.connect(url: endpoint.url, token: endpoint.token, appVersion: appVersion)
                connection = .connected
                backoff = .seconds(1)
                apply(.hello(hello))
                for await message in await client.messages {
                    apply(message)
                }
                connection = .disconnected
            } catch {
                connection = .failed("\(error)")
            }
            if Task.isCancelled { break }
            if replacedElsewhere {
                connection = .failed(Self.replacedText(brand: brand.name))
                while replacedElsewhere && !Task.isCancelled { await pause(.seconds(3600)) }
                backoff = .seconds(1)
                continue
            }
            await pause(backoff)
            backoff = min(backoff * 2, .seconds(10))
        }
    }

    /// Sleep between attempts, early-out on `startGateway`.
    private func pause(_ duration: Duration) async {
        let waiter: Task<Void, Never> = Task { try? await Task.sleep(for: duration) }
        reconnectWait = waiter
        await waiter.value
        if reconnectWait == waiter { reconnectWait = nil }
    }

    /// The token file the settings name, as a URL; `nil` for the default.
    static func tokenOverride(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    /// Where to connect: the settings override when set, else a running
    /// gateway found through the ledger, else one this app starts.
    private func endpoint(supervisor: GatewaySupervisor, settings: Settings) async -> (url: URL, token: String)? {
        if let override = settings.gatewayURL, let url = URL(string: override) {
            guard let token = supervisor.readToken() else { return nil }
            return (url, token)
        }
        if let found = await supervisor.discover() {
            return (URL(string: "ws://127.0.0.1:\(found.port)")!, found.token)
        }
        guard autoStartGateway, let started = try? await supervisor.start() else { return nil }
        return (URL(string: "ws://127.0.0.1:\(started.port)")!, started.token)
    }
}

// MARK: - Gateway lifecycle from the app

extension AppModel {
    /// Stop the gateway: `gateway.stop` through the socket (the gateway
    /// interrupts every turn, runs the deployment's stop command, closes
    /// the socket and exits), then wait up to `timeout` for the socket to
    /// close. Returns whether it did. Automatic start is off afterwards,
    /// so the loop does not bring the gateway straight back; Start turns
    /// it on again. Without a socket of its own (the window is closed, so
    /// the loop is not running; or it is between attempts) the gateway may
    /// still be up: it is found the way the loop finds it and told through
    /// a socket opened for just that.
    @discardableResult
    func stopGateway(timeout: Duration = .seconds(10)) async -> Bool {
        autoStartGateway = false
        guard connection == .connected else {
            return await stopDetachedGateway(timeout: timeout)
        }
        send(.gatewayStop(GatewayStop()))
        let closed = await waitForDisconnect(timeout)
        if closed { supervisor?.noteStopped() }
        return closed
    }

    /// Stop a gateway this app is not attached to. Closing the main window
    /// ends the connection loop, so a quit with "stop everything" after
    /// that has no socket to speak through — and `send` would drop the
    /// frame on the floor while the gateway ran on. Find the gateway (the
    /// settings override, else the ledger; automatic start is already
    /// off, so nothing is started to be stopped), attach, say
    /// `gateway.stop`, and wait for it to close the socket, which is its
    /// answer. Nothing found: nothing to stop.
    private func stopDetachedGateway(timeout: Duration) async -> Bool {
        guard let supervisor, let endpoint = await endpoint(supervisor: supervisor, settings: settings) else {
            self.supervisor?.noteStopped()
            return true
        }
        let client = GatewayClient()
        defer { Task { await client.disconnect() } }
        do {
            _ = try await client.connect(url: endpoint.url, token: endpoint.token, appVersion: appVersion)
            try await client.send(.gatewayStop(GatewayStop()))
        } catch {
            return false
        }
        let stream = await client.messages
        let closed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream {}
                return true
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if closed { supervisor.noteStopped() }
        return closed
    }

    /// Start (or attach to) a gateway: automatic start goes back on and
    /// the connection loop is woken; without a loop (no window open) the
    /// supervisor is started directly and the next loop attaches to it.
    func startGateway() {
        autoStartGateway = true
        replacedElsewhere = false
        if loopRunning {
            reconnectWait?.cancel()
        } else if let supervisor {
            Task { _ = try? await supervisor.start() }
        }
    }

    /// "Settings changed — restart the gateway to apply": stop it (`gateway.stop`, as Stop
    /// does) and start it again; the new gateway's `hello` clears the
    /// stale mark.
    func restartGateway(timeout: Duration = .seconds(10)) async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        await stopGateway(timeout: timeout)
        startGateway()
    }

    /// The update the strip offers: a version was found and the deployment
    /// can run the update (`hello.can_update`).
    var offeredUpdate: String? {
        guard hello?.canUpdate == true else { return nil }
        return updateVersion
    }

    /// What quitting does to the gateway (spec §5.5, D19): keep it running
    /// (the default: the app only detaches) or stop everything and wait
    /// for the socket to close, up to `timeout`.
    func prepareToQuit(behaviour: Settings.QuitBehaviour, timeout: Duration = .seconds(10)) async {
        switch behaviour {
        case .keepRunning:
            return
        case .stopEverything:
            await stopGateway(timeout: timeout)
        }
    }

    private func waitForDisconnect(_ timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while connection == .connected {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}

extension GatewaySupervisor {
    /// One line for the status strip.
    var statusText: String {
        StatusStripPresentation.gatewayText(status)
    }
}

/// The status line's one line about edits that couldn't be saved.
struct EditNotice: Equatable, Sendable {
    let name: String
    let path: String
    let chat: Int?

    var text: String { "Couldn't save \(name) — open it to fix" }
}

// MARK: - v0.25 sign-in (PORT-3); in this file for `transcripts`' private setter.

extension AppModel {
    /// Apply a `signin.wait`.
    func receiveSigninWait(_ wait: SigninWait) {
        let chat = wait.chat
        switch wait.state {
        case .waiting:
            signinContinuing[chat] = nil
            signinWaits[chat] = wait
            setSigninPaused(chat: chat, turn: wait.turn, paused: true)
        case .current:
            // "Signed in. Continuing…" for a moment, then the card closes;
            // the marker stays paused (ruling 15), and the note marks where it carried on.
            signinWaits[chat] = wait
            let began = Date()
            signinContinuing[chat] = began
            appendSigninNote(chat: chat, at: wait.ts)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(SigninPresentation.continuingSeconds))
                guard let self, self.signinContinuing[chat] == began else { return }
                self.signinContinuing[chat] = nil
                if self.signinWaits[chat]?.state == .current { self.signinWaits[chat] = nil }
            }
        case .stopped:
            endSigninCard(chat: chat, turn: wait.turn)
        }
    }

    /// Don't wait (and the card's ×, ruling 12): the gateway stops waiting; the turn stays ended.
    func stopSignin(chat: Int) {
        guard let wait = signinWaits[chat] else { return }
        if signsIn { send(.signinStop(SigninStop(chat: chat))) }
        endSigninCard(chat: chat, turn: wait.turn)
    }

    /// Open sign-in page: the gateway runs the deployment's sign-in command.
    func openSignin(chat: Int) {
        guard signsIn, signinWaits[chat]?.state == .waiting else { return }
        send(.signinOpen(SigninOpen(chat: chat)))
    }

    /// A code pasted from the browser goes to the gateway's sign-in command.
    func sendSigninCode(chat: Int, code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard signsIn, !trimmed.isEmpty, signinWaits[chat] != nil else { return }
        send(.signinCode(SigninCode(chat: chat, code: trimmed)))
    }

    /// The connection closed: no card outlives it (the gateway re-sends a running wait on attach).
    func clearSigninCards() {
        signinWaits = [:]
        signinContinuing = [:]
    }

    /// The gateway listed `signin.v1`: it reads `signin.open`, `signin.stop` and `signin.code`.
    private var signsIn: Bool { hello?.capabilities.contains(SigninWait.capability) == true }

    private func endSigninCard(chat: Int, turn: Int) {
        signinWaits[chat] = nil
        signinContinuing[chat] = nil
        setSigninPaused(chat: chat, turn: turn, paused: false)
    }

    private func setSigninPaused(chat: Int, turn: Int, paused: Bool) {
        guard var items = transcripts[chat] else { return }
        guard let index = items.lastIndex(where: { if case .turnMarker(let m) = $0 { m.turn == turn } else { false } }),
            case .turnMarker(var marker) = items[index], marker.signinPaused != paused
        else { return }
        marker.signinPaused = paused
        items[index] = .turnMarker(marker)
        transcripts[chat] = items
    }

    /// A "Continued after sign-in" line already stands after the person's last
    /// message with no reply text after it: a second is the same continue.
    static func hasSigninNoteSinceLastReply(_ items: [TranscriptItem]) -> Bool {
        for item in items.reversed() {
            switch item {
            case .signinContinued: return true
            case .assistantText, .userText: return false
            default: continue
            }
        }
        return false
    }

    private func appendSigninNote(chat: Int, at: String) {
        var items = transcripts[chat] ?? []
        if Self.hasSigninNoteSinceLastReply(items) { return }
        items.append(.signinContinued(id: "\(chat):\(at):\(items.count)", at: at))
        transcripts[chat] = items
    }
}
