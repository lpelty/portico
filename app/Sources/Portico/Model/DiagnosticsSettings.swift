import AppKit
import Foundation

/// v0.37 (PORT-169): the words of Settings → Gateway → Diagnostics, the Help menu's three items
/// and the notification after a capture. Pure, so they are tested without a window. The words
/// are the design's (screens ZN1 to ZN4).
enum DiagnosticsPresentation {
    static let sectionTitle = "Diagnostics"
    static let switchLabel = "Record diagnostics"
    static let switchHelp =
        "Keeps a record of what the app does, to trace a fault: clicks, key presses and timings. Never what you type or what is on screen. It stays on this Mac."
    static let captureLabel = "Capture app state"
    static let captureHelp =
        "Saves what the app is doing right now and marks the time, so whoever is helping can find it. Also in the Help menu, which works when the window does not respond."
    static let captureButton = "Capture now"
    static let saveButton = "Save a copy…"
    static let deleteButton = "Delete…"
    static let footnote =
        "Save a copy makes one file you can send to whoever is helping you. Turning recording off keeps what was recorded until you delete it."
    static let unreachable = "The gateway cannot be reached, so this cannot be changed now."
    static let deleteTitle = "Delete the diagnostic records?"
    static let deleteConfirm = "Delete"
    static let showInFinder = "Show in Finder"
    static let savedPrefix = "Saved to Downloads"
    static let menuRecord = "Record Diagnostics"
    static let menuCapture = "Capture App State"
    static let menuSettings = "Diagnostics Settings…"
    static let notificationTitle = "Diagnostics captured"

    /// "53 MB"; "Less than 1 MB" under half a megabyte; nothing is "0 MB".
    static func size(_ bytes: Int) -> String {
        if bytes <= 0 { return "0 MB" }
        if bytes < 500_000 { return "Less than 1 MB" }
        return "\(max(1, Int((Double(bytes) / 1_000_000).rounded()))) MB"
    }

    /// "Dec 12".
    static func day(_ instant: String?, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard let date = SessionTime.parse(instant) else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }

    /// "2:14 PM".
    static func clock(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        SessionTime.clock(date, calendar: calendar, locale: locale)
    }

    struct RecordRow: Equatable {
        var title: String
        var detail: String
        /// Save a copy and Delete: whenever something is kept.
        var hasRecord: Bool
    }

    /// The second row: `nil` while off with nothing recorded (the section is then the switch
    /// and the capture row only).
    static func recordRow(_ state: DiagnosticsState?, calendar: Calendar = .current, locale: Locale = .current) -> RecordRow? {
        guard let state, state.on || state.size > 0 else { return nil }
        let amount = size(state.size)
        if state.on {
            let since = day(state.since, calendar: calendar, locale: locale)
            var detail = "\(amount) on this Mac."
            if let limit = state.limitBytes { detail += " Past \(size(limit)) the oldest records are dropped." }
            return RecordRow(title: since.map { "Recording since \($0)" } ?? "Recording", detail: detail, hasRecord: state.size > 0)
        }
        let first = day(state.first, calendar: calendar, locale: locale)
        let last = day(state.last, calendar: calendar, locale: locale)
        var detail = "\(amount) kept on this Mac"
        if let first, let last {
            detail += first == last ? ", recorded \(first)." : ", recorded \(first) to \(last)."
        } else {
            detail += "."
        }
        return RecordRow(title: "Not recording", detail: detail, hasRecord: true)
    }

    /// "53 MB recorded since Dec 12 will be removed from this Mac. This can't be undone."
    static func deleteMessage(_ state: DiagnosticsState?, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let amount = size(state?.size ?? 0)
        let since = day(state?.first, calendar: calendar, locale: locale)
        let what = since.map { "\(amount) recorded since \($0)" } ?? "\(amount) recorded"
        return "\(what) will be removed from this Mac. This can't be undone."
    }

    /// The capture row's line: after a capture it begins "Last captured today at 2:14 PM."
    static func captureLine(last: Date?, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard let last else { return captureHelp }
        let when: String
        if calendar.isDate(last, inSameDayAs: now) {
            when = "today at \(clock(last, calendar: calendar, locale: locale))"
        } else {
            let day = SessionTime.day(
                last, withYear: !calendar.isDate(last, equalTo: now, toGranularity: .year), calendar: calendar, locale: locale)
            when = "\(day) at \(clock(last, calendar: calendar, locale: locale))"
        }
        return "Last captured \(when). \(captureHelp)"
    }

