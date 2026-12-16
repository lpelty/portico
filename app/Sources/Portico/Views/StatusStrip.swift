import AppKit
import SwiftUI

/// What the strip under the toolbar says (v0.4, W1): the model · the
/// services, and on the right the update (and "Settings changed — restart
/// the gateway to apply" when the config changed). The chat's state word
/// and its folder are gone: the working line in the conversation says the
/// agent is working, and the Files pane shows the folder. The context is
/// on the session card only (v0.11, item 64). The gateway is one of the
/// services (its own row, from the app), not a segment of its own.
struct StatusStripPresentation: Equatable, Sendable {
    /// The model's name from `context.usage` (A1/S5's Model segment), when known.
    var modelText: String? = nil
    var services: ServicesPresentation
    /// The supervisor's one line about the gateway, for Settings.
    var gatewayText: String
    /// The model as a menu (v0.15, AN1): set only when the gateway has
    /// `models.v1` and the shown session is live; `nil` is plain text.
    var modelMenu: ModelMenuPresentation? = nil

    /// The model segment is the menu, not plain words.
    var hasModelMenu: Bool { modelMenu?.menu == true }

    static let separator = " · "

    /// The whole strip in words, for its tooltip and accessibility.
    var text: String {
        [modelText, services.label].compactMap { $0 }.joined(separator: Self.separator)
    }

    /// How much the strip says at its width (W4): full words, then short
    /// ones, then the model as its icon alone (PORT-115: it used to leave
    /// the strip). It never wraps.
    enum Fit: Int, CaseIterable, Comparable, Sendable {
        case full, compact, minimal

        static func < (a: Fit, b: Fit) -> Bool { a.rawValue < b.rawValue }
    }

    /// The strip has a model segment, at every fit (PORT-115).
    var showsModel: Bool { modelText != nil }

    /// The model segment's words at a fit: the name, the short name, none
    /// (the segment is then its icon, and the menu's chevron).
    func model(at fit: Fit) -> String? {
        switch fit {
        case .full: modelText
        case .compact: modelText.map(Self.shortModelName)
        case .minimal: nil
        }
    }

    /// The services control's words at a fit: the sentence, else `Services`.
    func servicesLabel(at fit: Fit) -> String {
        fit == .full ? services.label : ServicesPresentation.compactLabel
    }

    // MARK: fitting

    /// The strip's measures, shared by the view and `fit(width:)`.
    enum Measure {
        static let fontSize: CGFloat = 12
        static let sidePadding: CGFloat = 16
        static let spacing: CGFloat = 16
        /// Between an icon and its words.
        static let iconGap: CGFloat = 5
        /// The segments' icons, as drawn.
        static let modelIcon = Symbol(name: "cpu", size: 11)
        static let chevron = Symbol(name: "chevron.down", size: 8, weight: .semibold)
        /// The model menu's own padding either side, inside its hover fill (AN1: 3 × 7).
        static let modelMenuPadding: CGFloat = 7
        /// The widest the model's name is drawn (PORT-68): a longer one (a
        /// Bedrock ARN) is truncated in the middle, so the segment stays in
        /// the strip where a short name would.
        static let modelMaxWidth: CGFloat = 200
        static let restartIcon = Symbol(name: "arrow.clockwise", size: 10, weight: .semibold)
        static let updateIcon = Symbol(name: "arrow.down.circle", size: 11)
        static let updateIconCompact = Symbol(name: "arrow.down.circle", size: 13)
        /// The services control around its words: dot and gap, the gap
        /// before the chevron, and its own padding.
        static let servicesChrome: CGFloat = 6 + 5 + 5 + 16
        /// Room left over so a fit is not on the pixel (text drawn a hair
        /// wider than measured, a symbol's optical margins).
        static let slack: CGFloat = 20
    }

    /// An SF Symbol at the size and weight the strip draws it.
    struct Symbol: Equatable, Sendable {
        var name: String
        var size: CGFloat
        var weight: NSFont.Weight = .regular
    }

    /// How the strip's words and icons are measured; the tests give their own.
    struct Metrics {
        /// Words in the strip's font.
        var text: (String) -> CGFloat
        var symbol: (Symbol) -> CGFloat

        /// AppKit's measure of the real fonts and symbols.
        static var system: Metrics { scaled(1) }

        /// The same at a text scale (v0.15 §3): the words grow, the icons
        /// keep their size.
        static func scaled(_ scale: CGFloat) -> Metrics {
            Metrics(text: { textWidth($0, scale: scale) }, symbol: symbolWidth)
        }
    }

