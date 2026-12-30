import SwiftUI

/// The window as the A1 frame lays it out (`design/portico.pen`,
/// "A1 · Classic three-column"): a sidebar of chats and files on the left
/// (260 until dragged), the conversation in the middle under a 52-high
/// toolbar and a 30-high status strip, and the viewer on the right (440
/// for documents, 640 for web pages, until dragged; `ColumnWidths`). The
/// toolbar's two end buttons collapse the side columns; the sidebar's top band is
/// where the traffic lights sit, so the window has no title bar of its own.
struct MainWindow: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: Settings
    /// `/mcp` and `/plugin` bring Settings forward at their tab (v0.18).
    @Environment(\.openSettings) private var openSettings
    /// The width a column had when its divider drag began.
    @State private var dragStart: CGFloat?
    /// v0.33 (PORT-109): which of the narrow bar's callouts is open.
    @StateObject private var callouts: SidebarBarCallouts

    /// `callouts`: a test's own, so it can open one without a pointer.
    init(callouts: @autoclosure @escaping () -> SidebarBarCallouts = SidebarBarCallouts()) {
        _callouts = StateObject(wrappedValue: callouts())
    }
    /// v0.28: the viewer divider's grip is centred on its line, as the
    /// sidebar's is. It is an AppKit view over the window (`DividerGrip`),
    /// so the web view no longer takes the half over it (v0.14 kept the
    /// whole grip on the conversation side for that reason).
    static let viewerDividerGripSide: ColumnDivider.GripSide = .centred
    /// v0.31.1 (PORT-104): the viewer divider's grip is 24 points wide
    /// (the sidebar divider's stays 14: wider, it would lie over the ends
    /// of the sidebar's rows and its scroll bar).
    static let viewerGrip: CGFloat = 24

    /// Where the viewer divider's grip starts, from the window's left edge:
    /// the line is the point before the viewer column.
    static func viewerGripLeading(window: CGFloat, viewer: CGFloat) -> CGFloat {
        window - viewer - 1 + ColumnDivider.gripSpan(viewerDividerGripSide, grip: viewerGrip).lowerBound
    }

    /// How far the conversation's scrollers keep from its right edge: the
    /// viewer grip's reach while the viewer is shown, else nothing (fix I-1).
    static func scrollerClearance(viewerShown: Bool) -> CGFloat {
        viewerShown ? ColumnDivider.overhang(viewerDividerGripSide, grip: viewerGrip) : 0
    }

    var body: some View {
        GeometryReader { geometry in
            let widths = columnWidths(window: geometry.size.width)
            HStack(spacing: 0) {
                if let sidebar = widths.sidebar {
                    SidebarColumn()
                        .frame(width: sidebar)
                        .transition(.move(edge: .leading))
                    ColumnDivider(
                        onDrag: { dx in
                            let start = dragStart ?? sidebar
                            dragStart = start
                            settings.sidebarWidth = ColumnWidths.clampSidebar(start + dx)
                        },
                        onEnd: { dragStart = nil },
                        onReset: { settings.sidebarWidth = ColumnWidths.sidebarDefault })
                }
                MainColumn()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.viewerGripClearance, Self.scrollerClearance(viewerShown: widths.viewer != nil))
                // The shown chat's viewer: the conversation's, or (Y1) the
                // live session's beside the welcome that continues it.
                if let viewer = widths.viewer {
                    // The line alone: its grip is the overlay below.
                    ColumnDivider(grips: false, onDrag: { _ in }, onEnd: {}, onReset: {})
                    ViewerColumn(chat: model.shownChat)
                        .frame(width: viewer)
                        // v0.11 (67): the panel eases in, fading as it slides,
                        // rather than appearing all at once.
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .leading) {
                // A callout that lies over the grip (focus) takes its place: no grip under it to press or to set the cursor.
                if let viewer = widths.viewer,
                   !SidebarBarPresentation.calloutCovers(
                    callouts.open, gripLeading: Self.viewerGripLeading(window: geometry.size.width, viewer: viewer)) {
                    DividerGrip(
                        onDrag: { dx in
                            let start = dragStart ?? viewer
                            dragStart = start
                            // In focus the drag moves focus's own split; the widths to come back to stay as they were.
                            guard !focused else {
                                settings.focusConversationWidth = ColumnWidths.focusConversation(
                                    viewer: start - dx, window: geometry.size.width - barWidth)
                                return
                            }
                            settings.setViewerWidth(
                                ColumnWidths.clampViewer(start - dx, sidebar: widths.sidebar ?? barWidth, window: geometry.size.width),
                                for: viewerFit)
                        },
                        onEnd: { dragStart = nil },
                        onReset: {
                            guard !focused else {
                                settings.focusConversationWidth = nil
                                return
                            }
                            settings.setViewerWidth(ColumnWidths.viewerDefault(for: viewerFit), for: viewerFit)
                        })
                        .frame(width: Self.viewerGrip)
                        .padding(.leading, Self.viewerGripLeading(window: geometry.size.width, viewer: viewer))
                }
            }
            // The bar's callouts lie over everything beside the bar: the
            // conversation and, where that is narrow (focus), the viewer
            // and its divider's grip. Drawn last, from under the toolbar.
            .overlayPreferenceValue(SidebarBarCalloutAnchors.self) { anchors in
                SidebarBarCalloutLayer(anchors: anchors)
                    .padding(.top, Theme.toolbarHeight + 1)
            }
        }
        .background(Theme.window)
        .environmentObject(callouts)
        // A callout closes when something in it is chosen (a session, a
        // file), and when what it sits beside goes or changes (spec 20).
        .onChange(of: model.sidebarVisible) { callouts.close() }
        .onChange(of: model.shownChat) { callouts.close() }
        .onChange(of: model.localShows) { callouts.close() }
        .onChange(of: model.quickOpenShown) { callouts.close() }
        .onChange(of: model.documentMode) { callouts.close() }
        // PORT-167: the press trace says each change of the columns, and which callout is open.
        .onChange(of: layoutTrace, initial: true) { _, now in
            InputTrace.noteLayout(sidebar: now.sidebar, viewer: now.viewer, focused: now.focused, fit: now.fit)
        }
        .onChange(of: callouts.open) { _, open in
            InputTrace.callout = switch open {
            case .history: "history"
            case .files: "files"
            case nil: "none"
            }
        }
        // Escape that nothing else used closes the open callout (spec 20).
        .onExitCommand { callouts.close() }
        .environment(\.unusedEscape) { [callouts] in
            guard callouts.open != nil else { return false }
            // The composer's key handler runs inside a view update: close after it.
            DispatchQueue.main.async { callouts.close() }
            return true
        }
        .askToLogDialog(model)
        .teamShareDialog(model)
        .newSpaceSheet(model)
        .gatewayConfirmDialog(model, place: .window)
        .onChange(of: model.settingsOpenRequests) { openSettings() }
        .overlay {
            if model.quickOpenShown, let chat = model.filesChat {
                QuickOpenView(chat: chat)
            }
        }
        // No title bar: the columns run to the top edge, and the sidebar's
        // first band is where the traffic lights sit.
        .ignoresSafeArea(.container, edges: .top)
        .animation(.easeInOut(duration: 0.18), value: model.sidebarShown)
        .animation(.easeOut(duration: 0.22), value: viewerShown)
        .animation(.easeInOut(duration: 0.18), value: focused)
        // A prototype after a document: the viewer moves to the width
        // remembered for that fit (not while a divider is being dragged).
        .animation(dragStart == nil ? .easeInOut(duration: 0.18) : nil, value: viewerFit)
        .frame(minWidth: Theme.minimumWindowSize.width, minHeight: Theme.minimumWindowSize.height)
    }

    private var viewerShown: Bool {
        model.viewerColumnShown
    }

    /// The viewer's fit: a space's (700 where the window allows), else the
    /// current artifact's, reading when nothing is shown.
    private var viewerFit: ColumnWidths.Fit {
        if model.windowPageOpen { return .space }
        return ColumnWidths.Fit(media: model.shownChat.flatMap { model.current[$0]?.media })
    }

    /// Focus (V3) is on for the chat shown and its viewer is up.
    private var focused: Bool { model.layoutFocused }

    /// The columns as the press trace notes them (PORT-167); the trace adds the screen.
    private var layoutTrace: InputTrace.Layout {
        InputTrace.Layout(sidebar: model.sidebarShown, viewer: viewerShown, focused: focused, fit: viewerFit.rawValue, screen: "")
    }

    /// The narrow bar's width while it is drawn: the conversation's
    /// minimum is kept beside it, as beside the sidebar.
    private var barWidth: CGFloat { model.sidebarBarShown ? SidebarBarPresentation.width + 1 : 0 }

    /// The remembered widths of the columns that are shown, fitted to the
    /// window; in focus, no sidebar and the viewer's focus width.
    private func columnWidths(window: CGFloat) -> (sidebar: CGFloat?, viewer: CGFloat?) {
        // In focus the bar stands beside the conversation, which keeps its own width.
        if focused {
            return (nil, ColumnWidths.focusViewer(window: window - barWidth, conversation: settings.focusConversationWidth))
        }
        return ColumnWidths.fit(
            sidebar: model.sidebarShown ? settings.sidebarWidth : nil,
            viewer: viewerShown ? settings.viewerWidth(for: viewerFit) : nil,
            window: window - barWidth)
    }
}

