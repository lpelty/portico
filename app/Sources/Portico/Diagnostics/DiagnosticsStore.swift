import Foundation

/// v0.37 (PORT-169): what keeps the diagnostics folder under its limit, and what makes the one
/// file a person sends. Works on a folder it is given; nothing here knows the app's home.
enum DiagnosticsStore {
    /// Past this the oldest recordings, then the oldest captures, are removed.
    static let limit = 200_000_000
    /// Past this the trace becomes `trace.1.log`, replacing the one before.
    static let traceLimit = 40_000_000
    static let olderTrace = "trace.1.log"

    struct Kept: Equatable {
        var url: URL
        var bytes: Int
        var modified: Date
    }

    /// Every regular file under `directory` (links are not followed), with its size.
    static func files(in directory: URL) -> [Kept] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys), options: []) else { return [] }
        var found: [Kept] = []
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true,
                  values.isRegularFile == true else { continue }
            found.append(Kept(url: url, bytes: values.fileSize ?? 0, modified: values.contentModificationDate ?? .distantPast))
        }
        return found
    }

    static func size(of directory: URL) -> Int {
        files(in: directory).reduce(0) { $0 + $1.bytes }
    }

    /// The trace past `traceLimit` is set aside as `trace.1.log`. Returns whether it was: the
    /// caller closes its handle first and opens the new file at its next line.
    @discardableResult
    static func rotateTrace(in directory: URL, limit: Int = traceLimit) -> Bool {
        let trace = directory.appendingPathComponent("trace.log")
        guard let size = (try? trace.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > limit else { return false }
        let older = directory.appendingPathComponent(olderTrace)
        try? FileManager.default.removeItem(at: older)
        return (try? FileManager.default.moveItem(at: trace, to: older)) != nil
    }

    /// Remove the oldest recordings, then the oldest captures, until the folder is at or under
    /// `limit`. A file in `keeping` (a recording being written) is never removed. Returns what went.
    @discardableResult
    static func enforce(limit: Int = limit, in directory: URL, keeping: Set<URL> = []) -> [URL] {
        var total = size(of: directory)
        guard total > limit else { return [] }
        var removed: [URL] = []
        let kept = Set(keeping.map { $0.standardizedFileURL.path })

        let recordings = files(in: directory.appendingPathComponent("recordings", isDirectory: true))
            .filter { !kept.contains($0.url.standardizedFileURL.path) }
            .sorted { $0.modified < $1.modified }
        for file in recordings where total > limit {
            guard (try? FileManager.default.removeItem(at: file.url)) != nil else { continue }
            total -= file.bytes
            removed.append(file.url)
        }

        let captures = directory.appendingPathComponent("captures", isDirectory: true)
        let folders = ((try? FileManager.default.contentsOfDirectory(
            at: captures, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey])) ?? [])
            .filter { url in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return values?.isDirectory == true && values?.isSymbolicLink != true
            }
            .sorted { modified($0) < modified($1) }
        for folder in folders where total > limit {
            let bytes = size(of: folder)
            guard (try? FileManager.default.removeItem(at: folder)) != nil else { continue }
            total -= bytes
            removed.append(folder)
        }
        return removed
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    enum SaveError: Error, Equatable {
        case nothingToSave
        case failed(String)
    }

    /// `portico-diagnostics-2026-12-29.zip`; `-2`, `-3` when the name is taken in `folder`.
    static func copyName(date: Date, in folder: URL, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let stem = String(format: "portico-diagnostics-%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        var name = "\(stem).zip"
        var count = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            name = "\(stem)-\(count).zip"
            count += 1
        }
        return name
    }

    /// One zip of the whole folder (the trace, the recordings and every capture), in `downloads`.
    static func saveCopy(from directory: URL, to downloads: URL, date: Date = Date(), calendar: Calendar = .current) throws -> URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              !files(in: directory).isEmpty else { throw SaveError.nothingToSave }
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let target = downloads.appendingPathComponent(copyName(date: date, in: downloads, calendar: calendar))
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zip.arguments = ["-c", "-k", "--keepParent", directory.path, target.path]
        let errors = Pipe()
        zip.standardError = errors
        zip.standardOutput = FileHandle.nullDevice
        do {
            try zip.run()
        } catch {
            throw SaveError.failed(error.localizedDescription)
        }
        let said = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: target)
            throw SaveError.failed(said.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return target
    }
}
