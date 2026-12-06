import XCTest
@testable import Snapper

/// Async / instance-state tests for `NewOrderSheetViewModel`.
///
/// Pure-helper coverage (canSubmit / buildBody / needsPrice /
/// needsStopPrice / makeCommand) lives in
/// `Views/NewOrderSheetTests.swift` and exercises the static
/// surface. The tests here drive the live VM through real async
/// branches: instrument loading, race-guard, sticky-error
/// recovery, submit re-entry, idempotency key stability across
/// retries.
@MainActor
final class NewOrderSheetViewModelTests: XCTestCase {

    private var mockAPI: MockAPIClient!

    override func setUp() {
        super.setUp()
        mockAPI = MockAPIClient()
    }

    override func tearDown() {
        mockAPI = nil
        super.tearDown()
    }
    private func makeViewModel(
        exchanges: [String] = ["kraken"],
        defaultExchange: String? = nil,
        walletIsPaper: Bool = false,
        idempotencyKey: String = "test-idempotency-key"
    ) -> NewOrderSheetViewModel {
        return NewOrderSheetViewModel(
            exchanges: exchanges,
            walletPublicId: "wallet-1",
            walletIsPaper: walletIsPaper,
            defaultExchange: defaultExchange,
            api: mockAPI,
            idempotencyKey: idempotencyKey,
            sessionProvider: { OrderSubmitterHarness.session() },
            createGate: { true }
        )
    }

    private func makeInstrument(
        canTrade: Bool = true,
        instrumentPublicId: String = "inst-1",
        symbol: String = "BTC-USD",
        exchange: String = "kraken"
    ) -> InstrumentDetailData {
        return InstrumentDetailData(
            type: "instrument_detail",
            sequenceId: 1,
            publicId: "envelope-id",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-test",
            topic: nil,
            instrumentPublicId: instrumentPublicId,
            symbolPublicId: "sym-1",
            symbol: symbol,
            exchange: exchange,
            canTrade: canTrade,
            canMarketData: true,
            instrumentResolved: true,
            instrumentKind: "spot",
            expiryAt: nil
        )
    }

    private func makeValidOrderViewModel() -> NewOrderSheetViewModel {
        let viewModel = makeViewModel(idempotencyKey: "initial-order-key")
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "1"
        viewModel.priceText = "100"
        viewModel.stopPriceText = "90"
        viewModel.orderType = "stop_limit"
        return viewModel
    }
    func testInitialStateUsesFirstExchangeWhenNoDefault() {
        let viewModel = makeViewModel(exchanges: ["kraken", "binance"])
        XCTAssertEqual(viewModel.selectedExchange, "kraken")
        XCTAssertEqual(viewModel.idempotencyKey, "test-idempotency-key")
        XCTAssertNil(viewModel.selectedInstrument)
        XCTAssertEqual(viewModel.side, "buy")
        XCTAssertEqual(viewModel.orderType, "limit")
        XCTAssertFalse(viewModel.isLoadingInstruments)
        XCTAssertFalse(viewModel.isSubmitting)
        XCTAssertNil(viewModel.loadError)
        XCTAssertTrue(viewModel.availableInstruments.isEmpty)
    }

    func testInitialStateUsesDefaultExchangeWhenProvided() {
        let viewModel = makeViewModel(
            exchanges: ["kraken", "binance"],
            defaultExchange: "binance"
        )
        XCTAssertEqual(viewModel.selectedExchange, "binance")
    }

    func testInitialStateUsesEmptyExchangeForEmptyExchangeList() {
        let viewModel = makeViewModel(exchanges: [])
        XCTAssertEqual(viewModel.selectedExchange, "")
    }
    func testLoadInstrumentsSuccessPopulatesAvailable() async {
        let viewModel = makeViewModel()
        let instrument = makeInstrument()
        mockAPI.fetchInstrumentsHandler = { _ in [instrument] }
        await viewModel.loadInstruments()
        XCTAssertEqual(viewModel.availableInstruments.count, 1)
        XCTAssertEqual(viewModel.availableInstruments.first?.instrumentPublicId, "inst-1")
        XCTAssertNil(viewModel.loadError)
        XCTAssertFalse(viewModel.isLoadingInstruments)
    }