extension AppModel {
    /// The chat whose files the sidebar, quick open and the document view
    /// use: the one shown, else (single presentation) the live session.
    var filesChat: Int? {
        guard hello?.capabilities.contains("files") == true else { return nil }
        return selected ?? liveSession?.chat
    }
}

/// The left column: a band for the traffic lights, then the chat list and
/// (when the gateway offers files) the files pane for the selected chat.
struct SidebarColumn: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: Theme.sidebarBandHeight)
                .standsInForTitleBar()
            SidebarContent()
        }
        .background(Theme.sidebar)
    }
}

/// The sidebar below the traffic lights' band.
struct SidebarContent: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.isSinglePresentation {
                // S1: the session card and the History row, then the files.
                SessionSidebar()
                if let chat = model.filesChat {
                    FilesView(chat: chat)
                        .id(chat)
                        .frame(maxHeight: .infinity)
                } else {
                    Spacer(minLength: 0)
                }
            } else if let chat = model.selected, model.hello?.capabilities.contains("files") == true {
                VSplitView {
                    ChatListView()
                        .frame(minHeight: 120)
                    FilesView(chat: chat)
                        .id(chat)
                        .frame(minHeight: 120)
                }
            } else {
                ChatListView()
            }
            // Pinned below whatever scrolls above it (v0.9 decision 6, AE1).
            SidebarFooter()
        }
    }
}

