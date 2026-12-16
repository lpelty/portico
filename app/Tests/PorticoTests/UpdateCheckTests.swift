import Foundation
import XCTest

@testable import Portico

/// v0.35.2: Check for Updates, from the app's menu and the services menu. No window, no real gateway.
@MainActor
final class UpdateCheckTests: XCTestCase {
    private final class Sent { var checks: [String?] = [] }

    private func connected(offers: Bool = true) -> (AppModel, Sent) {
        let model = AppModel()
        let sent = Sent()
        model.outbound = { if case .updateCheck(let m) = $0 { sent.checks.append(m.id) } }
        model.setConnection(.connected)
        model.apply(.hello(hello(offers: offers)))
        return (model, sent)
    }

    private func hello(offers: Bool) -> HelloServer {
        HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.35.2", epoch: "e",
            brand: Brand(name: "Acme", agentName: "Agent"), actions: [], roots: [], commands: [],
            capabilities: offers ? ["files", "update.check"] : ["files"], canUpdate: true)
    }

    func testAnUpdateFoundAsksAtOnceAndCancelKeepsTheNotice() {
        for place in [UpdateCheckPlace.menuBar, .services] {
            let (model, sent) = connected()
            model.checkForUpdate(from: place)
            XCTAssertTrue(model.checkingForUpdate)
            model.apply(.updateAvailable(UpdateAvailable(version: "0.57.0")))
            XCTAssertNil(model.updateAlert, "only the answer to the person's own check asks")
            model.apply(.updateChecked(UpdateChecked(version: "0.57.0", id: sent.checks[0])))
            XCTAssertEqual(model.updateAlert, .offer)
            XCTAssertFalse(model.checkingForUpdate)
            model.updateAlert = nil  // Cancel
            XCTAssertEqual(model.offeredUpdate, "0.57.0", "Update available stays, to click later")
            model.servicesMenuClosed()
            XCTAssertEqual(model.offeredUpdate, "0.57.0")
        }
    }

    func testTheSixHourlyCheckStaysQuiet() {
        let (model, _) = connected()
        model.apply(.updateAvailable(UpdateAvailable(version: "0.57.0")))
        XCTAssertNil(model.updateAlert)
        XCTAssertEqual(model.offeredUpdate, "0.57.0")
    }

    func testNoUpdateIsSaidWhereItWasAsked() {
        let (model, sent) = connected()
        model.apply(.updateAvailable(UpdateAvailable(version: "0.57.0")))
        model.checkForUpdate(from: .services)
        model.apply(.updateChecked(UpdateChecked(id: sent.checks[0])))
        XCTAssertEqual(model.updateCheck, .upToDate)
        XCTAssertNil(model.updateAlert)
        XCTAssertNil(model.offeredUpdate, "up to date and Update available never show together")
        model.servicesMenuClosed()
        XCTAssertNil(model.updateCheck, "the next opening offers the check again")

        model.checkForUpdate(from: .menuBar)
        model.apply(.updateChecked(UpdateChecked(id: sent.checks[1])))
        XCTAssertEqual(model.updateAlert, .upToDate)
        XCTAssertNil(model.updateCheck)
    }

    func testAFailedCheckSaysWhyAndKeepsTheNotice() {
        let (model, sent) = connected()
        model.apply(.updateAvailable(UpdateAvailable(version: "0.57.0")))
        let reason = "the update check exited 7: no network"
        model.checkForUpdate(from: .services)
        model.apply(.error(ErrorMessage(code: "gateway.error", message: "other", id: "not-ours")))
        XCTAssertTrue(model.checkingForUpdate)
        model.apply(.error(ErrorMessage(code: "update.check_failed", message: reason, id: sent.checks[0])))
        XCTAssertEqual(model.updateCheck, .failed(reason))
        XCTAssertEqual(model.offeredUpdate, "0.57.0")

        model.checkForUpdate(from: .menuBar)
        model.apply(.error(ErrorMessage(code: "update.check_failed", message: reason, id: sent.checks[1])))
        XCTAssertEqual(model.updateAlert, .failed(reason))
        XCTAssertEqual(UpdateCheckPresentation.reason(reason), "The update check exited 7: no network.")
    }

    func testOneCheckAtATimeAnswersWhereItWasLastAsked() {
        let (model, sent) = connected()
        model.checkForUpdate(from: .services)
        model.servicesMenuClosed()
        XCTAssertTrue(model.checkingForUpdate, "closing the menu does not lose the check")
        model.checkForUpdate(from: .menuBar)
        XCTAssertEqual(sent.checks.count, 1)
        model.apply(.updateChecked(UpdateChecked(id: sent.checks[0])))
        XCTAssertEqual(model.updateAlert, .upToDate)
    }

    func testNothingIsOfferedOrSentWithoutTheCapability() {
        let (model, sent) = connected(offers: false)
        XCTAssertFalse(model.offersUpdateCheck)
        model.checkForUpdate(from: .menuBar)
        XCTAssertTrue(sent.checks.isEmpty)
        XCTAssertNil(model.updateCheck)
    }

    func testAGatewayThatStopsAnswersAWaitingCheck() {
        let (model, _) = connected()
        model.checkForUpdate(from: .menuBar)
        model.setConnection(.disconnected)
        XCTAssertFalse(model.checkingForUpdate)
        XCTAssertEqual(model.updateAlert, .failed(UpdateCheckPresentation.gatewayStopped))
    }

    func testAServicesCheckCutOffByARestartStillSaysWhyOnceReconnected() {
        let (model, sent) = connected()
        model.checkForUpdate(from: .services)
        model.servicesMenuClosed()
        model.setConnection(.disconnected)
        model.setConnection(.connecting)
        model.setConnection(.connected)
        model.apply(.hello(hello(offers: true)))
        XCTAssertEqual(model.updateCheck, .failed(UpdateCheckPresentation.gatewayStopped), "read when the menu opens")
        model.checkForUpdate(from: .services)
        XCTAssertEqual(sent.checks.count, 2, "and the check can be asked again")
        XCTAssertTrue(model.checkingForUpdate)
    }

    func testTheFramesReadAsTheGatewayWritesThem() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func example(_ name: String) throws -> Data {
            try Data(contentsOf: root.appendingPathComponent("protocol/examples/\(name).json"))
        }
        guard case .updateCheck(let ask) = try JSONDecoder().decode(ClientMessage.self, from: example("client.update.check")),
              case .updateChecked(let answer) = try JSONDecoder().decode(ServerMessage.self, from: example("server.update.checked"))
        else { return XCTFail() }
        XCTAssertEqual(ask.id, answer.id)
        XCTAssertEqual(answer.version, "0.3.1")
    }
}