    /// The text's width in the strip's font, at a text scale.
    static func textWidth(_ text: String, scale: CGFloat = 1) -> CGFloat {
        let font = Theme.nsFont(Measure.fontSize, scale: scale)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The symbol's width as AppKit draws it; a guess on the generous side
    /// should the symbol be missing.
    static func symbolWidth(_ symbol: Symbol) -> CGFloat {
        let configuration = NSImage.SymbolConfiguration(pointSize: symbol.size, weight: symbol.weight)
        guard let image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        else { return ceil(symbol.size * 1.5) }
        return ceil(image.size.width)
    }

    /// The width the strip needs at a fit, the right-hand items included
    /// (`restart`: the stale-config button shows, with its words unless
    /// `restartWords` is false; `update`: the version offered).
    func width(
        at fit: Fit, restart: Bool, restartWords: Bool = true, update: String?, team: [CGFloat] = [],
        metrics: Metrics = .system
    ) -> CGFloat {
        func labelled(_ icon: Symbol, _ text: CGFloat) -> CGFloat {
            metrics.symbol(icon) + Measure.iconGap + text
        }
        var segments: [CGFloat] = []
        if let model = model(at: fit) {
            var segment = labelled(Measure.modelIcon, min(metrics.text(model), Measure.modelMaxWidth))
            if hasModelMenu {
                segment += Measure.iconGap + metrics.symbol(Measure.chevron) + 2 * Measure.modelMenuPadding
            }
            segments.append(segment)
        } else if showsModel {
            var segment = metrics.symbol(Measure.modelIcon)
            if hasModelMenu {
                segment += Measure.iconGap + metrics.symbol(Measure.chevron) + 2 * Measure.modelMenuPadding
            }
            segments.append(segment)
        }
        segments.append(Measure.servicesChrome + metrics.text(servicesLabel(at: fit)) + metrics.symbol(Measure.chevron))
        segments.append(0)  // the spacer
        if restart {
            segments.append(
                restartWords
                    ? labelled(Measure.restartIcon, metrics.text(Self.restartText)) : metrics.symbol(Measure.restartIcon))
        }
        segments += team
        if let update {
            segments.append(
                fit == .full
                    ? labelled(Measure.updateIcon, metrics.text(Self.updateText(update)))
                    : metrics.symbol(Measure.updateIconCompact))
        }
        let gaps = CGFloat(max(segments.count - 1, 0)) * Measure.spacing
        return 2 * Measure.sidePadding + segments.reduce(0, +) + gaps + Measure.slack
    }

    /// What the strip draws at a width: its fit, and whether the
    /// stale-config notice keeps its words (v0.11, item 71).
    struct Layout: Equatable, Sendable {
        var fit: Fit
        var restartWords: Bool
        /// v0.27: how much the team notices say.
        var team: TeamStripPresentation.Fit = .full
    }

    /// The fullest layout that fits `width`. The other segments shrink
    /// first; the stale-config notice keeps its words through every fit
    /// and becomes a bare icon only when even the minimal strip has no
    /// room for them (v0.11, item 71: it used to fold as soon as the strip
    /// left full, so whenever the viewer was open). A width not measured
    /// yet (the first frame) is the full strip, so it does not flash
    /// minimal first.
    ///
    /// v0.27 (ZJ3): with team notices the rest of the strip shortens first
    /// and they keep their words; then the quiet line folds to its icon,
    /// then the words shorten, then each notice is its icon. None disappears.
    func layout(
        width: CGFloat?, restart: Bool, update: String?, team: TeamStripPresentation = .none,
        metrics: Metrics = .system
    ) -> Layout {
        guard let width else { return Layout(fit: .full, restartWords: true) }
        let teamFits: [TeamStripPresentation.Fit] = team.notices.isEmpty ? [.full] : TeamStripPresentation.Fit.allCases
        for teamFit in teamFits {
            let extra = team.widths(at: teamFit, metrics: metrics)
            for fit in teamFit == .full ? Fit.allCases : [.minimal]
            where self.width(at: fit, restart: restart, update: update, team: extra, metrics: metrics) <= width {
                return Layout(fit: fit, restartWords: true, team: teamFit)
            }
        }
        return Layout(fit: .minimal, restartWords: !restart, team: teamFits.last ?? .full)
    }

    /// The fullest fit that fits `width`; `minimal` when none does.
    func fit(width: CGFloat?, restart: Bool, update: String?, metrics: Metrics = .system) -> Fit {
        layout(width: width, restart: restart, update: update, metrics: metrics).fit
    }

    // MARK: words

    /// `claude-sonnet-5-5` reads `Claude Sonnet 5.5`; a dated id drops the
    /// date; a name that is not a Claude id is shown as sent.
    static func modelDisplayName(_ id: String) -> String {
        var parts = id.split(separator: "-").map(String.init)
        guard parts.first?.lowercased() == "claude", parts.count > 1 else { return id }
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        let words = parts.prefix { Int($0) == nil }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let version = parts.drop { Int($0) == nil }.joined(separator: ".")
        return (words + (version.isEmpty ? [] : [version])).joined(separator: " ")
    }

    /// The name without its vendor: `Claude Opus 5.5` reads `Opus 5.5`.
    /// A name of one word, or whose second word is a version (`GPT 6`),
    /// stays as it is.
    static func shortModelName(_ name: String) -> String {
        let words = name.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count > 1, let second = words[1].first, !second.isNumber else { return name }
        return words.dropFirst().joined(separator: " ")
    }

    /// The stale-config notice (v0.11, item 63): it names its cause, and
    /// wears the wait colour and a restart arrow where Update available
    /// wears the accent and a download arrow.
    static let restartText = "Settings changed — restart the gateway to apply"

    static func updateText(_ version: String) -> String {
        "Update available (\(version))"
    }

    /// v0.34.2: a click on Update available asks first. The question's
    /// title, what it says will happen, and its two buttons.
    static func updateConfirmTitle(_ brand: String) -> String { "Update \(brand) now?" }
    static func updateConfirmMessage(_ brand: String) -> String {
        "Updating \(brand) closes the app and stops anything running in it, including conversations that are mid-reply. It reopens when the update is done."
    }
    static let updateConfirmYes = "Update"
    static let updateConfirmNo = "Cancel"

    static func gatewayText(_ status: GatewaySupervisor.Status) -> String {
        switch status {
        case .stopped: "gateway stopped"
        case .starting: "gateway starting"
        case .running(let port): "gateway running :\(port)"
        case .failed(let reason): "gateway failed: \(reason)"
        }
    }
}

extension AppModel {
    /// The strip for the shown chat (or the session the welcome continues)
    /// and the supervisor's view of the gateway.
    func statusStrip(gateway: GatewaySupervisor.Status) -> StatusStripPresentation {
        let menu = shownChat.map { modelMenu(for: $0) }
        return StatusStripPresentation(
            modelText: shownChat.flatMap { stripModelName(for: $0, menu: menu) },
            services: servicesPresentation(gateway: gateway),
            gatewayText: StatusStripPresentation.gatewayText(gateway),
            modelMenu: menu?.menu == true ? menu : nil)
    }