    func testLoadInstrumentsSkipsForEmptySelectedExchange() async {
        let viewModel = makeViewModel(exchanges: [])
        /// The handler must NOT fire — record any call to fail loud.
        let calls = CallCounter()
        mockAPI.fetchInstrumentsHandler = { _ in
            await calls.increment()
            return []
        }
        await viewModel.loadInstruments()
        let count = await calls.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(viewModel.isLoadingInstruments)
    }

    func testLoadInstrumentsFailureSetsLoadError() async {
        let viewModel = makeViewModel()
        mockAPI.fetchInstrumentsHandler = { _ in throw APIError.invalidResponse }
        await viewModel.loadInstruments()
        XCTAssertTrue(viewModel.availableInstruments.isEmpty)
        XCTAssertEqual(viewModel.loadError, "Couldn't load instruments. Pull to refresh.")
        XCTAssertFalse(viewModel.isLoadingInstruments)
    }

    /// Bug-fix regression guard for v0.3.1 Q9a: a successful retry
    /// after a load failure must clear the sticky error banner. The
    /// pre-MVVM body never reset `loadError` on success so the
    /// banner persisted after recovery.
    func testLoadInstrumentsClearsLoadErrorOnRecovery() async {
        let viewModel = makeViewModel()
        /// First attempt fails — stamps loadError.
        mockAPI.fetchInstrumentsHandler = { _ in throw APIError.invalidResponse }
        await viewModel.loadInstruments()
        XCTAssertNotNil(viewModel.loadError)
        /// Second attempt succeeds — must clear loadError.
        let instrument = makeInstrument()
        mockAPI.fetchInstrumentsHandler = { _ in [instrument] }
        await viewModel.loadInstruments()
        XCTAssertNil(viewModel.loadError)
        XCTAssertEqual(viewModel.availableInstruments.count, 1)
    }

    /// Cross-exchange race guard: if the user changes
    /// `selectedExchange` while a fetch is in flight, the result
    /// for the OLD exchange must NOT overwrite the state that the
    /// new exchange's task will eventually populate.
    func testLoadInstrumentsRaceGuardDropsStaleSuccessResults() async {
        let viewModel = makeViewModel(exchanges: ["kraken", "binance"])
        /// Slow fetch for kraken; fast for binance — but we won't
        /// even let the binance task run; we just need to verify
        /// the kraken stale result is ignored after we change exchange.
        mockAPI.fetchInstrumentsHandler = { exchange in
            if exchange == "kraken" {
                try await Task.sleep(nanoseconds: 50_000_000)
                return [
                    InstrumentDetailData(
                        type: "instrument_detail",
                        sequenceId: 1,
                        publicId: "envelope-id",
                        timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                        sessionId: "session-test",
                        topic: nil,
                        instrumentPublicId: "stale-inst",
                        symbolPublicId: "sym-1",
                        symbol: "STALE",
                        exchange: "kraken",
                        canTrade: true,
                        canMarketData: true,
                        instrumentResolved: true,
                        instrumentKind: "spot",
                        expiryAt: nil
                    )
                ]
            }
            return []
        }
        let task = Task { await viewModel.loadInstruments() }
        /// Give the task time to enter the await, then change exchange.
        try? await Task.sleep(nanoseconds: 10_000_000)
        viewModel.selectedExchange = "binance"
        await task.value
        /// Stale kraken response must NOT have populated state.
        XCTAssertTrue(
            viewModel.availableInstruments.isEmpty,
            "Race-guard must drop stale fetch result after exchange change"
        )
    }

    /// Race-guard on the loading flag itself: a stale kraken task
    /// completing AFTER the user switched to binance must NOT flip
    /// `isLoadingInstruments` back to `false`, because a fresh
    /// binance task is presumably in flight and re-enabling Submit
    /// would let the user fire an order against a venue whose
    /// instruments aren't loaded yet. Pre-fix-up the `defer` block
    /// fired unconditionally; now the same exchange-token check
    /// gates it.
    func testLoadInstrumentsRaceGuardKeepsLoadingFlagWhenExchangeSwitched() async {
        let viewModel = makeViewModel(exchanges: ["kraken", "binance"])
        mockAPI.fetchInstrumentsHandler = { exchange in
            if exchange == "kraken" {
                try await Task.sleep(nanoseconds: 50_000_000)
                return []
            }
            return []
        }
        let task = Task { await viewModel.loadInstruments() }
        try? await Task.sleep(nanoseconds: 10_000_000)
        /// Switch to binance; simulate the .task(id:) modifier
        /// firing a fresh in-flight loading state.
        viewModel.selectedExchange = "binance"
        viewModel.isLoadingInstruments = true
        /// Stale kraken task completes and runs its defer block.
        await task.value
        XCTAssertTrue(
            viewModel.isLoadingInstruments,
            "Stale defer must not flip isLoadingInstruments while a fresh task is in flight"
        )
    }

