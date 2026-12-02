import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - FileNode

/// One row of the Files pane: an entry the gateway listed, or the
/// placeholder shown under a directory that has not been listed yet.
/// The placeholder's appearance is what asks the gateway for that
/// directory, so each directory is listed once, when it is first opened.
struct FileNode: Identifiable, Equatable {
    var chat: Int
    var root: String
    /// The gateway's relative path of this entry (`src/lib`, `main.py`).
    var path: String
    var name: String
    var dir: Bool
    var size: Int?
    /// `true` for the loading row under an unlisted directory; `path` is
    /// then the directory to list.
    var placeholder: Bool = false

    var id: String { "\(chat)|\(root)|\(path)|\(placeholder ? "loading" : "entry")" }

    /// The directory this node's listing lives under (the node itself for
    /// a directory, its parent for a file).
    var directoryPath: String {
        if dir || placeholder { return path }
        return (path as NSString).deletingLastPathComponent
    }
}

// MARK: - FilesView

/// The sidebar's lower half: the chat's folder as root `chat`, then the
/// deployment's roots from `hello`, each an outline listed lazily (one
/// `files.list` per directory the first time it opens). A filter field
/// narrows to what has been listed so far. A click shows a file in the
/// viewer at once (no gateway round trip); **Add to chat** and a drag
/// onto the input bar attach it to the next message.
struct FilesView: View {
    let chat: Int
    @EnvironmentObject private var model: AppModel
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                SidebarSectionLabel("Files")
                Spacer(minLength: 0)
                HeaderIcon(systemName: "magnifyingglass", help: "Find a file (⌘P)") {
                    model.quickOpenShown = true
                }
                HeaderIcon(systemName: "arrow.clockwise", help: "List the open folders again") {
                    model.refreshFiles(chat: chat)
                }
                .disabled(model.connection != .connected)
                HeaderIcon(
                    systemName: model.documentMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: model.documentMode ? "Back to the conversation (⌘⇧F)" : "Open the document view (⌘⇧F)"
                ) {
                    model.toggleDocumentView()
                }
            }
            .padding(.top, 18)
            .padding(.bottom, 6)
            .padding(.horizontal, 16)
            FilesTabSwitch(selection: $model.filesTab, shared: model.team != nil)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            switch model.filesTab {
            case .folder:
                header
                if filter.trimmingCharacters(in: .whitespaces).isEmpty {
                    tree
                } else {
                    matches
                }
            case .bookmarks:
                BookmarksView(chat: chat)
            case .shared:
                // v0.27 (ZJ1). A gateway without team knowledge has no such tab: the folders show.
                header
                if model.team != nil {
                    TeamSharedView(chat: chat, filter: filter)
                } else {
                    tree
                }
            }
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter files", text: $filter)
                .textFieldStyle(.plain)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.hover)
                .foregroundStyle(.secondary)
                .tip("Clear the filter")
            }
        }
        .scaledFont(12)
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.border, lineWidth: 1))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    // MARK: the outline

    private var tree: some View {
        FileTree(chat: chat, showsChanged: true)
    }

    // MARK: the filter's flat list

    /// Every listed entry, in every root, whose name contains the filter.
    private var matchingNodes: [FileNode] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        var found: [FileNode] = []
        for root in model.browsableRoots(for: chat) {
            collect(root: root.name, path: "", needle: needle, into: &found)
        }
        return found
    }

    private func collect(root: String, path: String, needle: String, into found: inout [FileNode]) {
        guard let entries = model.fileEntries(chat: chat, root: root, path: path) else { return }
        for entry in entries {
            let childPath = AppModel.childPath(path, entry.name)
            if entry.name.lowercased().contains(needle) {
                found.append(FileNode(chat: chat, root: root, path: childPath, name: entry.name, dir: entry.dir, size: entry.size))
            }
            if entry.dir {
                collect(root: root, path: childPath, needle: needle, into: &found)
            }
        }
    }

    private var matches: some View {
        let changed = ChangedFiles.matching(model.changedThisSession(chat: chat), filter: filter)
        let nodes = matchingNodes
        return List {
            if !changed.isEmpty {
                Section {
                    ChangedHeading().solidRow()
                    ForEach(changed, id: \.path) { file in
                        ChangedFileRow(chat: chat, path: file.path, at: file.at).solidRow()
                    }
                }
                .listSectionSeparator(.hidden)
            }
            ForEach(nodes) { node in
                FileRow(node: node, subtitle: "\(node.root)/\(node.path)").solidRow()
            }
        }
        .solidList()
        .overlay {
            if nodes.isEmpty && changed.isEmpty {
                ContentUnavailableView.search(text: filter)
            }
        }
    }
}

