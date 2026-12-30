import AppKit
import XCTest
@testable import Portico

/// v0.37 (PORT-169): the diagnostics switch in Settings, the record's size limit, Save a copy
/// and Capture app state.
@MainActor
final class DiagnosticsSettingsTests: XCTestCase {
    private var tmp: URL!
    private var savedHome: URL!
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private let us = Locale(identifier: "en_US")

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("portico-diagset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        savedHome = Diagnostics.home
        Diagnostics.home = tmp
        Diagnostics.refresh()
    }

    override func tearDown() async throws {
        ScrollTrace.closeHandle()
        Diagnostics.closeAll()
        Diagnostics.home = savedHome
        Diagnostics.refresh()
        try? FileManager.default.removeItem(at: tmp)
    }

    @discardableResult
    private func file(_ path: String, bytes: Int, age: TimeInterval = 0) throws -> URL {
        let url = Diagnostics.directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: Diagnostics.directory.appendingPathComponent(path).path)
    }

    // MARK: the frames

    func testTheStateDecodesAndTheRequestsEncode() throws {
        let json = #"{"type":"diagnostics.state","ts":"2026-12-29T19:00:00Z","id":"d1","on":true,"since":"2026-12-12T08:00:00Z","bytes":53000000,"first":"2026-12-12T08:00:00Z","last":"2026-12-29T18:00:00Z","limit_bytes":200000000,"last_capture":"2026-12-29T14:14:00Z"}"#
        guard case .diagnosticsState(let state) = try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8)) else {
            return XCTFail("not a diagnostics.state")
        }
        XCTAssertTrue(state.on)
        XCTAssertEqual(state.size, 53_000_000)
        XCTAssertEqual(state.limitBytes, 200_000_000)
        XCTAssertEqual(state.lastCapture, "2026-12-29T14:14:00Z")
        XCTAssertEqual(state.envelope.id, "d1")

        let bare = #"{"type":"diagnostics.state","ts":"2026-12-29T19:00:00Z","on":false}"#
        guard case .diagnosticsState(let off) = try JSONDecoder().decode(ServerMessage.self, from: Data(bare.utf8)) else {
            return XCTFail("not a diagnostics.state")
        }
        XCTAssertEqual(off.size, 0)

        func sent(_ message: ClientMessage) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        }
        XCTAssertEqual(try sent(.diagnosticsSet(DiagnosticsSet(on: true, id: "a")))["type"] as? String, "diagnostics.set")
        XCTAssertEqual(try sent(.diagnosticsSet(DiagnosticsSet(on: true, id: "a")))["on"] as? Bool, true)
        XCTAssertEqual(try sent(.diagnosticsGet(DiagnosticsGet(id: "a")))["type"] as? String, "diagnostics.get")
        XCTAssertEqual(try sent(.diagnosticsDelete(DiagnosticsDelete(id: "a")))["type"] as? String, "diagnostics.delete")
        XCTAssertEqual(try sent(.diagnosticsCapture(DiagnosticsCapture(capture: "x", id: "a")))["capture"] as? String, "x")
        XCTAssertTrue(HelloClient.appCapabilities.contains("diagnostics.v1"))
    }

    // MARK: the words

    func testTheRecordRowFollowsTheDesign() {
        let present = { DiagnosticsPresentation.recordRow($0, calendar: self.utc, locale: self.us) }
        XCTAssertNil(present(nil))
        XCTAssertNil(present(DiagnosticsState(on: false, bytes: 0)), "off with nothing recorded: no record row")

        let on = present(DiagnosticsState(
            on: true, since: "2026-12-12T08:00:00Z", bytes: 53_000_000, limitBytes: 200_000_000))
        XCTAssertEqual(on?.title, "Recording since Dec 12")
        XCTAssertEqual(on?.detail, "53 MB on this Mac. Past 200 MB the oldest records are dropped.")
        XCTAssertEqual(on?.hasRecord, true)

        let fresh = present(DiagnosticsState(on: true, since: "2026-12-12T08:00:00Z", bytes: 0, limitBytes: 200_000_000))
        XCTAssertEqual(fresh?.hasRecord, false, "nothing kept yet: nothing to save or delete")

        let off = present(DiagnosticsState(
            on: false, bytes: 53_000_000, first: "2026-12-12T08:00:00Z", last: "2026-12-29T18:00:00Z"))
        XCTAssertEqual(off?.title, "Not recording")
        XCTAssertEqual(off?.detail, "53 MB kept on this Mac, recorded Dec 12 to Dec 29.")
        XCTAssertEqual(off?.hasRecord, true)

        let oneDay = present(DiagnosticsState(
            on: false, bytes: 20_000, first: "2026-12-29T08:00:00Z", last: "2026-12-29T18:00:00Z"))
        XCTAssertEqual(oneDay?.detail, "Less than 1 MB kept on this Mac, recorded Dec 29.")
    }

    func testTheDeleteQuestionAndTheCaptureLines() {
        let state = DiagnosticsState(on: true, bytes: 53_000_000, first: "2026-12-12T08:00:00Z")
        XCTAssertEqual(
            DiagnosticsPresentation.deleteMessage(state, calendar: utc, locale: us),
            "53 MB recorded since Dec 12 will be removed from this Mac. This can't be undone.")

        let taken = SessionTime.parse("2026-12-29T14:14:00Z")!
        let later = SessionTime.parse("2026-12-29T16:00:00Z")!
        XCTAssertEqual(
            DiagnosticsPresentation.captureLine(last: nil, now: later, calendar: utc, locale: us),
            DiagnosticsPresentation.captureHelp)
        XCTAssertTrue(
            DiagnosticsPresentation.captureLine(last: taken, now: later, calendar: utc, locale: us)
                .replacingOccurrences(of: "\u{202F}", with: " ")
                .hasPrefix("Last captured today at 2:14 PM. Saves what the app is doing right now"))
        XCTAssertEqual(
            DiagnosticsPresentation.notificationBody(at: taken, calendar: utc, locale: us)
                .replacingOccurrences(of: "\u{202F}", with: " "),
            "2:14 PM. Tell whoever is helping you this time.")
        XCTAssertEqual(DiagnosticsPresentation.size(0), "0 MB")
        XCTAssertEqual(DiagnosticsPresentation.size(1_400_000), "1 MB")
    }

    // MARK: the limit

    func testPastTheLimitTheOldestRecordingsGoFirstThenTheOldestCaptures() throws {
        try file("trace.log", bytes: 100)
        try file("recordings/1-old.jsonl", bytes: 400, age: 300)
        try file("recordings/1-mid.jsonl", bytes: 400, age: 200)
        let open = try file("recordings/1-open.jsonl", bytes: 400, age: 400)
        try file("captures/a/state.json", bytes: 300, age: 500)
        try file("captures/b/state.json", bytes: 300, age: 100)
        let directory = Diagnostics.directory

        XCTAssertEqual(DiagnosticsStore.enforce(limit: 5_000, in: directory), [], "under the limit: nothing goes")

        let first = DiagnosticsStore.enforce(limit: 1_600, in: directory, keeping: [open])
        XCTAssertEqual(first.map(\.lastPathComponent), ["1-old.jsonl"])
        XCTAssertLessThanOrEqual(DiagnosticsStore.size(of: directory), 1_600)

        let second = DiagnosticsStore.enforce(limit: 900, in: directory, keeping: [open])
        XCTAssertEqual(second.map(\.lastPathComponent), ["1-mid.jsonl", "a"], "the recording being written is kept; the oldest capture goes")
        XCTAssertTrue(exists("recordings/1-open.jsonl"))
        XCTAssertTrue(exists("captures/b/state.json"))
        XCTAssertTrue(exists("trace.log"))
    }

    func testALongTraceIsSetAsideOnceAndTheOneBeforeIsReplaced() throws {
        try file("trace.log", bytes: 500)
        try file("trace.1.log", bytes: 7)
        XCTAssertFalse(DiagnosticsStore.rotateTrace(in: Diagnostics.directory, limit: 500))
        XCTAssertTrue(DiagnosticsStore.rotateTrace(in: Diagnostics.directory, limit: 499))
        XCTAssertFalse(exists("trace.log"))
        XCTAssertEqual(DiagnosticsStore.size(of: Diagnostics.directory), 500)
    }

    func testTheSwitchKeepsWritingAfterTheTraceIsSetAside() throws {
        try FileManager.default.createDirectory(at: Diagnostics.directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Diagnostics.switchFile.path, contents: nil)
        Diagnostics.refresh()
        ScrollTrace.note("before")
        XCTAssertTrue(exists("trace.log"))
        Diagnostics.keepUnderLimit(traceLimit: 1)
        XCTAssertTrue(exists("trace.1.log"))
        ScrollTrace.note("after")
        let text = try String(contentsOf: Diagnostics.tracePath, encoding: .utf8)
        XCTAssertTrue(text.contains("after") && !text.contains("before"), text)
        XCTAssertEqual(Diagnostics.keepUnderLimit(), [], "with no folder or a small one, nothing is removed")
    }

    // MARK: the copy

    func testSaveACopyMakesOneZipNamedByTheDateAndNeverReplacesOne() throws {
        try file("trace.log", bytes: 100)
        try file("recordings/1-x.jsonl", bytes: 100)
        try file("captures/a/state.json", bytes: 10)
        let downloads = tmp.appendingPathComponent("Downloads")
        let day = SessionTime.parse("2026-12-29T12:00:00Z")!

        let first = try DiagnosticsStore.saveCopy(from: Diagnostics.directory, to: downloads, date: day, calendar: utc)
        XCTAssertEqual(first.lastPathComponent, "portico-diagnostics-2026-12-29.zip")
        let second = try DiagnosticsStore.saveCopy(from: Diagnostics.directory, to: downloads, date: day, calendar: utc)
        XCTAssertEqual(second.lastPathComponent, "portico-diagnostics-2026-12-29-2.zip")

        let out = tmp.appendingPathComponent("out")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", first.path, out.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        for path in ["trace.log", "recordings/1-x.jsonl", "captures/a/state.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("diagnostics/\(path)").path), path)
        }
    }

    func testThereIsNothingToSaveFromAnEmptyOrMissingFolder() throws {
        let downloads = tmp.appendingPathComponent("Downloads")
        XCTAssertThrowsError(try DiagnosticsStore.saveCopy(from: Diagnostics.directory, to: downloads)) {
            XCTAssertEqual($0 as? DiagnosticsStore.SaveError, .nothingToSave)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.path), "nothing is made for nothing")
    }

    // MARK: the capture

    func testACaptureWorksWithRecordingOffAndHoldsNoText() throws {
        XCTAssertFalse(Diagnostics.isOn)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.title = "Quarterly numbers SECRET-TITLE"
        let field = NSTextField(string: "typed SECRET-TEXT")
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        let at = SessionTime.parse("2026-12-29T19:14:05Z")!
        let shown = Capture.Shown(chat: 191, board: false, connection: "connected", settingsOpen: true, recording: false)

        let taken = try XCTUnwrap(Capture.write(at: at, shown: shown, windows: [window], version: "0.37.0"))
        XCTAssertEqual(taken.name, "2026-12-29T19-14-05Z")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Diagnostics.switchFile.path), "a capture does not turn recording on")
        let data = try Data(contentsOf: taken.folder.appendingPathComponent("state.json"))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("SECRET"), text)
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((state["showing"] as? [String: Any])?["chat"] as? Int, 191)
        let windows = try XCTUnwrap(state["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0]["width"] as? Int, 400)
        XCTAssertNotNil((windows[0]["first_responder"] as? [String])?.first)

        let modes = try FileManager.default.attributesOfItem(atPath: taken.folder.path)[.posixPermissions] as? Int
        XCTAssertEqual(modes, 0o700)
        let again = try XCTUnwrap(Capture.write(at: at, shown: shown, windows: [], version: "0.37.0"))
        XCTAssertEqual(again.name, "2026-12-29T19-14-05Z-2", "two in one second are two captures")
    }

    func testACaptureThatCannotBeWrittenSaysSo() throws {
        // A file where the folder would be.
        try Data().write(to: Diagnostics.directory)
        let shown = Capture.Shown(chat: nil, board: true, connection: "disconnected", settingsOpen: false, recording: false)
        XCTAssertNil(Capture.write(shown: shown, windows: [], version: "0.37.0"))
    }

    func testTheModelCapturesNotifiesAndRemembersWhen() async throws {
        final class Notes: SpaceNotifying {
            var messages: [(id: String, title: String, body: String)] = []
            func post(space: String, title: String, body: String, target: String?) {}
            func postMessage(id: String, title: String, body: String) { messages.append((id, title, body)) }
        }
        let model = AppModel()
        let notes = Notes()
        model.spaceNotifier = notes
        XCTAssertNil(model.diagnosticsLastCapture)
        model.captureAppState(windows: [])
        XCTAssertNotNil(model.diagnosticsLastCapture)
        XCTAssertEqual(notes.messages.map(\.title), ["Diagnostics captured"])
        XCTAssertTrue(notes.messages[0].body.hasSuffix("Tell whoever is helping you this time."))
        let captures = try FileManager.default.contentsOfDirectory(atPath: Diagnostics.directory.appendingPathComponent("captures").path)
        XCTAssertEqual(captures.count, 1)
        XCTAssertFalse(model.diagnosticsOffered, "an older gateway: the capture is still taken")
    }

    // MARK: round 2

    func testDeletingTheRecordWhileRecordingStartsTheRecordingsAgain() throws {
        try FileManager.default.createDirectory(at: Diagnostics.directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Diagnostics.switchFile.path, contents: nil)
        Diagnostics.refresh()
        XCTAssertTrue(Diagnostics.isOn)
        XCTAssertNotNil(Diagnostics.recorder(for: 4))
        var notices = 0
        let token = NotificationCenter.default.addObserver(forName: Diagnostics.switched, object: nil, queue: nil) { _ in notices += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        Diagnostics.letGoForDelete()
        XCTAssertTrue(Diagnostics.recorders.isEmpty)
        XCTAssertEqual(notices, 0, "not before the gateway has answered: the folder is about to go")
        Diagnostics.refresh()  // the gateway's answer, or the next poll: the switch is still on
        XCTAssertEqual(notices, 1, "each open conversation is told to start a new recording")
        Diagnostics.refresh()
        XCTAssertEqual(notices, 1, "once")
    }

    func testASampleNamesNoHomeFolder() {
        let report = """
            Path:            /Users/pat/Applications/Acme.app/Contents/MacOS/Acme
            Parent Process:  launchd
                0x100000000 - 0x100ffffff  com.example.app (1.0) /Users/pat/Applications/Acme.app/Contents/MacOS/Acme
                0x180000000 - 0x180ffffff  libsystem.dylib /usr/lib/system/libsystem.dylib
                0x190000000 - 0x190ffffff  helper /Users/someone-else/Library/helper
            """
        let clean = Capture.scrubbed(report, home: "/Users/pat")
        XCTAssertFalse(clean.contains("pat"))
        XCTAssertFalse(clean.contains("someone-else"))
        XCTAssertTrue(clean.contains("~/Applications/Acme.app/Contents/MacOS/Acme"))
        XCTAssertTrue(clean.contains("/usr/lib/system/libsystem.dylib"), "what names nobody is kept")
        XCTAssertEqual(Capture.scrubbed("x /Volumes/work/home/pat/a", home: "/Volumes/work/home/pat"), "x ~/a", "a home folder elsewhere")
    }
}
