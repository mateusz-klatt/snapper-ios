import SwiftUI
import XCTest
@testable import Snapper

/// Coverage for the equity-plane and calculation-history sections of
/// the P&L timeline: the pure derivations in ``PnlTimelineDetails``
/// and ``PnlEquityHonestyNote``, plus hosted renders of
/// ``PnlEquitySection``, ``PnlCalculationHistorySection`` and the full
/// ``PnlTimelineView`` so every new section body runs in a live window.
@MainActor
final class PnlTimelineDetailsTests: XCTestCase {

    private static let base = Date(timeIntervalSince1970: 1_700_000_000)

    private var window: UIWindow?
    private var defaultsSuite: (name: String, defaults: UserDefaults)?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window?.windowScene = nil
        window = nil
        if let defaultsSuite {
            defaultsSuite.defaults.removePersistentDomain(forName: defaultsSuite.name)
        }
        defaultsSuite = nil
        try await super.tearDown()
    }

    func testLatestSampledPointSkipsTrailingWithheldPoints() {
        let sampled = makePoint(equity: 100, drawdown: 0.1)
        let withheld = makePoint()
        let points = [makePoint(equity: 50), sampled, withheld]

        XCTAssertEqual(PnlTimelineDetails.latestSampledPoint(points)?.equity, 100)
        XCTAssertNil(PnlTimelineDetails.latestSampledPoint([withheld]))
        XCTAssertNil(PnlTimelineDetails.latestSampledPoint([]))
    }

    func testLatestSampledPointAcceptsAnySingleEquityPlaneValue() {
        XCTAssertNotNil(PnlTimelineDetails.latestSampledPoint([makePoint(cash: 1)]))
        XCTAssertNotNil(PnlTimelineDetails.latestSampledPoint([makePoint(positionValue: 1)]))
        XCTAssertNotNil(PnlTimelineDetails.latestSampledPoint([makePoint(drawdown: 0)]))
    }

    func testMaxDrawdownIgnoresWithheldPoints() {
        let points = [makePoint(drawdown: 0.05), makePoint(), makePoint(drawdown: 0.2), makePoint(drawdown: 0.1)]
        XCTAssertEqual(PnlTimelineDetails.maxDrawdown(points), 0.2)
        XCTAssertNil(PnlTimelineDetails.maxDrawdown([makePoint()]))
    }

    func testHonestyNotesEmptyForCleanCoverage() {
        XCTAssertEqual(PnlTimelineDetails.honestyNotes(makeCoverage()), [])
        XCTAssertFalse(PnlTimelineDetails.showsFlowsCaveat(makeCoverage()))
    }

    func testHonestyNotesListEveryCaveatInOrder() {
        let coverage = makeCoverage(
            venueScope: "spot_only",
            externalFlowsAdjusted: false,
            convertedFrom: "USD",
            conversionRateSource: "binance",
            conversionWithheldMinutes: 3,
            drawdownWithheldReason: "converted_basis"
        )
        XCTAssertEqual(PnlTimelineDetails.honestyNotes(coverage), [
            .spotOnly,
            .flowsUnadjusted,
            .restatedFrom("USD"),
            .pricedOn("binance"),
            .conversionWithheld(3),
            .drawdownConverted,
        ])
        XCTAssertTrue(PnlTimelineDetails.showsFlowsCaveat(coverage))
    }

    func testHonestyNotesSkipAdjustedFlowsAndOtherScopes() {
        let coverage = makeCoverage(venueScope: "all_venues", externalFlowsAdjusted: true)
        XCTAssertEqual(PnlTimelineDetails.honestyNotes(coverage), [])
    }

    func testHonestyNoteTextResolvesTemplates() {
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(
            PnlEquityHonestyNote.spotOnly.text(language: .en, locale: locale),
            "Spot venue only — balances held on other venues are excluded."
        )
        XCTAssertEqual(
            PnlEquityHonestyNote.flowsUnadjusted.text(language: .en, locale: locale),
            "External deposits and withdrawals are not adjusted out."
        )
        XCTAssertEqual(
            PnlEquityHonestyNote.restatedFrom("USD").text(language: .en, locale: locale),
            "These figures are restated from USD at each minute's close, not sampled natively in this currency."
        )
        XCTAssertEqual(
            PnlEquityHonestyNote.pricedOn("binance").text(language: .en, locale: locale),
            "Priced on binance."
        )
        XCTAssertEqual(
            PnlEquityHonestyNote.conversionWithheld(4).text(language: .en, locale: locale),
            "Minutes dropped for want of a proven close: 4."
        )
        XCTAssertEqual(
            PnlEquityHonestyNote.drawdownConverted.text(language: .en, locale: locale),
            "Drawdown is withheld on a converted basis, because the running peak is tracked in the sampled currency."
        )
    }

    func testCoverageBasisLineJoinsKnownParts() {
        let coverage = makeCoverage(
            firstMinute: Self.base,
            lastMinute: Self.base.addingTimeInterval(60),
            sampleCalcVersion: "eq.2",
            valuationBasis: "mark"
        )
        let line = PnlTimelineDetails.coverageBasisLine(coverage) { date in
            String(Int(date.timeIntervalSince1970))
        }
        XCTAssertEqual(line, "mark · eq.2 · 1700000000 · 1700000060")
        XCTAssertNil(PnlTimelineDetails.coverageBasisLine(makeCoverage()) { _ in "x" })
    }

    func testCatalogKeysForHistoryStatusesAndReasons() throws {
        XCTAssertEqual(
            PnlTimelineDetails.executionHistoryStatusKey(.asRecorded),
            "positions.timeline.executionHistory.statuses.as_recorded"
        )
        XCTAssertEqual(
            PnlTimelineDetails.executionHistoryStatusKey(.operatorCorrected),
            "positions.timeline.executionHistory.statuses.operator_corrected"
        )
        XCTAssertEqual(
            PnlTimelineDetails.correctionReasonKey(.unwitnessedPhantom),
            "positions.timeline.executionHistory.reasons.unwitnessed_phantom"
        )
        XCTAssertEqual(
            PnlTimelineDetails.correctionReasonKey(.unwitnessedLegacyLineage),
            "positions.timeline.executionHistory.reasons.unwitnessed_legacy_lineage"
        )
        XCTAssertEqual(LocaleStrings.localized(
            PnlTimelineDetails.executionHistoryStatusKey(.operatorCorrected),
            in: .en
        ), "Corrected by operator")
    }

    func testVerbatimScopeAndRateSourceLabels() {
        XCTAssertEqual(PnlTimelineDetails.correctionScopeLabel(makeCorrection()), "kraken #42")
        let source = PnlFxRateSourceData(
            sourceCurrency: "USDT",
            valuationCurrency: "USD",
            baseCurrency: "USDT",
            quoteCurrency: "USD",
            exchange: "kraken"
        )
        XCTAssertEqual(PnlTimelineDetails.rateSourceLabel(source), "USDT → USD · USDT/USD@kraken")
    }

    func testEquitySectionRendersSampledAndUnsampledCoverage() throws {
        let appState = try makeAppState(api: MockAPIClient())
        let sampled = makeCoverage(
            sampled: true,
            externalFlowsAdjusted: false,
            completeMinutes: 1_440,
            firstMinute: Self.base,
            convertedFrom: "USD",
            conversionWithheldMinutes: 2
        )
        let points = [makePoint(equity: 1_000, cash: 400, positionValue: 600, drawdown: 0.12), makePoint()]
        let root = try host(VStack {
            PnlEquitySection(coverage: sampled, points: points, valuationCcy: "EUR")
            PnlEquitySection(coverage: makeCoverage(), points: [], valuationCcy: "USD")
            PnlEquitySection(coverage: makeCoverage(sampled: true), points: [makePoint()], valuationCcy: "USD")
        }, appState: appState)
        XCTAssertNotNil(root.window)
    }

    func testCalculationHistoryRendersWithAndWithoutCorrections() throws {
        let appState = try makeAppState(api: MockAPIClient())
        let corrected = makeSeries(
            points: [],
            history: PnlExecutionHistoryData(status: .operatorCorrected, corrections: [makeCorrection()]),
            rateSources: [PnlFxRateSourceData(
                sourceCurrency: "USDT",
                valuationCurrency: "USD",
                baseCurrency: "USDT",
                quoteCurrency: "USD",
                exchange: "kraken"
            )]
        )
        let root = try host(VStack {
            PnlCalculationHistorySection(data: corrected)
            PnlCalculationHistorySection(data: makeSeries(points: []))
        }, appState: appState)
        XCTAssertNotNil(root.window)
    }

    /// The full timeline renders the new sections in both the populated
    /// and the empty-series branch.
    func testTimelineHostsNewSectionsForPopulatedAndEmptySeries() async throws {
        for points in [[makePoint(equity: 10, drawdown: 0.01)], []] {
            let api = MockAPIClient()
            let fetched = expectation(description: "series fetched")
            fetched.assertForOverFulfill = false
            let series = makeSeries(
                points: points,
                coverage: makeCoverage(sampled: true),
                history: PnlExecutionHistoryData(status: .operatorCorrected, corrections: [makeCorrection()])
            )
            api.fetchPnlSeriesHandler = { _, _, _, _, _, _ in
                fetched.fulfill()
                return series
            }
            let appState = try makeAppState(api: api)
            appState.availableWallets = [makeWallet()]
            appState.selectedWalletPublicId = "wallet-1"

            let root = try host(
                PnlTimelineView(staleOpenPositions: []) {},
                appState: appState
            )
            await fulfillment(of: [fetched], timeout: 5)
            try await Task.sleep(for: .milliseconds(100))
            root.layoutIfNeeded()
            XCTAssertNotNil(root.window)
        }
    }

    private func makeAppState(api: MockAPIClient) throws -> AppState {
        let suite = "PnlTimelineDetailsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if let defaultsSuite {
            defaultsSuite.defaults.removePersistentDomain(forName: defaultsSuite.name)
        }
        defaultsSuite = (suite, defaults)
        let appState = AppState(userDefaults: defaults, apiClientProvider: { api })
        appState.locale = .us
        return appState
    }

    private func host<Content: View>(_ content: Content, appState: AppState) throws -> UIView {
        let auth = AuthService(session: .shared)
        let webSocket = WebSocketManager(
            authService: auth,
            taskFactory: FakeWebSocketTaskFactory(task: FakeWebSocketTask()),
            sleeper: FakeSleeper()
        )
        let controller = UIHostingController(rootView: content
            .environment(appState)
            .environmentObject(auth)
            .environmentObject(webSocket)
            .environment(\.locale, appState.locale.nativeLocale))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hostedWindow = UIWindow(windowScene: scene)
        hostedWindow.rootViewController = controller
        hostedWindow.makeKeyAndVisible()
        window?.isHidden = true
        window = hostedWindow
        controller.view.layoutIfNeeded()
        return controller.view
    }

    private func makeWallet() -> WalletInfo {
        return WalletInfo(
            type: nil,
            sequenceId: 1,
            publicId: "wallet-1",
            timestamp: Self.base,
            sessionId: "session-1",
            topic: nil,
            label: "Main",
            description: nil,
            isPaper: false
        )
    }

    private func makeCorrection() -> PnlExecutionCorrectionData {
        return PnlExecutionCorrectionData(
            correctionPublicId: "corr-1",
            targetExecutionPublicId: "exec-1",
            exchange: "kraken",
            scopeSequence: 42,
            reason: .unwitnessedPhantom,
            correctionTime: Self.base
        )
    }

    private func makeCoverage(
        sampled: Bool = false,
        venueScope: String? = nil,
        externalFlowsAdjusted: Bool? = nil,
        completeMinutes: Int = 0,
        firstMinute: Date? = nil,
        lastMinute: Date? = nil,
        sampleCalcVersion: String? = nil,
        valuationBasis: String? = nil,
        convertedFrom: String? = nil,
        conversionRateSource: String? = nil,
        conversionWithheldMinutes: Int = 0,
        drawdownWithheldReason: String? = nil
    ) -> PnlEquityCoverageData {
        return PnlEquityCoverageData(
            sampled: sampled,
            venueScope: venueScope,
            externalFlowsAdjusted: externalFlowsAdjusted,
            completeMinutes: completeMinutes,
            firstMinute: firstMinute,
            lastMinute: lastMinute,
            sampleCalcVersion: sampleCalcVersion,
            valuationBasis: valuationBasis,
            convertedFrom: convertedFrom,
            conversionRateSource: conversionRateSource,
            conversionWithheldMinutes: conversionWithheldMinutes,
            drawdownWithheldReason: drawdownWithheldReason
        )
    }

    private func makePoint(
        equity: Double? = nil,
        cash: Double? = nil,
        positionValue: Double? = nil,
        drawdown: Double? = nil
    ) -> PnlTimelinePointData {
        return PnlTimelinePointData(
            pointTime: Self.base,
            realizedPnl: 1.0,
            feePnl: 0.0,
            accrualPnl: 0.0,
            unrealizedPnl: 1.0,
            netPnl: 2.0,
            equity: equity,
            cash: cash,
            positionValue: positionValue,
            drawdown: drawdown,
            valuationStatus: .complete,
            incompletenessReasons: [],
            perInstrument: [],
            attribution: [],
            carriedInputs: nil,
            maxCarryAgeMinutes: nil,
            totalRoundingAdjusted: nil,
            totalDeviationUlps: nil,
            absorberDeviationUlps: nil,
            instrumentAbsorberId: nil,
            attributionAbsorberKey: nil
        )
    }

    private func makeSeries(
        points: [PnlTimelinePointData],
        coverage: PnlEquityCoverageData? = nil,
        history: PnlExecutionHistoryData = PnlExecutionHistoryData(status: .asRecorded, corrections: []),
        rateSources: [PnlFxRateSourceData] = []
    ) -> PnlSeriesData {
        return PnlSeriesData(
            type: nil,
            sequenceId: 1,
            publicId: "pnl-1",
            timestamp: Self.base,
            sessionId: "session-1",
            topic: nil,
            walletPublicId: "wallet-1",
            mode: "live",
            granularity: "1m",
            valuationCcy: "USD",
            fromTime: Self.base,
            toTime: Self.base.addingTimeInterval(3_600),
            asOf: Self.base,
            markSource: "finalized_1m_candle_close",
            rateSources: rateSources,
            calcVersion: "5A.13",
            equityCoverage: coverage ?? makeCoverage(),
            executionHistory: history,
            points: points
        )
    }
}
