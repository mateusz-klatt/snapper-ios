import SwiftUI
import XCTest
@testable import Snapper

@MainActor
final class AccountsViewTests: XCTestCase {

    private var appState: AppState!
    private let observed = Date(timeIntervalSince1970: 1_767_225_601)

    override func setUp() {
        super.setUp()
        let suiteName = "AccountsViewTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        appState = AppState(
            userDefaults: defaults,
            preferredLanguagesProvider: { ["en-US"] }
        )
    }

    override func tearDown() {
        appState = nil
        super.tearDown()
    }

    func testNumberFormattingUsesTwoToEightFractionDigits() {
        XCTAssertEqual(AccountCard.formatNumber(12, locale: appState.locale), "12.00")
        XCTAssertEqual(AccountCard.formatNumber(12.123456789, locale: appState.locale), "12.12345679")
    }

    func testPnLFormattingShowsPlusOnlyForGain() {
        XCTAssertEqual(AccountCard.formatPnL(2.5, locale: appState.locale), "+2.50")
        XCTAssertEqual(AccountCard.formatPnL(0, locale: appState.locale), "0.00")
        XCTAssertEqual(AccountCard.formatPnL(-2.5, locale: appState.locale), "-2.50")
    }

    func testTimestampFormattingProducesLocalizedDateAndTime() {
        let formatted = AccountCard.formatTimestamp(
            Date(timeIntervalSince1970: 1_700_000_000),
            locale: appState.locale
        )

        XCTAssertFalse(formatted.isEmpty)
        XCTAssertTrue(formatted.contains("2023"))
    }

    func testModeLabelLocalizesKnownValuesAndPassesUnknownThrough() {
        XCTAssertEqual(AccountCard.modeLabel("live", appState: appState), "Live")
        XCTAssertEqual(AccountCard.modeLabel("paper", appState: appState), "Paper")
        XCTAssertEqual(AccountCard.modeLabel("future_mode", appState: appState), "future_mode")
        XCTAssertEqual(AccountCard.modeLabel(nil, appState: appState), "N/A")
    }

    func testSideLabelLocalizesKnownValuesAndPassesUnknownThrough() {
        XCTAssertEqual(AccountCard.sideLabel("buy", appState: appState), "Buy")
        XCTAssertEqual(AccountCard.sideLabel("sell", appState: appState), "Sell")
        XCTAssertEqual(AccountCard.sideLabel("flat", appState: appState), "flat")
    }

    func testPnLColorHandlesGainLossAndZero() {
        XCTAssertEqual(AccountCard.pnlColor(1, appState: appState), Color.financialRising(for: appState))
        XCTAssertEqual(AccountCard.pnlColor(-1, appState: appState), Color.financialFalling(for: appState))
        XCTAssertEqual(AccountCard.pnlColor(0, appState: appState), Color.secondary)
    }

    /// Host the actual grid and check the same localized strings its cells render.
    func testFuturesCardDistinguishesVenueTickerAndMissingMarks() throws {
        let state = try XCTUnwrap(appState)
        let tick = observed.addingTimeInterval(-15)
        let venue = position("BTC", price: 61000, source: "venue", asOf: observed, funding: -1.25)
        let missing = position("ETH", price: nil, source: nil, asOf: nil, funding: nil)
        let timed = position("SOL", price: 150.25, source: "futures_ticker", asOf: tick, funding: 0)
        let untimed = position("ADA", price: 0.75, source: "futures_ticker", asOf: nil, funding: 0.25)
        let account = futuresAccount([venue, missing, timed, untimed])
        let truth = AccountTruth.derive(state: account, now: observed, lastSuccessfulFetch: observed)
        let controller = UIHostingController(rootView: AccountCard(account: account, truth: truth)
            .environment(state)
            .environment(\.locale, state.locale.nativeLocale))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
        }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        XCTAssertTrue(controller.view.window === window)

        let locale = state.locale
        let venueText = AccountCard.markPriceText(venue, locale: locale)
        XCTAssertEqual(venueText.price, "61,000.00")
        XCTAssertNil(venueText.badge)
        let missingText = AccountCard.markPriceText(missing, locale: locale)
        XCTAssertEqual(missingText.price, "Mark unavailable")
        XCTAssertNil(missingText.badge)
        let timedText = AccountCard.markPriceText(timed, locale: locale)
        XCTAssertEqual(timedText.price, "150.25")
        XCTAssertEqual(timedText.badge, "Market data · \(AccountCard.formatTimestamp(tick, locale: locale))")
        let untimedText = AccountCard.markPriceText(untimed, locale: locale)
        XCTAssertEqual(untimedText.price, "0.75")
        XCTAssertEqual(untimedText.badge, "Market data")
        XCTAssertEqual(AccountCard.formatPnL(missing.unrealizedPnl, locale: locale), "+2.50")
        XCTAssertEqual(AccountCard.formatPnL(missing.unrealizedFunding, locale: locale), "N/A")
        XCTAssertEqual(AccountCard.formatPnL(timed.unrealizedFunding, locale: locale), "0.00")
        XCTAssertEqual(AccountCard.formatPnL(venue.unrealizedFunding, locale: locale), "-1.25")
    }

    private func position(
        _ asset: String, price: Double?, source: String?, asOf: Date?, funding: Double?
    ) -> AccountPositionEntry {
        AccountPositionEntry(
            symbol: "\(asset)-USD-PERP",
            side: "buy",
            size: 1,
            entryPrice: 100,
            markPrice: price,
            markSource: source,
            markAsOf: asOf,
            unrealizedPnl: 2.5,
            unrealizedFunding: funding,
            timestamp: observed
        )
    }

    private func futuresAccount(_ positions: [AccountPositionEntry]) -> PortfolioAccountState {
        PortfolioAccountState(
            type: "portfolio_account_state",
            sequenceId: 1,
            publicId: "account-1",
            timestamp: observed,
            sessionId: "session-1",
            topic: nil,
            walletPublicId: "wallet-1",
            exchange: "kraken_futures",
            mode: "live",
            syncStatus: "observed",
            effectiveStatus: "observed",
            isAuthoritative: true,
            balanceStatus: "observed",
            positionStatus: "observed",
            valuationStatus: "native_only",
            balances: [],
            openPositions: positions,
            balanceObservedAt: observed,
            positionObservedAt: observed,
            authoritativeUntil: observed.addingTimeInterval(15),
            currentAttemptObservationId: 1,
            balancePayloadSourceObservationId: 1,
            positionPayloadSourceObservationId: 1,
            error: nil,
            reconciliation: .fixture()
        )
    }

    func testTruthBannerAppearsForAnyNonAuthoritativeRow() {
        let live = AccountTruth(
            clientEffectiveStatus: "observed",
            isAuthoritative: true,
            authorityExpired: false,
            pollingStalled: false
        )
        let stale = AccountTruth(
            clientEffectiveStatus: "stale",
            isAuthoritative: false,
            authorityExpired: true,
            pollingStalled: false
        )

        XCTAssertFalse(AccountsView.shouldShowTruthBanner([]))
        XCTAssertFalse(AccountsView.shouldShowTruthBanner([live]))
        XCTAssertTrue(AccountsView.shouldShowTruthBanner([live, stale]))
    }
}
