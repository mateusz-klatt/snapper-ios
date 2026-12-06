import SwiftUI
import XCTest
@testable import Snapper

/// Coverage for the venue-account provenance footer: the label and
/// exact-decimal derivations in ``AccountProvenance`` and hosted
/// renders of ``AccountProvenanceFooter`` and ``AccountCard`` so every
/// new view body runs in a live window.
@MainActor
final class AccountProvenanceTests: XCTestCase {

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

    func testComponentStatusKeys() {
        let expected: [String: String] = [
            "observed": "accounts.provenance.status.observed",
            "unobserved": "accounts.provenance.status.unobserved",
            "error": "accounts.provenance.status.error",
            "simulated": "accounts.status.simulated",
            "stale": "accounts.status.stale",
            "clock_error": "accounts.status.clockError",
            "corrupt": "accounts.status.corrupt",
            "unsupported": "accounts.status.unsupported",
            "not_applicable": "accounts.status.notApplicable",
            "unknown": "accounts.status.unknown",
        ]
        for (status, key) in expected {
            XCTAssertEqual(AccountProvenance.componentStatusKey(status), key, status)
        }
        XCTAssertNil(AccountProvenance.componentStatusKey("brand_new"))
    }

    func testValuationStatusKeys() {
        XCTAssertEqual(
            AccountProvenance.valuationStatusKey("native_only"),
            "accounts.provenance.valuationStatus.native_only"
        )
        XCTAssertEqual(AccountProvenance.valuationStatusKey("stale"), "accounts.status.stale")
        XCTAssertNil(AccountProvenance.valuationStatusKey("converted"))
    }

    func testReconciliationStatusKeys() {
        XCTAssertEqual(
            AccountProvenance.reconciliationStatusKey(.matched),
            "accounts.provenance.reconciliationStatus.matched"
        )
        XCTAssertEqual(
            AccountProvenance.reconciliationStatusKey(.mismatched),
            "accounts.provenance.reconciliationStatus.mismatched"
        )
        XCTAssertEqual(
            AccountProvenance.reconciliationStatusKey(.incomplete),
            "accounts.provenance.reconciliationStatus.incomplete"
        )
        XCTAssertEqual(
            AccountProvenance.reconciliationStatusKey(.unsupported),
            "accounts.provenance.reconciliationStatus.unsupported"
        )
        XCTAssertEqual(
            AccountProvenance.reconciliationStatusKey(.error),
            "accounts.provenance.reconciliationStatus.error"
        )
        XCTAssertEqual(AccountProvenance.reconciliationStatusKey(.stale), "accounts.status.stale")
        XCTAssertEqual(AccountProvenance.reconciliationStatusKey(.clockError), "accounts.status.clockError")
        XCTAssertEqual(AccountProvenance.reconciliationStatusKey(.corrupt), "accounts.status.corrupt")
    }

    func testEvaluationStatusKeys() {
        XCTAssertEqual(
            AccountProvenance.evaluationStatusKey(.matched),
            "accounts.provenance.reconciliationStatus.matched"
        )
        XCTAssertEqual(
            AccountProvenance.evaluationStatusKey(.unsupported),
            "accounts.provenance.reconciliationStatus.unsupported"
        )
        XCTAssertEqual(AccountProvenance.evaluationStatusKey(.error), "accounts.provenance.status.error")
    }

    func testNumericSourceKeys() {
        XCTAssertEqual(
            AccountProvenance.numericSourceKey("venue_raw"),
            "accounts.provenance.numericSourceValue.venue_raw"
        )
        XCTAssertEqual(
            AccountProvenance.numericSourceKey("legacy_float"),
            "accounts.provenance.numericSourceValue.legacy_float"
        )
        XCTAssertNil(AccountProvenance.numericSourceKey("other"))
    }

    func testSourceObservationLabel() {
        XCTAssertEqual(AccountProvenance.sourceObservationLabel(123), "#123")
        XCTAssertNil(AccountProvenance.sourceObservationLabel(nil))
    }

    func testCatalogResolvesNewLabelsInEnglishAndPolish() {
        XCTAssertEqual(LocaleStrings.localized("accounts.provenance.title", in: .en), "Provenance")
        XCTAssertEqual(
            LocaleStrings.localized("accounts.provenance.numericSourceValue.venue_raw", in: .en),
            "Raw venue values"
        )
        XCTAssertEqual(LocaleStrings.localized("accounts.provenance.title", in: .pl), "Pochodzenie")
    }

    func testBalanceAmountPrefersExactDecimal() {
        XCTAssertEqual(
            AccountProvenance.balanceAmount(exact: "0.123456789012", numeric: 0.12, locale: .us),
            "0.123456789012"
        )
        XCTAssertEqual(AccountProvenance.balanceAmount(exact: "1234.5", numeric: 1, locale: .us), "1,234.50")
        XCTAssertEqual(AccountProvenance.balanceAmount(exact: "1e3", numeric: nil, locale: .us), "1,000.00")
    }

    func testBalanceAmountNeverFallsBackFromMalformedExactValue() {
        XCTAssertNil(AccountProvenance.balanceAmount(exact: "12abc", numeric: 12, locale: .us))
        XCTAssertNil(AccountProvenance.balanceAmount(exact: "", numeric: 12, locale: .us))
        XCTAssertNil(AccountProvenance.balanceAmount(exact: "1.2.3", numeric: 12, locale: .us))
    }

