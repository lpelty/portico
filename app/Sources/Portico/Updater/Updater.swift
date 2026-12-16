import AppKit
import Foundation

/// Self-update from the app (spec decision 14). "Update available"
/// relaunches this same binary in updater mode (`--update`): a small window
/// that runs `<gateway command> update` — which stops a running gateway,
/// runs the deployment's `update.run` and exits with its code — showing its
/// output as it comes. On success it reopens the app (without `--update`)
/// and quits; on failure it keeps the window with the log, what failed
/// above it, and Retry, Copy output and Open (v0.35.3). Portico owns the window and the relaunch; the deployment owns
/// the commands.
enum Updater {
    static let flag = "--update"
    /// `--wait-pid=<pid>`: the app that asked for the update. The updater
    /// waits for it to exit before running the update, so the old app
    /// cannot start the gateway again in the middle of it.
    ///
    /// One argument, never `--wait-pid <pid>` (v0.34.3). Launched with
    /// `--update --wait-pid <pid>` the updater had no window at all until
    /// its Dock icon was clicked, and the update, which the window starts,
    /// waited with it: AppKit took the bare pid for a file to open, and an
    /// app launched to open a file gets no first window from SwiftUI. Every
    /// argument the app adds starts with `-`. The two-argument form is
    /// still read and still stripped.
    static let waitFlag = "--wait-pid"
    /// How long the updater waits for the old app to quit.
    static let waitSeconds: Double = 30

    /// This launch is the updater's.
    static func isUpdaterLaunch(_ arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.dropFirst().contains(flag)
    }

    /// The arguments to launch the app again with (no program name): the
    /// ones it had, without `--update` and `--wait-pid` in either form (and
    /// without the `-psn_` serial LaunchServices adds), plus `--update` and
    /// `--wait-pid=<this pid>` when `updating`.
    static func relaunchArguments(
        _ arguments: [String] = CommandLine.arguments, updating: Bool,
        pid: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [String] {
        var kept: [String] = []
        var rest = arguments.dropFirst()[...]
        while let argument = rest.popFirst() {
            if argument == waitFlag {
                _ = rest.popFirst()
            } else if argument != flag && !argument.hasPrefix(waitFlag + "=") && !argument.hasPrefix("-psn_") {
                kept.append(argument)
            }
        }
        if updating { kept += [flag, "\(waitFlag)=\(pid)"] }
        return kept
    }

    /// The pid in `--wait-pid=<pid>` (or after `--wait-pid`), if any.
    static func waitPid(_ arguments: [String] = CommandLine.arguments) -> pid_t? {
        let rest = arguments.dropFirst()
        var text: String?
        if let joined = rest.first(where: { $0.hasPrefix(waitFlag + "=") }) {
            text = String(joined.dropFirst(waitFlag.count + 1))
        } else if let index = rest.firstIndex(of: waitFlag), index + 1 < arguments.count {
            text = arguments[index + 1]
        }
        guard let text, let pid = pid_t(text), pid > 0 else { return nil }
        return pid
    }

    /// Whether a process with `pid` still exists.
    static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// The name the updater window uses: the bundle's display name (an
    /// installed `.app` is named for the brand), else Portico.
    static func brandName(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = info?[key] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        }
        return "Portico"
    }

    /// The `.app` this process runs from, if it runs from one (a `swift
    /// run` build has none).
    static func appBundle(_ bundle: Bundle = .main) -> URL? {
        bundle.bundleURL.pathExtension == "app" ? bundle.bundleURL : nil
    }

    /// The main app's "Update available": start the updater and quit.
    @MainActor
    static func relaunchForUpdate() {
        launchSelf(arguments: relaunchArguments(updating: true)) { NSApp.terminate(nil) }
    }

    /// The updater's last step: open the app again, then quit.
    @MainActor
    static func reopenApp(thenQuit: Bool = true) {
        launchSelf(arguments: relaunchArguments(updating: false)) {
            if thenQuit { NSApp.terminate(nil) }
        }
    }