    /// Race-guard on the error path too: a kraken-side failure must
    /// not leak into the loadError slot once the user is on binance.
    func testLoadInstrumentsRaceGuardDropsStaleFailures() async {
        let viewModel = makeViewModel(exchanges: ["kraken", "binance"])
        mockAPI.fetchInstrumentsHandler = { exchange in
            if exchange == "kraken" {
                try await Task.sleep(nanoseconds: 50_000_000)
                throw APIError.httpError(503)
            }
            return []
        }
        let task = Task { await viewModel.loadInstruments() }
        try? await Task.sleep(nanoseconds: 10_000_000)
        viewModel.selectedExchange = "binance"
        await task.value
        XCTAssertNil(
            viewModel.loadError,
            "Race-guard must drop stale fetch error after exchange change"
        )
    }

    /// When the previously-selected instrument disappears from the
    /// fresh fetch's result set (e.g. the venue de-listed it), the
    /// VM must clear `selectedInstrument` so the picker does not
    /// keep a phantom row.
    func testLoadInstrumentsClearsStaleSelectedInstrumentMissingFromFetch() async {
        let viewModel = makeViewModel()
        /// Pre-select an instrument that the upcoming fetch will not return.
        viewModel.selectedInstrument = makeInstrument(instrumentPublicId: "delisted")
        mockAPI.fetchInstrumentsHandler = { _ in [] }
        await viewModel.loadInstruments()
        XCTAssertNil(viewModel.selectedInstrument)
    }

    func testLoadInstrumentsKeepsSelectedInstrumentPresentInFetch() async {
        let viewModel = makeViewModel()
        let current = makeInstrument(instrumentPublicId: "current")
        viewModel.selectedInstrument = current
        mockAPI.fetchInstrumentsHandler = { _ in [current] }

        await viewModel.loadInstruments()

        XCTAssertEqual(viewModel.selectedInstrument?.instrumentPublicId, "current")
        XCTAssertEqual(viewModel.availableInstruments.first?.instrumentPublicId, "current")
    }

    /// When the previously-selected instrument was for a different
    /// exchange than the one being loaded, the VM must clear it
    /// synchronously (BEFORE the await) so the user cannot tap
    /// Submit during the fetch and ship the stale instrument under
    /// a new exchange's name.
    func testLoadInstrumentsClearsStaleSelectedInstrumentFromOtherExchange() async {
        let viewModel = makeViewModel(exchanges: ["binance"])
        /// Pre-select an instrument from a previous exchange.
        viewModel.selectedInstrument = makeInstrument(
            instrumentPublicId: "old",
            exchange: "kraken"
        )
        mockAPI.fetchInstrumentsHandler = { _ in [] }
        await viewModel.loadInstruments()
        XCTAssertNil(viewModel.selectedInstrument)
    }
    func testSubmitFiresOnSubmitClosureWithBuiltBody() async {
        let viewModel = makeViewModel()
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "1.5"
        viewModel.priceText = "100"
        viewModel.orderType = "limit"
        let captured = CapturedBody()
        let result = await viewModel.submit { body in
            await captured.set(body)
            return true
        }
        XCTAssertTrue(result)
        let bodyOut = await captured.body
        XCTAssertNotNil(bodyOut)
        XCTAssertEqual(bodyOut?.quantity, 1.5)
        XCTAssertEqual(bodyOut?.price, 100)
        XCTAssertEqual(bodyOut?.idempotencyKey, "test-idempotency-key")
        XCTAssertFalse(viewModel.isSubmitting)
    }