    func testBalanceAmountFallsBackToNumericWithoutExactValue() {
        XCTAssertEqual(AccountProvenance.balanceAmount(exact: nil, numeric: 2.5, locale: .us), "2.50")
        XCTAssertNil(AccountProvenance.balanceAmount(exact: nil, numeric: nil, locale: .us))
    }

    func testParseExactDecimalAcceptsSignedAndScientificForms() {
        XCTAssertEqual(AccountProvenance.parseExactDecimal("-1.5"), Decimal(string: "-1.5"))
        XCTAssertEqual(AccountProvenance.parseExactDecimal("+.5"), Decimal(string: "0.5"))
        XCTAssertEqual(AccountProvenance.parseExactDecimal("2E-2"), Decimal(string: "0.02"))
        XCTAssertNil(AccountProvenance.parseExactDecimal("NaN"))
    }

    func testFooterAndCardRenderEveryProvenanceBranch() throws {
        let appState = try makeAppState()
        let full = makeAccount(
            valuationStatus: "native_only",
            balanceStatus: "observed",
            positionStatus: "unobserved",
            balances: [
                makeBalance(currency: "BTC", totalDecimal: "0.12345678901", numericProvenance: "venue_raw"),
                makeBalance(currency: "USD", totalDecimal: "bad", numericProvenance: "legacy_float"),
                makeBalance(currency: "EUR", totalDecimal: nil, numericProvenance: "mystery"),
                makeBalance(currency: "PLN", totalDecimal: nil, numericProvenance: nil),
            ],
            balanceSource: 41,
            positionSource: nil,
            reconciliation: makeReconciliation(effective: .mismatched, evaluation: .mismatched)
        )
        let unknown = makeAccount(
            valuationStatus: "converted",
            balanceStatus: "brand_new",
            positionStatus: "error",
            balances: nil,
            balanceSource: nil,
            positionSource: 7,
            reconciliation: makeReconciliation(effective: .stale, evaluation: nil)
        )
        let truth = AccountTruth.derive(state: full, now: Self.base, lastSuccessfulFetch: Self.base)
        let root = try host(VStack {
            AccountProvenanceFooter(account: full)
            AccountProvenanceFooter(account: unknown)
            AccountCard(account: full, truth: truth)
            AccountCard(account: unknown, truth: truth)
        }, appState: appState)
        XCTAssertNotNil(root.window)
    }

    private func makeAppState() throws -> AppState {
        let suite = "AccountProvenanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaultsSuite = (suite, defaults)
        let api = MockAPIClient()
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

    private func makeBalance(
        currency: String,
        totalDecimal: String?,
        numericProvenance: String?
    ) -> AccountBalanceEntry {
        return AccountBalanceEntry(
            currency: currency,
            total: 1.5,
            free: nil,
            used: 0.25,
            totalDecimal: totalDecimal,
            freeDecimal: nil,
            usedDecimal: nil,
            numericProvenance: numericProvenance
        )
    }

    private func makeReconciliation(
        effective: PortfolioReconciliationEffectiveStatus,
        evaluation: PortfolioReconciliationEvaluationStatus?
    ) -> PortfolioReconciliationView {
        return PortfolioReconciliationView(
            method: nil,
            evaluationStatus: evaluation,
            effectiveStatus: effective,
            isAuthoritative: false,
            evaluatedAt: nil,
            currentObservationId: nil,
            lastFullObservationId: nil,
            detailSourceObservationId: nil,
            lastFullOutcome: nil,
            consecutiveFullMismatches: 0,
            anchorPublicId: nil,
            venueAccountStatePublicId: nil,
            venueAccountObservationId: nil,
            sourceWatermarkKind: nil,
            sourceWatermark: nil,
            expected: nil,
            actual: nil,
            difference: nil,
            tolerance: nil,
            reconciledAt: nil,
            authoritativeUntil: nil,
            error: nil,
            openDriftEpisode: nil
        )
    }

    private func makeAccount(
        valuationStatus: String,
        balanceStatus: String,
        positionStatus: String,
        balances: [AccountBalanceEntry]?,
        balanceSource: Int?,
        positionSource: Int?,
        reconciliation: PortfolioReconciliationView
    ) -> PortfolioAccountState {
        return PortfolioAccountState(
            type: "portfolio_account_state",
            sequenceId: 1,
            publicId: "acct-\(balanceStatus)",
            timestamp: Self.base,
            sessionId: "session-1",
            topic: nil,
            walletPublicId: "wallet-1",
            exchange: "kraken",
            mode: "live",
            syncStatus: "observed",
            effectiveStatus: "observed",
            isAuthoritative: true,
            balanceStatus: balanceStatus,
            positionStatus: positionStatus,
            valuationStatus: valuationStatus,
            balances: balances,
            openPositions: [],
            balanceObservedAt: Self.base,
            positionObservedAt: nil,
            authoritativeUntil: Self.base.addingTimeInterval(300),
            currentAttemptObservationId: 1,
            balancePayloadSourceObservationId: balanceSource,
            positionPayloadSourceObservationId: positionSource,
            error: nil,
            reconciliation: reconciliation
        )
    }
}
