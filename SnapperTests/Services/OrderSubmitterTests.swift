import XCTest
@testable import Snapper

/// The order state machine over a real file store (snapper-ios #258,
/// plan section 4, PR 2): write-ahead, settle, recovery, Retry,
/// Dismiss, parking and the create gate.
@MainActor
final class OrderSubmitterTests: XCTestCase {

    private var harness: OrderSubmitterHarness!

    override func setUp() async throws {
        try await super.setUp()
        harness = OrderSubmitterHarness()
    }

    override func tearDown() async throws {
        harness = nil
        try await super.tearDown()
    }

    private var submitter: OrderSubmitter { harness.submitter }
    private var namespace: PendingOrderNamespace { PendingOrderFixture.namespace }

    private func stored() async throws -> PendingOrderSlot {
        try await harness.store.load(namespace)
    }

    private func storedRecord() async throws -> PendingOrderRecord {
        guard case .record(let record) = try await stored() else {
            throw XCTSkip("Expected a stored record")
        }
        return record
    }

    /// Records each send's token and pin.
    private final class Sends: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(retry: Bool, wire: Data, key: String, pin: SessionPin)] = []
        func append(_ create: DurableCreate, _ pin: SessionPin) {
            lock.withLock { stored.append((create.isRetry, create.wire, create.idempotencyKey, pin)) }
        }
        var all: [(retry: Bool, wire: Data, key: String, pin: SessionPin)] { lock.withLock { stored } }
    }

    /// Numbers the reads a test's loader performs.
    private final class LoadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    private func respond(_ attempt: CreateAttempt) -> Sends {
        let sends = Sends()
        harness.api.createOrderWireHandler = { create, pin in
            sends.append(create, pin)
            return attempt
        }
        return sends
    }

    private func sendUnknown() async throws {
        _ = respond(.response(statusCode: 503, body: Data()))
        await submitter.activate()
        let result = await submitter.send(try harness.review())
        XCTAssertEqual(result, .unknown)
    }

    func testTheGateStaysClosedUntilTheSlotHasBeenRead() async {
        XCTAssertFalse(submitter.canStartCreate)
        XCTAssertNil(submitter.unresolved)
        await submitter.activate()
        XCTAssertEqual(submitter.slots[namespace], .empty)
        XCTAssertTrue(submitter.canStartCreate)
        XCTAssertFalse(submitter.isBusy)
    }

    func testWithoutASessionNothingStarts() async throws {
        harness.session = nil
        await submitter.activate()
        XCTAssertFalse(submitter.canStartCreate)
        XCTAssertFalse(submitter.isBusy)
        XCTAssertNil(submitter.unresolved)
        let review = try harness.review(session: OrderSubmitterHarness.session())
        let result = await submitter.send(review)
        XCTAssertEqual(result, .blocked)
        let retried = await submitter.retry()
        XCTAssertEqual(retried, .blocked)
        let dismissed = await submitter.acknowledge()
        XCTAssertFalse(dismissed)
    }

    func testACreatedOrderSendsTheReviewedWireOnceAndClearsTheRecord() async throws {
        let sends = respond(OrderSubmitterHarness.created)
        await submitter.activate()
        let review = try harness.review()

        let result = await submitter.send(review)

        XCTAssertEqual(result, .created)
        XCTAssertEqual(sends.all.count, 1)
        XCTAssertEqual(sends.all.first?.wire, review.wire, "The reviewed bytes go out as they are")
        XCTAssertEqual(sends.all.first?.key, "key-1")
        XCTAssertEqual(sends.all.first?.retry, false)
        XCTAssertEqual(sends.all.first?.pin, OrderSubmitterHarness.pin)
        let slot = try await stored()
        XCTAssertEqual(slot, .empty)
        XCTAssertTrue(submitter.canStartCreate)
        XCTAssertNil(submitter.unresolved)
    }

    func testTheRecordIsDurableBeforeTheSend() async throws {
        await submitter.activate()
        let store = harness.store
        let namespace = namespace
        let seen = Sends()
        harness.api.createOrderWireHandler = { create, pin in
            seen.append(create, pin)
            let slot = try? await store.load(namespace)
            guard case .record(let record) = slot, record.phase == .sending else {
                return .response(statusCode: 500, body: Data("not persisted".utf8))
            }
            return OrderSubmitterHarness.created
        }
        let result = await submitter.send(try harness.review())
        XCTAssertEqual(result, .created, "The send saw its own persisted record")
        XCTAssertEqual(seen.all.count, 1)
    }

    func testAFailedWriteAheadSendsNothingAndReportsAStorageError() async throws {
        let sends = respond(OrderSubmitterHarness.created)
        await submitter.activate()
        harness.syncer.failing = true

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .saveFailed(storageUnsupported: true))
        XCTAssertTrue(sends.all.isEmpty, "Nothing may be sent when the reserve fails")
    }

    func testAnUndispatchableRecordIsASaveFailureNotAStorageError() async throws {
        let sends = respond(OrderSubmitterHarness.created)
        await submitter.activate()
        var review = try harness.review()
        review = OrderReview(token: 1, body: review.body, wire: Data("{}".utf8), session: review.session)

        let result = await submitter.send(review)

        XCTAssertEqual(result, .saveFailed(storageUnsupported: false))
        XCTAssertTrue(sends.all.isEmpty)
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testAnUnknownOutcomeKeepsTheRecordAndOffersRetry() async throws {
        try await sendUnknown()

        let record = try await storedRecord()
        XCTAssertEqual(record.phase, .unknown)
        XCTAssertFalse(record.alreadySubmitted)
        XCTAssertFalse(submitter.canStartCreate, "An unresolved order closes the gate")
        let banner = try XCTUnwrap(submitter.unresolved)
        XCTAssertEqual(banner.kind, .unknown)
        XCTAssertTrue(banner.canRetry)
        XCTAssertFalse(banner.isParked)
        XCTAssertEqual(banner.walletLabel, "Main")
        XCTAssertEqual(banner.summary, OrderSummary(instrument: "BTC/USD", side: "buy", quantity: 0.5))
        XCTAssertEqual(banner.createdAt, harness.clock)
    }

    func testAlreadySubmittedOffersNoRetry() async throws {
        _ = respond(.response(statusCode: 409, body: PendingOrderFixture.reusedKeyBody))
        await submitter.activate()

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .alreadySubmitted)
        let record = try await storedRecord()
        XCTAssertTrue(record.alreadySubmitted)
        XCTAssertEqual(record.phase, .unknown)
        let banner = try XCTUnwrap(submitter.unresolved)
        XCTAssertEqual(banner.kind, .alreadySubmitted)
        XCTAssertFalse(banner.canRetry)
        let retried = await submitter.retry()
        XCTAssertEqual(retried, .blocked)
    }

    func testAFirstAttemptRefusalDeletesTheRecordAndCarriesTheMessage() async throws {
        let body = Data(#"{"detail":"Caps exceeded"}"#.utf8)
        _ = respond(.response(statusCode: 422, body: body))
        await submitter.activate()

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .rejected(statusCode: 422, message: "Caps exceeded"))
        let slot = try await stored()
        XCTAssertEqual(slot, .empty)
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testANotSentFirstAttemptParksTheRecordInsteadOfDeletingIt() async throws {
        _ = respond(.failure(.notSent))
        await submitter.activate()

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .notSent)
        let record = try await storedRecord()
        XCTAssertEqual(record.idempotencyKey, "key-1", "The record stays with its key")
        XCTAssertFalse(submitter.canStartCreate)
        XCTAssertEqual(submitter.unresolved?.kind, .unknown)
    }

    func testASessionChangeMidFlightSettlesTheOriginalNamespaceOnly() async throws {
        await submitter.activate()
        let bob = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        harness.api.createOrderWireHandler = { [harness] _, _ in
            await MainActor.run { harness?.session = OrderSubmitterHarness.session(namespace: bob) }
            return .response(statusCode: 503, body: Data())
        }

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .unknown)
        XCTAssertFalse(submitter.isCurrent(namespace), "The caller must not publish this result")
        let record = try await storedRecord()
        XCTAssertEqual(record.phase, .unknown, "The late result still settled Alice's record")
        let bobSlot = try await harness.store.load(bob)
        XCTAssertEqual(bobSlot, .empty)
        await submitter.activate()
        XCTAssertNil(submitter.unresolved, "Bob never sees Alice's order")
        XCTAssertTrue(submitter.canStartCreate)

        harness.session = OrderSubmitterHarness.session()
        XCTAssertEqual(submitter.unresolved?.kind, .unknown, "Back as Alice, the order is shown again")
    }

    /// The session is read again after the durable write: when it moved
    /// to another user meanwhile, nothing is sent and the record is
    /// parked in the namespace it was reviewed in.
    func testASessionChangeDuringTheWriteAheadSendsNothingAndParks() async throws {
        let sends = respond(OrderSubmitterHarness.created)
        let bob = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        var reads = 0
        let racing = OrderSubmitter(store: harness.store, api: harness.api, session: {
            reads += 1
            return reads <= 2 ? OrderSubmitterHarness.session() : OrderSubmitterHarness.session(namespace: bob)
        })
        await racing.activate()

        let result = await racing.send(try harness.review(session: OrderSubmitterHarness.session()))

        XCTAssertEqual(result, .notSent)
        XCTAssertTrue(sends.all.isEmpty, "Nothing goes out under another user's session")
        let record = try await storedRecord()
        XCTAssertEqual(record.idempotencyKey, "key-1")
    }

    func testRecoveryAfterARelaunchShowsASendingRecordAsUnknown() async throws {
        _ = try await harness.store.reserveIfEmpty(PendingOrderFixture.record())
        let relaunched = OrderSubmitter(
            store: harness.store,
            api: harness.api,
            session: { OrderSubmitterHarness.session() }
        )

        await relaunched.activate()

        let banner = try XCTUnwrap(relaunched.unresolved)
        XCTAssertEqual(banner.kind, .unknown, "A sending record restores as unknown, never as not sent")
        XCTAssertTrue(banner.canRetry)
        XCTAssertFalse(relaunched.canStartCreate)
    }

    func testRetryRearmsAndSendsTheSameKeyAndBytes() async throws {
        try await sendUnknown()
        let original = try await storedRecord()
        let sends = respond(OrderSubmitterHarness.created)
        let checks = submitter.statusCheckRequests

        let result = await submitter.retry()

        XCTAssertEqual(result, .created)
        XCTAssertEqual(sends.all.count, 1)
        XCTAssertEqual(sends.all.first?.retry, true)
        XCTAssertEqual(sends.all.first?.wire, original.wire)
        XCTAssertEqual(sends.all.first?.key, original.idempotencyKey)
        let slot = try await stored()
        XCTAssertEqual(slot, .empty)
        XCTAssertEqual(submitter.statusCheckRequests, checks + 1, "A created retry reloads Orders")
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testARetryRefusedByCapsStaysUnknown() async throws {
        try await sendUnknown()
        _ = respond(.response(statusCode: 422, body: Data()))

        let result = await submitter.retry()

        XCTAssertEqual(result, .unknown)
        let record = try await storedRecord()
        XCTAssertEqual(record.attempts, 1)
        XCTAssertEqual(submitter.unresolved?.kind, .unknown)
    }

    func testAFailedRearmSendsNothingAndShowsTheStorageError() async throws {
        try await sendUnknown()
        let sends = respond(OrderSubmitterHarness.created)
        harness.syncer.failing = true

        let result = await submitter.retry()

        XCTAssertEqual(result, .saveFailed(storageUnsupported: true))
        XCTAssertTrue(sends.all.isEmpty)
        XCTAssertEqual(submitter.unresolved?.issue, .storageUnsupported)
    }

    func testAScopeChangeParksTheRecord() async throws {
        try await sendUnknown()
        let sends = respond(OrderSubmitterHarness.created)
        harness.session = OrderSubmitterHarness.session(wallet: "wallet-2")

        let banner = try XCTUnwrap(submitter.unresolved)
        XCTAssertFalse(banner.canRetry)
        XCTAssertTrue(banner.isParked)
        let result = await submitter.retry()
        XCTAssertEqual(result, .blocked)
        XCTAssertTrue(sends.all.isEmpty)

        harness.session = OrderSubmitterHarness.session(desk: "desk-2")
        XCTAssertEqual(submitter.unresolved?.isParked, true)
        harness.session = OrderSubmitterHarness.session(permissions: ["create:orders"])
        XCTAssertEqual(submitter.unresolved?.isParked, true)
        harness.session = OrderSubmitterHarness.session(permissions: ["create:orders", "read:orders"])
        XCTAssertEqual(submitter.unresolved?.canRetry, true, "Permission order does not matter")
    }

    func testDismissDeletesOnlyTheShownRecordAndReopensTheGate() async throws {
        try await sendUnknown()

        let cleared = await submitter.acknowledge()

        XCTAssertTrue(cleared)
        let slot = try await stored()
        XCTAssertEqual(slot, .empty)
        XCTAssertNil(submitter.unresolved)
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testDismissClearsAnUnreadableSlot() async throws {
        let url = harness.store.ordersDirectory.appendingPathComponent(namespace.fileName)
        try FileManager.default.createDirectory(at: harness.store.ordersDirectory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: url)
        await submitter.activate()
        XCTAssertEqual(submitter.unresolved?.kind, .unreadable)
        XCTAssertFalse(submitter.canStartCreate)

        let cleared = await submitter.acknowledge()

        XCTAssertTrue(cleared)
        XCTAssertTrue(submitter.canStartCreate)
    }

    /// Another instance replaced the record after the banner was drawn:
    /// Dismiss deletes only the record it showed, so the newer one stays
    /// and the banner says the clear did not happen.
    func testDismissNeverDeletesARecordItDidNotShow() async throws {
        try await sendUnknown()
        _ = try await harness.store.delete(namespace, key: "key-1")
        _ = try await harness.store.reserveIfEmpty(PendingOrderFixture.record(key: "key-2"))

        let cleared = await submitter.acknowledge()

        XCTAssertFalse(cleared)
        let record = try await storedRecord()
        XCTAssertEqual(record.idempotencyKey, "key-2")
        XCTAssertEqual(submitter.unresolved?.issue, .clearFailed)
        XCTAssertFalse(submitter.canStartCreate)
    }

    /// A delete whose directory sync fails after the unlink is not a
    /// durable clear: the gate stays closed and the banner says so until a
    /// later Dismiss syncs ``orders/``.
    func testADismissWhoseDirectorySyncFailsDoesNotClear() async throws {
        try await sendUnknown()
        harness.syncer.failing = true

        let cleared = await submitter.acknowledge()

        XCTAssertFalse(cleared)
        XCTAssertEqual(submitter.slots[namespace], .empty, "The unlink itself went through")
        XCTAssertEqual(submitter.recoveries[namespace].map { [$0.key: $0.outcome] }, ["key-1": .unknown])
        XCTAssertEqual(submitter.unresolved?.issue, .clearFailed)
        XCTAssertFalse(submitter.canStartCreate, "Not durable: no new order yet")

        harness.syncer.failing = false
        let retried = await submitter.acknowledge()
        XCTAssertTrue(retried, "Dismiss again syncs orders/ for the already-empty slot")
        XCTAssertNil(submitter.unresolved)
        XCTAssertTrue(submitter.canStartCreate)
    }

    /// "Clear local record" on a slot that already reads empty (a settle
    /// whose unlink went through but whose sync failed) re-syncs
    /// ``orders/`` before it clears anything.
    func testClearingAnAlreadyEmptySlotNeedsADurableDirectorySync() async throws {
        await submitter.activate()
        let syncer = harness.syncer
        let store = harness.store
        let namespace = namespace
        harness.api.createOrderWireHandler = { _, _ in
            syncer.failing = true
            return .response(statusCode: 422, body: Data())
        }
        _ = await submitter.send(try harness.review())
        let unlinked = try await store.load(namespace)
        XCTAssertEqual(unlinked, .empty)
        XCTAssertEqual(submitter.recoveries[namespace].map { [$0.key: $0.outcome] }, ["key-1": .rejected])

        let stillFailing = await submitter.acknowledge()
        XCTAssertFalse(stillFailing)
        XCTAssertEqual(submitter.unresolved?.kind, .stuck(created: false))
        XCTAssertFalse(submitter.canStartCreate)

        syncer.failing = false
        let cleared = await submitter.acknowledge()
        XCTAssertTrue(cleared)
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testConfirmEmptyRefusesAnOccupiedSlotAndAcceptsAMissingDirectory() async throws {
        let fresh = try await harness.store.confirmEmpty(namespace)
        XCTAssertTrue(fresh, "No orders/ directory yet: nothing to sync")
        _ = try await harness.store.reserveIfEmpty(PendingOrderFixture.record())
        let occupied = try await harness.store.confirmEmpty(namespace)
        XCTAssertFalse(occupied)
    }

    /// A Retry that settles durably clears the outcome remembered for its
    /// key, so the gate reopens right after the created retry.
    func testADurableRetrySettleClearsTheMatchingRecovery() async throws {
        await submitter.activate()
        let syncer = harness.syncer
        harness.api.createOrderWireHandler = { _, _ in
            syncer.failing = true
            return .response(statusCode: 503, body: Data())
        }
        let first = await submitter.send(try harness.review())
        XCTAssertEqual(first, .unknown)
        XCTAssertEqual(submitter.recoveries[namespace].map { [$0.key: $0.outcome] }, ["key-1": .unknown])
        XCTAssertEqual(submitter.unresolved?.canRetry, true)

        syncer.failing = false
        _ = respond(OrderSubmitterHarness.created)
        let retried = await submitter.retry()

        XCTAssertEqual(retried, .created)
        XCTAssertNil(submitter.recoveries[namespace])
        XCTAssertNil(submitter.unresolved)
        XCTAssertTrue(submitter.canStartCreate)
    }

    /// Of two overlapping loads only the one started last publishes. The
    /// older read (here one that failed before first unlock) returns
    /// FIRST, while the newer one is still reading: it must not publish,
    /// and the newer result must then land.
    func testAnOlderOverlappingLoadCannotOverwriteANewerOne() async throws {
        let first = SendGate()
        let second = SendGate()
        let calls = LoadCounter()
        let record = PendingOrderFixture.record()
        let loader = OrderSubmitter(
            store: harness.store,
            api: harness.api,
            session: { OrderSubmitterHarness.session() },
            read: { _ in
                if calls.next() == 1 {
                    await first.markStartedAndWait()
                    throw PendingOrderStoreError.readFailed("locked")
                }
                await second.markStartedAndWait()
                return .record(record)
            }
        )
        let older = Task { await loader.activate() }
        await first.awaitStarted()
        let newer = Task { await loader.activate() }
        await second.awaitStarted()

        await first.release()
        await older.value
        XCTAssertNotEqual(loader.slots[namespace], .unavailable, "The older read finished first and was dropped")

        await second.release()
        await newer.value
        XCTAssertEqual(loader.slots[namespace], .record(record), "The newer read publishes")
        XCTAssertEqual(loader.unresolved?.kind, .unknown)
    }

    /// A Retry that creates the order does not scope the Orders list: a
    /// later unresolved order shows the selected wallet until Check
    /// Orders is tapped for it.
    func testACreatedRetryDoesNotScopeTheOrdersList() async throws {
        try await retryCreatedThenParkAnotherUnknown()

        XCTAssertNotNil(submitter.unresolved)
        XCTAssertNil(submitter.statusCheckWallet)
    }

    /// A stored created settle ends a Check Orders scope, so it cannot
    /// come back for the next unresolved order.
    func testACreatedSettleEndsTheCheckOrdersScope() async throws {
        try await sendUnknown()
        submitter.requestStatusCheck(wallet: submitter.unresolved?.wallet)
        XCTAssertEqual(submitter.statusCheckWallet, "wallet-1")

        try await retryCreatedThenParkAnotherUnknown(alreadyUnknown: true)

        XCTAssertNotNil(submitter.unresolved)
        XCTAssertNil(submitter.statusCheckWallet, "The scope belonged to the order that was created")
    }

    /// A stored refusal ends the scope the same way. (A refusal is only
    /// definitive on a first attempt, so the scope here is one left over
    /// from an order whose slot was emptied elsewhere.)
    func testARefusedSettleEndsTheCheckOrdersScope() async throws {
        try await sendUnknown()
        submitter.requestStatusCheck(wallet: "wallet-1")
        _ = try await harness.store.delete(namespace, key: "key-1")
        await submitter.activate()
        _ = respond(.response(statusCode: 422, body: Data()))
        let refused = await submitter.send(try harness.review(body: OrderSubmitterHarness.body(key: "key-2")))
        XCTAssertEqual(refused, .rejected(statusCode: 422, message: nil))

        _ = respond(.response(statusCode: 503, body: Data()))
        let next = await submitter.send(try harness.review(body: OrderSubmitterHarness.body(key: "key-3")))
        XCTAssertEqual(next, .unknown)
        XCTAssertNil(submitter.statusCheckWallet, "The leftover scope ended with the refusal")
    }

    /// With nothing unresolved the scope is ignored, however the slot was
    /// emptied.
    func testTheCheckOrdersScopeIsIgnoredWhileNothingIsUnresolved() async throws {
        try await sendUnknown()
        submitter.requestStatusCheck(wallet: "wallet-1")
        _ = try await harness.store.delete(namespace, key: "key-1")

        await submitter.activate()

        XCTAssertNil(submitter.unresolved)
        XCTAssertNil(submitter.statusCheckWallet)
    }

    /// A created order whose slot was unlinked but not synced is still
    /// shown with its order, age and wallet, and Check Orders scopes to
    /// that wallet.
    func testAnUnsyncedCreatedSettleKeepsTheOrderOnTheBanner() async throws {
        await submitter.activate()
        let syncer = harness.syncer
        harness.api.createOrderWireHandler = { _, _ in
            syncer.failing = true
            return OrderSubmitterHarness.created
        }
        _ = await submitter.send(try harness.review())
        syncer.failing = false
        XCTAssertEqual(submitter.slots[namespace], .empty)

        let banner = try XCTUnwrap(submitter.unresolved)
        XCTAssertEqual(banner.kind, .stuck(created: true))
        XCTAssertEqual(banner.wallet, "wallet-1")
        XCTAssertEqual(banner.walletLabel, "Main")
        XCTAssertNotNil(banner.summary)
        submitter.requestStatusCheck(wallet: banner.wallet)
        XCTAssertEqual(submitter.statusCheckWallet, "wallet-1")
    }

    /// A Dismiss whose directory sync failed keeps the order on the banner.
    func testAnUnsyncedDismissKeepsTheOrderOnTheBanner() async throws {
        try await sendUnknown()
        harness.syncer.failing = true

        _ = await submitter.acknowledge()

        XCTAssertEqual(submitter.slots[namespace], .empty)
        XCTAssertEqual(submitter.recoveries[namespace]?.record?.idempotencyKey, "key-1")
        XCTAssertEqual(submitter.unresolved?.wallet, "wallet-1")
        XCTAssertNotNil(submitter.unresolved?.summary)
    }

    /// Retry the unknown order to a created result, then park a second
    /// order with an unknown outcome.
    private func retryCreatedThenParkAnotherUnknown(alreadyUnknown: Bool = false) async throws {
        if !alreadyUnknown {
            try await sendUnknown()
        }
        _ = respond(OrderSubmitterHarness.created)
        let retried = await submitter.retry()
        XCTAssertEqual(retried, .created)
        XCTAssertNil(submitter.unresolved)
        _ = respond(.response(statusCode: 503, body: Data()))
        let next = await submitter.send(try harness.review(body: OrderSubmitterHarness.body(key: "key-2")))
        XCTAssertEqual(next, .unknown)
    }

    func testTheSessionWalletCountsOnlyWhenActiveSelectedAndLoaded() throws {
        let main = WalletInfoFixture.make(publicId: "wallet-1", label: "Main")
        XCTAssertEqual(OrderSubmitter.verifiedWallet(selected: "wallet-1", active: "wallet-1", available: [main])?.publicId, "wallet-1")
        XCTAssertNil(OrderSubmitter.verifiedWallet(selected: "wallet-1", active: "wallet-2", available: [main]))
        XCTAssertNil(OrderSubmitter.verifiedWallet(selected: "wallet-1", active: nil, available: [main]))
        XCTAssertNil(OrderSubmitter.verifiedWallet(selected: "wallet-1", active: "wallet-1", available: []))
        XCTAssertNil(OrderSubmitter.verifiedWallet(selected: nil, active: nil, available: [main]))
    }

    /// After a sign-out and sign-in, the selection restored from
    /// UserDefaults is not yet the backend's active wallet and no wallets
    /// are loaded: the unresolved order stays parked, with no Retry.
    func testAStaleWalletAfterReLoginKeepsTheRecordParked() async throws {
        _ = try await harness.store.reserveIfEmpty(PendingOrderFixture.record())
        let auth = AuthService(session: .shared)
        let suite = "OrderSubmitterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(userDefaults: defaults)
        appState.selectedWalletPublicId = "wallet-1"
        auth.currentUser = try UserProfileFixture.make(publicId: PendingOrderFixture.identity, username: "alice")
        auth.isAuthenticated = true
        let live = OrderSubmitter.liveSession(auth: auth, appState: appState)
        XCTAssertEqual(live?.scope.wallet, "", "An unverified wallet is no wallet")
        let restored = OrderSubmitter(
            store: harness.store,
            api: harness.api,
            session: {
                live.map { OrderSession(pin: $0.pin, namespace: PendingOrderFixture.namespace, scope: PendingOrderRecord.Scope(
                    username: "alice", delegate: nil, desk: "desk-1", wallet: $0.scope.wallet,
                    walletLabel: nil, permissions: ["read:orders", "create:orders"]
                )) }
            }
        )

        await restored.activate()

        let banner = try XCTUnwrap(restored.unresolved)
        XCTAssertFalse(banner.canRetry)
        XCTAssertTrue(banner.isParked)
        let retried = await restored.retry()
        XCTAssertEqual(retried, .blocked)
    }

    func testCheckOrdersScopesToTheRecordWalletForThisSessionOnly() async throws {
        try await sendUnknown()
        submitter.requestStatusCheck(wallet: submitter.unresolved?.wallet)
        XCTAssertEqual(submitter.statusCheckWallet, "wallet-1")
        let bob = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        harness.session = OrderSubmitterHarness.session(namespace: bob)
        XCTAssertNil(submitter.statusCheckWallet, "Another session never inherits the scope")
        harness.session = OrderSubmitterHarness.session()
        XCTAssertEqual(submitter.statusCheckWallet, "wallet-1")
        submitter.clearStatusCheckWallet()
        XCTAssertNil(submitter.statusCheckWallet)
        submitter.requestStatusCheck(wallet: "wallet-1")
        let dismissed = await submitter.acknowledge()
        XCTAssertTrue(dismissed)
        XCTAssertNil(submitter.statusCheckWallet, "A durable dismiss ends the scope")
    }

    func testARefusedSettleIsRememberedUntilTheLocalRecordIsCleared() async throws {
        await submitter.activate()
        let syncer = harness.syncer
        harness.api.createOrderWireHandler = { _, _ in
            syncer.failing = true
            return OrderSubmitterHarness.created
        }

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .created)
        XCTAssertEqual(submitter.recoveries[namespace].map { [$0.key: $0.outcome] }, ["key-1": .created])
        let banner = try XCTUnwrap(submitter.unresolved)
        XCTAssertEqual(banner.kind, .stuck(created: true))
        XCTAssertFalse(banner.canRetry)
        XCTAssertFalse(submitter.canStartCreate, "A remembered outcome keeps the gate closed")

        syncer.failing = false
        let cleared = await submitter.acknowledge()
        XCTAssertTrue(cleared)
        XCTAssertNil(submitter.recoveries[namespace])
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testARememberedOutcomeGatesEvenAnEmptySlot() async throws {
        await submitter.activate()
        let store = harness.store
        let namespace = namespace
        harness.api.createOrderWireHandler = { _, _ in
            _ = try? await store.delete(namespace, key: "key-1")
            return .response(statusCode: 409, body: PendingOrderFixture.reusedKeyBody)
        }

        let result = await submitter.send(try harness.review())

        XCTAssertEqual(result, .alreadySubmitted)
        XCTAssertEqual(submitter.slots[namespace], .empty)
        XCTAssertEqual(submitter.unresolved?.kind, .alreadySubmitted)
        XCTAssertFalse(submitter.canStartCreate)
        let cleared = await submitter.acknowledge()
        XCTAssertTrue(cleared)
        XCTAssertTrue(submitter.canStartCreate)
    }

    func testASecondSendWhileOneIsInFlightIsBlockedAndTheShellIsBusy() async throws {
        await submitter.activate()
        let gate = SendGate()
        harness.api.createOrderWireHandler = { _, _ in
            await gate.markStartedAndWait()
            return OrderSubmitterHarness.created
        }
        let review = try harness.review()
        let first = Task { await submitter.send(review) }
        await gate.awaitStarted()

        XCTAssertTrue(submitter.isBusy)
        XCTAssertFalse(submitter.canStartCreate)
        XCTAssertEqual(submitter.unresolved?.kind, .busy)
        let second = await submitter.send(try harness.review(body: OrderSubmitterHarness.body(key: "key-2"), token: 2))
        XCTAssertEqual(second, .blocked)
        let dismissed = await submitter.acknowledge()
        XCTAssertFalse(dismissed, "Dismiss is refused while a send runs")

        await gate.release()
        let result = await first.value
        XCTAssertEqual(result, .created)
        XCTAssertFalse(submitter.isBusy)
    }

    func testTwoInstancesRacingConfirmSendOnce() async throws {
        let other = OrderSubmitter(store: harness.store, api: harness.api, session: { OrderSubmitterHarness.session() })
        await submitter.activate()
        await other.activate()
        let sends = respond(.response(statusCode: 503, body: Data()))

        let mine = submitter
        let firstReview = try harness.review()
        let secondReview = try harness.review(body: OrderSubmitterHarness.body(key: "key-2"), token: 2)
        async let first = mine.send(firstReview)
        async let second = other.send(secondReview)
        let results = await [first, second]

        XCTAssertEqual(results.filter { $0 == .unknown }.count, 1)
        XCTAssertEqual(results.filter { $0 == .blocked }.count, 1)
        XCTAssertEqual(sends.all.count, 1, "Exactly one create goes out")
        let record = try await storedRecord()
        XCTAssertEqual(record.idempotencyKey, sends.all.first?.key)
    }

    func testAReviewFromAnotherSessionOrScopeIsBlocked() async throws {
        let sends = respond(OrderSubmitterHarness.created)
        await submitter.activate()
        let other = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://other.example", identity: "user-0001"))

        let otherNamespace = await submitter.send(try harness.review(session: OrderSubmitterHarness.session(namespace: other)))
        let otherWallet = await submitter.send(try harness.review(session: OrderSubmitterHarness.session(wallet: "wallet-2")))
        let wireWallet = await submitter.send(try harness.review(body: OrderSubmitterHarness.body(wallet: "wallet-2")))

        XCTAssertEqual(otherNamespace, .blocked)
        XCTAssertEqual(otherWallet, .blocked)
        XCTAssertEqual(wireWallet, .blocked)
        XCTAssertTrue(sends.all.isEmpty)
    }

    func testAnUnreadableFileNowIsUnavailableNotUnreadable() async throws {
        let url = harness.store.ordersDirectory.appendingPathComponent(namespace.fileName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        await submitter.activate()

        XCTAssertEqual(submitter.slots[namespace], .unavailable)
        XCTAssertEqual(submitter.unresolved?.kind, .unavailable)
        XCTAssertFalse(submitter.canStartCreate)

        try FileManager.default.removeItem(at: url)
        await submitter.activate()
        XCTAssertTrue(submitter.canStartCreate, "Check again reads the slot anew")
    }

    func testCheckOrdersBumpsTheStatusRequest() {
        let before = submitter.statusCheckRequests
        submitter.requestStatusCheck()
        XCTAssertEqual(submitter.statusCheckRequests, before + 1)
    }

    func testTheWireIsSortedSnakeCaseAndCarriesTheWallet() throws {
        let review = try harness.review()
        let text = try XCTUnwrap(String(data: review.wire, encoding: .utf8))
        XCTAssertTrue(text.contains(#""wallet_public_id":"wallet-1""#))
        XCTAssertTrue(text.contains(#""idempotency_key":"key-1""#))
        XCTAssertLessThan(
            try XCTUnwrap(text.range(of: #""payload""#)).lowerBound,
            try XCTUnwrap(text.range(of: #""public_id""#)).lowerBound,
            "Keys are sorted"
        )
        XCTAssertEqual(try harness.review().wire, review.wire, "One review, one byte sequence")
        XCTAssertNil(OrderSummary.decode(Data("{}".utf8)))
    }

    func testTheLiveSessionReadsAuthAndTheSelectedWallet() throws {
        let auth = AuthService(session: .shared)
        let suite = "OrderSubmitterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(userDefaults: defaults)
        XCTAssertNil(OrderSubmitter.liveSession(auth: auth, appState: appState), "Signed out: no session")

        auth.currentUser = try UserProfileFixture.make(publicId: "user-0001", username: "alice", activeWallet: "wallet-1")
        auth.isAuthenticated = true
        appState.availableWallets = [WalletInfoFixture.make(publicId: "wallet-1", label: "Main")]
        appState.selectedWalletPublicId = "wallet-1"

        let session = try XCTUnwrap(OrderSubmitter.liveSession(auth: auth, appState: appState))
        XCTAssertEqual(session.namespace.identity, "user-0001")
        XCTAssertEqual(session.pin, auth.sessionPin())
        XCTAssertEqual(session.scope.username, "alice")
        XCTAssertEqual(session.scope.wallet, "wallet-1")
        XCTAssertEqual(session.scope.walletLabel, "Main")
        XCTAssertEqual(session.scope.permissions, ["create:orders", "read:orders"])
    }
}
