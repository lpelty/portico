import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The composer under the conversation (V2): attachment chips, a
/// multi-line editor, the deployment's action buttons from
/// `hello.actions`, then `+` (attach), the permission mode chip, the
/// Enter hint, and Send — or Stop alone (⌘.) while the chat is `working`
/// or `waiting on you`. Enter sends, Shift+Enter adds a line. v0.11 (item
/// 74): with a gateway that queues, the composer stays usable while the
/// agent works: Stop alone while nothing is typed, Stop (quiet) and Send
/// once something is; a send then waits above the composer
/// (`QueuedMessages`) for the agent's next step. File URLs
/// dropped anywhere on the bar, the text included, become chips; the
/// Files pane adds chips through `AppModel.attach`. v0.19: images show as
/// thumbnails, and ⌘V of image data or files attaches them.
///
/// v0.11 (item 66, AG4): `/` at the start opens the slash list above the
/// box — Portico's own commands, then the agent's — filtered as one types;
/// ↑/↓ move, Enter or Tab pick, Esc closes.
/// The forms of the row under the message box's text, fullest first.
enum ComposerControlsForm: CaseIterable, Sendable { case full, noHint, compact, tight }

/// The row under the message box's text, drawn at the fullest of four
/// forms that fits the width it is given (PORT-112): everything; without
/// the Enter hint; with the mode chip as its icon; and, for Focus at its
/// narrowest with Stop and Send both showing, with Stop as its icon.
/// Nothing in it wraps or is cut mid-word to make room.
struct ComposerControlsFit<Row: View>: View {
    typealias Form = ComposerControlsForm
    @ViewBuilder var row: (Form) -> Row

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.full)
            row(.noHint)
            row(.compact)
            row(.tight)
        }
    }
}

struct InputBar: View {
    let chat: Int
    /// The document view's open file (F3): the placeholder asks about it
    /// and the message carries it as an attachment.
    var about: String? = nil
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var dictation: Dictation
    @Environment(\.unusedEscape) private var unusedEscape
    @Environment(\.textScale) private var textScale
    @FocusState private var editorFocused: Bool
    @State private var slash = SlashListState()
    /// The composer's one intake for drops and pastes onto its text (v0.19 §8.1).
    @State private var intakes = ComposerIntakeHolder()

    /// The editor's text lives in the model (per chat) so it survives
    /// switching chats and comes back when the gateway refuses a send.
    private var draft: Binding<String> {
        Binding(get: { model.draft(for: chat) }, set: { model.setDraft($0, for: chat) })
    }
    private var attachments: [String] { model.draftAttachments[chat] ?? [] }
    private var busy: Bool { model.isBusy(chat: chat) }
    /// A send is out and unanswered: the gateway may be starting the
    /// engine (seconds) before `turn.started` makes the chat `working`.
    private var sending: Bool { model.isSending(chat: chat) }
    private var connected: Bool { model.connection == .connected }
    /// A `session.renew` is out: the session is logging and the next one
    /// is not there yet, so nothing is sent until it is.
    private var renewing: Bool { model.isRenewing(chat: chat) }
    /// A `session.log` is out (v0.4): typing goes on, sending waits.
    private var logging: Bool { model.isLogging(chat: chat) }
    private var canSend: Bool { InputBar.canSend(model, chat: chat, text: draft.wrappedValue) }
    /// v0.11: a send now would be queued for the agent's next step.
    private var queues: Bool { model.queuesWhileWorking }
    /// The slash list for what is typed, when it is open (v0.11 item 66).
    private var slashCompletion: SlashCompletion? {
        guard connected, !renewing else { return nil }
        return slash.completion(text: draft.wrappedValue, agentCommands: model.agentCommands(chat: chat))
    }

    /// Whether Send may go. A running turn, a log step or a renewal holds
    /// it back, unless the gateway queues (v0.11): then only a send still
    /// unanswered does, and the gateway holds the message until it can go.
    static func canSend(_ model: AppModel, chat: Int, text: String) -> Bool {
        let held = model.isBusy(chat: chat) || model.isRenewing(chat: chat) || model.isLogging(chat: chat)
        // v0.19: attachments alone are a message.
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(model.draftAttachments[chat] ?? []).isEmpty
        return model.connection == .connected && (!held || model.queuesWhileWorking) && !model.isSending(chat: chat)
            && hasContent
    }

