import AppKit
import XCTest

@testable import Portico

/// v0.34.1: "Update available" starts the updater and then quits the app.
/// The quit waits, inside `terminate`, for an answer the app's delegate
/// sends from a main-actor task (`applicationShouldTerminate` answers
/// "later"). That answer can only arrive if `terminate` was not itself
/// called from a job on the main queue: the queue does not start a second
/// job while one is running.
@MainActor
final class UpdaterQuitTests: XCTestCase {
    /// `terminate` waits in the modal-panel mode, which the main queue
    /// serves only once there is an application object.
    override func setUp() async throws { _ = NSApplication.shared }

    /// What `terminate` does while it waits: turn the run loop until the
    /// answer, sent from a main-actor task as the delegate sends it, arrives.
    private static func waitsForAMainActorAnswer(seconds: Double = 1) -> Bool {
        final class Box: @unchecked Sendable { var answered = false }
        let box = Box()
        Task { @MainActor in box.answered = true }
        let deadline = Date().addingTimeInterval(seconds)
        while !box.answered && Date() < deadline {
            RunLoop.current.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
        return box.answered
    }

    /// The fault, as it was: the quit called from a main-actor task (a job
    /// on the main queue) never gets its answer.
    func testAQuitFromInsideAMainActorTaskNeverGetsItsAnswer() async {
        let got = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                Task { @MainActor in done.resume(returning: Self.waitsForAMainActorAnswer(seconds: 0.5)) }
            }
        }
        XCTAssertFalse(got, "the main queue does not run a second job inside the first")
    }

    /// The fix: the updater's "then quit" step runs from the run loop, so
    /// the answer arrives while the quit waits for it.
    func testTheQuitAfterTheUpdaterStartsGetsItsAnswer() async {
        let got = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            // From another thread, as the launch's completion arrives.
            DispatchQueue.global().async {
                Updater.onMainRunLoop { done.resume(returning: Self.waitsForAMainActorAnswer()) }
            }
        }
        XCTAssertTrue(got)
    }
}
