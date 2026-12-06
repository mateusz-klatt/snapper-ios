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
        XCTAssertNil(viewModel.submitError)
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
        XCTAssertEqual(viewModel.submitError, "Couldn't submit the order. Try again.\nCaps exceeded")
        XCTAssertTrue(viewModel.canBeginNewOrder)
    }

    func testAFailedSaveSaysNothingWasSent() async throws {
        let viewModel = makeViewModel()
        harness.syncer.failing = true

        let (result, _) = try await confirm(OrderSubmitterHarness.created, on: viewModel)

        XCTAssertFalse(result)
        XCTAssertEqual(
            viewModel.submitError,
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
        XCTAssertEqual(viewModel.submitError, "Couldn't save the order on this device, so it wasn't sent. Try again.")
    }

    func testABlockedConfirmSaysAnotherOrderIsUnresolved() async throws {
        let viewModel = makeViewModel()
        let presentation = try XCTUnwrap(viewModel.beginNewOrderPresentation())
        let stale = try harness.review(session: OrderSubmitterHarness.session(desk: "desk-2"))

        let result = await viewModel.confirmNewOrder(review: stale, presentationID: presentation.id)

        XCTAssertFalse(result)
        XCTAssertEqual(
            viewModel.submitError,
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
        XCTAssertNil(viewModel.submitError, "Alice's refusal is not shown to Bob")
        XCTAssertEqual(viewModel.newOrderPresentation?.id, presentation.id)
    }

    func testRejectionMessageWithoutDetailIsTheGenericCopy() {
        XCTAssertEqual(OrdersViewModel.rejectionMessage(nil, language: .en), "Couldn't submit the order. Try again.")
        XCTAssertEqual(OrdersViewModel.rejectionMessage("", language: .en), "Couldn't submit the order. Try again.")
    }
}