    /// Send shows beside Stop while the agent works only with something to queue.
    static func showsSendWhileBusy(queues: Bool, text: String, attachments: [String] = []) -> Bool {
        queues && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    /// This composer for Talk (v0.9 decision 1): the words go into the
    /// chat's draft; "Send when I stop talking" sends it as Send would.
    private var voiceComposer: Dictation.Composer {
        Dictation.Composer(
            id: "chat-\(chat)",
            text: { [model, chat] in model.draft(for: chat) },
            setText: { [model, chat] in model.setDraft($0, for: chat) },
            send: { [model, chat, about] in
                let text = model.draft(for: chat)
                guard InputBar.canSend(model, chat: chat, text: text) else { return }
                model.sendMessage(chat: chat, text: text, about: about)
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let actions = model.hello?.actions, !actions.isEmpty {
                actionChips(actions)
            }
            composer
        }
        // v0.28 (PORT-79): the same drop as anywhere over the conversation, promised files included.
        .onDrop(of: DroppedFiles.types, isTargeted: Binding(
            get: { model.dropZones.contains(.bar) }, set: { model.setDropZone(.bar, $0) })
        ) { _ in
            // Read from the drag's pasteboard, not the providers (PORT-87).
            // Text, a link: not a file, so the drop is refused and nothing is attached.
            model.attachDropped(to: chat)
        }
        .onAppear { editorFocused = true }
        .onChange(of: model.composerFocusRequests) { editorFocused = true }
        // Said to the model, so a card docking leaves typed text alone (v0.16).
        .onChange(of: editorFocused, initial: true) { _, focused in
            if focused {
                model.focusedComposer = chat
            } else if model.focusedComposer == chat {
                model.focusedComposer = nil
            }
        }
        .onDisappear { if model.focusedComposer == chat { model.focusedComposer = nil } }
    }

    /// The frame's Input: one bordered box in the control colour holding the
    /// editor, then a row with Attach at the left and Stop and Send at the right.
    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !attachments.isEmpty {
                chips
            }
            editor
            ComposerControlsFit { form in controls(form) }
        }
        .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
        // v0.11 (AG1): the surface colour, 12 pt corners, 15 pt text.
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.border, lineWidth: 1))
        .slashList {
            if let completion = slashCompletion {
                SlashCommandList(
                    completion: completion, selection: slash.selection,
                    agentName: model.hello?.brand.agentName ?? model.brand.name,
                    appName: model.brand.name
                ) { item in
                    pickSlash(item, send: item.group == .portico)
                }
            }
        }
        .onChange(of: SlashCompletion.query(in: draft.wrappedValue)) { _, query in slash.queryChanged(to: query) }
    }

    /// The row under the text, at one of its forms (PORT-112): the Enter
    /// hint shows whole or not at all, and the mode chip keeps its label
    /// or is its icon. Talk's line, while it listens, shows in every form
    /// and may shorten: it is the state of a talk, not a label.
    private func controls(_ form: ComposerControlsForm) -> some View {
        let talk = DictationLine.text(dictation, composer: voiceComposer.id)
        return HStack(spacing: 8) {
                Button(action: pickAttachments) {
                    Image(systemName: "plus")
                        .font(Theme.iconFont(14))
                        .foregroundStyle(Theme.text2)
                        .frame(width: InputBar.iconButtonSide, height: InputBar.iconButtonSide)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hoverBox)
                .tip("Attach files to the next message")
                .disabled(!connected)
                if let mode = model.mode(of: chat) {
                    ModeChip(
                        mode: mode, agentName: model.hello?.brand.agentName ?? model.brand.name,
                        enabled: connected && !renewing, compact: form == .compact || form == .tight
                    ) { model.setMode($0, for: chat) }
                }
                Spacer(minLength: 0)
                // While Talk listens, its line in place of the Enter hint.
                if let talk {
                    Text(talk)
                        .scaledFont(11)
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                        .frame(minWidth: 0, idealWidth: form == .full ? nil : 0, alignment: .trailing)
                        .layoutPriority(-1)
                } else if form == .full {
                    Text(InputBar.enterHint)
                        .scaledFont(11)
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                        .fixedSize()
                }
                MicButton(composer: voiceComposer, side: InputBar.iconButtonSide, corner: InputBar.iconButtonCorner)
                    .disabled(renewing && !queues)
                if busy {
                    let typing = InputBar.showsSendWhileBusy(queues: queues, text: draft.wrappedValue, attachments: attachments)
                    Button(action: { model.stopTurn(chat: chat) }) {
                        InputBar.stopLabel(icon: form == .tight)
                    }
                    .buttonStyle(PillButtonStyle(
                        kind: typing ? .quiet : .primary(model.brand.accent ?? Theme.accent), compact: form == .tight))
                    .keyboardShortcut(".", modifiers: .command)
                    .tip("Stop the running turn (⌘.)")
                    .accessibilityLabel("Stop")
                    .disabled(!connected)
                    if typing {
                        sendButton(compact: form == .tight)
                    }
                } else {
                    sendButton(compact: false)
                }
        }
    }

    private func sendButton(compact: Bool) -> some View {
        Button(action: send) {
            Text("Send")
                .frame(height: compact ? 16 : nil)
        }
        .buttonStyle(PillButtonStyle(kind: .primary(model.brand.accent ?? Theme.accent), compact: compact))
        .keyboardShortcut(.return, modifiers: .command)
        .tip(
            model.dockedQuestion(for: chat) != nil
                ? "Reply instead of answering the question (Enter)"
                : busy ? "Send at \(model.hello?.brand.agentName ?? model.brand.name)'s next step (Enter)" : "Send (Enter)")
        .disabled(!canSend)
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            if draft.wrappedValue.isEmpty {
                Text(placeholder)
                    .scaledFont(15)
                    .foregroundStyle(Theme.text3)
                    .padding(.horizontal, 5)
                    .allowsHitTesting(false)
            }
            // The composer's text follows the text scale (v0.15 §3); the
            // NSTextView under TextEditor takes SwiftUI's font.
            TextEditor(text: draft)
                .scaledFont(15)
                .foregroundStyle(Theme.text)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .frame(minHeight: 20 * textScale, maxHeight: 160 * textScale)
                .fixedSize(horizontal: false, vertical: true)
                .focused($editorFocused)
                // v0.19 (§8.1): a file dropped or pasted onto the text, or
                // pasted image data, becomes an attachment, never path text.
                .background(ComposerTextViewFinder(intake: intakes.intake(for: chat) { [model, chat] in
                    model.makeIntake { model.attach($0, to: chat) }
                }))
                .disabled(renewing && !queues)
                .onKeyPress(.return, phases: .down) { press in
                    if slashCompletion != nil,
                        let key = SlashCompletion.Key(press.key, modifiers: press.modifiers, composing: InputBar.isComposing())
                    {
                        return slashKey(key)
                    }
                    return InputBar.handleReturn(modifiers: press.modifiers, composing: InputBar.isComposing(), send: send)
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .tab, .escape], phases: .down) { press in
                    guard let key = SlashCompletion.Key(press.key, modifiers: press.modifiers, composing: InputBar.isComposing()) else {
                        return .ignored
                    }
                    let used = slashKey(key)
                    // v0.33: an Escape with no list to close closes the narrow bar's open callout.
                    if used == .ignored, press.key == .escape, unusedEscape?() == true { return .handled }
                    return used
                }
        }
    }

    /// A key while the slash list is open (v0.11 item 66); ignored when it is closed.
    private func slashKey(_ key: SlashCompletion.Key) -> KeyPress.Result {
        guard let completion = slashCompletion else { return .ignored }
        if let picked = slash.apply(completion.handle(key, selection: slash.selection)) {
            pickSlash(picked.item, send: picked.send)
        }
        return .handled
    }

    /// Put the picked command in the composer; send it when it is one of
    /// Portico's own picked with Enter (as Enter on a typed `/log` did).
    private func pickSlash(_ item: SlashCompletion.Item, send andSend: Bool) {
        draft.wrappedValue = item.completion
        editorFocused = true
        if andSend { send() }
    }

    private var placeholder: String {
        Self.placeholder(
            connected: connected, renewing: renewing, logging: logging, sending: sending, about: about,
            agentName: model.hello?.brand.agentName ?? model.brand.name,
            thread: model.summary(of: chat).flatMap { $0.thread == nil ? nil : ThreadName.shown($0) },
            unusedThread: model.isUnusedThread(chat: chat),
            questionDocked: model.dockedQuestion(for: chat) != nil)
    }

    /// The editor's placeholder; in a thread, "Reply in Thread 2" (v0.16
    /// §2.3); under a docked question, "Or reply directly…" (§3.2): a send
    /// then declines the question and goes as the reply (`replyDirectly`).
    static func placeholder(
        connected: Bool, renewing: Bool, logging: Bool, sending: Bool, about: String?, agentName: String, thread: String?,
        unusedThread: Bool = false, questionDocked: Bool = false
    ) -> String {
        if !connected { return "Not connected" }
        if renewing { return "Starting the next session…" }
        if logging { return "Logging the session…" }
        if sending { return "Sending…" }
        if questionDocked { return "Or reply directly…" }
        if let about { return "Ask about \(URL(fileURLWithPath: about).lastPathComponent)" }
        // v0.28: a thread nothing was sent to asks what it is for; then "Reply in <its name>".
        if unusedThread { return ThreadName.unusedPlaceholder }
        if let thread { return "Reply in \(thread)" }
        return "Ask \(agentName), or drop a file here"
    }

    /// v0.19 (§8.1): images as 64-pt thumbnails (× on hover), other files as chips.
    private var chips: some View {
        AttachmentStrip(
            paths: attachments,
            onOpen: { model.reveal(file: $0, in: chat) },
            onRemove: { model.detach($0, from: chat) })
    }

    /// The deployment's actions as the frame's chips: a capsule in the
    /// control colour with a sparkle and the label.
    private func actionChips(_ actions: [Action]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                    Button {
                        // On its own: the typed text and the chips stay for the
                        // message they belong to.
                        model.sendAction(chat: chat, text: action.text)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(Theme.iconFont(11))
                                .foregroundStyle(Theme.text2)
                            Text(action.label)
                                .scaledFont(13)
                                .foregroundStyle(Theme.text)
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 12)
                        .background(Theme.control, in: Capsule())
                        .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.hoverCapsule)
                    .tip(action.text)
                    .disabled(!connected || busy || sending || renewing || logging)
                }
            }
        }
    }

    static let enterHint = "Enter to send · Shift+Enter for a new line"

    /// Stop's label: the word, or (the row's tightest form, PORT-112) the
    /// stop square at the word's height.
    @ViewBuilder
    static func stopLabel(icon: Bool) -> some View {
        if icon {
            // With the compact pill's 10-point sides this is a 28-point square.
            Image(systemName: "stop.fill").font(Theme.iconFont(9)).frame(width: 8, height: 16)
        } else {
            Text("Stop")
        }
    }

    /// v0.11 (72, AG6): `+` and the mic answer the pointer in Send's box,
    /// 28 tall with 6 corners (Send is `PillButtonStyle`: 6 + 16 + 6).
    static let iconButtonSide: CGFloat = 28
    static let iconButtonCorner: CGFloat = 6

    /// Enter sends; Shift+Enter (or Option+Enter) is left to the editor,
    /// which adds a line. While an input method is composing (marked
    /// text: Japanese, Chinese, Korean…) Return belongs to it — it commits
    /// the composition — so it is left to the editor too and nothing is sent.
    static func handleReturn(
        modifiers: EventModifiers, composing: Bool = false, send: () -> Void
    ) -> KeyPress.Result {
        if composing || modifiers.contains(.shift) || modifiers.contains(.option) { return .ignored }
        send()
        return .handled
    }

    /// Whether the focused text view holds marked text from an input
    /// method. The composer is an `NSTextView` under SwiftUI's `TextEditor`,
    /// the key window's first responder while one types in it.
    @MainActor
    static func isComposing() -> Bool {
        guard let responder = NSApplication.shared.keyWindow?.firstResponder as? NSTextInputClient else { return false }
        return responder.hasMarkedText()
    }

    /// The model clears the draft on send and restores it if the gateway
    /// refuses (`attachment.missing`, `chat.busy`).
    private func send() {
        // `/mcp` and `/plugin` open Settings at that tab, even while the
        // agent works; nothing is sent (v0.18 ruling 15).
        if model.runSettingsCommand(draft.wrappedValue) {
            draft.wrappedValue = ""
            return
        }
        // `/model` is answered by the app, even while the agent works, when
        // the answer is why it cannot change now (v0.26.7, PORT-75).
        if model.runModelCommand(draft.wrappedValue, chat: chat) {
            draft.wrappedValue = ""
            return
        }
        guard canSend else { return }
        // A talk into this composer ends first: what is shown is what goes.
        dictation.willSend(from: voiceComposer.id)
        model.sendMessage(chat: chat, text: draft.wrappedValue, about: about)
        editorFocused = true
    }

    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        panel.message = "Choose files to attach to the next message"
        FilePanel.present(panel, from: NSApp.keyWindow ?? NSApp.mainWindow) { urls in
            model.attach(urls.map(\.path), to: chat)
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
}