// MARK: - FileTree

/// The chat's roots as outlines, each directory listed lazily the first
/// time it opens. Shared by the sidebar's Folder tab (F1) and the
/// document view's tree (F3); a file's click goes where the person is
/// looking (`AppModel.reveal`). Drawn as a flat list rather than an
/// `OutlineGroup` so deep folders can indent less (`indent(depth:)`) and
/// keep their names on screen; a name that still does not fit is cut in
/// the middle, and hovering shows the whole path.
struct FileTree: View {
    let chat: Int
    /// CHANGED THIS SESSION as the list's first section, in the sidebar's
    /// Folders tab (v0.11, item 70); not in the document view's tree.
    var showsChanged: Bool = false
    @EnvironmentObject private var model: AppModel
    /// Whether CHANGED THIS SESSION shows all its files.
    @State private var allChanged = false

    /// One drawn line: an entry or a directory's placeholder, and how deep it sits.
    struct Line: Identifiable {
        let node: FileNode
        let depth: Int
        var id: String { node.id }
    }

    /// The sizes the lists draw, set explicitly because a list's default font
    /// ignores the text scale (v0.15 §3.3, amended 11-02): rows 13 pt, section
    /// headers 11 pt semibold. Since v0.19 the lists are plain, solid
    /// `Theme.sidebar` lists (`solidList()`), not the system's `.sidebar`
    /// style; the insets are set explicitly on the rows (`solidRow()`).
    static let rowSize: CGFloat = 13
    static let headerSize: CGFloat = 11

    /// Full steps for the first four levels, then small ones, so a file
    /// eight folders down still has room for its name.
    static func indent(depth: Int) -> CGFloat {
        CGFloat(min(depth, 4)) * 14 + CGFloat(max(0, depth - 4)) * 6
    }

