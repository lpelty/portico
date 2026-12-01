import Foundation
import XCTest

@testable import Portico

/// v0.30.1: the month's spend in the sidebar footer and its breakdown, as a
/// deployment's source handed it over: the figure's formats, the thresholds'
/// levels, the callout's lines, the footer's three states, and the Spend
/// switch reaching the gateway.
@MainActor
final class SpendTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func summary(
        total: Double = 412.8, today: Double = 18.4, thresholds: [Double] = [2200, 5000],
        note: String? = "List prices, less ten percent", asOf: String? = "2026-11-30T16:59:30Z"
    ) -> SpendSummary {
        SpendSummary(
            reported: true, month: "2026-11", total: total, today: today,
            models: [
                SpendModelRow(name: "Opus 5.5", tokens: 41_200_000, dollars: 1310.2),
                SpendModelRow(name: "Haiku 5.5", tokens: 9_800, dollars: 1.9),
            ],
            thresholds: thresholds, note: note, asOf: asOf)
    }

    private func shown(_ summary: SpendSummary) -> SpendPresentation {
        SpendPresentation(summary, locale: english, timeZone: newYork)
    }

    /// The system puts a narrow no-break space before "AM"; the tests read a plain one.
    private func plain(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "\u{202F}", with: " ")
    }

    private func hello(_ capabilities: [String]) -> HelloServer {
        HelloServer(
            protocol: protocolVersion, gatewayVersion: "0.30.1", epoch: "e-\(capabilities.count)",
            brand: Brand(name: "Portico", agentName: "Agent"), actions: [], roots: [], commands: [], capabilities: capabilities)
    }

    // MARK: - formats

    func testTheFooterFigureShowsCentsUnderAThousandAndWholeDollarsFromThere() {
        XCTAssertEqual(SpendPresentation.figure(0), "$0.00")
        XCTAssertEqual(SpendPresentation.figure(412.8), "$412.80")
        XCTAssertEqual(SpendPresentation.figure(999.99), "$999.99")
        XCTAssertEqual(SpendPresentation.figure(999.996), "$1,000")
        XCTAssertEqual(SpendPresentation.figure(1240.4), "$1,240")
        XCTAssertEqual(SpendPresentation.figure(2893.5), "$2,894")
        XCTAssertEqual(SpendPresentation.figure(-1), "$0.00")
        XCTAssertEqual(shown(summary()).figure, "$412.80")
    }

    func testTheLevelFollowsTheHandedThresholds() {
        XCTAssertEqual(shown(summary(total: 2199.99)).level, .plain)
        XCTAssertEqual(shown(summary(total: 2200)).level, .warning)
        XCTAssertEqual(shown(summary(total: 4999.99)).level, .warning)
        XCTAssertEqual(shown(summary(total: 5000)).level, .over)
        XCTAssertEqual(shown(summary(total: 9000, thresholds: [2200])).level, .warning, "one threshold has no second level")
        XCTAssertEqual(shown(summary(total: 9000, thresholds: [])).level, .plain)
    }

    func testTokenCounts() {
        XCTAssertEqual(SpendPresentation.tokens(0), "0")
        XCTAssertEqual(SpendPresentation.tokens(950), "950")
        XCTAssertEqual(SpendPresentation.tokens(1_000), "1K")
        XCTAssertEqual(SpendPresentation.tokens(9_800), "9.8K")
        XCTAssertEqual(SpendPresentation.tokens(999_960), "1M")
        XCTAssertEqual(SpendPresentation.tokens(41_200_000), "41.2M")
        XCTAssertEqual(SpendPresentation.tokens(1_300_000_000), "1.3B")
    }

    // MARK: - the breakdown (criterion 6)

    func testTheBreakdownShowsWhatWasHanded() throws {
        let spend = shown(summary())
        XCTAssertEqual(spend.title, "Spend · November")
        XCTAssertEqual(spend.totalLine, "$412.80 of $2,200")
        XCTAssertEqual(spend.today, "$18.40")
        XCTAssertEqual(spend.rows, [
            .init(id: "0", name: "Opus 5.5", tokens: "41.2M tokens", dollars: "$1,310.20"),
            .init(id: "1", name: "Haiku 5.5", tokens: "9.8K tokens", dollars: "$1.90"),
        ])
        XCTAssertEqual(spend.note, "List prices, less ten percent")
        // 16:59 UTC is 11:59 in New York; the system words the date its own way ("Nov 30 at 11:59 AM").
        let workedOut = try XCTUnwrap(plain(spend.workedOut))
        XCTAssertTrue(workedOut.hasPrefix("Worked out Nov 30"), workedOut)
        XCTAssertTrue(workedOut.hasSuffix("11:59 AM"), workedOut)
        XCTAssertEqual(spend.spoken, "Spend this month: $412.80")
        XCTAssertEqual(shown(summary(thresholds: [])).totalLine, "$412.80", "no threshold: the total alone")
        XCTAssertEqual(shown(summary(thresholds: [2200.5])).totalLine, "$412.80 of $2,200.50")
    }

    func testTheBreakdownLeavesOutANoteOrATimeItWasNotGiven() {
        XCTAssertNil(shown(summary(note: nil)).note)
        XCTAssertNil(shown(summary(note: "  ")).note)
        XCTAssertNil(shown(summary(asOf: nil)).workedOut)
        XCTAssertNil(shown(summary(asOf: "sometime")).workedOut)
    }

    func testTwoRowsWithOneNameAreBothShown() {
        var twice = summary()
        twice.models = [
            SpendModelRow(name: "Opus 5.5", tokens: 10, dollars: 1), SpendModelRow(name: "Opus 5.5", tokens: 20, dollars: 2),
        ]
        XCTAssertEqual(Set(shown(twice).rows.map(\.id)).count, 2)
    }

    func testAMonthTheAppCannotReadStillHasATitle() {
        var odd = summary()
        odd.month = "sometime"
        XCTAssertEqual(shown(odd).title, "Spend this month")
        odd.month = nil
        XCTAssertEqual(shown(odd).title, "Spend this month")
        XCTAssertEqual(SpendPresentation.monthName("2026-01", locale: english), "January")
        XCTAssertNil(SpendPresentation.monthName("2026-13", locale: english))
    }

    // MARK: - the footer's three states (criterion 5)

    func testTheFooterShowsNothingAPlaceholderOrTheFigure() {
        let none = SpendSummary(reported: false)
        let zero = SpendSummary(reported: true, month: "2026-12", total: 0, today: 0, asOf: "2026-12-01T00:00:05Z")
        XCTAssertEqual(SpendFigure.shows(setting: false, capable: true, summary: summary()), .nothing, "off: nothing, as before")
        XCTAssertEqual(SpendFigure.shows(setting: false, capable: true, summary: none), .nothing)
        XCTAssertEqual(SpendFigure.shows(setting: true, capable: true, summary: none), .placeholder, "on, no source: never an empty footer")
        XCTAssertEqual(SpendFigure.shows(setting: true, capable: true, summary: nil), .placeholder)
        XCTAssertEqual(SpendFigure.shows(setting: true, capable: true, summary: summary()), .figure)
        XCTAssertEqual(SpendFigure.shows(setting: true, capable: true, summary: zero), .figure)
        XCTAssertEqual(shown(zero).figure, "$0.00", "a reported month with no spend is a figure, not the placeholder")
        XCTAssertEqual(SpendFigure.shows(setting: true, capable: false, summary: nil), .nothing, "a gateway without spend.v1")
        XCTAssertEqual(SpendFigure.placeholder, "\u{2014}")
        XCTAssertEqual(SpendFigure.placeholderTip, "No spend source is attached")
    }

    func testTheFigureIsOffUntilThePersonTurnsItOnAndTheChoiceIsKept() throws {
        let suite = "spend-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.spendShown, "off by default")
        settings.spendShown = true
        XCTAssertTrue(Settings(defaults: defaults).spendShown, "kept across launches")
    }

    func testTheSettingsSectionIsThereOnlyOnAGatewayWithSpendV1() {
        XCTAssertEqual(GeneralSettingsPresentation.sectionTitles(capabilities: ["spend.v1"]), ["Folder", "Viewer", "Spend"])
        XCTAssertEqual(
            GeneralSettingsPresentation.sectionTitles(capabilities: ["spaces.v1", "spend.v1"]), ["Folder", "Viewer", "Spaces", "Spend"])
        XCTAssertFalse(GeneralSettingsPresentation.sectionTitles(capabilities: []).contains("Spend"))
    }

    // MARK: - the model

    func testTheModelKeepsTheLatestSummary() {
        let model = AppModel()
        model.outbound = { _ in }
        XCTAssertNil(model.spend)
        model.apply(.spendSummary(summary(total: 1)))
        model.apply(.spendSummary(SpendSummary(reported: false)))
        XCTAssertEqual(model.spend?.reported, false, "a restarted gateway's 'no source' replaces the old figure")
        model.apply(.spendSummary(summary(total: 2)))
        XCTAssertEqual(model.spend?.total, 2)
    }

    func testAGatewayWithoutSpendV1ClearsAnEarlierOnesSummary() {
        let model = AppModel()
        model.outbound = { _ in }
        model.apply(.hello(hello(["spend.v1"])))
        model.apply(.spendSummary(summary(total: 5)))
        model.apply(.hello(hello(["spend.v1"])))
        XCTAssertEqual(model.spend?.total, 5, "a reconnect to a gateway that sends summaries keeps the figure until the next one")
        model.apply(.hello(hello([])))
        XCTAssertNil(model.spend)
    }

    func testTheAppListsSpendV1AndDecodesBothShapesOfTheFrame() throws {
        XCTAssertTrue(HelloClient.appCapabilities.contains("spend.v1"))
        let full = #"{"type":"spend.summary","ts":"2026-11-30T12:00:00Z","reported":true,"month":"2026-11","total":3.5,"today":1.25,"models":[{"name":"M","tokens":10,"dollars":3}],"thresholds":[2200,5000],"note":"List prices","as_of":"2026-11-30T11:59:30Z"}"#
        guard case .spendSummary(let got) = try JSONDecoder().decode(ServerMessage.self, from: Data(full.utf8)) else {
            return XCTFail("spend.summary decodes into its case")
        }
        XCTAssertTrue(got.reported)
        XCTAssertEqual(got.models, [SpendModelRow(name: "M", tokens: 10, dollars: 3)])
        XCTAssertEqual([got.total, got.today], [3.5, 1.25])
        XCTAssertEqual([got.month, got.note, got.asOf], ["2026-11", "List prices", "2026-11-30T11:59:30Z"])
        let none = #"{"type":"spend.summary","ts":"2026-11-30T12:00:00Z","reported":false,"total":0,"today":0,"models":[],"thresholds":[]}"#
        guard case .spendSummary(let empty) = try JSONDecoder().decode(ServerMessage.self, from: Data(none.utf8)) else {
            return XCTFail("a summary with no source decodes too")
        }
        XCTAssertFalse(empty.reported)
        XCTAssertNil(empty.month)
        XCTAssertNil(empty.asOf)
    }

    // MARK: - the switch reaches the gateway (criterion 4)

    private func spendSettings(_ sent: [ClientMessage]) -> [Bool] {
        sent.compactMap { if case .spendSettings(let m) = $0 { m.enabled } else { nil } }
    }

    func testTheGatewayHearsTheSwitchAtConnectAndOnEachChange() throws {
        let suite = "spend-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let model = AppModel(settings: settings)
        var sent: [ClientMessage] = []
        model.outbound = { sent.append($0) }
        model.apply(.hello(hello(["spend.v1"])))
        XCTAssertEqual(spendSettings(sent), [false], "at connect, off by default")
        settings.spendShown = true
        XCTAssertEqual(spendSettings(sent), [false, true], "the new value, not the one before the change")
        settings.spendShown = false
        XCTAssertEqual(spendSettings(sent), [false, true, false])
        settings.spendShown = true
        model.apply(.hello(hello(["spend.v1"])))
        XCTAssertEqual(spendSettings(sent).last, true, "a reconnect says how it stands")
    }

    func testAGatewayWithoutSpendV1IsNotSentTheSwitch() throws {
        let suite = "spend-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let model = AppModel(settings: settings)
        var sent: [ClientMessage] = []
        model.outbound = { sent.append($0) }
        model.apply(.hello(hello([])))
        settings.spendShown = true
        XCTAssertEqual(spendSettings(sent), [])
    }

    func testTheSwitchMessagesWireShape() throws {
        let data = try JSONEncoder().encode(ClientMessage.spendSettings(SpendSettings(enabled: true, ts: "2026-11-30T12:00:00Z")))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(raw["type"] as? String, "spend.settings")
        XCTAssertEqual(raw["enabled"] as? Bool, true)
        XCTAssertEqual(Set(raw.keys), ["type", "enabled", "ts"])
    }
}