/// The frame's Button: 13-point medium label, 6 by 14 padding, radius 6.
/// `primary` fills with the accent; `quiet` is the control colour with a
/// border, and reads dimmed when disabled (the frame's inactive Stop).
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary(Color), quiet }

    let kind: Kind
    /// 12-pt text and 10-pt sides, for two pills sharing a sidebar card's
    /// row (v0.16 §9.6, AP4/AP5).
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        Pill(kind: kind, compact: compact, configuration: configuration)
    }

    /// The drawn pill; a view of its own so it can track the pointer.
    private struct Pill: View {
        let kind: Kind
        let compact: Bool
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

    var body: some View {
        configuration.label
            .scaledFont(compact ? 12 : 13, weight: .medium)
            .foregroundStyle(foreground)
            .padding(.vertical, 6)
            .padding(.horizontal, compact ? 10 : 14)
            .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                if case .quiet = kind {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.border, lineWidth: 1)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(!isEnabled ? .clear : configuration.isPressed ? Theme.pressTint : hovering ? Theme.hoverTint : .clear)
                    .allowsHitTesting(false)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onHover { hovering = $0 }
            .pointerStyle(isEnabled ? .link : nil)
    }

    private var foreground: Color {
        if case .primary = kind { return .white }
        return Theme.text
    }

    private var background: Color {
        if case .primary(let accent) = kind { return accent }
        return Theme.control
    }
    }
}
