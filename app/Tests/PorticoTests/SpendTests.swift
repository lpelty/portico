import Foundation
import XCTest

@testable import Portico

/// v0.30: the month-to-date spend in the sidebar footer and its breakdown:
/// the figure's formats, the thresholds' levels, the callout's lines, and
/// the model keeping the latest `spend.summary`.
@MainActor
final class SpendTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func summary(
        total: Double = 412.8, today: Double = 18.4, thresholds: [Double] = [2200, 5000],
        rates: SpendSummary.Rates = .configured, plan: Bool = false, hasLedger: Bool = true
    ) -> SpendSummary {
        SpendSummary(
            hasLedger: hasLedger, month: "2026-11", total: total, today: today,
            models: [
                SpendModelRow(model: "claude-opus-5-5", name: "Opus 5.5", tokens: 41_200_000, input: 1, output: 1, cacheRead: 1, cacheWrite: 1, dollars: 1310.2),
                SpendModelRow(model: "claude-haiku-5-5", name: "Haiku 5.5", tokens: 9_800, input: 1, output: 1, cacheRead: 1, cacheWrite: 1, dollars: 1.9),
            ],
            chats: [SpendChat(chat: 7, dollars: 2.15)], thresholds: thresholds, rates: rates, plan: plan)
    }

    private func shown(_ summary: SpendSummary, chat: Int? = 7) -> SpendPresentation {
        SpendPresentation(summary, chat: chat, locale: english)
    }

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

    func testTheLevelFollowsTheThresholds() {
        XCTAssertEqual(shown(summary(total: 2199.99)).level, .plain)
        XCTAssertEqual(shown(summary(total: 2200)).level, .warning)
        XCTAssertEqual(shown(summary(total: 4999.99)).level, .warning)
        XCTAssertEqual(shown(summary(total: 5000)).level, .over)
        XCTAssertEqual(shown(summary(total: 9000, thresholds: [2200])).level, .warning, "one threshold has no second level")
        XCTAssertEqual(shown(summary(total: 9000, thresholds: [])).level, .plain)
    }

    func testTheCalloutsLines() {
        let spend = shown(summary())
        XCTAssertEqual(spend.title, "Spend · November")
        XCTAssertEqual(spend.totalLine, "$412.80 of $2,200")
        XCTAssertEqual(spend.today, "$18.40")
        XCTAssertEqual(spend.thisChat, "$2.15")
        XCTAssertEqual(spend.rows, [
            .init(id: "claude-opus-5-5", name: "Opus 5.5", tokens: "41.2M tokens", dollars: "$1,310.20"),
            .init(id: "claude-haiku-5-5", name: "Haiku 5.5", tokens: "9.8K tokens", dollars: "$1.90"),
        ])
        XCTAssertEqual(spend.spoken, "Spend this month: $412.80")
        XCTAssertEqual(shown(summary(thresholds: [])).totalLine, "$412.80", "no threshold: the total alone")
        XCTAssertEqual(shown(summary(thresholds: [2200.5])).totalLine, "$412.80 of $2,200.50")
        XCTAssertNil(shown(summary(), chat: 8).thisChat, "a chat with no spend this month has no line")
        XCTAssertNil(shown(summary(), chat: nil).thisChat)
    }

    func testAMonthTheAppCannotReadStillHasATitle() {
        var odd = summary()
        odd.month = "sometime"
        XCTAssertEqual(shown(odd).title, "Spend this month")
        XCTAssertEqual(SpendPresentation.monthName("2026-01", locale: english), "January")
        XCTAssertNil(SpendPresentation.monthName("2026-13", locale: english))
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

    func testTheFootnoteSaysWhereTheRatesCameFrom() {
        let covers = " Covers what ran through this app on this Mac."
        XCTAssertEqual(shown(summary(rates: .configured)).footnote, "Rates: from this deployment's config." + covers)
        XCTAssertEqual(shown(summary(rates: .list)).footnote, "Rates: list price. An estimate." + covers)
        XCTAssertEqual(
            shown(summary(rates: .mixed)).footnote,
            "Rates: this deployment's config where set, list price elsewhere. An estimate." + covers)
        XCTAssertEqual(
            shown(summary(rates: .list, plan: true)).footnote,
            "Rates: list price. An estimate. On a Claude subscription the plan is what is billed, not this figure." + covers)
    }

    func testTheModelKeepsTheLatestSummary() {
        let model = AppModel()
        model.outbound = { _ in }
        XCTAssertNil(model.spend)
        model.apply(.spendSummary(summary(total: 1)))
        model.apply(.spendSummary(summary(total: 2)))
        XCTAssertEqual(model.spend?.total, 2)
    }

    func testTheAppListsSpendV1AndDecodesTheFrame() throws {
        XCTAssertTrue(HelloClient.appCapabilities.contains("spend.v1"))
        let json = #"{"type":"spend.summary","ts":"2026-11-30T12:00:00Z","has_ledger":true,"month":"2026-11","total":3.5,"today":1.25,"models":[{"model":"m","name":"M","tokens":10,"input":1,"output":2,"cache_read":3,"cache_write":4,"dollars":3.5}],"chats":[{"chat":4,"dollars":3.5}],"thresholds":[2200,5000],"rates":"mixed","plan":true}"#
        guard case .spendSummary(let got) = try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8)) else {
            return XCTFail("spend.summary decodes into its case")
        }
        XCTAssertEqual(got.models.first?.cacheRead, 3)
        XCTAssertEqual(got.models.first?.cacheWrite, 4)
        XCTAssertEqual([got.total, got.today], [3.5, 1.25])
        XCTAssertEqual(got.rates, .mixed)
        XCTAssertTrue(got.plan && got.hasLedger)
    }
}