    var body: some View {
        List {
            if showsChanged {
                changedSection
            }
            ForEach(model.browsableRoots(for: chat), id: \.name) { root in
                // The folder's name is an ordinary first row, not a section
                // header (v0.22.1): a plain list draws its own lighter fill
                // around a header and a line under it, whatever the header
                // asks for.
                let folded = model.isRootFolded(chat: chat, root: root.name)
                Section {
                    HStack(spacing: 6) {
                    Label {
                        Text(root.name)
                            .scaledFont(Self.headerSize, weight: .semibold)
                    } icon: {
                        // Icons keep their size (§3.4); this is the size the header drew it at before.
                        Image(systemName: root.name == AppModel.chatRoot ? "folder.badge.person.crop" : "folder")
                            .font(Theme.iconFont(Self.headerSize, weight: .semibold))
                    }
                    .foregroundStyle(Theme.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // v0.28: the name row folds its folder. A folder row's chevron, at the row's
                    // trailing edge so the name stays where it was.
                    Image(systemName: folded ? "chevron.right" : "chevron.down")
                        .font(Theme.iconFont(9, weight: .semibold))
                        .foregroundStyle(Theme.text3)
                        .frame(width: FileRow.disclosureWidth)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .onTapGesture { model.toggleRoot(chat: chat, root: root.name) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityValue(folded ? "Folded" : "Open")
                    .tip(root.path)
                    .solidRow()
                    if !folded {
                        ForEach(lines(root: root.name, path: "", depth: 0)) { line in
                            row(line).solidRow()
                        }
                    }
                }
                .listSectionSeparator(.hidden)
            }
        }
        .solidList()
        .overlay {
            if model.browsableRoots(for: chat).isEmpty {
                ContentUnavailableView("No folders", systemImage: "folder", description: Text("The chat's folder appears once the gateway lists the chat."))
            }
        }
    }

    /// The files the agent created or edited this session, newest change
    /// first, in the same list and the same rows as the folders below
    /// (v0.11, item 70: they sat in a box of their own), each with the
    /// time it last changed. The first `ChangedFiles.collapsedCount` show;
    /// the rest behind "N more". Nothing at all when nothing changed.
    @ViewBuilder
    private var changedSection: some View {
        let changed = model.changedThisSession(chat: chat)
        if !changed.isEmpty {
            let shown = ChangedFiles.shown(count: changed.count, expanded: allChanged)
            Section {
                ChangedHeading().solidRow()
                ForEach(changed.prefix(shown), id: \.path) { file in
                    ChangedFileRow(chat: chat, path: file.path, at: file.at).solidRow()
                }
                if changed.count > ChangedFiles.collapsedCount {
                    Button {
                        allChanged.toggle()
                    } label: {
                        Text(allChanged ? "Show fewer" : "\(changed.count - shown) more")
                            .scaledFont(10)
                            .foregroundStyle(.secondary)
                            .padding(.leading, FileRow.disclosureWidth + 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .solidRow()
                }
            }
            .listSectionSeparator(.hidden)
        }
    }

    /// The entries of one directory, followed by the contents of each open
    /// directory; a directory not listed yet gets one placeholder whose
    /// appearance asks for it.
    private func lines(root: String, path: String, depth: Int) -> [Line] {
        guard let entries = model.fileEntries(chat: chat, root: root, path: path) else {
            return [Line(node: FileNode(chat: chat, root: root, path: path, name: "", dir: true, placeholder: true), depth: depth)]
        }
        var out: [Line] = []
        for entry in entries {
            let childPath = AppModel.childPath(path, entry.name)
            out.append(Line(node: FileNode(chat: chat, root: root, path: childPath, name: entry.name, dir: entry.dir, size: entry.size), depth: depth))
            if entry.dir, model.isFolderOpen(chat: chat, root: root, path: childPath) {
                out += lines(root: root, path: childPath, depth: depth + 1)
            }
        }
        return out
    }

    /// v0.22.1 item 25: the open folders are the chat's, in the model, so
    /// they outlast this view (a tab switch tears it down).
    private func toggle(_ node: FileNode) {
        model.toggleFolder(chat: chat, root: node.root, path: node.path)
    }

    @ViewBuilder
    private func row(_ line: Line) -> some View {
        let node = line.node
        if node.placeholder {
            HStack(spacing: 2) {
                Color.clear.frame(width: Self.indent(depth: line.depth) + FileRow.disclosureWidth, height: 1)
                placeholder(node)
            }
        } else {
            FileRow(
                node: node, subtitle: nil, depth: line.depth,
                expanded: node.dir ? model.isFolderOpen(chat: chat, root: node.root, path: node.path) : nil,
                toggle: { toggle(node) })
        }
    }

    @ViewBuilder
    private func placeholder(_ node: FileNode) -> some View {
        if let refusal = model.fileListError(chat: chat, root: node.root, path: node.path) {
            // The gateway refused the listing (a link that leaves the
            // root, a directory gone): say so where the entries would
            // be; a click asks again.
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Text(refusal)
                    .scaledFont(10)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .contentShape(Rectangle())
            .hoverHighlight()
            .tip("Click to ask again")
            .onTapGesture { model.listFiles(chat: chat, root: node.root, path: node.path) }
        } else {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(model.connection == .connected ? "Listing…" : "Not connected")
                    .scaledFont(10)
                    .foregroundStyle(.secondary)
            }
            .onAppear { model.listFiles(chat: chat, root: node.root, path: node.path) }
        }
    }
}

// MARK: - FileRow

/// One listed entry: icon, name, size for a file; a click shows a file
/// in the viewer; the context menu adds it to the chat, opens it
/// externally or reveals it; a drag carries its file URL.
struct FileRow: View {
    let node: FileNode
    /// Shown under the name in the filter's flat list (root and path).
    let subtitle: String?
    /// How deep it sits in the tree (0 in the filter's flat list).
    var depth: Int = 0
    /// Whether a directory in the tree is open: draws the disclosure
    /// arrow. `nil` for a file, and in the flat list.
    var expanded: Bool? = nil
    /// Opens or closes a directory in the tree; `nil` in the flat list.
    var toggle: (() -> Void)? = nil

    /// The column the disclosure arrow sits in, kept for files too so names line up.
    static let disclosureWidth: CGFloat = 14
    @EnvironmentObject private var model: AppModel

    private var absolutePath: String? {
        model.absolutePath(
            chat: node.chat, root: node.root, path: (node.path as NSString).deletingLastPathComponent, name: node.name)
    }

    /// The file the viewer (or the document view) shows right now.
    private var isShown: Bool {
        guard !node.dir, let path = absolutePath else { return false }
        return model.documentMode ? model.documentFile == path : model.current[node.chat]?.location == path
    }

    private var teamFile: TeamFile? {
        guard !node.dir, let path = absolutePath else { return nil }
        return model.teamFile(at: path)
    }

    var body: some View {
        FileLine(
            icon: icon, folder: node.dir, name: node.name, subtitle: subtitle,
            disclosure: toggle == nil ? nil : (depth: depth, expanded: expanded), selected: isShown
        ) {
            if !node.dir, let size = node.size {
                Text(Self.sizeText(size))
                    .scaledFont(10)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            // v0.27 (ZJ4): a file under a team agreement wears its one mark at the right edge.
            if let teamFile, let state = model.teamState {
                TeamMarkView(file: teamFile, state: state)
            }
        }
        .tip(absolutePath ?? node.name)
        .onTapGesture {
            if node.dir { toggle?(); return }
            guard let path = absolutePath else { return }
            model.reveal(file: path, in: node.chat)
            model.teamOpened(absolutePath: path)
        }
        .contextMenu { menu }
        .modifier(DragFile(path: absolutePath))
    }

    private var icon: String {
        node.dir ? "folder" : FileIcon.systemName(for: node.name)
    }

    @ViewBuilder
    private var menu: some View {
        if let path = absolutePath {
            if !node.dir {
                Button("Open in viewer") { model.openArtifact(file: path, in: node.chat) }
                Button("Add to chat") { model.attach([path], to: node.chat) }
                    .tip("Attach to the next message", in: .menu)
                Button("Copy") { FileCopy.copy(path: path) }
                    .disabled(!FileCopy.canCopy(path: path))
                Divider()
            }
            Button(model.isBookmarked(path) ? "Remove bookmark" : "Bookmark") { model.toggleBookmark(path) }
            if !node.dir, Obsidian.opens(path: path) {
                Button("Open in Obsidian") { Obsidian.open(path: path) }
                    .disabled(!Obsidian.isInstalled)
            }
            Button("Open externally") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            if node.dir {
                Divider()
                Button("List again") { model.refreshFiles(chat: node.chat) }
            }
            if let teamFile, let state = model.teamState {
                TeamFileMenuItems(file: teamFile, state: state)
            } else if !node.dir, model.canShareWithTeam(absolutePath: path) {
                Divider()
                Button("Share with team…") { model.teamShareStart(absolutePaths: [path]) }
            }
        }
    }

    /// `1.2 KB`, `640 B`.
    static func sizeText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// The look every file row in the Files pane shares (the tree, the
/// filter's list, CHANGED THIS SESSION; v0.11, item 70): the disclosure
/// column when it sits in the tree, the icon, the name (and a subtitle),
/// something at the trailing end, the selected fill and the hover tint.
struct FileLine<Trailing: View>: View {
    let icon: String
    var folder: Bool = false
    let name: String
    var subtitle: String? = nil
    /// In the tree: how deep, and whether a directory is open (`nil` for a
    /// file, which keeps the column so names line up). `nil` in a flat list.
    var disclosure: (depth: Int, expanded: Bool?)? = nil
    var selected: Bool = false
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            if let disclosure {
                HStack(spacing: 0) {
                    Color.clear.frame(width: FileTree.indent(depth: disclosure.depth), height: 1)
                    Image(systemName: disclosure.expanded == true ? "chevron.down" : "chevron.right")
                        .font(Theme.iconFont(9, weight: .semibold))
                        .foregroundStyle(Theme.text3)
                        .opacity(disclosure.expanded == nil ? 0 : 1)
                        .frame(width: FileRow.disclosureWidth)
                }
                .padding(.trailing, -4)
            }
            Image(systemName: icon)
                .foregroundStyle(folder ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .scaledFont(FileTree.rowSize)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .scaledFont(10)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.vertical, 1)
        .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        // The whole line answers, arrow and indent included.
        .contentShape(Rectangle())
        .hoverHighlight()
    }
}

/// How many of CHANGED THIS SESSION show (v0.11, item 70): the first
/// `collapsedCount`, or every one once "N more" is pressed; so a busy
/// session does not push the folders far down the list.
enum ChangedFiles {
    static let collapsedCount = 5

    static func shown(count: Int, expanded: Bool) -> Int {
        expanded ? count : min(count, collapsedCount)
    }

    /// The changed files whose name contains the filter (case-insensitive);
    /// all of them when the filter is empty (v0.12, item 3).
    static func matching(_ changed: [ChangedFile], filter: String) -> [ChangedFile] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        if needle.isEmpty { return changed }
        return changed.filter { $0.name.lowercased().contains(needle) }
    }
}

/// CHANGED THIS SESSION's heading (v0.22 item 20): a plain heading in the
/// folders' type, drawn as the section's first row. As a list section
/// header it was the plain list's first, pinned header, which the system
/// draws in a band with a faint edge and a rule under it.
struct ChangedHeading: View {
    static let text = "Changed this session"

    var body: some View {
        Text(Self.text)
            .scaledFont(FileTree.headerSize, weight: .semibold)
            .foregroundStyle(.secondary)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A file in CHANGED THIS SESSION, drawn as the tree's file rows are
/// (`FileLine`), with the time it last changed at the end (compact; the
/// full date and time as a tooltip, v0.7 decision 1). A click shows it
/// where the person is looking; the menu is a file row's.
struct ChangedFileRow: View {
    let chat: Int
    let path: String
    let at: Date?
    @EnvironmentObject private var model: AppModel

    private var name: String { URL(fileURLWithPath: path).lastPathComponent }
    private var isShown: Bool {
        model.documentMode ? model.documentFile == path : model.current[chat]?.location == path
    }

    var body: some View {
        FileLine(
            icon: FileIcon.systemName(for: name), name: name,
            disclosure: (depth: 0, expanded: nil), selected: isShown
        ) {
            // v0.27: a team file wears its mark wherever its row appears, in place of the date text.
            if let file = model.teamFile(at: path), let state = model.teamState {
                TeamMarkView(file: file, state: state)
            } else if let at {
                CompactTime(date: at)
            }
        }
        .tip(path)
        .onTapGesture {
            model.reveal(file: path, in: chat)
            model.teamOpened(absolutePath: path)
        }
        .contextMenu {
            Button("Open in viewer") { model.reveal(file: path, in: chat) }
            Button("Add to chat") { model.attach([path], to: chat) }
                .tip("Attach to the next message", in: .menu)
            Button("Copy") { FileCopy.copy(path: path) }
                .disabled(!FileCopy.canCopy(path: path))
            Divider()
            Button(model.isBookmarked(path) ? "Remove bookmark" : "Bookmark") { model.toggleBookmark(path) }
            if Obsidian.opens(path: path) {
                Button("Open in Obsidian") { Obsidian.open(path: path) }
                    .disabled(!Obsidian.isInstalled)
            }
            Button("Open externally") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        .draggable(URL(fileURLWithPath: path))
    }
}

/// `.draggable` with the file's URL when the row has one; the input bar's
/// drop target turns it into an attachment chip.
private struct DragFile: ViewModifier {
    let path: String?

    func body(content: Content) -> some View {
        if let path {
            content.draggable(URL(fileURLWithPath: path))
        } else {
            content
        }
    }
}

// MARK: - The header's icon buttons

/// One of the FILES header's 18-point icon buttons (F1: search, refresh,
/// expand).
struct HeaderIcon: View {
    let systemName: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(Theme.iconFont(12))
                .foregroundStyle(Theme.text2)
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .tip(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Bookmarks (F2, v0.4's words)

/// The Files pane's Bookmarks tab: BOOKMARKS (from settings, by absolute
/// path) and nothing else; CHANGED THIS SESSION is the Folders tab's
/// (v0.18.1, Larry: keep Bookmarks clean). With no bookmarks it says so, left
/// at the pane's edge, without a BOOKMARKS heading under the Bookmarks tab
/// (v0.11, item 62; AG6).
struct BookmarksView: View {
    let chat: Int
    @EnvironmentObject private var model: AppModel

    /// The empty tab's two lines (AG6).
    static let emptyTitle = "No bookmarks yet."
    static let emptyHint = "Right-click a file or folder and choose Bookmark to keep it here."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                let bookmarks = model.settings.pinnedFiles
                if bookmarks.isEmpty {
                    empty
                } else {
                    SidebarSectionLabel("Bookmarks")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    ForEach(bookmarks, id: \.self) { path in
                        BookmarkRow(chat: chat, path: path, at: nil)
                    }
                }
                // Changed this session lives in the Folders tab only (v0.18.1).
            }
            // The column spans the pane, so the words start at its edge
            // rather than in a narrow column centred in it.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.emptyTitle)
                .scaledFont(12.5)
                .foregroundStyle(Theme.text2)
            Text(Self.emptyHint)
                .scaledFont(12)
                .foregroundStyle(Theme.text3)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// One Bookmarks-tab row: icon, name, and for a changed file the time it
/// last changed. A click shows a file where the person is looking (viewer
/// or document view); a bookmarked folder is revealed in Finder.
struct BookmarkRow: View {
    let chat: Int
    let path: String
    /// When a changed file last changed, shown compact with the full date
    /// and time as a tooltip (v0.7 decision 1); nil for a bookmark.
    let at: Date?
    @EnvironmentObject private var model: AppModel

    private var name: String { URL(fileURLWithPath: path).lastPathComponent }
    private var isDirectory: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
    private var isShown: Bool {
        model.documentMode ? model.documentFile == path : model.current[chat]?.location == path
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isDirectory ? "folder" : FileIcon.systemName(for: name))
                .font(Theme.iconFont(12))
                .foregroundStyle(Theme.text2)
                .frame(width: 16)
            Text(name)
                .scaledFont(13)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            // v0.27: a team file wears its mark here too, in place of the date text.
            if let file = model.teamFile(at: path), let state = model.teamState {
                TeamMarkView(file: file, state: state)
            } else if let at {
                CompactTime(date: at)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 10)
        .background(isShown ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .hoverHighlight(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.horizontal, 8)
        .tip(path)
        .onTapGesture {
            if isDirectory {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } else {
                model.reveal(file: path, in: chat)
            }
        }
        .contextMenu {
            if !isDirectory {
                Button("Open in viewer") { model.reveal(file: path, in: chat) }
                Button("Add to chat") { model.attach([path], to: chat) }
                Button("Copy") { FileCopy.copy(path: path) }
                    .disabled(!FileCopy.canCopy(path: path))
                if Obsidian.opens(path: path) {
                    Button("Open in Obsidian") { Obsidian.open(path: path) }
                        .disabled(!Obsidian.isInstalled)
                }
                Divider()
            }
            Button(model.isBookmarked(path) ? "Remove bookmark" : "Bookmark") { model.toggleBookmark(path) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        .draggable(URL(fileURLWithPath: path))
    }
}

/// The SF Symbol a file's name gets, by media kind (shared by the tree,
/// Bookmarks, quick open and the document view).
enum FileIcon {
    static func systemName(for name: String) -> String {
        switch Media.of(path: name) {
        case .markdown: "doc.richtext"
        case .image: "photo"
        case .html: "globe"
        case .pdf: "doc.text"
        case .text: "doc.plaintext"
        case .url: "link"
        case .other: URL(fileURLWithPath: name).pathExtension.lowercased() == "csv" ? "tablecells" : "doc"
        }
    }
}


/// The Folders | Bookmarks switch under the FILES header (F1/F2; "Folders"
/// since v0.11, item 61, as it lists more than one): two halves
/// spanning the sidebar. A segmented `Picker` keeps its own narrow width on
/// macOS, so this is drawn by hand.
struct FilesTabSwitch: View {
    @Binding var selection: AppModel.FilesTab
    /// v0.27: the Shared tab, only when the deployment has team knowledge.
    var shared = false

    static let foldersTitle = "Folders"
    static let sharedTitle = "Shared"

    var body: some View {
        HStack(spacing: 2) {
            item(Self.foldersTitle, .folder)
            item("Bookmarks", .bookmarks)
            if shared { item(Self.sharedTitle, .shared) }
        }
        .padding(2)
        .background(Theme.control, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files view")
    }

    private func item(_ title: String, _ tab: AppModel.FilesTab) -> some View {
        let on = selection == tab
        return Button { selection = tab } label: {
            Text(title)
                .scaledFont(11, weight: on ? .semibold : .regular)
                .foregroundStyle(on ? Theme.text : Theme.text2)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
                .background(on ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