/// The middle column: the toolbar, the status strip, the conversation.
struct MainColumn: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            MainToolbar()
            Rectangle().fill(Theme.borderSubtle).frame(height: 1)
            // v0.33 (PORT-109): a closed sidebar leaves its bar here, under
            // the toolbar; `MainWindow` draws its callouts over the window.
            HStack(spacing: 0) {
                if model.sidebarBarShown {
                    SidebarBar()
                    Rectangle().fill(Theme.border).frame(width: 1)
                }
                VStack(spacing: 0) {
                    StatusStrip()
                    Rectangle().fill(Theme.borderSubtle).frame(height: 1)
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Theme.window)
    }

    @ViewBuilder
    private var content: some View {
        if model.documentMode, let chat = model.filesChat {
            DocumentView(chat: chat)
        } else {
            // Decided from state before drawing (v0.6): never a welcome
            // that then jumps to a conversation.
            switch model.mainScreen {
            case .conversation(let chat):
                ConversationView(chat: chat)
                    .id(chat)
            case .start, .continuing:
                StartView()
            case .waiting:
                Color.clear
            }
        }
    }
}

/// The 52-high bar over the conversation: collapse the sidebar, the brand
/// (icon and name), the spaces switcher (when there are spaces), and
/// collapse the viewer. The chat's title is not here: the session card
/// names the session. The whole bar stands in for the title bar, since
/// there is none: it drags the window, and a double-click zooms it (v0.31).
struct MainToolbar: View {
    @EnvironmentObject private var model: AppModel
    /// The header image follows the window's appearance (v0.26.7).
    @Environment(\.colorScheme) private var colorScheme