    /// Run `work` on the main thread from the run loop itself, not as a job
    /// on the main queue. The quit that follows a launch waits inside
    /// `terminate` for an answer the app's delegate sends from a main-actor
    /// task; the main queue starts no second job while one is running, so a
    /// quit called from a main-actor task waited for ever (v0.34.1).
    nonisolated static func onMainRunLoop(_ work: @escaping @MainActor () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { work() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// v0.34.2: put this app's windows above every other app's. The updater
    /// starts while the app that launched it is quitting, and the system
    /// then brings some third app forward; its window was left behind them.
    @MainActor
    static func comeForward() {
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        for window in NSApp.windows where window.canBecomeMain {
            window.orderFrontRegardless()
        }
    }

    /// Waits until no process with `pid` is left, for at most `seconds`.
    /// True when it is gone (or there was none to wait for); false when
    /// the time ran out with it still there.
    @discardableResult
    static func whenGone(_ pid: pid_t?, within seconds: Double = waitSeconds) async -> Bool {
        guard let pid else { return true }
        let deadline = Date().addingTimeInterval(seconds)
        while isRunning(pid) {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// Launch another instance of this app: through LaunchServices for an
    /// `.app` (a new instance, since this one is still running), else the
    /// executable directly.
    @MainActor
    private static func launchSelf(arguments: [String], then done: @escaping @MainActor () -> Void) {
        if let bundle = appBundle() {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = arguments
            NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { launched, _ in
                let pid = launched?.processIdentifier
                onMainRunLoop {
                    // v0.34.2: this app is the one in front, so it hands the
                    // front to what it launched; otherwise the new window
                    // opens behind every other app's.
                    if let pid, let other = NSRunningApplication(processIdentifier: pid) {
                        NSApp.yieldActivation(to: other)
                        other.activate()
                    }
                    done()
                }
            }
        } else if let executable = Bundle.main.executableURL {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            try? process.run()
            done()
        }
    }
}

/// What a failed update's window says (v0.35.3). Pure, so it is tested without a window.
enum UpdateFailure {
    /// The most problems shown above the log; the log has them all.
    static let shown = 4

    /// What the command itself marked as failed: each line that starts with ✗, with the
    /// `fix:` line right after it when there is one. A line said twice counts once, with the
    /// first `fix:` line either of them had.
    static func problems(in lines: [String]) -> [String] {
        var found: [(line: String, fix: String?)] = []
        for (index, line) in lines.enumerated() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("✗") else { continue }
            var fix: String?
            if index + 1 < lines.count {
                let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("fix:") { fix = next }
            }
            if let seen = found.firstIndex(where: { $0.line == text }) {
                found[seen].fix = found[seen].fix ?? fix
            } else {
                found.append((text, fix))
            }
        }
        return found.map { problem in problem.fix.map { "\(problem.line)\n\($0)" } ?? problem.line }
    }

    static func more(_ count: Int) -> String? {
        count > shown ? "\(count - shown) more in the output below" : nil
    }

    static let footer = "Retry the update, or copy the output if you need help with it."

    static let retry = "Retry update"
    static let copy = "Copy output"
    static let copied = "Copied"
}

/// Runs the update command and collects its output, line by line, for the
/// updater window.
@MainActor
final class UpdateRunner: ObservableObject {
    enum State: Equatable, Sendable {
        case idle
        case running
        case succeeded
        case failed(Int32)
        case couldNotStart(String)
    }

    @Published private(set) var lines: [String] = []
    @Published private(set) var state: State = .idle

    /// The whole output as one text: what the window shows and Copy output copies.
    var output: String { lines.joined(separator: "\n") }

    private let resolve: () throws -> URL
    private let arguments: [String]
    private let environment: [String: String]
    private let waitFor: pid_t?
    private let waitSeconds: Double
    private var partial = ""

    /// - Parameters:
    ///   - resolve: finds the command; by default the gateway command, as
    ///     the supervisor looks it up.
    ///   - arguments: `["update"]`.
    ///   - waitFor: the old app's pid (`--wait-pid`): the update runs only
    ///     once it has exited, so it cannot restart the gateway mid-update.
    init(
        resolve: (() throws -> URL)? = nil, arguments: [String] = ["update"],
        environment: [String: String]? = nil,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        waitFor: pid_t? = Updater.waitPid(), waitSeconds: Double = Updater.waitSeconds
    ) {
        self.waitFor = waitFor
        self.waitSeconds = waitSeconds
        if let resolve {
            self.resolve = resolve
        } else {
            self.resolve = { try GatewaySupervisor().resolveCommand() }
        }
        self.arguments = arguments
        let env = environment ?? ProcessInfo.processInfo.environment
        // The app's own folder (Info.plist, then PORTICO_HOME, then ~/.portico), so the
        // update stops and restarts the gateway this app runs, and bin/install keeps it.
        self.environment = GatewaySupervisor.childEnvironment(home: GatewaySupervisor.resolveHome(environment: env, infoDictionary: infoDictionary), base: env)
    }

    /// Run the command to its end; stdout and stderr arrive in `lines` as
    /// they are written. Returns the final state. Run again (Retry update),
    /// it starts over with an empty log.
    @discardableResult
    func run() async -> State {
        guard state != .running else { return state }
        lines = []
        partial = ""
        let command: URL
        do {
            command = try resolve()
        } catch {
            state = .couldNotStart("\(error)")
            lines.append("\(error)")
            return state
        }
        state = .running
        if let pid = waitFor, Updater.isRunning(pid) {
            lines.append("Waiting for the app to quit…")
            let deadline = Date().addingTimeInterval(waitSeconds)
            while Updater.isRunning(pid) {
                if Date() >= deadline {
                    let why = "The app (pid \(pid)) did not quit within \(Int(waitSeconds)) seconds; not updating."
                    lines.append(why)
                    state = .couldNotStart(why)
                    return state
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        lines.append("$ \(([command.path] + arguments).joined(separator: " "))")

        let process = Process()
        process.executableURL = command
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Output arrives on the pipe's queue and is handed to the main
        // actor in order; the stream ends at EOF, or a moment after the
        // command exits when something it started still holds the pipe.
        let (chunks, feed) = AsyncStream<Data>.makeStream()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                feed.finish()
            } else {
                feed.yield(data)
            }
        }
        let (exited, exit) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { finished in
            exit.yield(finished.terminationStatus)
            exit.finish()
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            feed.finish()
            state = .couldNotStart("could not run \(command.path): \(error.localizedDescription)")
            lines.append("could not run \(command.path): \(error.localizedDescription)")
            return state
        }
        // The write end is the child's now; closing ours lets the read end
        // see EOF when the child (and anything it started) is done.
        try? pipe.fileHandleForWriting.close()
        let reader = pipe.fileHandleForReading
        Task.detached {
            for await _ in exited {}
            try? await Task.sleep(for: .seconds(1))
            reader.readabilityHandler = nil
            feed.finish()
        }
        for await data in chunks {
            take(data)
        }
        process.waitUntilExit()
        let code = process.terminationStatus
        if !partial.isEmpty {
            lines.append(partial)
            partial = ""
        }
        state = code == 0 ? .succeeded : .failed(code)
        if code != 0 { lines.append("The update exited with code \(code).") }
        return state
    }

    private func take(_ data: Data) {
        partial += String(decoding: data, as: UTF8.self)
        while let newline = partial.firstIndex(of: "\n") {
            lines.append(String(partial[..<newline]).trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
            partial = String(partial[partial.index(after: newline)...])
        }
    }
}
