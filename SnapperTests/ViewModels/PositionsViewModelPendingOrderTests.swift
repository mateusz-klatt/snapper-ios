import XCTest
@testable import Snapper

/// How ``PositionsViewModel`` routes partial reduce and full close
/// orders through ``OrderSubmitter`` and ``PendingOrderStore``
/// (snapper-ios #270): durable write-ahead before dispatch,
/// body-carried ``idempotency_key``, banner hand-over on unknown / 409
/// / parked outcomes, Retry reusing the exact persisted key and bytes,
/// bidirectional gate sharing with ``OrdersViewModel``, scope / wallet
/// verification, and cross-session namespace isolation.
@MainActor
final class PositionsViewModelPendingOrderTests: XCTestCase {

    private var harness: OrderSubmitterHarness!
    private var appState: AppState!
    private var suiteName = ""

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_796_000_000)

    private static let fixedProvenance = EnvelopeMinter.Provenance(
        publicId: "01961234-5678-7000-8000-000000000270",
        sessionId: "session-270",
        sequenceId: 11,
        timestamp: Date(timeIntervalSince1970: 1_796_000_000),
        timestampString: "2026-12-30T00:53:20Z"
    )

    override func setUp() async throws {
        try await super.setUp()
        harness = OrderSubmitterHarness()
        suiteName = "PositionsViewModelPendingOrderTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        appState = AppState(userDefaults: defaults)
        appState.locale = .us
        appState.availableWallets = [WalletInfoFixture.make(publicId: "wallet-1", label: "Main")]
        appState.selectedWalletPublicId = "wallet-1"
        harness.api.fetchPositionsHandler = { [] }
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

    private func makeViewModel() -> PositionsViewModel {
        PositionsViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
    }

    private func makeOrdersViewModel() -> OrdersViewModel {
        OrdersViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
    }

    private func makePosition(
        publicId: String = "pos-1",
        instrument: String = "BTC/USD",
        instrumentPublicId: String? = "inst-1",
        walletPublicId: String? = "wallet-1",
        quantity: Double = 1.0,
        mode: String? = "live"
    ) -> PositionSnapshot {
        PositionData(
            type: "position_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-270",
            topic: nil,
            instrument: instrument,
            instrumentPublicId: instrumentPublicId,
            exchange: "kraken",
            mode: mode,
            quantity: quantity,
            averagePrice: 50_000,
            unrealizedPnl: 120,
            realizedPnl: 0,
            markPrice: nil,
            markedAt: nil,
            markAsOf: nil,
            markStale: nil,
            sourceVenueEventId: nil,
            positionCyclePublicId: "cycle-1",
            walletPublicId: walletPublicId,
            canProtect: nil,
            financing: nil,
            isDust: nil,
            quantityDecimals: nil,
            priceDecimals: nil
        )
    }

    private final class RecordedSends: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(retry: Bool, key: String, wire: Data, pin: SessionPin, onDiskSlot: PendingOrderSlot?)] = []

        func append(
            _ create: DurableCreate,
            pin: SessionPin,
            onDiskSlot: PendingOrderSlot?
        ) {
            lock.withLock {
                items.append((create.isRetry, create.idempotencyKey, create.wire, pin, onDiskSlot))
            }
        }

        var all: [(retry: Bool, key: String, wire: Data, pin: SessionPin, onDiskSlot: PendingOrderSlot?)] {
            lock.withLock { items }
        }
    }

    private static func decodePayload(_ wire: Data) throws -> [String: Any] {
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        return try XCTUnwrap(envelope["payload"] as? [String: Any])
    }

    func testReduceReservesRecordBeforeSendingAndCarriesIdempotencyKey() async throws {
        let viewModel = makeViewModel()
        let position = makePosition(quantity: 1.0)
        let refreshed = makePosition(quantity: 0.75)
        harness.api.fetchPositionsHandler = { [refreshed] }
        let store = harness.store
        let namespace = PendingOrderFixture.namespace
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            let slot = try? await store.load(namespace)
            sends.append(create, pin: pin, onDiskSlot: slot)
            return OrderSubmitterHarness.created
        }

        let succeeded = await viewModel.submitMarketReduce(
            position: position,
            quantity: 0.25,
            idempotencyKey: "reduce-key-1",
            provenance: Self.fixedProvenance
        )

        XCTAssertTrue(succeeded)
        XCTAssertNil(viewModel.submitError)
        XCTAssertEqual(viewModel.positions.map(\.quantity), [0.75])
        XCTAssertEqual(sends.all.count, 1)
        let first = try XCTUnwrap(sends.all.first)
        XCTAssertFalse(first.retry)
        XCTAssertEqual(first.key, "reduce-key-1")
        XCTAssertEqual(first.pin, OrderSubmitterHarness.pin)
        guard case .record(let persistedDuringSend) = first.onDiskSlot else {
            return XCTFail("Expected sending record on disk before network dispatch, got \(String(describing: first.onDiskSlot))")
        }
        XCTAssertEqual(persistedDuringSend.phase, .sending)
        XCTAssertEqual(persistedDuringSend.idempotencyKey, "reduce-key-1")
        XCTAssertEqual(persistedDuringSend.wire, first.wire)
        let payload = try Self.decodePayload(first.wire)
        XCTAssertEqual(payload["idempotency_key"] as? String, "reduce-key-1")
        XCTAssertEqual(payload["reduce_only"] as? Bool, true)
        XCTAssertEqual(payload["side"] as? String, "sell")
        XCTAssertEqual(payload["quantity"] as? Double, 0.25)
        XCTAssertEqual(payload["wallet_public_id"] as? String, "wallet-1")
        let settledSlot = try await store.load(namespace)
        XCTAssertEqual(settledSlot, .empty)
        XCTAssertTrue(harness.submitter.canStartCreate)
    }

    func testCloseReservesRecordBeforeSendingAndCarriesIdempotencyKeyForShortPosition() async throws {
        let viewModel = makeViewModel()
        let shortPosition = makePosition(quantity: -2.5)
        let store = harness.store
        let namespace = PendingOrderFixture.namespace
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            let slot = try? await store.load(namespace)
            sends.append(create, pin: pin, onDiskSlot: slot)
            return OrderSubmitterHarness.created
        }

        let succeeded = await viewModel.submitClose(
            position: shortPosition,
            idempotencyKey: "close-key-1",
            provenance: Self.fixedProvenance
        )

        XCTAssertTrue(succeeded)
        XCTAssertNil(viewModel.submitError)
        XCTAssertEqual(sends.all.count, 1)
        let first = try XCTUnwrap(sends.all.first)
        XCTAssertEqual(first.key, "close-key-1")
        guard case .record(let persistedDuringSend) = first.onDiskSlot else {
            return XCTFail("Expected sending record on disk before close dispatch")
        }
        XCTAssertEqual(persistedDuringSend.phase, .sending)
        XCTAssertEqual(persistedDuringSend.idempotencyKey, "close-key-1")
        let payload = try Self.decodePayload(first.wire)
        XCTAssertEqual(payload["idempotency_key"] as? String, "close-key-1")
        XCTAssertEqual(payload["reduce_only"] as? Bool, true)
        XCTAssertEqual(payload["side"] as? String, "buy")
        XCTAssertEqual(payload["quantity"] as? Double, 2.5)
        let settledSlot = try await store.load(namespace)
        XCTAssertEqual(settledSlot, .empty)
    }

    func testTimeoutParksRecordShowsBannerAndRetryReusesExactKeyAndWire() async throws {
        let viewModel = makeViewModel()
        let position = makePosition(instrument: "ETH/USD", quantity: 1.5)
        let store = harness.store
        let namespace = PendingOrderFixture.namespace
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            let slot = try? await store.load(namespace)
            sends.append(create, pin: pin, onDiskSlot: slot)
            return .failure(.network(code: URLError.timedOut.rawValue))
        }

        let handedOver = await viewModel.submitClose(
            position: position,
            idempotencyKey: "timeout-close-key",
            provenance: Self.fixedProvenance
        )

        XCTAssertTrue(handedOver, "An unknown outcome closes any sheet and hands over to the shell banner")
        XCTAssertNil(viewModel.submitError, "No misleading failure alert on top of an unknown outcome")
        XCTAssertFalse(harness.submitter.canStartCreate)
        XCTAssertFalse(viewModel.canBeginReduce(for: position))
        let parkedSlot = try await store.load(namespace)
        guard case .record(let parkedRecord) = parkedSlot else {
            return XCTFail("Expected unknown record on disk after timeout, got \(parkedSlot)")
        }
        XCTAssertEqual(parkedRecord.phase, .unknown)
        XCTAssertEqual(parkedRecord.idempotencyKey, "timeout-close-key")
        let banner = try XCTUnwrap(harness.submitter.unresolved)
        XCTAssertEqual(banner.kind, .unknown)
        XCTAssertTrue(banner.canRetry)
        XCTAssertFalse(banner.isParked)
        XCTAssertEqual(banner.wallet, "wallet-1")
        XCTAssertEqual(banner.walletLabel, "Main")
        XCTAssertEqual(banner.summary, OrderSummary(instrument: "ETH/USD", side: "sell", quantity: 1.5))

        let firstSend = try XCTUnwrap(sends.all.first)
        harness.api.createOrderWireHandler = { create, pin in
            let slot = try? await store.load(namespace)
            sends.append(create, pin: pin, onDiskSlot: slot)
            return OrderSubmitterHarness.created
        }
        let statusChecksBefore = harness.submitter.statusCheckRequests

        let retryResult = await harness.submitter.retry()

        XCTAssertEqual(retryResult, .created)
        XCTAssertEqual(sends.all.count, 2)
        let retrySend = sends.all[1]
        XCTAssertTrue(retrySend.retry)
        XCTAssertEqual(retrySend.key, "timeout-close-key")
        XCTAssertEqual(retrySend.wire, firstSend.wire, "Retry must replay the exact persisted bytes")
        XCTAssertNil(harness.submitter.unresolved)
        XCTAssertTrue(harness.submitter.canStartCreate)
        XCTAssertTrue(viewModel.canBeginReduce(for: position))
        XCTAssertEqual(harness.submitter.statusCheckRequests, statusChecksBefore + 1)
    }

    func testGateBlocksCloseAndReduceWhileUnresolvedRecordExistsAndViceVersa() async throws {
        let positionsVM = makeViewModel()
        let ordersVM = makeOrdersViewModel()
        let position = makePosition()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return .response(statusCode: 503, body: Data())
        }

        let presentation = try XCTUnwrap(ordersVM.beginNewOrderPresentation())
        let orderHandedOver = await ordersVM.confirmNewOrder(
            review: try harness.review(),
            presentationID: presentation.id
        )
        XCTAssertTrue(orderHandedOver)
        XCTAssertEqual(sends.all.count, 1)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .unknown)

        XCTAssertFalse(positionsVM.canBeginReduce(for: position))
        let closeResult = await positionsVM.submitClose(position: position, idempotencyKey: "blocked-close")
        XCTAssertFalse(closeResult)
        XCTAssertEqual(
            positionsVM.submitError,
            "Another order is still unresolved. Resolve it before placing a new one."
        )
        positionsVM.submitError = nil
        let reduceResult = await positionsVM.submitMarketReduce(
            position: position,
            quantity: 0.25,
            idempotencyKey: "blocked-reduce"
        )
        XCTAssertFalse(reduceResult)
        XCTAssertEqual(
            positionsVM.submitError,
            "Another order is still unresolved. Resolve it before placing a new one."
        )
        XCTAssertEqual(sends.all.count, 1, "Blocked close and reduce must not dispatch any request")

        let cleared = await harness.submitter.acknowledge()
        XCTAssertTrue(cleared)
        XCTAssertTrue(positionsVM.canBeginReduce(for: position))

        let closeTimedOut = await positionsVM.submitClose(position: position, idempotencyKey: "close-blocks-new")
        XCTAssertTrue(closeTimedOut)
        XCTAssertEqual(sends.all.count, 2)
        XCTAssertFalse(ordersVM.canBeginNewOrder, "An unresolved close also closes the new-order gate")
        XCTAssertNil(ordersVM.beginNewOrderPresentation())
    }

    func testKeyReuse409OnReduceMarksAlreadySubmittedWithNoRetry() async throws {
        let viewModel = makeViewModel()
        let position = makePosition()
        harness.api.createOrderWireHandler = { _, _ in
            .response(statusCode: 409, body: PendingOrderFixture.reusedKeyBody)
        }

        let handedOver = await viewModel.submitMarketReduce(
            position: position,
            quantity: 0.5,
            idempotencyKey: "reused-reduce-key"
        )

        XCTAssertTrue(handedOver)
        XCTAssertNil(viewModel.submitError)
        let banner = try XCTUnwrap(harness.submitter.unresolved)
        XCTAssertEqual(banner.kind, .alreadySubmitted)
        XCTAssertFalse(banner.canRetry)
        let retryResult = await harness.submitter.retry()
        XCTAssertEqual(retryResult, .blocked)
        XCTAssertFalse(viewModel.canBeginReduce(for: position))
    }

    func testWrongWalletUnverifiedWalletOrSignedOutSessionBlocksReduceWithoutSending() async throws {
        let viewModel = makeViewModel()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return OrderSubmitterHarness.created
        }

        let otherWalletPosition = makePosition(walletPublicId: "wallet-2")
        XCTAssertFalse(viewModel.canBeginReduce(for: otherWalletPosition))
        let wrongWalletResult = await viewModel.submitClose(position: otherWalletPosition)
        XCTAssertFalse(wrongWalletResult)
        XCTAssertEqual(
            viewModel.submitError,
            "Another order is still unresolved. Resolve it before placing a new one."
        )

        harness.session = OrderSubmitterHarness.session(wallet: "")
        let activePosition = makePosition(walletPublicId: "wallet-1")
        XCTAssertFalse(viewModel.canBeginReduce(for: activePosition))
        let unverifiedResult = await viewModel.submitMarketReduce(position: activePosition, quantity: 0.5)
        XCTAssertFalse(unverifiedResult)

        harness.session = nil
        XCTAssertFalse(viewModel.canBeginReduce(for: activePosition))
        let signedOutResult = await viewModel.submitClose(position: activePosition)
        XCTAssertFalse(signedOutResult)

        XCTAssertTrue(sends.all.isEmpty)
        let slot = try await harness.store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .empty)
    }

    func testWriteAheadSyncFailureSendsNothingAndSurfacesStorageError() async throws {
        let viewModel = makeViewModel()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return OrderSubmitterHarness.created
        }
        harness.syncer.failing = true

        let succeeded = await viewModel.submitClose(position: makePosition(), idempotencyKey: "unsent-key")

        XCTAssertFalse(succeeded)
        XCTAssertTrue(sends.all.isEmpty)
        XCTAssertEqual(
            viewModel.submitError,
            "This device's storage couldn't save the order safely, so it wasn't sent."
        )
    }

    func testFirstAttemptRejectionClearsSlotAndSurfacesBackendMessage() async throws {
        let viewModel = makeViewModel()
        let body = Data(#"{"detail":"Reduce exceeds open position"}"#.utf8)
        harness.api.createOrderWireHandler = { _, _ in
            .response(statusCode: 422, body: body)
        }

        let succeeded = await viewModel.submitMarketReduce(
            position: makePosition(),
            quantity: 0.5,
            idempotencyKey: "rejected-reduce"
        )

        XCTAssertFalse(succeeded)
        XCTAssertEqual(
            viewModel.submitError,
            "Couldn't submit the order. Try again.\nReduce exceeds open position"
        )
        let slot = try await harness.store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .empty)
        XCTAssertTrue(harness.submitter.canStartCreate)
    }

    func testRefusalWithStuckLocalRecordHandsOverToBanner() async throws {
        let viewModel = makeViewModel()
        let syncer = harness.syncer
        harness.api.createOrderWireHandler = { _, _ in
            syncer.failing = true
            return .response(statusCode: 422, body: Data())
        }

        let handedOver = await viewModel.submitClose(position: makePosition(), idempotencyKey: "stuck-close")

        XCTAssertTrue(handedOver)
        XCTAssertNil(viewModel.submitError)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .stuck(created: false))
        XCTAssertFalse(viewModel.canBeginReduce(for: makePosition()))
    }

    func testCrossSessionResultSettlesOriginalNamespaceOnlyAndPublishesNothingToNewSession() async throws {
        let viewModel = makeViewModel()
        let alice = PendingOrderFixture.namespace
        let bob = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        harness.api.createOrderWireHandler = { [harness] _, _ in
            await MainActor.run {
                harness?.session = OrderSubmitterHarness.session(namespace: bob)
            }
            return .response(statusCode: 503, body: Data())
        }

        let result = await viewModel.submitClose(
            position: makePosition(),
            idempotencyKey: "alice-close-key"
        )

        XCTAssertFalse(result, "Caller does not publish Alice's completion once Bob is signed in")
        XCTAssertNil(viewModel.submitError)
        let aliceSlot = try await harness.store.load(alice)
        guard case .record(let aliceRecord) = aliceSlot else {
            return XCTFail("Expected Alice's close to settle in Alice's namespace, got \(aliceSlot)")
        }
        XCTAssertEqual(aliceRecord.phase, .unknown)
        XCTAssertEqual(aliceRecord.idempotencyKey, "alice-close-key")
        let bobSlot = try await harness.store.load(bob)
        XCTAssertEqual(bobSlot, .empty)

        await harness.submitter.activate()
        XCTAssertNil(harness.submitter.unresolved, "Bob never sees Alice's unresolved close")
        XCTAssertTrue(harness.submitter.canStartCreate)

        harness.session = OrderSubmitterHarness.session(namespace: alice)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .unknown)
    }

    func testCrossSessionRefusalDoesNotLeakSubmitErrorToNewSession() async throws {
        let viewModel = makeViewModel()
        let bob = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        harness.api.createOrderWireHandler = { [harness] _, _ in
            await MainActor.run {
                harness?.session = OrderSubmitterHarness.session(namespace: bob)
            }
            return .response(statusCode: 422, body: Data(#"{"detail":"Alice error"}"#.utf8))
        }

        let result = await viewModel.submitMarketReduce(
            position: makePosition(),
            quantity: 0.5,
            idempotencyKey: "alice-refused-key"
        )

        XCTAssertFalse(result)
        XCTAssertNil(viewModel.submitError, "Alice's refusal message must not be shown to Bob")
    }

    func testTwoViewModelsRacingCloseAgainstSharedSubmitterSendAtMostOnce() async throws {
        let firstVM = makeViewModel()
        let secondVM = makeViewModel()
        let position = makePosition()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return OrderSubmitterHarness.created
        }

        async let first = firstVM.submitClose(position: position, idempotencyKey: "race-1")
        async let second = secondVM.submitClose(position: position, idempotencyKey: "race-2")
        let outcomes = await [first, second]

        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        XCTAssertEqual(outcomes.filter { !$0 }.count, 1)
        XCTAssertEqual(sends.all.count, 1, "Shared submitter must serialize concurrent close calls")
    }

    func testInvalidQuantityAndFlatPositionAreRejectedBeforeSend() async {
        let viewModel = makeViewModel()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return OrderSubmitterHarness.created
        }

        let zeroQty = await viewModel.submitMarketReduce(position: makePosition(quantity: 1.0), quantity: 0)
        XCTAssertFalse(zeroQty)
        XCTAssertEqual(viewModel.submitError, "Invalid quantity")

        viewModel.submitError = nil
        let nonFiniteQty = await viewModel.submitMarketReduce(position: makePosition(quantity: 1.0), quantity: .nan)
        XCTAssertFalse(nonFiniteQty)
        XCTAssertEqual(viewModel.submitError, "Invalid quantity")

        viewModel.submitError = nil
        let flatPosition = await viewModel.submitMarketReduce(position: makePosition(quantity: 0.0), quantity: 0.5)
        XCTAssertFalse(flatPosition)
        XCTAssertEqual(viewModel.submitError, "Invalid quantity")
        XCTAssertTrue(sends.all.isEmpty)
    }

    func testEmptyIdempotencyKeyFailsCommandBuildWithoutSending() async {
        let viewModel = makeViewModel()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return OrderSubmitterHarness.created
        }

        let succeeded = await viewModel.submitMarketReduce(
            position: makePosition(quantity: 1.0),
            quantity: 0.5,
            idempotencyKey: ""
        )

        XCTAssertFalse(succeeded)
        XCTAssertEqual(
            viewModel.submitError,
            "Couldn't save the order on this device, so it wasn't sent. Try again."
        )
        XCTAssertTrue(sends.all.isEmpty)
    }

    func testExternalSlotReservationCausesPostSendBlockedError() async throws {
        let viewModel = makeViewModel()
        let sends = RecordedSends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin: pin, onDiskSlot: nil)
            return OrderSubmitterHarness.created
        }
        _ = try await harness.store.reserveIfEmpty(PendingOrderFixture.record())

        let succeeded = await viewModel.submitMarketReduce(
            position: makePosition(quantity: 1.0),
            quantity: 0.5,
            idempotencyKey: "post-send-blocked"
        )

        XCTAssertFalse(succeeded)
        XCTAssertEqual(
            viewModel.submitError,
            "Another order is still unresolved. Resolve it before placing a new one."
        )
        XCTAssertTrue(sends.all.isEmpty)
        XCTAssertFalse(harness.submitter.canStartCreate)
    }
}
