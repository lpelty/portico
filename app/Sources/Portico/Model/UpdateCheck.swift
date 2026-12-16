import Foundation

/// Where the person asked for an update check (v0.35.2), and so where its answer shows.
enum UpdateCheckPlace: Equatable, Sendable {
    case menuBar, services
}

/// A check the person asked for: running, or the answer the services menu shows in the button's place.
enum UpdateCheckState: Equatable, Sendable {
    case checking(id: String, place: UpdateCheckPlace)
    case upToDate
    case failed(String)
}

/// What the window says about updates.
enum UpdateAlert: Equatable, Sendable {
    /// The question before an update, from the strip's Update available or a check that found one.
    case offer
    /// A menu bar check's other answers.
    case upToDate
    case failed(String)
}

/// The words of Check for Updates. Pure, so they are tested without a window.
enum UpdateCheckPresentation {
    static let menuTitle = "Check for Updates…"
    static let buttonTitle = "Check for updates"
    static let checking = "Checking…"
    static let failedTitle = "Couldn't check for updates"
    static let gatewayStopped = "the gateway stopped before the check finished"

    static func upToDate(_ brand: String) -> String { "\(brand) is up to date" }

    /// The gateway's reason as a sentence of its own.
    static func reason(_ message: String) -> String {
        let text = message.prefix(1).uppercased() + message.dropFirst()
        return text.hasSuffix(".") ? text : text + "."
    }
}

extension AppModel {
    enum UpdateCheckOutcome: Equatable {
        case found, upToDate
        case failed(String)
    }

    /// The deployment can check for an update and install it; else neither control shows.
    var offersUpdateCheck: Bool {
        hello?.capabilities.contains(UpdateCheck.capability) ?? false
    }

    var checkingForUpdate: Bool {
        if case .checking? = updateCheck { return true }
        return false
    }

    /// Check for Updates. One at a time: asked again from the other place, the running
    /// check answers there.
    func checkForUpdate(from place: UpdateCheckPlace) {
        guard connection == .connected, offersUpdateCheck else { return }
        if case .checking(let id, _)? = updateCheck {
            updateCheck = .checking(id: id, place: place)
            return
        }
        let id = Self.requestId()
        updateCheck = .checking(id: id, place: place)
        send(.updateCheck(UpdateCheck(id: id)))
    }

    /// The gateway answered request `id`. An update found asks at once, wherever the
    /// person asked; Cancel leaves the strip's Update available (`offeredUpdate`).
    func finishUpdateCheck(id: String?, _ outcome: UpdateCheckOutcome) {
        guard case .checking(let pending, let place)? = updateCheck, pending == id else { return }
        updateCheck = nil
        switch (outcome, place) {
        case (.found, _): updateAlert = .offer
        case (.upToDate, .menuBar): updateAlert = .upToDate
        case (.upToDate, .services): updateCheck = .upToDate
        case (.failed(let reason), .menuBar): updateAlert = .failed(reason)
        case (.failed(let reason), .services): updateCheck = .failed(reason)
        }
    }

    /// The connection ended: a check still running gets no answer.
    func endUpdateCheck() {
        guard case .checking(let id, _)? = updateCheck else { return }
        finishUpdateCheck(id: id, .failed(UpdateCheckPresentation.gatewayStopped))
    }

    /// The services menu closed: its next opening offers the check again, not an old answer.
    func servicesMenuClosed() {
        if !checkingForUpdate { updateCheck = nil }
    }
}
