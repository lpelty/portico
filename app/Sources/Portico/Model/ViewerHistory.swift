import Foundation

/// v0.34 (PORT-99): one viewer's Back and Forward list. Every document the
/// viewer showed and every link followed inside one, in the order the person
/// saw them. Each conversation's viewer has its own; none survives a restart.
struct ViewerHistory: Equatable {
    static let limit = 50

    struct Entry: Equatable {
        /// The document the viewer shows for this entry.
        var artifact: Artifact
        /// The page a link inside the document went to: an outside site, or
        /// another local file (`file` names it). `nil` on the document itself.
        var address: URL?
        /// The local file `address` shows, when it is one: its address in the
        /// pane is only good while that pane lives.
        var file: URL?
        /// How far down it was scrolled when last seen (web pages).
        var scroll: Double?

        /// What a hover names: the page's file or site, or the document's title.
        @MainActor var name: String {
            if let file { return file.lastPathComponent }
            if let address { return ViewerPageAddress.display(address) }
            return ArtifactPresentation(artifact: artifact).title
        }

        /// Gone from disk: Back and Forward pass over it.
        var isMissing: Bool {
            if let file { return !FileManager.default.fileExists(atPath: file.path) }
            if address != nil { return false }
            return ArtifactPresentation(artifact: artifact).isMissing
        }

        func isSamePlace(as other: Entry) -> Bool {
            artifact.location == other.artifact.location && address == other.address && file == other.file
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var index = 0

    var current: Entry? { entries.indices.contains(index) ? entries[index] : nil }

    /// The viewer shows `artifact` (the agent opened it, or the person did).
    /// The document already showing does not join the list again: the same
    /// file under a new id only replaces what the entry holds.
    mutating func visit(_ artifact: Artifact) {
        if let shown = current, shown.artifact.location == artifact.location {
            entries[index].artifact = artifact
            return
        }
        push(Entry(artifact: artifact))
    }

    /// A link inside the shown document went to `address`; `nil`: the pane
    /// came back to the document itself other than by Back or Forward.
    mutating func follow(_ address: URL?, file: URL?) {
        guard let shown = current else { return }
        let entry = Entry(artifact: shown.artifact, address: address, file: file)
        if shown.isSamePlace(as: entry) { return }
        push(entry)
    }

    /// Going somewhere new drops what Forward held, as a browser does.
    private mutating func push(_ entry: Entry) {
        if !entries.isEmpty { entries.removeSubrange((index + 1)...) }
        entries.append(entry)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        index = entries.count - 1
    }

    /// The scroll of the entry now showing, as the pane reports it.
    mutating func note(scroll: Double) {
        guard entries.indices.contains(index) else { return }
        entries[index].scroll = scroll
    }

    /// The nearest entry behind (`-1`) or ahead (`+1`) that is still there
    /// and is not the place already showing.
    func target(_ step: Int, missing: (Entry) -> Bool = { $0.isMissing }) -> Int? {
        guard let shown = current else { return nil }
        var i = index + step
        while entries.indices.contains(i) {
            if !missing(entries[i]) && !entries[i].isSamePlace(as: shown) { return i }
            i += step
        }
        return nil
    }

    /// Move to `target` (from `target(_:)`), and say what is there.
    @discardableResult
    mutating func go(to target: Int) -> Entry? {
        guard entries.indices.contains(target) else { return nil }
        index = target
        return entries[target]
    }

    /// The viewer went back by itself to a document shown before (the file it
    /// had switched to was removed): the list steps to that document, and the
    /// removed one stays behind as an entry Back and Forward pass over.
    mutating func stepBack(toLocation location: String) -> Bool {
        guard let i = entries[..<min(index, entries.count)].lastIndex(where: { $0.artifact.location == location && $0.address == nil })
        else { return false }
        index = i
        return true
    }
}
