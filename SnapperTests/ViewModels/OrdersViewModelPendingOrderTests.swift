import XCTest
@testable import Snapper

/// How ``OrdersViewModel`` publishes a confirmed order's outcome and
/// gates new orders on the ``OrderSubmitter`` (snapper-ios #258).
@MainActor
final class OrdersViewModelPendingOrderTests: XCTestCase {

    private var harness: OrderSubmitterHarness!
    private var appState: AppState!
    private var suiteName = ""

    override func setUp() async throws {
        try await super.setUp()
        harness = OrderSubmitterHarness()
        suiteName = "OrdersViewModelPendingOrderTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        appState = AppState(userDefaults: defaults)
        appState.locale = .us
        appState.availableWallets = [WalletInfoFixture.make(publicId: "wallet-1", label: "Main")]
        appState.selectedWalletPublicId = "wallet-1"
        harness.api.fetchOrdersHandler = { [] }
        harness.api.fetchExecutionsHandler = { [] }
        await harness.submitter.activate()
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suiteName)
        harness = nil
        appState = nil
        try await super.tearDown()
    }

    private func makeViewModel() -> OrdersViewModel {
        OrdersViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
    }

    private func confirm(
        _ attempt: CreateAttempt,
        on viewModel: OrdersViewModel
    ) async throws -> (result: Bool, presentation: OrdersViewModel.NewOrderPresentation) {
        harness.api.createOrderWireHandler = { _, _ in attempt }
        let presentation = try XCTUnwrap(viewModel.beginNewOrderPresentation())
        let result = await viewModel.confirmNewOrder(review: try harness.review(), presentationID: presentation.id)
        return (result, presentation)
    }

    func testAnUnknownOutcomeHandsOverToTheBannerAndClosesTheGate() async throws {
        let viewModel = makeViewModel()

        let (result, _) = try await confirm(.response(statusCode: 503, body: Data()), on: viewModel)

        XCTAssertTrue(result)
        XCTAssertNil(viewModel.newOrderPresentation, "The sheet closes; the shell banner takes over")
        XCTAssertNil(viewModel.newOrderError)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .unknown)
        XCTAssertFalse(viewModel.canBeginNewOrder)
        XCTAssertNil(viewModel.beginNewOrderPresentation(), "The + button is refused while the order is unresolved")
    }

    func testAlreadySubmittedAndNotSentAlsoHandOver() async throws {
        let viewModel = makeViewModel()
        let (submitted, _) = try await confirm(.response(statusCode: 409, body: PendingOrderFixture.reusedKeyBody), on: viewModel)
        XCTAssertTrue(submitted)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .alreadySubmitted)
        await harness.submitter.acknowledge()

        let (parked, _) = try await confirm(.failure(.notSent), on: viewModel)
        XCTAssertTrue(parked)
        XCTAssertNil(viewModel.newOrderPresentation)
        XCTAssertNotNil(harness.submitter.unresolved)
    }

    func testARejectionKeepsTheSheetWithTheBackendMessage() async throws {
        let viewModel = makeViewModel()
        let body = Data(#"{"detail":"Caps exceeded"}"#.utf8)

        let (result, presentation) = try await confirm(.response(statusCode: 422, body: body), on: viewModel)

        XCTAssertFalse(result)
        XCTAssertEqual(viewModel.newOrderPresentation?.id, presentation.id)
        XCTAssertEqual(viewModel.newOrderError, "Couldn't submit the order. Try again.\nCaps exceeded")
        XCTAssertTrue(viewModel.canBeginNewOrder)
    }

    func testAFailedSaveSaysNothingWasSent() async throws {
        let viewModel = makeViewModel()
        harness.syncer.failing = true

        let (result, _) = try await confirm(OrderSubmitterHarness.created, on: viewModel)

        XCTAssertFalse(result)
        XCTAssertEqual(
            viewModel.newOrderError,
            "This device's storage couldn't save the order safely, so it wasn't sent."
        )
    }

    func testAnUndispatchableRecordIsAPlainSaveFailure() async throws {
        let viewModel = makeViewModel()
        let presentation = try XCTUnwrap(viewModel.beginNewOrderPresentation())
        let reviewed = try harness.review()
        let broken = OrderReview(token: 1, body: reviewed.body, wire: Data("{}".utf8), session: reviewed.session)

        let result = await viewModel.confirmNewOrder(review: broken, presentationID: presentation.id)

        XCTAssertFalse(result)
        XCTAssertEqual(viewModel.newOrderError, "Couldn't save the order on this device, so it wasn't sent. Try again.")
    }

    func testABlockedConfirmSaysAnotherOrderIsUnresolved() async throws {
        let viewModel = makeViewModel()
        let presentation = try XCTUnwrap(viewModel.beginNewOrderPresentation())
        let stale = try harness.review(session: OrderSubmitterHarness.session(desk: "desk-2"))

        let result = await viewModel.confirmNewOrder(review: stale, presentationID: presentation.id)

        XCTAssertFalse(result)
        XCTAssertEqual(
            viewModel.newOrderError,
            "Another order is still unresolved. Resolve it before placing a new one."
        )
    }

    func testASessionChangeMidFlightPublishesNothing() async throws {
        let viewModel = makeViewModel()
        let bob = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        harness.api.createOrderWireHandler = { [harness] _, _ in
            await MainActor.run { harness?.session = OrderSubmitterHarness.session(namespace: bob) }
            return .response(statusCode: 422, body: Data())
        }
        let presentation = try XCTUnwrap(viewModel.beginNewOrderPresentation())

        let result = await viewModel.confirmNewOrder(review: try harness.review(), presentationID: presentation.id)

        XCTAssertFalse(result)
        XCTAssertNil(viewModel.newOrderError, "Alice's refusal is not shown to Bob")
        XCTAssertEqual(viewModel.newOrderPresentation?.id, presentation.id)
    }

    /// A refusal whose record could not be cleared closes the sheet: the
    /// gate is closed, so Review could never be tapped again, and the
    /// shell banner offers "Clear local record".
    func testARefusalWithAStuckRecordHandsOverToTheBanner() async throws {
        let viewModel = makeViewModel()
        let syncer = harness.syncer
        harness.api.createOrderWireHandler = { _, _ in
            syncer.failing = true
            return .response(statusCode: 422, body: Data())
        }
        let presentation = try XCTUnwrap(viewModel.beginNewOrderPresentation())

        let result = await viewModel.confirmNewOrder(review: try harness.review(), presentationID: presentation.id)

        XCTAssertTrue(result)
        XCTAssertNil(viewModel.newOrderPresentation)
        XCTAssertNil(viewModel.newOrderError)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .stuck(created: false))
    }

    /// Check Orders shows the unresolved order's wallet even while another
    /// wallet is selected, says so, and goes back on request.
    func testCheckOrdersShowsTheRecordWalletNotTheSelectedOne() async throws {
        let viewModel = makeViewModel()
        _ = try await confirm(.response(statusCode: 503, body: Data()), on: viewModel)
        appState.availableWallets.append(WalletInfoFixture.make(publicId: "wallet-2", label: "Other"))
        appState.selectedWalletPublicId = "wallet-2"
        harness.session = OrderSubmitterHarness.session(wallet: "wallet-2")
        viewModel.orders = [
            Self.order(publicId: "placed-in-main", wallet: "wallet-1"),
            Self.order(publicId: "other", wallet: "wallet-2"),
        ]
        XCTAssertEqual(viewModel.filteredOpen.map(\.publicId), ["other"], "The selected wallet hides the order")
        XCTAssertEqual(harness.submitter.unresolved?.isParked, true)

        harness.submitter.requestStatusCheck(wallet: harness.submitter.unresolved?.wallet)

        XCTAssertEqual(viewModel.walletFilter, "wallet-1")
        XCTAssertEqual(viewModel.filteredOpen.map(\.publicId), ["placed-in-main"])
        XCTAssertEqual(viewModel.filteredRecent.map(\.publicId), ["placed-in-main"])
        XCTAssertEqual(viewModel.statusCheckWalletLabel, "Main")

        viewModel.showSelectedWallet()
        XCTAssertEqual(viewModel.walletFilter, "wallet-2")
        XCTAssertNil(viewModel.statusCheckWalletLabel)
    }

    func testTheScopeNoticeIsHiddenWhenTheRecordWalletIsSelected() async throws {
        let viewModel = makeViewModel()
        _ = try await confirm(.response(statusCode: 503, body: Data()), on: viewModel)
        harness.submitter.requestStatusCheck(wallet: "wallet-1")
        XCTAssertEqual(viewModel.walletFilter, "wallet-1")
        XCTAssertNil(viewModel.statusCheckWalletLabel)
        harness.submitter.requestStatusCheck(wallet: "wallet-9")
        XCTAssertEqual(viewModel.statusCheckWalletLabel, "wallet-9", "Without a matching banner the ID is shown")
    }

    /// Without a matching banner label the notice names the wallet from
    /// the loaded wallets, never its raw ID.
    func testTheScopeNoticeFallsBackToTheLoadedWalletLabel() async throws {
        let viewModel = makeViewModel()
        _ = try await confirm(.response(statusCode: 503, body: Data()), on: viewModel)
        appState.availableWallets.append(WalletInfoFixture.make(publicId: "wallet-2", label: "Other"))

        harness.submitter.requestStatusCheck(wallet: "wallet-2")

        XCTAssertEqual(viewModel.statusCheckWalletLabel, "Other")
    }

    /// Picking a wallet ends the Check Orders scope: the list follows the
    /// user's choice.
    func testAManualWalletPickEndsTheCheckOrdersScope() async throws {
        let viewModel = makeViewModel()
        _ = try await confirm(.response(statusCode: 503, body: Data()), on: viewModel)
        harness.submitter.requestStatusCheck(wallet: "wallet-1")
        appState.availableWallets.append(WalletInfoFixture.make(publicId: "wallet-2", label: "Other"))
        appState.selectedWalletPublicId = "wallet-2"
        XCTAssertEqual(viewModel.walletFilter, "wallet-1")

        WalletPickerViewModel(api: harness.api, appState: appState, submitter: harness.submitter).selectWallet("wallet-2")

        XCTAssertNil(harness.submitter.statusCheckWallet)
        XCTAssertEqual(viewModel.walletFilter, "wallet-2")
    }

    func testAnUnverifiedSessionWalletBlocksANewOrder() {
        let viewModel = makeViewModel()
        harness.session = OrderSubmitterHarness.session(wallet: "")
        XCTAssertFalse(viewModel.canBeginNewOrder)
        XCTAssertNil(viewModel.beginNewOrderPresentation())
    }

    func testOpeningOrClosingASheetClearsItsError() throws {
        let viewModel = makeViewModel()
        let first = try XCTUnwrap(viewModel.beginNewOrderPresentation())
        viewModel.newOrderError = "Refused"
        viewModel.submitError = "Cancel failed"
        viewModel.endNewOrderPresentation(id: first.id)
        XCTAssertNil(viewModel.newOrderError, "No stale sheet error after a dismissal")
        XCTAssertEqual(viewModel.submitError, "Cancel failed", "The Orders alert keeps only its own errors")
        viewModel.newOrderError = "Stale"
        _ = viewModel.beginNewOrderPresentation()
        XCTAssertNil(viewModel.newOrderError)
    }

    private static func order(publicId: String, wallet: String) -> OrderStatus {
        let timestamp = Date(timeIntervalSince1970: 1_796_000_000)
        return OrderData(
            type: "order_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: timestamp,
            sessionId: "session-258",
            topic: nil,
            exchangeOrderId: nil,
            clientOrderId: "cli-\(publicId)",
            instrument: "BTC/USD",
            exchange: "kraken",
            mode: nil,
            side: "buy",
            status: "open",
            orderType: "market",
            size: 0.5,
            filledSize: 0.0,
            price: nil,
            averagePrice: nil,
            reason: nil,
            timeInForce: nil,
            error: nil,
            createdAt: timestamp,
            updatedAt: nil,
            leverage: nil,
            reduceOnly: nil,
            walletPublicId: wallet,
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

    func testRejectionMessageWithoutDetailIsTheGenericCopy() {
        XCTAssertEqual(OrdersViewModel.rejectionMessage(nil, language: .en), "Couldn't submit the order. Try again.")
        XCTAssertEqual(OrdersViewModel.rejectionMessage("", language: .en), "Couldn't submit the order. Try again.")
    }
}
