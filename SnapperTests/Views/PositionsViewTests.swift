import SwiftUI
import UIKit
import XCTest
@testable import Snapper

@MainActor
final class PositionsViewTests: XCTestCase {
    private var window: UIWindow?
    private var defaultsSuite: (name: String, defaults: UserDefaults)?

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_700_000_000)

    /// Deterministic provenance for builder tests — the live minter
    /// would advance counters across tests; here we want every
    /// command tagged with the same fixture so assertions on
    /// ``sessionId`` / ``sequenceId`` are stable.
    private static let fixedProvenance = EnvelopeMinter.Provenance(
        publicId: "test-public-id",
        sessionId: "session-test",
        sequenceId: 7,
        timestamp: baseTimestamp,
        timestampString: "2023-11-14T22:13:20.000Z"
    )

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

    private func makePosition(
        publicId: String,
        walletPublicId: String?,
        instrumentPublicId: String? = "inst-1",
        quantity: Double = 1.0,
        positionCyclePublicId: String? = nil,
        averagePrice: Double? = 50000.0,
        unrealizedPnl: Double? = 0,
        markPrice: Double? = nil,
        markStale: Bool? = nil,
        priceDecimals: Int? = nil
    ) -> PositionSnapshot {
        return PositionData(
            type: "position",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-test",
            topic: nil,
            instrument: "BTC-USD",
            instrumentPublicId: instrumentPublicId,
            exchange: "kraken",
            mode: nil,
            quantity: quantity,
            averagePrice: averagePrice,
            unrealizedPnl: unrealizedPnl,
            realizedPnl: 0.0,
            markPrice: markPrice,
            markedAt: nil,
            markAsOf: nil,
            markStale: markStale,
            sourceVenueEventId: nil,
            positionCyclePublicId: positionCyclePublicId,
            walletPublicId: walletPublicId,
            canProtect: nil,
            financing: nil,
            isDust: nil,
            quantityDecimals: nil,
            priceDecimals: priceDecimals
        )
    }

    func testStaleMarkWithoutPriceUsesPlaceholder() {
        let position = makePosition(publicId: "missing-price", walletPublicId: "wallet-a", markStale: true)

        XCTAssertEqual(StalePositionMark.priceLabel(for: position, locale: .us), "—")
    }

    func testStaleMarkUsesInstrumentPrecisionWhenProvided() {
        let padded = makePosition(publicId: "padded", walletPublicId: "wallet-a", markPrice: 12.5, priceDecimals: 4)
        let rounded = makePosition(publicId: "rounded", walletPublicId: "wallet-a", markPrice: 12.567, priceDecimals: 0)

        XCTAssertEqual(StalePositionMark.priceLabel(for: padded, locale: .pl), "12,5000")
        XCTAssertEqual(StalePositionMark.priceLabel(for: rounded, locale: .us), "13")
    }

    func testStaleMarkFallsBackToTwoThroughEightFractionDigits() {
        let padded = makePosition(publicId: "padded", walletPublicId: "wallet-a", markPrice: 12)
        let rounded = makePosition(publicId: "rounded", walletPublicId: "wallet-a", markPrice: 12.123456789)

        XCTAssertEqual(StalePositionMark.priceLabel(for: padded, locale: .us), "12.00")
        XCTAssertEqual(StalePositionMark.priceLabel(for: rounded, locale: .us), "12.12345679")
    }

    func testFreshPositionWithoutUnrealizedPnLUsesSecondaryColor() throws {
        let appState = try makeAppState(api: MockAPIClient())
        let position = makePosition(publicId: "missing-pnl", walletPublicId: "wallet-a", unrealizedPnl: nil, markStale: false)

        XCTAssertEqual(PositionCard.unrealizedPnlColor(for: position, appState: appState), .secondary)
    }

    func testHomeShowsStaleMarkForStalePositionsOnly() async throws {
        let api = MockAPIClient()
        let stale = (1...12).map {
            makePosition(publicId: "stale-\($0)", walletPublicId: "wallet-a", markPrice: 12.5, markStale: true)
        }
        let fresh = (1...12).map {
            makePosition(publicId: "fresh-\($0)", walletPublicId: "wallet-b", markPrice: 12.5, markStale: false)
        }
        api.fetchPositionsHandler = { stale + fresh }
        api.fetchOrdersHandler = { [] }
        api.fetchWalletsHandler = { throw APIError.httpError(503) }
        let appState = try makeAppState(api: api)
        appState.selectedWalletPublicId = "wallet-a"
        let root = try host(HomeView(), appState: appState)
        let scroll = try await waitFor("Home scroll view") {
            self.views(of: UIScrollView.self, in: root).first { $0.contentSize.height > $0.bounds.height }
        }
        let staleHeight = scroll.contentSize.height
        appState.selectedWalletPublicId = "wallet-b"
        let freshHeight = try await waitForHeight(of: scroll, where: { $0 < staleHeight })
        appState.selectedWalletPublicId = "wallet-a"
        _ = try await waitForHeight(of: scroll, where: { $0 > freshHeight })
    }

    func testReducePositionShowsItsStaleMark() async throws {
        let position = makePosition(publicId: "stale", walletPublicId: "wallet-a", markPrice: 12.5, markStale: true)
        let root = try host(ReducePositionView(position: position) { _ in false }, appState: makeAppState(api: MockAPIClient()))

        let form = try await waitFor("reduce form") {
            self.views(of: UICollectionView.self, in: root).first { $0.numberOfSections == 2 }
        }
        XCTAssertEqual(form.numberOfItems(inSection: 0), 3)
    }

    func testPositionsTimelineShowsSelectedWalletStaleMarksAndRefreshesThem() async throws {
        let api = MockAPIClient()
        func candidate(markStale: Bool) -> PositionSnapshot {
            makePosition(publicId: "candidate", walletPublicId: "wallet-a", markPrice: 12.5, markStale: markStale)
        }
        let staleCandidate = candidate(markStale: true)
        let fresh = makePosition(publicId: "fresh", walletPublicId: "wallet-a", markPrice: 19.5, markStale: false)
        let otherWallet = makePosition(publicId: "other-wallet", walletPublicId: "wallet-b", markPrice: 25.5, markStale: true)
        let initialPositions = [staleCandidate, fresh, otherWallet]
        let refreshedPositions = [candidate(markStale: false), fresh, otherWallet]
        api.fetchPositionsHandler = { initialPositions }
        api.fetchWalletsHandler = { throw APIError.httpError(503) }
        let appState = try makeAppState(api: api)
        appState.selectedWalletPublicId = "wallet-a"

        let viewModel = PositionsViewModel(api: api, appState: appState)
        viewModel.positions = initialPositions
        XCTAssertEqual(viewModel.stalePositionsForSelectedWallet.map(\.publicId), [staleCandidate.publicId])
        viewModel.positions = refreshedPositions
        XCTAssertTrue(viewModel.stalePositionsForSelectedWallet.isEmpty)

        let root = try host(PositionsView(), appState: appState)
        _ = try await waitFor("both selected-wallet positions") {
            self.views(of: UICollectionView.self, in: root).first {
                $0.numberOfSections > 0 && $0.numberOfItems(inSection: 0) == 2
            }
        }

        let picker = try await waitFor("positions picker") {
            self.views(of: UISegmentedControl.self, in: root).first {
                $0.allControlEvents.contains(.valueChanged)
            }
        }
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)

        let scroll = try await waitFor("timeline scroll view") {
            self.views(of: UIScrollView.self, in: root).first { !($0 is UICollectionView) && $0.contentSize.height > 0 }
        }
        let staleHeight = scroll.contentSize.height
        let card = UIHostingController(rootView: PositionCard(position: staleCandidate).environment(appState))
        let cardHeight = card.sizeThatFits(in: scroll.bounds.size).height
        XCTAssertGreaterThan(cardHeight, 0)

        let timelineReloaded = expectation(description: "Timeline reloads its wallet data")
        let positionsReloaded = expectation(description: "Positions refresh follows timeline refresh")
        api.fetchWalletsHandler = {
            timelineReloaded.fulfill()
            return []
        }
        api.fetchPositionsHandler = {
            positionsReloaded.fulfill()
            return refreshedPositions
        }
        let refresh = try XCTUnwrap(scroll.refreshControl)
        refresh.sendActions(for: .valueChanged)
        await fulfillment(of: [timelineReloaded, positionsReloaded], timeout: 3, enforceOrder: true)
        _ = try await waitFor("the stale section to disappear, removing more height than one card") {
            let height = scroll.contentSize.height
            return staleHeight - height > cardHeight ? height : nil
        }
    }

    private func makeAppState(api: MockAPIClient) throws -> AppState {
        let suite = "PositionsViewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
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
            .environment(\.locale, appState.locale.nativeLocale)
            .environment(\.timeZone, .gmt))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        controller.view.layoutIfNeeded()
        return controller.view
    }

    private func views<Control: UIView>(of type: Control.Type, in view: UIView) -> [Control] {
        let matching = (view as? Control).map { [$0] } ?? []
        return matching + view.subviews.flatMap { views(of: type, in: $0) }
    }

    private func waitForHeight(of scroll: UIScrollView, where predicate: (CGFloat) -> Bool) async throws -> CGFloat {
        try await waitFor("a matching scroll content height") {
            let height = scroll.contentSize.height
            return predicate(height) ? height : nil
        }
    }

    private func waitFor<T>(_ description: String, _ value: () -> T?) async throws -> T {
        for _ in 0..<60 {
            if let result = value() { return result }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(value(), "Hosted view did not show \(description)")
    }

    func testStaleMarkKeepsTheMarkPriceAndDimsUnrealizedPnL() {
        let position = makePosition(
            publicId: "stale",
            walletPublicId: "wallet-a",
            unrealizedPnl: -124.875,
            markPrice: 49875.125,
            markStale: true
        )

        XCTAssertTrue(position.hasStaleMark)
        XCTAssertEqual(StalePositionMark.priceLabel(for: position, locale: .us), "49,875.125")
        XCTAssertEqual(PositionCard.unrealizedPnlColor(for: position, appState: .shared), .secondary)
    }

    func testFreshAndLegacyMarksKeepExistingUnrealizedPnLColors() {
        let appState = AppState.shared
        let fresh = makePosition(publicId: "fresh", walletPublicId: "wallet-a", unrealizedPnl: 100, markStale: false)
        let legacy = makePosition(publicId: "legacy", walletPublicId: "wallet-a", unrealizedPnl: -100)

        XCTAssertFalse(fresh.hasStaleMark)
        XCTAssertFalse(legacy.hasStaleMark)
        XCTAssertEqual(PositionCard.unrealizedPnlColor(for: fresh, appState: appState), .financialRising(for: appState))
        XCTAssertEqual(PositionCard.unrealizedPnlColor(for: legacy, appState: appState), .financialFalling(for: appState))
    }

    func testStaleMarkAccessibilityLabelLocalizesTheTimestampInTheUsersTimeZone() throws {
        let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 7_200))
        let label = StalePositionMark.accessibilityLabel(asOf: Self.baseTimestamp, locale: .pl, timeZone: timeZone)

        XCTAssertTrue(label.hasPrefix("Nieaktualne. Wycena z "))
        XCTAssertTrue(label.contains("00:13:20"))
    }

    func testStaleMarkAccessibilityLabelWithoutEvidenceTimeUsesTheBadgeLabel() {
        XCTAssertEqual(StalePositionMark.accessibilityLabel(asOf: nil, locale: .us, timeZone: .gmt), "Stale")
    }

    func testDirectionForPositiveQuantityIsLong() {
        XCTAssertEqual(PositionCard.direction(for: 1.5), "Long")
    }

    func testDirectionForNegativeQuantityIsShort() {
        XCTAssertEqual(PositionCard.direction(for: -2.0), "Short")
    }

    /// A zero quantity surfaces "Flat" rather than misleading the user
    /// into thinking the position has direction. The backend stops
    /// emitting positions once a cycle closes, but during a tight
    /// reduce/replace window the WS feed can momentarily report 0.
    func testDirectionForZeroQuantityIsFlat() {
        XCTAssertEqual(PositionCard.direction(for: 0.0), "Flat")
    }

    func testDirectionLocalizesEveryQuantityShapeInPolish() {
        XCTAssertEqual(PositionCard.direction(for: 1.5, in: .pl), "Długa")
        XCTAssertEqual(PositionCard.direction(for: -2.0, in: .pl), "Krótka")
        XCTAssertEqual(PositionCard.direction(for: 0.0, in: .pl), "Zerowa")
    }

    func testActionSheetTitleLocalizesAndSubstitutesInstrumentAndExchange() {
        let position = makePosition(publicId: "p-title", walletPublicId: "wallet-a")
        XCTAssertEqual(
            PositionsView.actionSheetTitle(for: position, in: .en),
            "BTC-USD on kraken"
        )
        XCTAssertEqual(
            PositionsView.actionSheetTitle(for: position, in: .pl),
            "BTC-USD na kraken"
        )
    }

    func testActionSheetTitleWithoutPositionIsEmpty() {
        XCTAssertEqual(PositionsView.actionSheetTitle(for: nil, in: .pl), "")
    }

    func testCloseConfirmationTitleUsesInstrumentAndLocalizedFallback() {
        let position = makePosition(publicId: "p-close", walletPublicId: "wallet-a")
        XCTAssertEqual(
            PositionsView.closeConfirmationTitle(for: position, in: .en),
            "Close BTC-USD?"
        )
        XCTAssertEqual(
            PositionsView.closeConfirmationTitle(for: position, in: .pl),
            "Zamknąć BTC-USD?"
        )
        XCTAssertEqual(PositionsView.closeConfirmationTitle(for: nil, in: .en), "Close position?")
        XCTAssertEqual(PositionsView.closeConfirmationTitle(for: nil, in: .pl), "Zamknąć pozycję?")
    }

    func testCloseSubmitMessageUsesAbsoluteQuantityAndLocalizedTemplate() {
        let position = makePosition(
            publicId: "p-submit",
            walletPublicId: "wallet-a",
            quantity: -2.5
        )
        XCTAssertEqual(
            PositionsView.closeSubmitMessage(for: position, locale: .us),
            "Submits a reduce-only market order for 2.5000 BTC-USD."
        )
        XCTAssertEqual(
            PositionsView.closeSubmitMessage(for: position, locale: .pl),
            "Składa zlecenie rynkowe tylko zmniejszające pozycję na 2,5000 BTC-USD."
        )
    }

    func testFilterRespectsWalletScope() {
        let walletA = makePosition(publicId: "p-a", walletPublicId: "wallet-a")
        let walletB = makePosition(publicId: "p-b", walletPublicId: "wallet-b")
        let orphan = makePosition(publicId: "p-orphan", walletPublicId: nil)

        let scoped = PositionsViewModel.filter(
            positions: [walletA, walletB, orphan],
            selectedWalletPublicId: "wallet-a"
        )

        XCTAssertEqual(Set(scoped.map(\.publicId)), Set(["p-a", "p-orphan"]))
    }

    func testFilterPassesThroughWhenNoWalletSelected() {
        let walletA = makePosition(publicId: "p-a", walletPublicId: "wallet-a")
        let walletB = makePosition(publicId: "p-b", walletPublicId: "wallet-b")

        let unscoped = PositionsViewModel.filter(
            positions: [walletA, walletB],
            selectedWalletPublicId: nil
        )

        XCTAssertEqual(unscoped.count, 2)
    }

    func testWalletMatchesPolicyMirrorsOrdersView() {
        XCTAssertTrue(PositionsViewModel.walletMatches(rowWalletId: nil, selected: nil))
        XCTAssertTrue(PositionsViewModel.walletMatches(rowWalletId: nil, selected: "wallet-a"))
        XCTAssertTrue(PositionsViewModel.walletMatches(rowWalletId: "wallet-a", selected: nil))
        XCTAssertTrue(PositionsViewModel.walletMatches(rowWalletId: "wallet-a", selected: "wallet-a"))
        XCTAssertFalse(PositionsViewModel.walletMatches(rowWalletId: "wallet-b", selected: "wallet-a"))
    }

    func testMakeReduceCommandLongPositionFiresSell() {
        let position = makePosition(publicId: "p-1", walletPublicId: "wallet-a", quantity: 0.5)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 0.25,
            provenance: Self.fixedProvenance
        )
        XCTAssertNotNil(command)
        guard let command else { return }
        XCTAssertEqual(command.payload.side, "sell")
        XCTAssertEqual(command.payload.orderType, "market")
        XCTAssertEqual(command.payload.quantity, 0.25)
        XCTAssertEqual(command.payload.reduceOnly, true)
        XCTAssertEqual(command.payload.instrument, "BTC-USD")
        XCTAssertEqual(command.payload.instrumentPublicId, "inst-1")
        XCTAssertEqual(command.payload.walletPublicId, "wallet-a")
        XCTAssertEqual(command.payload.idempotencyKey?.isEmpty, false, "Reduce commands must carry a non-empty idempotency key")
        XCTAssertEqual(command.type, "create_order_command")
    }

    func testMakeReduceCommandStampsExplicitIdempotencyKeyAndRejectsInvalidInputs() {
        let position = makePosition(publicId: "p-key", walletPublicId: "wallet-a", quantity: 1.0)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 0.5,
            idempotencyKey: "reduce-key-270",
            provenance: Self.fixedProvenance
        )
        XCTAssertEqual(command?.payload.idempotencyKey, "reduce-key-270")
        XCTAssertNil(PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 0.5,
            idempotencyKey: "",
            provenance: Self.fixedProvenance
        ))
        XCTAssertNil(PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 0,
            idempotencyKey: "reduce-key-270",
            provenance: Self.fixedProvenance
        ))
    }

    func testMakeReduceCommandShortPositionFiresBuy() {
        let position = makePosition(publicId: "p-2", walletPublicId: "wallet-a", quantity: -1.0)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 1.0,
            provenance: Self.fixedProvenance
        )
        XCTAssertNotNil(command)
        guard let command else { return }
        XCTAssertEqual(
            command.payload.side,
            "buy",
            "Short positions liquidate via the buy side."
        )
        XCTAssertEqual(command.payload.reduceOnly, true)
    }

    func testMakeReduceCommandFullCloseHandlesNegativeQuantityAbsolutely() {
        let position = makePosition(publicId: "p-3", walletPublicId: "wallet-a", quantity: -2.5)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 2.5,
            provenance: Self.fixedProvenance
        )
        XCTAssertNotNil(command)
        guard let command else { return }
        XCTAssertEqual(command.payload.quantity, 2.5)
        XCTAssertEqual(command.payload.side, "buy")
    }

    /// Provenance plumbing — the builder must propagate the injected
    /// envelope onto the outbound command so the backend gap
    /// detector sees the iOS-minted ``session_id`` and
    /// monotonic ``sequence_id``.
    func testMakeReduceCommandStampsInjectedProvenance() {
        let position = makePosition(publicId: "p-4", walletPublicId: "wallet-a", quantity: 1.0)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 1.0,
            provenance: Self.fixedProvenance
        )
        XCTAssertNotNil(command)
        guard let command else { return }
        XCTAssertEqual(command.publicId, "test-public-id")
        XCTAssertEqual(command.sessionId, "session-test")
        XCTAssertEqual(command.sequenceId, 7)
        XCTAssertEqual(command.timestamp, Self.baseTimestamp)
    }

    /// Backend rejects orders with empty ``walletPublicId`` /
    /// ``instrumentPublicId``; the builder must refuse to mint the
    /// command (returns nil) when the source position arrives without
    /// either id, and ``submitMarketReduce`` must surface the error to
    /// the user instead of firing a malformed request.
    func testMakeReduceCommandReturnsNilWhenWalletIdMissing() {
        let position = makePosition(publicId: "p-5", walletPublicId: nil, quantity: 1.0)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 1.0,
            provenance: Self.fixedProvenance
        )
        XCTAssertNil(command)
    }

    func testMakeReduceCommandReturnsNilWhenWalletIdEmpty() {
        let position = makePosition(publicId: "p-empty-wallet", walletPublicId: "", quantity: 1.0)
        let command = PositionsViewModel.makeReduceCommand(
            position: position,
            quantity: 1.0,
            provenance: Self.fixedProvenance
        )
        XCTAssertNil(command)
    }

    func testMakeReduceCommandReturnsNilWhenInstrumentIdMissingOrEmpty() {
        let missingInstrument = makePosition(
            publicId: "p-missing-inst",
            walletPublicId: "wallet-a",
            instrumentPublicId: nil
        )
        let emptyInstrument = makePosition(
            publicId: "p-empty-inst",
            walletPublicId: "wallet-a",
            instrumentPublicId: ""
        )

        XCTAssertNil(PositionsViewModel.makeReduceCommand(
            position: missingInstrument,
            quantity: 1.0,
            provenance: Self.fixedProvenance
        ))
        XCTAssertNil(PositionsViewModel.makeReduceCommand(
            position: emptyInstrument,
            quantity: 1.0,
            provenance: Self.fixedProvenance
        ))
    }

    func testCanSubmitReduceRequiresBothIds() {
        let ok = makePosition(publicId: "p-ok", walletPublicId: "wallet-a", quantity: 1.0)
        let missingWallet = makePosition(publicId: "p-mw", walletPublicId: nil, quantity: 1.0)
        let emptyWallet = PositionData(
            type: "position",
            sequenceId: 1,
            publicId: "p-empty-wallet",
            timestamp: Self.baseTimestamp,
            sessionId: "session-test",
            topic: nil,
            instrument: "BTC-USD",
            instrumentPublicId: "inst-1",
            exchange: "kraken",
            mode: nil,
            quantity: 1.0,
            averagePrice: 50000.0,
            unrealizedPnl: 0.0,
            realizedPnl: 0.0,
            markPrice: nil,
            markedAt: nil,
            markAsOf: nil,
            markStale: nil,
            sourceVenueEventId: nil,
            positionCyclePublicId: nil,
            walletPublicId: "",
            canProtect: nil,
            financing: nil,
            isDust: nil,
            quantityDecimals: nil,
            priceDecimals: nil
        )
        let missingInstrument = makePosition(
            publicId: "p-missing-inst",
            walletPublicId: "wallet-a",
            instrumentPublicId: nil
        )
        let emptyInstrument = makePosition(
            publicId: "p-empty-inst",
            walletPublicId: "wallet-a",
            instrumentPublicId: ""
        )
        XCTAssertTrue(PositionsViewModel.canSubmitReduce(position: ok))
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: missingWallet))
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: emptyWallet))
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: missingInstrument))
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: emptyInstrument))
    }

    /// PnL Phase 2: plan attachment requires BOTH an open cycle and a
    /// truthful entry price — an honest-NULL entry means the backend
    /// would 422 the plan, so the actions must not be offered.
    func testCanAttachPlanRequiresCycleAndEntryPrice() {
        let eligible = makePosition(
            publicId: "p-attach",
            walletPublicId: "wallet-a",
            positionCyclePublicId: "cycle-1"
        )
        let noCycle = makePosition(
            publicId: "p-no-cycle",
            walletPublicId: "wallet-a"
        )
        let noEntry = makePosition(
            publicId: "p-no-entry",
            walletPublicId: "wallet-a",
            positionCyclePublicId: "cycle-1",
            averagePrice: nil
        )
        XCTAssertTrue(PositionsViewModel.canAttachPlan(position: eligible))
        XCTAssertFalse(PositionsViewModel.canAttachPlan(position: noCycle))
        XCTAssertFalse(PositionsViewModel.canAttachPlan(position: noEntry))
    }

    /// PnL Phase 2: a net-zero aggregate of opposing paper strategy
    /// shards stays ACTIVE on the surface but has nothing to reduce —
    /// eligibility requires a quantity strictly beyond the TradeService
    /// zero-snap epsilon, in either direction.
    func testCanSubmitReduceRequiresNonZeroQuantity() {
        let flat = makePosition(
            publicId: "p-flat",
            walletPublicId: "wallet-a",
            quantity: 0.0
        )
        let epsilon = makePosition(
            publicId: "p-epsilon",
            walletPublicId: "wallet-a",
            quantity: 1e-13
        )
        let boundary = makePosition(
            publicId: "p-boundary",
            walletPublicId: "wallet-a",
            quantity: 1e-12
        )
        let short = makePosition(
            publicId: "p-short",
            walletPublicId: "wallet-a",
            quantity: -0.5
        )
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: flat))
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: epsilon))
        XCTAssertFalse(PositionsViewModel.canSubmitReduce(position: boundary))
        XCTAssertTrue(PositionsViewModel.canSubmitReduce(position: short))
    }

    /// Surface-load-errors branch (PR #2): a refresh failure on top
    /// of an empty list must surface an actionable error variant
    /// instead of the "No positions" empty state.
    func testShouldShowLoadErrorWhenEmptyAndLoadFailed() {
        XCTAssertTrue(
            PositionsViewModel.shouldShowLoadError(
                filteredCount: 0,
                loadError: .httpError(503),
                isLoading: false
            )
        )
    }

    /// Cached rows take priority over the error variant — surfacing
    /// a full-screen error on top of live data would hide positions
    /// the user is already trading against.
    func testShouldNotShowLoadErrorWhenListNonEmpty() {
        XCTAssertFalse(
            PositionsViewModel.shouldShowLoadError(
                filteredCount: 3,
                loadError: .invalidResponse,
                isLoading: false
            )
        )
    }

    /// Mid-load suppression — the spinner is the canonical waiting
    /// state, the error branch only takes over after the load
    /// settles.
    func testShouldNotShowLoadErrorWhileLoading() {
        XCTAssertFalse(
            PositionsViewModel.shouldShowLoadError(
                filteredCount: 0,
                loadError: .invalidResponse,
                isLoading: true
            )
        )
    }

    func testShouldNotShowLoadErrorWhenNoError() {
        XCTAssertFalse(
            PositionsViewModel.shouldShowLoadError(
                filteredCount: 0,
                loadError: nil,
                isLoading: false
            )
        )
    }
}
