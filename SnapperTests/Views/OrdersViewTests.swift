import SwiftUI
import XCTest
@testable import Snapper

@MainActor
final class OrdersViewTests: XCTestCase {

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_700_000_000)

    private var harness: OrderSubmitterHarness?

    override func tearDown() async throws {
        harness = nil
        try await super.tearDown()
    }

    private func makePresentationViewModel() async throws -> OrdersViewModel {
        let suiteName = "OrdersViewBindingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(userDefaults: defaults)
        state.availableWallets = [
            WalletInfo(
                type: "wallet_info",
                sequenceId: 1,
                publicId: "wallet-binding",
                timestamp: Self.baseTimestamp,
                sessionId: "session-binding-test",
                topic: nil,
                label: "Binding test wallet",
                description: nil,
                isPaper: false
            ),
        ]
        state.selectedWalletPublicId = "wallet-binding"
        let harness = OrderSubmitterHarness(session: OrderSubmitterHarness.session(wallet: "wallet-binding"))
        self.harness = harness
        await harness.submitter.activate()
        return OrdersViewModel(api: MockAPIClient(), appState: state, submitter: harness.submitter)
    }

    /// Given the View has not constructed its model, when SwiftUI reads or clears
    /// the real sheet binding, then the adapter safely retains no presentation.
    func testNewOrderBindingWithoutViewModelIsSafe() {
        let binding = OrdersView.newOrderPresentationBinding(for: nil)
        XCTAssertNil(binding.wrappedValue)
        binding.wrappedValue = nil
        XCTAssertNil(binding.wrappedValue)
    }

    /// Given the actual binding captured active A, when SwiftUI dismisses through
    /// its nil setter, then only A ends and unrelated submit error state survives.
    func testCurrentNewOrderBindingDismissesItsCapturedPresentation() async throws {
        let model = try await makePresentationViewModel()
        let presentation = try XCTUnwrap(model.beginNewOrderPresentation())
        let binding = OrdersView.newOrderPresentationBinding(for: model)
        model.submitError = "Current submission error"
        XCTAssertEqual(binding.wrappedValue, presentation)

        binding.wrappedValue = nil

        XCTAssertNil(model.newOrderPresentation)
        XCTAssertNil(binding.wrappedValue)
        XCTAssertEqual(model.submitError, "Current submission error")
    }

    /// Given A's real binding remains retained after B opens, when A's delayed
    /// nil callback executes, then B and its exact error remain untouched.
    func testRetainedNewOrderBindingCannotDismissReplacementPresentation() async throws {
        let model = try await makePresentationViewModel()
        let first = try XCTUnwrap(model.beginNewOrderPresentation())
        let retained = OrdersView.newOrderPresentationBinding(for: model)
        model.endNewOrderPresentation(id: first.id)
        let second = try XCTUnwrap(model.beginNewOrderPresentation())
        model.submitError = "Replacement B error"
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(retained.wrappedValue, second)

        retained.wrappedValue = nil

        XCTAssertEqual(model.newOrderPresentation, second)
        XCTAssertEqual(retained.wrappedValue, second)
        XCTAssertEqual(model.submitError, "Replacement B error")
    }

    /// Given the binding captured no active lifetime, when a sheet opens later
    /// and the earlier binding clears, then it cannot borrow that newer lifetime.
    func testInitiallyEmptyNewOrderBindingCannotDismissLaterPresentation() async throws {
        let model = try await makePresentationViewModel()
        let binding = OrdersView.newOrderPresentationBinding(for: model)
        XCTAssertNil(binding.wrappedValue)
        let presentation = try XCTUnwrap(model.beginNewOrderPresentation())
        XCTAssertEqual(binding.wrappedValue, presentation)

        binding.wrappedValue = nil

        XCTAssertEqual(model.newOrderPresentation, presentation)
    }

    /// Given an empty or active actual model, when SwiftUI writes a nonnil item,
    /// then the adapter cannot create or replace the model-owned presentation.
    func testNewOrderBindingCannotFabricateOrReplacePresentation() async throws {
        let model = try await makePresentationViewModel()
        let offered = OrdersViewModel.NewOrderPresentation(
            id: UUID(),
            exchanges: ["paper"],
            walletPublicId: "unselected-wallet",
            walletIsPaper: true
        )
        let initiallyEmpty = OrdersView.newOrderPresentationBinding(for: model)
        initiallyEmpty.wrappedValue = offered
        XCTAssertNil(model.newOrderPresentation)

        let actual = try XCTUnwrap(model.beginNewOrderPresentation())
        let active = OrdersView.newOrderPresentationBinding(for: model)
        model.submitError = "Actual presentation error"
        active.wrappedValue = offered

        XCTAssertEqual(model.newOrderPresentation, actual)
        XCTAssertEqual(active.wrappedValue, actual)
        XCTAssertEqual(model.submitError, "Actual presentation error")
    }

    /// A small order keeps its digits, a price shows only when there is one,
    /// and the time follows the app's language, not the phone's.
    func testUnplacedOrderRowTexts() throws {
        let market = UnplacedOrder.fixture()
        XCTAssertTrue(UnplacedOrderRow.sizeText(for: market, locale: .us).contains("0.00006"))
        XCTAssertTrue(UnplacedOrderRow.sizeText(for: market, locale: .pl).contains("0,00006"))
        XCTAssertNil(UnplacedOrderRow.priceText(for: market, locale: .us))

        let limit = UnplacedOrder.fixture(price: 46475.5)
        let price = try XCTUnwrap(UnplacedOrderRow.priceText(for: limit, locale: .us))
        XCTAssertTrue(price.contains("46,475.5000"))

        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let created = UnplacedOrderRow.createdText(for: market, locale: .us, timeZone: utc)
        XCTAssertTrue(created.contains("Nov 14, 2023"), created)
        XCTAssertTrue(created.contains("10:13"), created)
        XCTAssertTrue(
            UnplacedOrderRow.createdText(for: market, locale: .pl, timeZone: utc).contains("22:13")
        )
    }

    /// The section draws its rows, and takes no space without any.
    func testUnplacedOrdersSectionRendersOnlyWithRows() throws {
        func height(_ orders: [UnplacedOrder]) -> CGFloat {
            let renderer = ImageRenderer(
                content: VStack { UnplacedOrdersSection(orders: orders, locale: .us) }.frame(width: 320)
            )
            return renderer.uiImage?.size.height ?? 0
        }
        let bare = height([.fixture(reason: nil)])
        let full = height([.fixture(price: 46475.5, reason: "Insufficient funds")])
        XCTAssertGreaterThan(bare, 0)
        XCTAssertGreaterThan(full, bare)
        XCTAssertLessThan(height([]), bare)
    }

    private func makeOrder(
        publicId: String,
        status: String,
        walletPublicId: String?,
        createdAtOffset: TimeInterval,
        price: Double? = 50000.0
    ) -> OrderStatus {
        return OrderData(
            type: "order_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-orders-test",
            topic: nil,
            exchangeOrderId: nil,
            clientOrderId: "cli-\(publicId)",
            instrument: "BTCUSD",
            exchange: "kraken",
            mode: nil,
            side: "buy",
            status: status,
            orderType: "limit",
            size: 1.0,
            filledSize: 0.0,
            price: price,
            averagePrice: nil,
            reason: nil,
            timeInForce: nil,
            error: nil,
            createdAt: Self.baseTimestamp.addingTimeInterval(createdAtOffset),
            updatedAt: nil,
            leverage: nil,
            reduceOnly: nil,
            walletPublicId: walletPublicId,
            operatorPublicId: nil,
            userPublicId: nil,
            planPublicId: nil,
            pairedGroupId: nil,
            pairedGroupSize: nil,
            pairedGroupIndex: nil,
            pairedGroupPolicy: nil,
            idempotencyKey: nil,
            postOnly: nil,
            inertFlags: nil
        )
    }

    func testCancelConfirmationMessageENFormatsLimitOrder() {
        let order = makeOrder(
            publicId: "order-en",
            status: "open",
            walletPublicId: "wallet-a",
            createdAtOffset: 0,
            price: 1.5
        )
        XCTAssertEqual(
            OrdersView.cancelConfirmationMessage(for: order, locale: .us),
            "BTCUSD BUY 1.0000 @ 1.5000 will be cancelled at the venue."
        )
    }

    func testCancelConfirmationMessagePLFormatsMarketOrder() {
        let order = makeOrder(
            publicId: "order-pl",
            status: "open",
            walletPublicId: "wallet-a",
            createdAtOffset: 0,
            price: nil
        )
        XCTAssertEqual(
            OrdersView.cancelConfirmationMessage(for: order, locale: .pl),
            "BTCUSD BUY 1,0000 @ rynkowa zostanie anulowane na platformie."
        )
    }

    private func makeExecution(
        publicId: String,
        walletPublicId: String?
    ) -> ExecutionRecord {
        return ExecutionData(
            type: "execution_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-orders-test",
            topic: nil,
            tradeId: nil,
            exchangeOrderId: nil,
            clientOrderId: "cli-\(publicId)",
            instrument: "BTCUSD",
            exchange: "kraken",
            side: "buy",
            size: 1.0,
            price: 50000.0,
            lastSize: 1.0,
            lastPrice: 50000.0,
            fee: 0.1,
            feeAsset: "USD",
            status: "filled",
            executedAt: Self.baseTimestamp,
            walletPublicId: walletPublicId,
            operatorPublicId: nil,
            userPublicId: nil,
            liquidityRole: nil,
            pairedGroupId: nil,
            pairedGroupSize: nil,
            pairedGroupIndex: nil,
            pairedGroupPolicy: nil
        )
    }

    /// Open lifecycle states from ``OrderStatusEnum`` (``new`` /
    /// ``submitted`` / ``open`` / ``partially_filled``) pass through;
    /// terminal states (``filled``/``cancelled``/``rejected``) drop.
    func testFilterOpenKeepsOnlyOpenStatuses() {
        let orders = [
            makeOrder(publicId: "n", status: "new", walletPublicId: nil, createdAtOffset: 0),
            makeOrder(publicId: "s", status: "submitted", walletPublicId: nil, createdAtOffset: 1),
            makeOrder(publicId: "o", status: "open", walletPublicId: nil, createdAtOffset: 2),
            makeOrder(publicId: "p", status: "partially_filled", walletPublicId: nil, createdAtOffset: 3),
            makeOrder(publicId: "f", status: "filled", walletPublicId: nil, createdAtOffset: 4),
            makeOrder(publicId: "c", status: "cancelled", walletPublicId: nil, createdAtOffset: 5),
            makeOrder(publicId: "r", status: "rejected", walletPublicId: nil, createdAtOffset: 6),
        ]

        let result = OrdersViewModel.filterOpen(orders: orders, selectedWalletPublicId: nil)

        XCTAssertEqual(result.map(\.publicId), ["n", "s", "o", "p"])
    }

    /// Recent sorts newest-first by ``createdAt`` and caps at the
    /// page limit. Wallet scope still applies — rows from other
    /// wallets are removed before the sort + cap.
    func testFilterRecentSortsByCreatedAtAndCaps() {
        let orders = [
            makeOrder(publicId: "old", status: "filled", walletPublicId: "w-a", createdAtOffset: 0),
            makeOrder(publicId: "newest", status: "filled", walletPublicId: "w-a", createdAtOffset: 100),
            makeOrder(publicId: "mid", status: "filled", walletPublicId: "w-a", createdAtOffset: 50),
            makeOrder(publicId: "other", status: "filled", walletPublicId: "w-b", createdAtOffset: 200),
        ]

        let scoped = OrdersViewModel.filterRecent(
            orders: orders,
            selectedWalletPublicId: "w-a",
            limit: 50
        )

        XCTAssertEqual(scoped.map(\.publicId), ["newest", "mid", "old"])

        let capped = OrdersViewModel.filterRecent(
            orders: orders,
            selectedWalletPublicId: nil,
            limit: 2
        )

        XCTAssertEqual(capped.count, 2)
        XCTAssertEqual(capped.first?.publicId, "other")
    }

    /// Fills respect wallet scope; rows with ``nil`` wallet pass
    /// through so legacy / system executions are not silently dropped.
    func testFilterFillsRespectsWalletScope() {
        let executions = [
            makeExecution(publicId: "x-a", walletPublicId: "w-a"),
            makeExecution(publicId: "x-b", walletPublicId: "w-b"),
            makeExecution(publicId: "x-orphan", walletPublicId: nil),
        ]

        let scoped = OrdersViewModel.filterFills(
            executions: executions,
            selectedWalletPublicId: "w-a"
        )

        XCTAssertEqual(Set(scoped.map(\.publicId)), Set(["x-a", "x-orphan"]))

        let unscoped = OrdersViewModel.filterFills(
            executions: executions,
            selectedWalletPublicId: nil
        )

        XCTAssertEqual(unscoped.count, 3)
    }

    func testWalletMatchesCoversScopedUnscopedAndLegacyRows() {
        XCTAssertTrue(OrdersViewModel.walletMatches(rowWalletId: nil, selected: nil))
        XCTAssertTrue(OrdersViewModel.walletMatches(rowWalletId: "w-a", selected: nil))
        XCTAssertTrue(OrdersViewModel.walletMatches(rowWalletId: nil, selected: "w-a"))
        XCTAssertTrue(OrdersViewModel.walletMatches(rowWalletId: "w-a", selected: "w-a"))
        XCTAssertFalse(OrdersViewModel.walletMatches(rowWalletId: "w-b", selected: "w-a"))
    }

    /// Surface-load-errors branch (PR #2): the orders list prepends
    /// a "Couldn't load" Section when the most recent fetch failed.
    func testShouldShowLoadErrorWhenErrorMessageSet() {
        XCTAssertTrue(
            OrdersViewModel.shouldShowLoadError(
                errorMessage: "Network unavailable",
                isLoading: false
            )
        )
    }

    /// Mid-load suppression — the spinner state owns the screen, no
    /// stale error banner flashes above an active fetch.
    func testShouldNotShowLoadErrorWhileLoading() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowLoadError(
                errorMessage: "Network unavailable",
                isLoading: true
            )
        )
    }

    func testShouldNotShowLoadErrorWhenNil() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowLoadError(
                errorMessage: nil,
                isLoading: false
            )
        )
    }

    /// Empty-string defensiveness — the catch block sets
    /// ``error.localizedDescription`` which can theoretically be
    /// empty, in which case the banner has nothing to show.
    func testShouldNotShowLoadErrorOnEmptyString() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowLoadError(
                errorMessage: "",
                isLoading: false
            )
        )
    }

    /// Loading-placeholder branch (PR #2 fix-up): when isLoading
    /// suppresses the error banner and the active segment has no
    /// rows, a "Loading…" placeholder replaces the blank list the
    /// user would otherwise stare at after tapping Retry.
    func testShouldShowLoadingPlaceholderWhenLoadingAndEmpty() {
        XCTAssertTrue(
            OrdersViewModel.shouldShowLoadingPlaceholder(
                isLoading: true,
                activeSegmentIsEmpty: true
            )
        )
    }

    /// Cached rows take priority — re-fetching while the user has
    /// existing data on screen leaves the list visible instead of
    /// pushing a placeholder above their working data.
    func testShouldNotShowLoadingPlaceholderWhenSegmentHasData() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowLoadingPlaceholder(
                isLoading: true,
                activeSegmentIsEmpty: false
            )
        )
    }

    func testShouldNotShowLoadingPlaceholderWhenIdle() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowLoadingPlaceholder(
                isLoading: false,
                activeSegmentIsEmpty: true
            )
        )
    }

    /// Settled load with no rows in the active segment: the empty
    /// state replaces the blank list.
    func testShouldShowEmptyStateWhenSettledAndEmpty() {
        XCTAssertTrue(
            OrdersViewModel.shouldShowEmptyState(
                isLoading: false,
                errorMessage: nil,
                activeSegmentIsEmpty: true
            )
        )
    }

    func testShouldNotShowEmptyStateWhenSegmentHasRows() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowEmptyState(
                isLoading: false,
                errorMessage: nil,
                activeSegmentIsEmpty: false
            )
        )
    }

    /// The "Loading…" placeholder owns the space while a load runs.
    func testShouldNotShowEmptyStateWhileLoading() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowEmptyState(
                isLoading: true,
                errorMessage: nil,
                activeSegmentIsEmpty: true
            )
        )
    }

    /// A failed load shows the error banner, not "No open orders".
    func testShouldNotShowEmptyStateWhenLoadFailed() {
        XCTAssertFalse(
            OrdersViewModel.shouldShowEmptyState(
                isLoading: false,
                errorMessage: "Network down",
                activeSegmentIsEmpty: true
            )
        )
    }

    /// An empty error string does not raise the banner, so the empty
    /// state still shows.
    func testShouldShowEmptyStateWhenErrorMessageIsEmpty() {
        XCTAssertTrue(
            OrdersViewModel.shouldShowEmptyState(
                isLoading: false,
                errorMessage: "",
                activeSegmentIsEmpty: true
            )
        )
    }

    /// Every segment's empty-state keys resolve to English catalog copy.
    func testEmptyStateKeysResolveForEverySegment() {
        let expected: [OrdersSegment: (String, String)] = [
            .open: ("No open orders", "Your open orders will appear here."),
            .recent: ("No recent orders", "Your recent orders will appear here."),
            .fills: ("No fills", "Your order fills will appear here."),
        ]
        for segment in OrdersSegment.allCases {
            XCTAssertEqual(LocaleStrings.localized(segment.emptyTitleKey, in: .en), expected[segment]?.0)
            XCTAssertEqual(LocaleStrings.localized(segment.emptyMessageKey, in: .en), expected[segment]?.1)
            XCTAssertFalse(segment.emptySystemImage.isEmpty)
        }
    }

    /// Polish copy comes from the catalog, not the English fallback.
    func testOpenEmptyStateTitleIsLocalized() {
        XCTAssertEqual(
            LocaleStrings.localized(OrdersSegment.open.emptyTitleKey, in: .pl),
            "Brak otwartych zleceń"
        )
    }
}
