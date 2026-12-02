import AppKit

/// Copy file (v0.31, PORT-100): puts a file on the pasteboard as Finder's
/// Copy does, so a paste into Slack uploads it, a paste into an email
/// attaches it and a paste into Finder makes a copy. The file as it is.
enum FileCopy {
    /// The viewer button's words; "file" so it is not read as the page's text.
    static let title = "Copy file"
    static let help = "Copy this file, to paste into another app"

    /// Whether there is a file at `path` to copy: a folder is not one.
    static func canCopy(path: String, fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Copies the file at `path`. False, with the pasteboard left as it
    /// was, when the file is gone or is a folder.
    @discardableResult
    static func copy(path: String, to pasteboard: NSPasteboard = .general) -> Bool {
        guard canCopy(path: path) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([URL(fileURLWithPath: path) as NSURL])
    }
}