    func testSubmitReturnsFalseAndSkipsClosureWhenBuildBodyReturnsNil() async {
        let viewModel = makeViewModel()
        /// No instrument → buildBody returns nil → submit short-circuits.
        let calls = CallCounter()
        let result = await viewModel.submit { _ in
            await calls.increment()
            return true
        }
        XCTAssertFalse(result)
        let count = await calls.count
        XCTAssertEqual(count, 0)
    }

    func testSubmitClearsIsSubmittingOnFailure() async {
        let viewModel = makeViewModel()
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "1"
        viewModel.orderType = "market"
        let result = await viewModel.submit { _ in return false }
        XCTAssertFalse(result)
        XCTAssertFalse(
            viewModel.isSubmitting,
            "isSubmitting must clear after a failed submit so the user can retry"
        )
    }

    /// Re-entry guard: a second submit while the first is in flight
    /// must short-circuit so a frantic double-tap cannot fire two
    /// parallel `createOrder` requests.
    func testSubmitGuardsAgainstReentryWhileInFlight() async {
        let viewModel = makeViewModel()
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "1"
        viewModel.orderType = "market"

        let counter = CallCounter()
        let firstTask = Task {
            await viewModel.submit { _ in
                await counter.increment()
                try? await Task.sleep(nanoseconds: 50_000_000)
                return true
            }
        }
        /// Allow the first call to enter the await.
        try? await Task.sleep(nanoseconds: 10_000_000)
        /// Second submit while the first is in flight — must reject.
        let secondResult = await viewModel.submit { _ in
            await counter.increment()
            return true
        }
        await firstTask.value
        let totalCalls = await counter.count
        XCTAssertEqual(totalCalls, 1, "Re-entry guard must reject concurrent submit")
        XCTAssertFalse(secondResult)
    }
    /// An unchanged order retains its key after a missing response
    /// so a retry cannot duplicate an order accepted by the server.
    func testIdempotencyKeyStableAcrossRetries() async {
        let viewModel = makeViewModel(idempotencyKey: "stable-key-9")
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "1"
        viewModel.orderType = "market"
        let collector = KeyCollector()
        /// First attempt fails.
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            return false
        }
        /// Retry must reuse the same key.
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            return true
        }
        let keys = await collector.keys
        XCTAssertEqual(keys, ["stable-key-9", "stable-key-9"])
    }

    func testCorrectedPayloadRotatesKeyAndRetainsItForRetry() async {
        let viewModel = makeValidOrderViewModel()
        let collector = KeyCollector()
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            return false
        }
        viewModel.quantityText = "2"
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            return false
        }
        viewModel.quantityText = " 2,00\n"
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            return true
        }
        let keys = await collector.keys
        XCTAssertEqual(keys.count, 3)
        guard keys.count == 3 else { return }
        XCTAssertEqual(keys[0], "initial-order-key")
        XCTAssertFalse(keys[1].isEmpty)
        XCTAssertNotEqual(keys[1], keys[0])
        XCTAssertEqual(keys[2], keys[1])
    }

    func testEveryMaterialPayloadChangeRotatesKey() {
        let changes: [(String, @MainActor (NewOrderSheetViewModel) -> Void)] = [
            ("quantity", { $0.quantityText = "2" }),
            ("side", { $0.side = "sell" }),
            ("order type", { $0.orderType = "market" }),
            ("price", { $0.priceText = "101" }),
            ("stop price", { $0.stopPriceText = "91" }),
            ("leverage", { $0.leverageText = "2" }),
            ("reduce only", { $0.reduceOnly = true }),
            ("instrument identity", { $0.selectedInstrument = self.makeInstrument(instrumentPublicId: "inst-2") }),
            ("instrument symbol", { $0.selectedInstrument = self.makeInstrument(symbol: "ETH-USD") }),
            ("venue", {
                $0.selectedExchange = "kraken_futures"
                $0.selectedInstrument = self.makeInstrument(exchange: "kraken_futures")
            })
        ]
        for (name, change) in changes {
            let viewModel = makeValidOrderViewModel()
            let initialBody = viewModel.buildBody()
            XCTAssertEqual(initialBody?.idempotencyKey, "initial-order-key", name)
            change(viewModel)
            let changedBody = viewModel.buildBody()
            XCTAssertNotNil(changedBody, name)
            XCTAssertNotEqual(changedBody?.idempotencyKey, initialBody?.idempotencyKey, name)
            XCTAssertEqual(viewModel.buildBody()?.idempotencyKey, changedBody?.idempotencyKey, name)
        }
    }

    func testEquivalentParsedNumbersAndWhitespaceRetainKey() {
        let viewModel = makeValidOrderViewModel()
        viewModel.leverageText = "5"
        let initialBody = viewModel.buildBody()
        viewModel.quantityText = "\n 1,00\t"
        viewModel.priceText = "1e2"
        viewModel.stopPriceText = "90.00"
        viewModel.leverageText = " 05 "
        let equivalentBody = viewModel.buildBody()
        XCTAssertNotNil(equivalentBody)
        XCTAssertEqual(equivalentBody?.idempotencyKey, initialBody?.idempotencyKey)
    }

    func testUnusedPriceFieldsAndBlankLeverageRetainKey() {
        let viewModel = makeValidOrderViewModel()
        viewModel.orderType = "market"
        let initialBody = viewModel.buildBody()
        viewModel.priceText = "NaN"
        viewModel.stopPriceText = "inf"
        viewModel.leverageText = " \n\t"
        let equivalentBody = viewModel.buildBody()
        XCTAssertNotNil(equivalentBody)
        XCTAssertEqual(equivalentBody?.idempotencyKey, initialBody?.idempotencyKey)
        XCTAssertNil(equivalentBody?.price)
        XCTAssertNil(equivalentBody?.stopPrice)
        XCTAssertNil(equivalentBody?.leverage)
    }

    func testInvalidFormDoesNotReplacePreviousAttemptKey() {
        let viewModel = makeValidOrderViewModel()
        let initialBody = viewModel.buildBody()
        viewModel.quantityText = "inf"
        XCTAssertNil(viewModel.buildBody())
        XCTAssertEqual(viewModel.idempotencyKey, initialBody?.idempotencyKey)
        viewModel.quantityText = "1"
        XCTAssertEqual(viewModel.buildBody()?.idempotencyKey, initialBody?.idempotencyKey)
    }

    func testInFlightFormEditsCannotRotateKeyOrSendAnotherOrder() async {
        let viewModel = makeValidOrderViewModel()
        let collector = KeyCollector()
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            viewModel.quantityText = "2"
            XCTAssertNil(viewModel.buildBody())
            XCTAssertEqual(viewModel.idempotencyKey, "initial-order-key")
            let secondResult = await viewModel.submit { _ in
                XCTFail("A second order must not be sent while the first is in flight")
                return true
            }
            XCTAssertFalse(secondResult)
            viewModel.quantityText = "1"
            return false
        }
        _ = await viewModel.submit { body in
            await collector.append(body.idempotencyKey ?? "")
            return true
        }
        let keys = await collector.keys
        XCTAssertEqual(keys, ["initial-order-key", "initial-order-key"])
    }

    /// Sheet re-presentation gets a fresh VM (and therefore a fresh
    /// random key). Two newly-constructed VMs without an explicit
    /// key must produce distinct, non-empty values.
    func testIdempotencyKeyChangesAcrossPresentations() {
        let vm1 = NewOrderSheetViewModel(
            exchanges: ["kraken"],
            walletPublicId: "w",
            walletIsPaper: false,
            api: mockAPI
        )
        let vm2 = NewOrderSheetViewModel(
            exchanges: ["kraken"],
            walletPublicId: "w",
            walletIsPaper: false,
            api: mockAPI
        )
        XCTAssertNotEqual(vm1.idempotencyKey, vm2.idempotencyKey)
        XCTAssertFalse(vm1.idempotencyKey.isEmpty)
        XCTAssertFalse(vm2.idempotencyKey.isEmpty)
    }
    func testNeedsPriceComputedReflectsOrderType() {
        let viewModel = makeViewModel()
        viewModel.orderType = "limit"
        XCTAssertTrue(viewModel.needsPrice)
        viewModel.orderType = "market"
        XCTAssertFalse(viewModel.needsPrice)
        viewModel.orderType = "stop_limit"
        XCTAssertTrue(viewModel.needsPrice)
        viewModel.orderType = "stop"
        XCTAssertFalse(viewModel.needsPrice)
    }

    func testNeedsStopPriceComputedReflectsOrderType() {
        let viewModel = makeViewModel()
        viewModel.orderType = "stop"
        XCTAssertTrue(viewModel.needsStopPrice)
        viewModel.orderType = "stop_limit"
        XCTAssertTrue(viewModel.needsStopPrice)
        viewModel.orderType = "limit"
        XCTAssertFalse(viewModel.needsStopPrice)
        viewModel.orderType = "market"
        XCTAssertFalse(viewModel.needsStopPrice)
    }

    func testCanSubmitReflectsFormState() {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.canSubmit, "No instrument → cannot submit")
        viewModel.selectedInstrument = makeInstrument()
        XCTAssertFalse(viewModel.canSubmit, "No quantity → cannot submit")
        viewModel.quantityText = "1"
        viewModel.orderType = "market"
        XCTAssertTrue(viewModel.canSubmit, "Market order with quantity + instrument")
        viewModel.isSubmitting = true
        XCTAssertFalse(viewModel.canSubmit, "Cannot submit while a submit is in flight")
    }

    func testCanSubmitUsesWalletContextForLeverage() {
        for isPaper in [false, true] {
            let viewModel = makeViewModel(walletIsPaper: isPaper)
            viewModel.selectedInstrument = makeInstrument()
            viewModel.quantityText = "1"
            viewModel.orderType = "market"
            viewModel.leverageText = "5"
            XCTAssertEqual(viewModel.canSubmit, !isPaper)
            XCTAssertEqual(viewModel.buildBody() != nil, !isPaper)
            viewModel.leverageText = ""
            XCTAssertTrue(viewModel.canSubmit)
            XCTAssertNotNil(viewModel.buildBody())
        }
    }

    func testSubmitDoesNotSendInvalidLeverageOrNonFiniteQuantity() async {
        let viewModel = makeViewModel()
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "1"
        viewModel.orderType = "market"
        viewModel.leverageText = "abc"
        let calls = CallCounter()
        let invalidLeverageResult = await viewModel.submit { _ in
            await calls.increment()
            return true
        }
        XCTAssertFalse(invalidLeverageResult)
        viewModel.leverageText = ""
        viewModel.quantityText = "inf"
        let invalidQuantityResult = await viewModel.submit { _ in
            await calls.increment()
            return true
        }
        XCTAssertFalse(invalidQuantityResult)
        let count = await calls.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(viewModel.isSubmitting)
    }

    func testBuildBodyDelegatesToStaticHelperWithVMState() {
        let viewModel = makeViewModel(walletIsPaper: true, idempotencyKey: "k-paper")
        viewModel.selectedInstrument = makeInstrument()
        viewModel.quantityText = "0.25"
        viewModel.orderType = "market"
        let body = viewModel.buildBody()
        XCTAssertNotNil(body)
        XCTAssertEqual(body?.mode, "paper")
        XCTAssertEqual(body?.quantity, 0.25)
        XCTAssertEqual(body?.idempotencyKey, "k-paper")
        XCTAssertEqual(body?.walletPublicId, "wallet-1")
    }
}
/// Crosses isolation cleanly under Swift 6 strict concurrency. VM
/// closures are not declared `@Sendable`, so technically a plain
/// `var` capture would work, but routing through actors keeps the
/// test agnostic to how the VM sequences its callers and avoids
/// false positives on future tightening of the closure signature.
private actor CallCounter {
    private(set) var count: Int = 0
    func increment() { count += 1 }
}

private actor CapturedBody {
    private(set) var body: CreateOrderBody?
    func set(_ value: CreateOrderBody) { body = value }
}

private actor KeyCollector {
    private(set) var keys: [String] = []
    func append(_ key: String) { keys.append(key) }
}

/// The pre-review test contract, expressed through Review and Confirm:
/// review the form, arm Confirm at once, and confirm with the review's
/// token, handing the reviewed body to ``onSubmit``.
extension NewOrderSheetViewModel {
    @discardableResult
    func submit(via onSubmit: (CreateOrderBody) async -> Bool) async -> Bool {
        guard beginReview(), let token = review?.token else { return false }
        armConfirm(token: token)
        return await confirm(token: token) { await onSubmit($0.body) }
    }
}