    /// The notification's second line: "2:14 PM. Tell whoever is helping you this time."
    static func notificationBody(at date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        "\(clock(date, calendar: calendar, locale: locale)). Tell whoever is helping you this time."
    }
}

extension AppModel {
    /// The gateway offers the switch (v0.37); an older one has only its command line.
    var diagnosticsOffered: Bool { hello?.capabilities.contains(DiagnosticsState.capability) == true }
    /// The switch can be changed now: the gateway offers it and is reachable (rule 12).
    var diagnosticsReachable: Bool { diagnosticsOffered && settingsConnected }
    /// Whether recording is on: what the gateway last said, else the switch file the app reads.
    var diagnosticsRecording: Bool { diagnostics?.on ?? Diagnostics.isOn }
    /// When the newest capture was taken: this run's, else what the gateway read from the folder.
    var diagnosticsLastCapture: Date? { lastCaptureAt ?? SessionTime.parse(diagnostics?.lastCapture) }

    /// Ask for the switch and the record as they are on disk now.
    func refreshDiagnostics() {
        guard diagnosticsReachable else { return }
        send(.diagnosticsGet(DiagnosticsGet(id: Self.requestId())))
    }

    func setDiagnostics(_ on: Bool) {
        guard diagnosticsReachable else { return }
        send(.diagnosticsSet(DiagnosticsSet(on: on, id: Self.requestId())))
    }

    /// Delete was confirmed. The app lets go of its open files first; what is still being
    /// recorded starts again on the new record at the next poll of the switch.
    func deleteDiagnostics() {
        guard diagnosticsReachable else { return }
        ScrollTrace.closeHandle()
        Diagnostics.letGoForDelete()
        diagnosticsSaved = nil
        send(.diagnosticsDelete(DiagnosticsDelete(id: Self.requestId())))
    }

    func applyDiagnostics(_ state: DiagnosticsState) {
        diagnostics = state
        // The app reads the switch file itself; do it now so writing starts or stops at once.
        Diagnostics.refresh()
    }

    /// Save a copy: one zip in Downloads. The zip is made off the main thread.
    func saveDiagnosticsCopy(to downloads: URL? = nil) {
        guard !diagnosticsSaving else { return }
        let folder = downloads
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let source = Diagnostics.directory
        diagnosticsSaving = true
        diagnosticsSaveFailed = nil
        Task { [weak self] in
            let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                Result { try DiagnosticsStore.saveCopy(from: source, to: folder) }
            }.value
            guard let self else { return }
            self.diagnosticsSaving = false
            switch result {
            case .success(let url): self.diagnosticsSaved = url
            case .failure: self.diagnosticsSaveFailed = "Couldn't save the copy to Downloads."
            }
        }
    }

    /// Capture app state: from Settings, the Help menu or its shortcut. The notification is
    /// posted as soon as the state is written, before the sample has finished.
    func captureAppState(windows: [NSWindow]? = nil, now: Date = Date()) {
        let shown = Capture.Shown(
            chat: selected, board: boardOpen, connection: "\(connection)",
            settingsOpen: !settingsTabsShowing.isEmpty, recording: Diagnostics.isOn)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        guard let taken = Capture.write(at: now, shown: shown, windows: windows ?? NSApp?.windows ?? [], version: version) else {
            spaceNotifier?.postMessage(
                id: "diagnostics.capture", title: "Couldn't capture diagnostics", body: "The diagnostics folder could not be written.")
            return
        }
        lastCaptureAt = taken.at
        spaceNotifier?.postMessage(
            id: "diagnostics.capture", title: DiagnosticsPresentation.notificationTitle,
            body: DiagnosticsPresentation.notificationBody(at: taken.at))
        Task { [weak self] in
            await Capture.sample(into: taken.folder)
            guard let self else { return }
            // The gateway adds the deployment's part, if it names one, and answers with the sizes.
            if self.diagnosticsReachable {
                self.send(.diagnosticsCapture(DiagnosticsCapture(capture: taken.name, id: Self.requestId())))
            }
        }
    }
}