    /// The strip's model name (v0.15): a model just chosen in the menu,
    /// else the one `context.usage` named, else (before any reply, with a
    /// gateway that offers `models.v1`) the current choice's label: Default
    /// named by the model it resolves to (11-02), "Default" with no list.
    func stripModelName(for chat: Int, menu: ModelMenuPresentation?) -> String? {
        if let chosen = chosenModelName[chat] { return chosen }
        if let name = modelName(for: chat) { return StatusStripPresentation.modelDisplayName(name) }
        guard let menu, menu.hasCapability, menu.live else { return nil }
        return menu.currentLabel
    }
}

/// The one-line strip under the toolbar. It never wraps: it measures
/// itself and drops words as it narrows (W4).
struct StatusStrip: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var supervisor: GatewaySupervisor
    /// `nil` until the strip has been laid out once.
    @State private var width: CGFloat?
    @State private var servicesShown = false
    @State private var modelMenuShown = false
    @Environment(\.textScale) private var textScale

    var body: some View {
        let strip = model.statusStrip(gateway: supervisor.status)
        let team = model.teamStrip
        let layout = strip.layout(
            width: width, restart: model.configStale, update: model.offeredUpdate, team: team,
            metrics: .scaled(textScale))
        let fit = layout.fit
        let menuOnScreen = strip.showsModel && strip.modelMenu?.menu == true && model.shownChat != nil
        HStack(spacing: StatusStripPresentation.Measure.spacing) {
            if let name = strip.modelText {
                if let menu = strip.modelMenu, menu.menu, let chat = model.shownChat {
                    ModelMenuControl(
                        menu: menu, chat: chat, label: strip.model(at: fit), name: name, shown: $modelMenuShown)
                } else {
                    segment(StatusStripPresentation.Measure.modelIcon, strip.model(at: fit), help: name)
                }
            }
            ServicesControl(services: strip.services, label: strip.servicesLabel(at: fit), shown: $servicesShown)
            Spacer(minLength: 0)
            if let notice = model.editNotice {
                Button {
                    model.showEditedFile(path: notice.path, chat: notice.chat)
                } label: {
                    Text(notice.text)
                        .scaledFont(12)
                        .foregroundStyle(Theme.deny)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .tip("Open \(notice.name); your edits are kept")
            }
            if model.configStale {
                restartButton(compact: !layout.restartWords)
            }
            ForEach(team.notices) { notice in
                TeamNoticeView(notice: notice, fit: layout.team) { model.teamAct(notice.kind) }
            }
            if let version = model.offeredUpdate {
                updateButton(version, compact: fit != .full)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, StatusStripPresentation.Measure.sidePadding)
        .frame(height: Theme.statusStripHeight)
        .frame(maxWidth: .infinity)
        .background(Theme.panel)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Status: \(strip.text)")
        .updateAlert(model)
        // `/model` (v0.26.7): open the menu; with no menu on screen (the
        // model is plain words), the choices as one line instead.
        .onChange(of: model.modelMenuRequests) {
            if menuOnScreen {
                modelMenuShown = true
            } else if let chat = model.shownChat {
                model.listModels(chat: chat)
            }
        }
    }

    /// The model as plain words; `text` nil is the icon alone (PORT-115).
    private func segment(_ icon: StatusStripPresentation.Symbol, _ text: String?, help: String) -> some View {
        HStack(spacing: StatusStripPresentation.Measure.iconGap) {
            Image(systemName: icon.name)
                .font(Theme.iconFont(icon.size))
            if let text { ModelNameText(name: text) }
        }
        .foregroundStyle(Theme.text2)
        .fixedSize()
        .tip(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Model: \(help)")
    }

    private func restartButton(compact: Bool) -> some View {
        Button {
            // Asks first while a turn runs (v0.8 decision 3).
            model.request(.restart)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: StatusStripPresentation.Measure.restartIcon.name)
                    .font(Theme.iconFont(StatusStripPresentation.Measure.restartIcon.size, weight: .semibold))
                if !compact {
                    Text(model.restarting ? "Restarting…" : StatusStripPresentation.restartText)
                        .scaledFont(12)
                }
            }
            .foregroundStyle(Theme.wait)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .disabled(model.restarting)
        .tip("The settings file changed after the gateway started. Restart the gateway to use them.")
        .accessibilityLabel(StatusStripPresentation.restartText)
    }

    private func updateButton(_ version: String, compact: Bool) -> some View {
        Button {
            model.updateAlert = .offer
        } label: {
            HStack(spacing: 5) {
                let icon = compact ? StatusStripPresentation.Measure.updateIconCompact : StatusStripPresentation.Measure.updateIcon
                Image(systemName: icon.name)
                    .font(Theme.iconFont(icon.size))
                if !compact {
                    Text(StatusStripPresentation.updateText(version))
                        .scaledFont(12)
                }
            }
            .foregroundStyle(model.brand.accent ?? Theme.accent)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .tip("\(StatusStripPresentation.updateText(version)). Install it: \(model.brand.name) closes, updates, and opens again")
        .accessibilityLabel(StatusStripPresentation.updateText(version))
    }
}

/// The model's name in the strip (PORT-68): its own width, or, when it
/// measures wider than `modelMaxWidth`, exactly that width with the middle
/// cut. The width is given outright, so the text is truncated whatever its
/// container proposes.
struct ModelNameText: View {
    let name: String
    @Environment(\.textScale) private var textScale

    /// The name measures wider than the cap at this text scale.
    static func truncates(_ name: String, scale: CGFloat = 1) -> Bool {
        StatusStripPresentation.textWidth(name, scale: scale) > StatusStripPresentation.Measure.modelMaxWidth
    }

    var body: some View {
        Text(name)
            .scaledFont(StatusStripPresentation.Measure.fontSize)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(width: Self.truncates(name, scale: textScale) ? StatusStripPresentation.Measure.modelMaxWidth : nil)
    }
}

/// What the strip's model menu shows (v0.15, AN1): the engine's models
/// with a check on the current one, dimmed while a reply runs, and plain
/// text (no menu) before any list has come (11-02), for a past session, or
/// for a gateway without `models.v1`.
struct ModelMenuPresentation: Equatable, Sendable {
    var choices: [ModelChoice]
    /// The current choice's `value`; `nil` is the deployment's default.
    var current: String?
    /// A reply is running or a send waits for its answer.
    var busy: Bool
    /// The session is not an ended one open read-only.
    var live: Bool
    /// The gateway's `hello` lists `models.v1`.
    var hasCapability: Bool
    /// The socket is up: a choice made now would go nowhere.
    var connected: Bool = true

    static let busyHelp = "Change the model after this reply"
    static let disconnectedHelp = "Not connected"
    static let footer = "Applies to this session and new ones."
    /// The label when nothing names a model at all.
    static let defaultLabel = "Default"

    /// The model is a menu, not plain words: a live session, a gateway
    /// with `models.v1`, and a list to choose from.
    var menu: Bool { hasCapability && live && !choices.isEmpty }
    /// The menu opens; dimmed while a reply runs.
    var enabled: Bool { menu && !busy && connected }
    /// The dimmed menu's tooltip: why it is dimmed.
    var help: String? {
        guard menu else { return nil }
        if !connected { return Self.disconnectedHelp }
        return busy ? Self.busyHelp : nil
    }
    func checked(_ value: String) -> Bool {
        (current ?? Models.defaultValue) == value
    }

    /// The name of the model Default resolves to (11-02): the first other
    /// choice running the same model (`resolvedModel`), else Default's
    /// model id raw; `nil` when the list does not say.
    var defaultModelName: String? {
        Self.defaultModelName(in: choices)
    }

    static func defaultModelName(in choices: [ModelChoice]) -> String? {
        guard let resolved = choices.first(where: { $0.value == Models.defaultValue })?.resolvedModel,
              !resolved.isEmpty
        else { return nil }
        let same = choices.first { $0.value != Models.defaultValue && $0.resolvedModel == resolved }
        return same.map { shortChoiceName($0.displayName) } ?? resolved
    }

    /// The current choice as the strip names it before a reply does.
    var currentLabel: String {
        Self.label(for: current, in: choices)
    }

    /// `value`'s label in `choices`: Default (`nil` or `"default"`) is the
    /// model it resolves to when the list says, else the choice's short
    /// name; a value the list lacks is itself; "Default" when nothing names it.
    static func label(for value: String?, in choices: [ModelChoice]) -> String {
        let wanted = value ?? Models.defaultValue
        if wanted == Models.defaultValue, let name = defaultModelName(in: choices) { return name }
        if let choice = choices.first(where: { $0.value == wanted }) { return shortChoiceName(choice.displayName) }
        return wanted == Models.defaultValue ? defaultLabel : wanted
    }

    /// A row's secondary text: its description; Default's leads with the
    /// model it resolves to, unless the description already names it.
    func secondaryText(for choice: ModelChoice) -> String {
        guard choice.value == Models.defaultValue, let name = defaultModelName else { return choice.description }
        if choice.description.isEmpty { return name }
        if choice.description.localizedCaseInsensitiveContains(name) { return choice.description }
        return "\(name) · \(choice.description)"
    }

    /// A choice's name for the strip: without a trailing parenthetical
    /// ("Default (recommended)" reads "Default").
    static func shortChoiceName(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return name }
        let trimmed = name[..<open].trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? name : trimmed
    }
}

/// The strip's model as a menu (v0.15, AN1): the chip and name, a chevron
/// in the third text colour, the hover fill; a click opens the list.
struct ModelMenuControl: View {
    let menu: ModelMenuPresentation
    let chat: Int
    /// The words drawn; nil at the strip's narrowest fit, where the control
    /// is its icon and chevron (PORT-115).
    let label: String?
    /// The full model name: the tooltip when the menu is not dimmed, and
    /// what accessibility reads at every fit.
    let name: String
    @Binding var shown: Bool
    @EnvironmentObject private var model: AppModel

    private typealias Measure = StatusStripPresentation.Measure

    /// The tooltip: the model's full name, or why the menu is dimmed. As
    /// icon and chevron alone (`named` false) nothing on screen names the
    /// model, so a dimmed menu's reason follows the name and never
    /// replaces it (PORT-115).
    static func tooltip(name: String, help: String?, named: Bool) -> String {
        guard let help else { return name }
        return named ? help : "\(name) · \(help)"
    }

    var body: some View {
        // The tooltip sits on a wrapper: a disabled button's own may not show,
        // and the dimmed menu's tooltip is the reason it is dimmed.
        HStack(spacing: 0) {
            Button {
                shown.toggle()
            } label: {
                HStack(spacing: Measure.iconGap) {
                    Image(systemName: Measure.modelIcon.name)
                        .font(Theme.iconFont(Measure.modelIcon.size))
                    if let label { ModelNameText(name: label) }
                    Image(systemName: shown ? "chevron.up" : Measure.chevron.name)
                        .font(Theme.iconFont(Measure.chevron.size, weight: .semibold))
                        .foregroundStyle(Theme.text3)
                }
                .foregroundStyle(Theme.text2)
                .fixedSize()
                .padding(.horizontal, Measure.modelMenuPadding)
                .padding(.vertical, 3)
                .background(shown ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverButtonStyle(shape: AnyShape(RoundedRectangle(cornerRadius: 6, style: .continuous))))
            .disabled(!menu.enabled)
            .opacity(menu.enabled ? 1 : 0.5)
        }
        .tip(Self.tooltip(name: name, help: menu.help, named: label != nil), keepsOwnHint: true)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Model: \(name)")
        .accessibilityHint(menu.help ?? "Choose the model")
        .onChange(of: menu.enabled) { _, enabled in
            if !enabled { shown = false }
        }
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            ModelMenu(chat: chat, closeMenu: { shown = false })
                .lineLimit(nil)
                .environmentObject(model)
                .popoverSurface()
        }
    }
}

/// The model menu (AN1): each choice's name over its description, a check
/// in the accent on the current one, and the footer saying where it
/// applies. Reads the model itself so a new `models` frame shows while open.
struct ModelMenu: View {
    let chat: Int
    var closeMenu: () -> Void = {}
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let menu = model.modelMenu(for: chat)
        VStack(alignment: .leading, spacing: 1) {
            ForEach(menu.choices) { choice in
                ModelChoiceRow(
                    choice: choice, secondary: menu.secondaryText(for: choice), checked: menu.checked(choice.value),
                    accent: model.brand.accent ?? Theme.accent
                ) {
                    model.setModel(choice.value, chat: chat)
                    closeMenu()
                }
                .disabled(!menu.enabled)
            }
            Text(ModelMenuPresentation.footer)
                .scaledFont(11)
                .foregroundStyle(Theme.text2)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Under the names: past the row's padding, check and gap.
                .padding(EdgeInsets(top: 8, leading: 10 + 14 + 9, bottom: 4, trailing: 10))
                .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 1) }
        }
        .padding(6)
        .frame(width: 330)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One choice in the model menu: the check's place, the name (medium when
/// current), the description in the third text colour.
struct ModelChoiceRow: View {
    let choice: ModelChoice
    /// The line under the name: the description (Default's names its model).
    let secondary: String
    let checked: Bool
    let accent: Color
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "checkmark")
                    .font(Theme.iconFont(11, weight: .semibold))
                    .foregroundStyle(accent)
                    .opacity(checked ? 1 : 0)
                    .frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.displayName)
                        .scaledFont(13, weight: checked ? .medium : .regular)
                        .foregroundStyle(Theme.text)
                    if !secondary.isEmpty {
                        Text(secondary)
                            .scaledFont(11)
                            .foregroundStyle(Theme.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                hovering && isEnabled ? Theme.selected : .clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

/// The strip's services control (W3): a dot and the services sentence
/// (or "Services") with a chevron; a click opens the menu.
struct ServicesControl: View {
    let services: ServicesPresentation
    let label: String
    @Binding var shown: Bool
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var supervisor: GatewaySupervisor

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(ServiceColors.tone(services.tone))
                    .frame(width: 6, height: 6)
                Text(label)
                    .scaledFont(12)
                    .foregroundStyle(services.tone == .down ? Theme.wait : Theme.text2)
                Image(systemName: shown ? "chevron.up" : StatusStripPresentation.Measure.chevron.name)
                    .font(Theme.iconFont(StatusStripPresentation.Measure.chevron.size, weight: .semibold))
                    .foregroundStyle(Theme.text3)
            }
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(shown ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .tip(services.label)
        .accessibilityLabel("Services: \(services.label)")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            // A popover is its own window: hand it what the menu reads.
            // The strip is one line (`.lineLimit(1)` above), and that
            // reaches into the popover: undo it so details wrap.
            // A question the menu asks closes it: the sheet is the window's.
            ServicesMenu(closeMenu: { shown = false })
                .lineLimit(nil)
                .environmentObject(model)
                .environmentObject(supervisor)
                .popoverSurface()
        }
    }
}

