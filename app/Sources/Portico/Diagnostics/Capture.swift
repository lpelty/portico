import AppKit
import Foundation

/// v0.37 (PORT-169): "Capture app state". One folder under `diagnostics/captures/`, named by the
/// UTC time, holding what the app was doing at that instant: `state.json` (the windows, what
/// holds the keyboard, what is shown) and `sample.txt` (a one-second sample of the process).
/// Class names, flags, sizes and ids only: never a title, a path or any text from a field.
/// It works with recording off; the folder is made without the switch file.
@MainActor
enum Capture {
    struct Taken: Equatable {
        var name: String
        var folder: URL
        var at: Date
    }

    /// What `state.json` holds beside the windows; the caller says what the app is showing.
    struct Shown: Equatable {
        var chat: Int?
        var board: Bool
        var connection: String
        var settingsOpen: Bool
        var recording: Bool
    }

    /// `2026-12-29T19-14-05Z`: the capture's name, safe as a folder name and in a frame.
    nonisolated static func name(at date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
    }

    /// The class of `responder` and of each one after it in the chain, nearest first.
    static func responderChain(from responder: NSResponder?, limit: Int = 16) -> [String] {
        var names: [String] = []
        var next = responder
        while let current = next, names.count < limit {
            names.append(String(describing: type(of: current)))
            next = current.nextResponder
        }
        return names
    }

    /// One window as the capture records it. Nothing here reads a title or a field's value.
    static func describe(_ window: NSWindow, app: NSApplication = .shared) -> [String: Any] {
        [
            "class": String(describing: type(of: window)),
            "key": window.isKeyWindow,
            "main": window.isMainWindow,
            "visible": window.isVisible,
            "miniaturized": window.isMiniaturized,
            "sheet": window.attachedSheet != nil,
            "is_sheet": window.isSheet,
            "modal": app.modalWindow === window,
            "level": window.level.rawValue,
            "children": window.childWindows?.count ?? 0,
            "ignores_mouse": window.ignoresMouseEvents,
            "width": Int(window.frame.width),
            "height": Int(window.frame.height),
            "first_responder": responderChain(from: window.firstResponder),
        ]
    }

    static func state(at date: Date, shown: Shown, windows: [NSWindow], version: String) -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var showing: [String: Any] = [
            "board": shown.board, "connection": shown.connection, "settings_open": shown.settingsOpen,
            "recording": shown.recording,
        ]
        if let chat = shown.chat { showing["chat"] = chat }
        return [
            "captured": formatter.string(from: date),
            "app_version": version,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "active": NSApp?.isActive ?? false,
            "showing": showing,
            "windows": windows.map { describe($0) },
        ]
    }

    /// Make the capture's folder (and `diagnostics/`, `captures/` when missing, each 0700) and
    /// write `state.json` (0600). `nil` when the folder cannot be made.
    static func write(
        at date: Date = Date(), shown: Shown, windows: [NSWindow], version: String, in directory: URL = Diagnostics.directory
    ) -> Taken? {
        let manager = FileManager.default
        let captures = directory.appendingPathComponent("captures", isDirectory: true)
        let owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        var name = Self.name(at: date)
        var count = 2
        while manager.fileExists(atPath: captures.appendingPathComponent(name).path) {
            name = "\(Self.name(at: date))-\(count)"
            count += 1
        }
        let folder = captures.appendingPathComponent(name, isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: owner)
            try manager.createDirectory(at: captures, withIntermediateDirectories: true, attributes: owner)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: owner)
            let data = try JSONSerialization.data(
                withJSONObject: state(at: date, shown: shown, windows: windows, version: version),
                options: [.prettyPrinted, .sortedKeys])
            let file = folder.appendingPathComponent("state.json")
            guard manager.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return nil }
        } catch {
            return nil
        }
        // With recording on, the trace says where the capture falls among its lines.
        ScrollTrace.note("capture name=\(name)")
        return Taken(name: name, folder: folder, at: date)
    }

    /// A sample report without the person's name: their home folder, wherever a path names it,
    /// reads `~`, and so does any other `/Users/<name>`.
    nonisolated static func scrubbed(_ text: String, home: String = NSHomeDirectory()) -> String {
        var out = text
        if home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
        out = out.replacingOccurrences(of: #"/Users/[^/\s]+"#, with: "~", options: .regularExpression)
        return out
    }

    /// A one-second sample of this process into `sample.txt`, off the main thread: it is still
    /// written when the main thread is the part that is stuck.
    nonisolated static func sample(into folder: URL, pid: Int32 = ProcessInfo.processInfo.processIdentifier) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let target = folder.appendingPathComponent("sample.txt")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                process.arguments = ["\(pid)", "1", "-file", target.path]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                if (try? process.run()) != nil {
                    let limit = DispatchTime.now() + .seconds(20)
                    let finished = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .utility).async {
                        process.waitUntilExit()
                        finished.signal()
                    }
                    if finished.wait(timeout: limit) == .timedOut { process.terminate() }
                    if let text = try? String(contentsOf: target, encoding: .utf8) {
                        try? scrubbed(text).write(to: target, atomically: true, encoding: .utf8)
                    } else {
                        try? FileManager.default.removeItem(at: target)  // unreadable: not kept unscrubbed
                    }
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                }
                done.resume()
            }
        }
    }
}