extension SpendTests {
    func testAGatewayWithoutSpendV1ClearsAnEarlierOnesSummary() {
        let model = AppModel()
        model.outbound = { _ in }
        func hello(_ capabilities: [String]) -> HelloServer {
            HelloServer(
                protocol: protocolVersion, gatewayVersion: "0.30.0", epoch: "e-\(capabilities.count)",
                brand: Brand(name: "Portico", agentName: "Agent"), actions: [], roots: [], commands: [], capabilities: capabilities)
        }
        model.apply(.hello(hello(["spend.v1"])))
        model.apply(.spendSummary(SpendSummary(hasLedger: true, month: "2026-11", total: 5, today: 1)))
        model.apply(.hello(hello(["spend.v1"])))
        XCTAssertEqual(model.spend?.total, 5, "a reconnect to a gateway that sends summaries keeps the figure until the next one")
        model.apply(.hello(hello([])))
        XCTAssertNil(model.spend)
    }
}

extension SpendTests {
    func testTheFigureIsOffUntilThePersonTurnsItOnAndTheChoiceIsKept() throws {
        let suite = "spend-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.spendShown, "off by default")
        let recorded = SpendSummary(hasLedger: true, month: "2026-11", total: 5, today: 1)
        XCTAssertFalse(SpendFigure.visible(setting: settings.spendShown, summary: recorded))
        settings.spendShown = true
        XCTAssertTrue(SpendFigure.visible(setting: settings.spendShown, summary: recorded))
        XCTAssertTrue(Settings(defaults: defaults).spendShown, "kept across launches")
        XCTAssertFalse(SpendFigure.visible(setting: true, summary: nil))
        XCTAssertFalse(
            SpendFigure.visible(setting: true, summary: SpendSummary(hasLedger: false, month: "2026-11", total: 0, today: 0)))
    }

    func testTheSettingsSectionIsThereOnlyOnAGatewayWithSpendV1() {
        XCTAssertEqual(GeneralSettingsPresentation.sectionTitles(capabilities: ["spend.v1"]), ["Folder", "Viewer", "Spend"])
        XCTAssertEqual(
            GeneralSettingsPresentation.sectionTitles(capabilities: ["spaces.v1", "spend.v1"]), ["Folder", "Viewer", "Spaces", "Spend"])
        XCTAssertFalse(GeneralSettingsPresentation.sectionTitles(capabilities: []).contains("Spend"))
    }
}
