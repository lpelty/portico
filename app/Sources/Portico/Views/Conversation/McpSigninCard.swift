import SwiftUI

/// v0.37 (PORT-168): the words and buttons of the sign-in card (screens ZO1 and ZO2). Pure.
enum McpSigninPresentation {
    typealias State = McpSignin.Server.State

    enum Mark: Equatable { case plug, spinner, tick, warning }
    enum Action: Equatable {
        case signIn, cancel, tryAgain

        var label: String {
            switch self {
            case .signIn: "Sign in"
            case .cancel: "Cancel"
            case .tryAgain: "Try again"
            }
        }
    }

    /// One line: a mark, the words in the primary colour, then the quieter words.
    struct Line: Equatable {
        var mark: Mark
        var strong: String
        var rest: String
        var action: Action?
        var dismissable: Bool
    }

    /// A card for one server.
    static func line(title: String, state: State) -> Line {
        switch state {
        case .needsAuth:
            Line(mark: .plug, strong: title, rest: "needs you to sign in", action: .signIn, dismissable: true)
        case .signingIn:
            Line(mark: .spinner, strong: title, rest: "Finish signing in in your browser", action: .cancel, dismissable: false)
        case .signedIn:
            Line(mark: .tick, strong: "Signed in", rest: "to \(title)", action: nil, dismissable: false)
        case .failed:
            Line(mark: .warning, strong: "Couldn't sign in", rest: "to \(title)", action: .tryAgain, dismissable: true)
        }
    }

    /// Whether the card is one line: one server and none uncounted.
    static func isSingle(_ card: McpSignin) -> Bool { card.servers.count == 1 && (card.more ?? 0) == 0 }

    /// Every server on the card, shown or counted.
    static func total(_ card: McpSignin) -> Int { card.servers.count + (card.more ?? 0) }

    /// The heading of a card for several: "5 servers" "need you to sign in".
    static func heading(_ card: McpSignin) -> (strong: String, rest: String) {
        ("\(total(card)) servers", "need you to sign in")
    }

    /// "2 more in Settings"; `nil` when every server has a row.
    static func moreLine(_ card: McpSignin) -> String? {
        guard let more = card.more, more > 0 else { return nil }
        return "\(more) more in Settings"
    }

    /// A row of a card for several: its button, or "Signed in" / "Signing in…" in words.
    struct Row: Equatable {
        var title: String
        var action: Action?
        var note: String?
        var done: Bool
    }

    static func row(_ server: McpSignin.Server) -> Row {
        switch server.shown {
        case .needsAuth: Row(title: server.title, action: .signIn, note: nil, done: false)
        case .signingIn: Row(title: server.title, action: .cancel, note: "Finish in your browser", done: false)
        case .signedIn: Row(title: server.title, action: nil, note: "Signed in", done: true)
        case .failed: Row(title: server.title, action: .tryAgain, note: "Couldn't sign in", done: false)
        }
    }

    /// Which row's Sign in is the filled one: the first that still needs it.
    static func primary(_ card: McpSignin) -> String? {
        card.servers.first { $0.shown == .needsAuth || $0.shown == .failed }?.name
    }

    /// A card for several has its cross until every row is signed in.
    static func dismissable(_ card: McpSignin) -> Bool {
        card.servers.contains { $0.shown != .signedIn }
    }
}

extension AppModel {
    /// A button on the sign-in card. Sign in and Try again start the same sign-in as the
    /// server's row in Settings.
    func signinCard(_ action: McpSigninPresentation.Action, server name: String) {
        guard settingsConnected else { return }
        switch action {
        case .signIn, .tryAgain: send(.mcpSignIn(McpSignIn(name: name, id: Self.requestId())))
        case .cancel: send(.mcpSignInCancel(McpSignInCancel(name: name, id: Self.requestId())))
        }
    }

    /// The cross: the card goes now; the gateway is told so it stays gone for the session.
    func dismissSigninCard(_ card: McpSignin) {
        removeSigninCard(card.card, chat: card.chat)
        guard settingsConnected else { return }
        send(.mcpSigninDismiss(McpSigninDismiss(card: card.card, id: Self.requestId())))
    }
}

/// The card in the conversation's flow: the shape of a tool line. It never blocks typing.
struct McpSigninCardView: View {
    let card: McpSignin
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if McpSigninPresentation.isSingle(card), let server = card.servers.first {
                single(server)
            } else {
                several
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func single(_ server: McpSignin.Server) -> some View {
        let line = McpSigninPresentation.line(title: server.title, state: server.shown)
        return HStack(spacing: 8) {
            mark(line.mark)
            Text(line.strong).scaledFont(13, weight: .medium).foregroundStyle(Theme.text).lineLimit(1)
            Text(line.rest).scaledFont(13).foregroundStyle(Theme.text2).lineLimit(1)
            Spacer(minLength: 8)
            if let action = line.action {
                button(action, server: server.name, filled: action == .signIn)
            }
            if line.dismissable { cross }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var several: some View {
        let heading = McpSigninPresentation.heading(card)
        let primary = McpSigninPresentation.primary(card)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                mark(.plug)
                Text(heading.strong).scaledFont(13, weight: .medium).foregroundStyle(Theme.text)
                Text(heading.rest).scaledFont(13).foregroundStyle(Theme.text2)
                Spacer(minLength: 8)
                if McpSigninPresentation.dismissable(card) { cross }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Rectangle().fill(Theme.border).frame(height: 1)
            ForEach(card.servers) { server in
                let row = McpSigninPresentation.row(server)
                HStack(spacing: 8) {
                    Text(row.title)
                        .scaledFont(13)
                        .foregroundStyle(row.done ? Theme.text2 : Theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let note = row.note {
                        if row.done { mark(.tick) }
                        Text(note).scaledFont(12).foregroundStyle(Theme.text2)
                    }
                    if let action = row.action {
                        button(action, server: server.name, filled: action != .cancel && server.name == primary)
                    }
                }
                .padding(.leading, 34)
                .padding(.trailing, 12)
                .padding(.vertical, 5)
            }
            if let more = McpSigninPresentation.moreLine(card) {
                Button(more) { model.openSettings(at: .mcpServers) }
                    .buttonStyle(.plain)
                    .scaledFont(12)
                    .foregroundStyle(Theme.accent)
                    .padding(.leading, 34)
                    .padding(.top, 3)
                    .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private func mark(_ mark: McpSigninPresentation.Mark) -> some View {
        Group {
            switch mark {
            case .plug:
                Image(systemName: "powerplug").font(Theme.iconFont(11, weight: .semibold)).foregroundStyle(Theme.wait)
            case .spinner:
                ProgressView().controlSize(.mini)
            case .tick:
                Image(systemName: "checkmark").font(Theme.iconFont(11, weight: .semibold)).foregroundStyle(Theme.working)
            case .warning:
                Image(systemName: "exclamationmark.triangle").font(Theme.iconFont(11, weight: .semibold)).foregroundStyle(Theme.deny)
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    private func button(_ action: McpSigninPresentation.Action, server: String, filled: Bool) -> some View {
        Button(action.label) { model.signinCard(action, server: server) }
            .buttonStyle(SettingsButtonStyle(kind: filled ? .accent : .quiet))
            .disabled(model.connection != .connected)
    }

    private var cross: some View {
        Button {
            model.dismissSigninCard(card)
        } label: {
            Image(systemName: "xmark").font(Theme.iconFont(10, weight: .semibold)).foregroundStyle(Theme.text2)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Dismiss for this session")
        .accessibilityLabel("Dismiss")
    }
}