    private var items: [ToolbarLayout.Item] {
        ToolbarLayout.items(
            showSwitcher: ToolbarLayout.showsSwitcher,
            showViewerToggle: model.shownChat != nil && !model.documentMode)
    }

    var body: some View {
        let items = items
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element) { index, item in
                view(for: item)
                    .padding(.trailing, ToolbarLayout.gap(after: item, next: items.indices.contains(index + 1) ? items[index + 1] : nil))
                    // On the padded item: a priority set inside the padding is not the row's to read.
                    .layoutPriority(ToolbarLayout.priority(of: item))
            }
        }
        .padding(.leading, model.sidebarShown ? 16 : Theme.trafficLightsInset)
        .padding(.trailing, 16)
        .frame(height: Theme.toolbarHeight)
        .frame(maxWidth: .infinity)
        .standsInForTitleBar()
    }

    @ViewBuilder
    private func view(for item: ToolbarLayout.Item) -> some View {
        switch item {
        case .sidebarToggle:
            PanelToggle(
                shown: model.sidebarShown, side: .leading,
                help: model.sidebarVisible ? "Hide the sidebar" : "Show the sidebar"
            ) { model.toggleSidebar() }
            .disabled(model.awaitingFirstSession)
        case .brand:
            HStack(spacing: 8) {
                if let header = model.brand.headerImage(light: colorScheme == .light) {
                    HeaderImage(image: header, label: model.brand.name)
                } else {
                    BrandMark(brand: model.brand)
                    Text(model.brand.name)
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            // The brand is not a control: a press or a double-click on it
            // goes through to the title bar's stand-in behind (v0.31).
            .allowsHitTesting(false)
        case .switcher:
            SpaceSwitcher()
        case .spacer:
            Spacer(minLength: 0)
        case .viewerToggle:
            if let chat = model.shownChat {
                let shown = model.isViewerShown(for: chat)
                PanelToggle(shown: shown, side: .trailing, help: shown ? "Hide the viewer" : "Show the viewer") {
                    model.setViewer(visible: !shown, for: chat)
                }
            }
        }
    }
}

/// The brand's icon from `hello` (rounded when it is a flat square, v0.7
/// decision 5), or a 20-point rounded square in the accent when the
/// gateway sent none (the frame's placeholder).
struct BrandMark: View {
    let brand: BrandPresentation

    var body: some View {
        if let icon = brand.icon {
            BrandIcon(icon: icon, side: 20)
        } else {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(brand.accent ?? Theme.accent)
                .frame(width: 20, height: 20)
        }
    }
}

/// The deployment's header image in place of the mark and the name (v0.7,
/// frame "AB1 · Header image sizes"): 28 points tall, as wide as its own
/// proportions make it, never stretched; a very wide image is capped at
/// `maxWidth` and drawn shorter instead.
struct HeaderImage: View {
    let image: NSImage
    let label: String

    static let height: CGFloat = 28
    static let maxWidth: CGFloat = 200

    /// The drawn size: `height` tall at the image's aspect ratio, or
    /// `maxWidth` wide when that would be wider.
    static func size(of image: NSImage) -> CGSize {
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else { return CGSize(width: height, height: height) }
        let ratio = natural.width / natural.height
        let width = height * ratio
        return width <= maxWidth ? CGSize(width: width, height: height) : CGSize(width: maxWidth, height: maxWidth / ratio)
    }

    var body: some View {
        let size = Self.size(of: image)
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size.width, height: size.height)
            .accessibilityLabel(label)
    }
}

/// One of the toolbar's two end buttons: `sidebar.left` or `sidebar.right`.
struct PanelToggle: View {
    enum Side { case leading, trailing }

    let shown: Bool
    let side: Side
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: side == .leading ? "sidebar.left" : "sidebar.right")
                .font(Theme.iconFont(15, weight: .regular))
                .foregroundStyle(shown ? Theme.text2 : Theme.text)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .tip(help)
        .accessibilityLabel(help)
    }
}