/// The services colours: green up, amber for the strip's "down", grey
/// while checking; a down row's own dot is red.
enum ServiceColors {
    static func tone(_ tone: ServicesPresentation.Tone) -> Color {
        switch tone {
        case .up: Theme.working
        case .down: Theme.wait
        case .checking: Theme.idle
        }
    }

    static func row(_ state: ServiceState) -> Color {
        switch state {
        case .up: Theme.working
        case .down: Theme.deny
        case .stuck: Theme.wait
        case .checking: Theme.idle
        }
    }
}

/// The services menu (W3; v0.11, item 60, AG3): one line per service,
/// its dot carrying the state, and a second line only when it says
/// something (the gateway's port, a check's detail, an error in red). One
/// Restart all at the foot. The Gateway row shows Stop and Restart on hover (v0.12);
/// a row's own Restart, and the gateway's Stop or Start, are also on its context menu. Reads the
/// model itself so it stays current while open.
struct ServicesMenu: View {
    /// Closes the popover, so a confirmation sheet is not hidden behind it.
    var closeMenu: () -> Void = {}
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var supervisor: GatewaySupervisor

    var body: some View {
        let services = model.servicesPresentation(gateway: supervisor.status)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(services.rows) { row in
                ServiceRowView(row: row, closeMenu: closeMenu)
            }
            Rectangle().fill(Theme.border).frame(height: 1)
                .padding(.top, 4)
            RestartAllRow(closeMenu: closeMenu)
                .padding(EdgeInsets(top: 6, leading: 8, bottom: 4, trailing: 8))
            if model.offersUpdateCheck {
                UpdateCheckRow()
                    .padding(EdgeInsets(top: 0, leading: 8, bottom: 4, trailing: 8))
            }
        }
        // The question is the window's: the menu must not cover it.
        .onChange(of: model.updateAlert) { _, alert in if alert != nil { closeMenu() } }
        .onDisappear { model.servicesMenuClosed() }
        .padding(8)
        .frame(width: 420)
        // A popover takes its content's ideal size; without this the
        // wrapped lines above are measured as one line and cut short.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Check for updates, under Restart all and quieter than it (v0.35.2). The
/// answer takes the button's place until the menu closes; an update found
/// asks in the window instead.
struct UpdateCheckRow: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            switch model.updateCheck {
            case .upToDate?:
                Text(UpdateCheckPresentation.upToDate(model.brand.name))
                    .scaledFont(12)
                    .foregroundStyle(Theme.text2)
                    .padding(.vertical, 3)
            case .failed(let reason)?:
                VStack(spacing: 2) {
                    button
                    Text("\(UpdateCheckPresentation.failedTitle). \(UpdateCheckPresentation.reason(reason))")
                        .scaledFont(12)
                        .foregroundStyle(Theme.deny)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            default:
                button
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var button: some View {
        Button {
            model.checkForUpdate(from: .services)
        } label: {
            HStack(spacing: 6) {
                if model.checkingForUpdate { ProgressView().controlSize(.mini) }
                Text(model.checkingForUpdate ? UpdateCheckPresentation.checking : UpdateCheckPresentation.buttonTitle)
                    .scaledFont(12)
                    .foregroundStyle(Theme.text2)
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .disabled(model.checkingForUpdate || model.connection != .connected)
    }
}

extension View {
    /// The window's words about updates: the question before one is installed
    /// (v0.34.2), and the answers to a check from the menu bar (v0.35.2).
    func updateAlert(_ model: AppModel) -> some View {
        let brand = model.brand.name
        let title = switch model.updateAlert {
        case .upToDate?: UpdateCheckPresentation.upToDate(brand)
        case .failed?: UpdateCheckPresentation.failedTitle
        case .offer?, nil: StatusStripPresentation.updateConfirmTitle(brand)
        }
        return alert(
            title,
            isPresented: Binding(get: { model.updateAlert != nil }, set: { if !$0 { model.updateAlert = nil } }),
            presenting: model.updateAlert
        ) { shown in
            if shown == .offer {
                // Nothing quits until the person says so; Cancel leaves the notice as it was.
                Button(StatusStripPresentation.updateConfirmYes) { Updater.relaunchForUpdate() }
                    .keyboardShortcut(.defaultAction)
                Button(StatusStripPresentation.updateConfirmNo, role: .cancel) {}
            } else {
                Button("OK") {}
                    .keyboardShortcut(.defaultAction)
            }
        } message: { shown in
            switch shown {
            case .offer: Text(StatusStripPresentation.updateConfirmMessage(brand))
            case .failed(let reason): Text(UpdateCheckPresentation.reason(reason))
            case .upToDate: EmptyView()
            }
        }
        // Asked from the menu bar with Settings in front, or this window in the Dock: the answer is here.
        .onChange(of: model.updateAlert) { _, shown in
            guard shown != nil else { return }
            let window = NSApp.windows.first {
                $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized)
                    && $0.identifier?.rawValue.contains("Settings") != true
            }
            if window?.isMiniaturized == true { window?.deminiaturize(nil) }
            window?.makeKeyAndOrderFront(nil)
        }
    }
}

/// One service in the menu: dot, name, and the second line when there is
/// one (`ServiceRow.menuDetail`), red when it is an error. A restart the
/// row asked for spins at its end; when it fails, the gateway's reason
/// shows under the row in red until the next try (v0.8). The context menu
/// has the row's Restart (a deployment service with a restart command) or
/// the gateway's Stop or Start and Restart, as Settings › Gateway (v0.8
/// decision 3).
struct ServiceRowView: View {
    let row: ServiceRow
    var closeMenu: () -> Void = {}
    @EnvironmentObject private var model: AppModel
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Circle()
                .fill(ServiceColors.row(row.state))
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .scaledFont(13)
                    .foregroundStyle(Theme.text)
                // The whole line, wrapped: a down service's reason is the
                // part worth reading, so it is never cut short (v0.5).
                if let detail = row.menuDetail {
                    line(detail, error: row.menuDetailIsError)
                }
                if let reason = restartError {
                    line(reason, error: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if row.view != nil {
                // v0.26.6: the service's own page, in the viewer; in every state.
                RowActionButton(title: "View", systemImage: "eye", help: "Show \(row.name) in the viewer") {
                    if model.viewService(row) { closeMenu() }
                }
                .disabled(!model.canViewService)
            }
            if restarting {
                ProgressView().controlSize(.small)
                    .tip("Restarting \(row.name)…")
            } else if ServicesPresentation.rowActions(row).contains(.restart) {
                // v0.17: a down or stuck service's Restart is on its row, always visible.
                RowActionButton(title: "Restart", systemImage: "arrow.clockwise", help: "Restart \(row.name)") {
                    model.restartService(row.id)
                }
                .disabled(!model.canRestart(service: row.id))
            } else if hovering {
                // v0.12, item 1: the Gateway row's Stop and Restart, visible on hover,
                // drawn as the app's other small row actions (Copy under a reply).
                HStack(spacing: 2) {
                    ForEach(ServicesPresentation.hoverControls(row), id: \.title) { control in
                        RowActionButton(title: control.title, systemImage: control.systemImage, help: Self.help(control)) {
                            press(control)
                        }
                        .disabled(!ServicesPresentation.gatewayControlEnabled(control, gateway: row, restarting: model.restarting))
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        // The whole row, padding included, is the hover target (v0.14 test
        // fix): before the padding and the shape, only the drawn dot and
        // words counted, a thin strip the pointer had to find.
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { actions }
        .accessibilityElement(children: .combine)
    }

    private func line(_ text: String, error: Bool) -> some View {
        Text(text)
            .scaledFont(12)
            .foregroundStyle(error ? Theme.deny : Theme.text2)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var restartError: String? {
        row.isGateway ? nil : model.restartError(service: row.id)
    }

    private var restarting: Bool {
        row.isGateway ? model.restarting : model.isRestarting(service: row.id)
    }

    @ViewBuilder
    private var actions: some View {
        if row.isGateway {
            ForEach(ServicesPresentation.gatewayControls(row), id: \.title) { control in
                Button("\(control.title) gateway") { press(control) }
                    .disabled(!ServicesPresentation.gatewayControlEnabled(control, gateway: row, restarting: model.restarting))
            }
        } else {
            if row.view != nil {
                Button("View \(row.name)") { if model.viewService(row) { closeMenu() } }
                    .disabled(!model.canViewService)
            }
            if ServicesPresentation.rowActions(row).contains(.restart) {
                Button("Restart \(row.name)") { model.restartService(row.id) }
                    .disabled(!model.canRestart(service: row.id))
            }
        }
    }

    private func press(_ control: GatewayControl) {
        switch control {
        case .start: model.startGateway()
        case .stop: if model.request(.stop) { closeMenu() }
        case .restart: if model.request(.restart) { closeMenu() }
        }
    }

    static func help(_ control: GatewayControl) -> String {
        switch control {
        case .start: "Start the gateway"
        case .stop: "Stop the gateway: running turns are interrupted"
        case .restart: "Stop the gateway and start it again, reading the config afresh"
        }
    }
}

/// The menu's one restart control, full width at its foot (v0.11, item
/// 60): the deployment's restart command for all its services when it has
/// one (asks first, sends `services.restart_all`, spins until a fresh
/// `services.status`), else a restart of the gateway (asks while a turn
/// runs). The gateway's reason shows under it in red when it fails.
struct RestartAllRow: View {
    var closeMenu: () -> Void = {}
    @EnvironmentObject private var model: AppModel

    private var action: GatewayAction {
        ServicesPresentation.restartAllAction(offersRestartAll: model.offersRestartAll)
    }

    private var busy: Bool {
        action == .restartAll ? model.restartingAll != nil : model.restarting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if model.request(action) { closeMenu() }
            } label: {
                HStack(spacing: 6) {
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.counterclockwise")
                            .font(Theme.iconFont(11, weight: .medium))
                            .foregroundStyle(Theme.text2)
                    }
                    Text(busy ? "Restarting…" : ServicesPresentation.restartAllTitle)
                        .scaledFont(12.5)
                        .foregroundStyle(Theme.text)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .padding(.horizontal, 10)
                .background(Theme.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.border, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover)
            .disabled(busy || (action == .restartAll && model.connection != .connected))
            .tip(action == .restartAll
                ? "Run the deployment's restart command for all its services"
                : ServiceRowView.help(.restart))
            if let reason = model.restartAllError {
                // As a down row's reason: the whole of it, wrapped, red.
                Text(reason)
                    .scaledFont(12)
                    .foregroundStyle(Theme.deny)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
