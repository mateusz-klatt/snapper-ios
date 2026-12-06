import XCTest
@testable import Snapper

/// Async / instance-state tests for `WalletPickerViewModel`.
///
/// Pure-helper coverage (currentLabel, shouldShowLoadError,
/// walletDisplayName) lives in `Views/WalletPickerTests.swift` and
/// exercises the static surface. The tests here drive the live VM
/// through `loadWallets()` against a deterministic `MockAPIClient`
/// + an ephemeral `AppState` so production `AppState.shared` /
/// `UserDefaults.standard` are never touched.
@MainActor
final class WalletPickerViewModelTests: XCTestCase {

    private var mockAPI: MockAPIClient!
    private var appState: AppState!
    private var userDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        mockAPI = MockAPIClient()
        /// Each test gets a fresh in-memory UserDefaults so wallet
        /// selection writes from one test don't bleed into the next.
        let suiteName = "WalletPickerViewModelTests-\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        userDefaults.removePersistentDomain(forName: suiteName)
        self.userDefaults = userDefaults
        appState = AppState(userDefaults: userDefaults)
        /// Pin the locale to ``.us`` so the picker's catalog lookups
        /// resolve to English regardless of the host machine's
        /// preferred-language list. ``.us`` maps to ``CatalogLanguage.en``.
        appState.locale = .us
    }

    override func tearDown() async throws {
        mockAPI = nil
        appState = nil
        userDefaults = nil
        try await super.tearDown()
    }

    private func makeViewModel() -> WalletPickerViewModel {
        return WalletPickerViewModel(api: mockAPI, appState: appState)
    }

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeWallet(
        publicId: String,
        label: String = "main",
        isPaper: Bool = false
    ) -> WalletInfo {
        return WalletInfo(
            type: "wallet_info",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-test",
            topic: nil,
            label: label,
            description: nil,
            isPaper: isPaper
        )
    }

    func testInitialStateHasNoLoadError() {
        let viewModel = makeViewModel()
        XCTAssertNil(viewModel.loadError)
        XCTAssertTrue(viewModel.isLoading)
    }

    func testInitialAvailableWalletsAreEmpty() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.availableWallets.isEmpty)
    }

    func testLoadWalletsSuccessPopulatesAppState() async {
        let viewModel = makeViewModel()
        let live = makeWallet(publicId: "p-1", label: "default")
        let paper = makeWallet(publicId: "p-2", label: "default-paper", isPaper: true)
        mockAPI.fetchWalletsHandler = { [live, paper] }
        await viewModel.loadWallets()
        XCTAssertEqual(viewModel.availableWallets.count, 2)
        XCTAssertEqual(appState.availableWallets.count, 2)
        XCTAssertEqual(appState.availableWallets.first?.publicId, "p-1")
        XCTAssertNil(viewModel.loadError)
    }

    /// First-launch UX: no prior wallet selection cached → the
    /// successful load must fall through to the first wallet so
    /// the rest of the app has something to filter on without the
    /// user having to interact with the picker.
    func testLoadWalletsAutoPicksFirstWalletWhenNoSelectionCached() async {
        let viewModel = makeViewModel()
        XCTAssertNil(appState.selectedWalletPublicId)
        let wallets = [
            makeWallet(publicId: "p-first"),
            makeWallet(publicId: "p-second"),
        ]
        mockAPI.fetchWalletsHandler = { wallets }
        await viewModel.loadWallets()
        XCTAssertEqual(appState.selectedWalletPublicId, "p-first")
    }

    /// Returning user with a cached selection — the picker must
    /// preserve their previous pick instead of resetting it to
    /// the first row of the fresh fetch.
    func testLoadWalletsKeepsCachedSelection() async {
        appState.selectedWalletPublicId = "p-cached"
        let viewModel = makeViewModel()
        let wallets: [WalletInfo] = [
            makeWallet(publicId: "p-fresh"),
            makeWallet(publicId: "p-cached"),
        ]
        mockAPI.fetchWalletsHandler = { wallets }
        await viewModel.loadWallets()
        XCTAssertEqual(
            appState.selectedWalletPublicId,
            "p-cached",
            "A cached selection must NOT be replaced by the first row of a fresh fetch"
        )
    }

    /// A persisted selection absent from the user's loaded visible
    /// wallets (for example, from another backend or revoked access)
    /// must be dropped before any refresh hint is sent.
    func testLoadWalletsClearsInvisiblePersistedSelectionAndFallsBackToFirstVisible() async {
        appState.selectedWalletPublicId = "p-stale-invisible"
        let viewModel = makeViewModel()
        let wallets = [
            makeWallet(publicId: "p-visible-1"),
            makeWallet(publicId: "p-visible-2"),
        ]
        mockAPI.fetchWalletsHandler = { wallets }

        await viewModel.loadWallets()

        XCTAssertEqual(appState.selectedWalletPublicId, "p-visible-1")
    }

    /// Access to the last visible wallet was revoked: a successful fetch
    /// with zero wallets must clear the persisted selection so it can
    /// never be replayed as a refresh wallet hint.
    func testLoadWalletsEmptyVisibleListClearsPersistedSelection() async {
        appState.selectedWalletPublicId = "p-stale-invisible"
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "p-stale-invisible")
        let viewModel = makeViewModel()
        mockAPI.fetchWalletsHandler = { [] }

        await viewModel.loadWallets()

        XCTAssertTrue(appState.availableWallets.isEmpty)
        XCTAssertNil(appState.selectedWalletPublicId)
        XCTAssertNil(userDefaults.string(forKey: "selected_wallet_public_id"))
    }

    /// A failed fetch says nothing about visibility, so the persisted
    /// selection survives it.
    func testLoadWalletsFailureKeepsPersistedSelection() async {
        appState.selectedWalletPublicId = "p-cached"
        let viewModel = makeViewModel()
        mockAPI.fetchWalletsHandler = { throw APIError.httpError(503) }

        await viewModel.loadWallets()

        XCTAssertEqual(appState.selectedWalletPublicId, "p-cached")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "p-cached")
    }

    /// Empty fetch result with no prior cache: do not fabricate a
    /// selection. The picker capsule then surfaces "Select wallet"
    /// or "Wallets unavailable" depending on the error state.
    func testLoadWalletsEmptyResultLeavesSelectionNil() async {
        let viewModel = makeViewModel()
        mockAPI.fetchWalletsHandler = { [] }
        await viewModel.loadWallets()
        XCTAssertNil(appState.selectedWalletPublicId)
        XCTAssertTrue(appState.availableWallets.isEmpty)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.currentLabel, "Wallets unavailable")
    }

    func testLoadWalletsFailureSetsAPIErrorOnLoadError() async {
        let viewModel = makeViewModel()
        mockAPI.fetchWalletsHandler = {
            throw APIError.httpError(503)
        }
        await viewModel.loadWallets()
        guard case .httpError(let code) = viewModel.loadError else {
            XCTFail("Expected APIError.httpError; got \(String(describing: viewModel.loadError))")
            return
        }
        XCTAssertEqual(code, 503)
    }

    /// A non-`APIError` thrown from the API layer (e.g. a decoder
    /// surfacing `DecodingError`) must funnel into `.invalidResponse`
    /// so the UI presents a single, predictable error variant
    /// instead of leaking a raw Foundation error string.
    func testLoadWalletsNonAPIErrorFallsBackToInvalidResponse() async {
        struct UnexpectedError: Error {}
        let viewModel = makeViewModel()
        mockAPI.fetchWalletsHandler = { throw UnexpectedError() }
        await viewModel.loadWallets()
        guard case .invalidResponse = viewModel.loadError else {
            XCTFail("Expected APIError.invalidResponse; got \(String(describing: viewModel.loadError))")
            return
        }
    }

    /// A successful load AFTER a failure must clear the sticky
    /// error banner. Mirrors the Q9a regression guard pattern from
    /// `NewOrderSheetViewModel`.
    func testLoadWalletsClearsLoadErrorOnRecovery() async {
        let viewModel = makeViewModel()
        mockAPI.fetchWalletsHandler = { throw APIError.httpError(503) }
        await viewModel.loadWallets()
        XCTAssertNotNil(viewModel.loadError)
        let wallet = makeWallet(publicId: "p-recovered")
        mockAPI.fetchWalletsHandler = { [wallet] }
        await viewModel.loadWallets()
        XCTAssertNil(viewModel.loadError)
        XCTAssertEqual(viewModel.availableWallets.count, 1)
    }

    func testSelectWalletWritesAppStateSelection() {
        let viewModel = makeViewModel()
        viewModel.selectWallet("p-pick")
        XCTAssertEqual(appState.selectedWalletPublicId, "p-pick")
        XCTAssertEqual(viewModel.selectedWalletPublicId, "p-pick")
    }

    func testSelectWalletReplacesPriorSelection() {
        appState.selectedWalletPublicId = "p-old"
        let viewModel = makeViewModel()
        viewModel.selectWallet("p-new")
        XCTAssertEqual(appState.selectedWalletPublicId, "p-new")
    }

    func testSelectWalletCanClearSelection() {
        appState.selectedWalletPublicId = "p-old"
        let viewModel = makeViewModel()
        viewModel.selectWallet(nil)
        XCTAssertNil(appState.selectedWalletPublicId)
    }

    func testCurrentLabelFromAppStateSnapshot() {
        let viewModel = makeViewModel()
        /// Empty + no error: loading state.
        XCTAssertEqual(viewModel.currentLabel, "Loading wallets...")
        /// Cached wallets + no selection: select-prompt.
        appState.availableWallets = [
            makeWallet(publicId: "p-1", label: "default"),
        ]
        XCTAssertEqual(viewModel.currentLabel, "Select wallet")
        /// Cached wallets + matching selection: the wallet display name.
        appState.selectedWalletPublicId = "p-1"
        XCTAssertEqual(viewModel.currentLabel, "default · Live")
        /// Empty + error state: collapses to "Wallets unavailable".
        appState.availableWallets = []
        appState.selectedWalletPublicId = nil
        viewModel.loadError = .httpError(503)
        XCTAssertEqual(viewModel.currentLabel, "Wallets unavailable")
    }

    func testShouldShowLoadErrorReflectsCachedWalletsAndError() {
        let viewModel = makeViewModel()
        /// No error: never show the error prompt.
        XCTAssertFalse(viewModel.shouldShowLoadError)
        /// Error + no cached wallets: show.
        viewModel.loadError = .httpError(503)
        XCTAssertTrue(viewModel.shouldShowLoadError)
        /// Error + cached wallets: stay quiet (cached data > error).
        appState.availableWallets = [makeWallet(publicId: "p-1")]
        XCTAssertFalse(viewModel.shouldShowLoadError)
    }

    /// Appearance and Retry share one flow: a successful load scopes the
    /// backend session to the resulting selection.
    func testLoadAndScopeScopesLoadedSelection() async {
        appState.selectedWalletPublicId = "p-saved"
        let wallets = [makeWallet(publicId: "p-other"), makeWallet(publicId: "p-saved")]
        mockAPI.fetchWalletsHandler = { wallets }
        let scoper = FakeWalletScoper()

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(scoper.requestedWalletIds, ["p-saved"])
        XCTAssertEqual(appState.selectedWalletPublicId, "p-saved")
    }

    /// The first load fails, and Retry then finds that the saved
    /// wallet is gone. The fallback selection must reach the backend
    /// scope, not just UserDefaults.
    func testRetryAfterFailedLoadScopesFallbackSelection() async {
        appState.selectedWalletPublicId = "p-gone"
        let viewModel = makeViewModel()
        let scoper = FakeWalletScoper()
        mockAPI.fetchWalletsHandler = { throw APIError.httpError(503) }

        await viewModel.loadAndScope(using: scoper)
        XCTAssertTrue(viewModel.shouldShowLoadError)
        XCTAssertTrue(scoper.requestedWalletIds.isEmpty)

        let wallets = [makeWallet(publicId: "p-fallback"), makeWallet(publicId: "p-second")]
        mockAPI.fetchWalletsHandler = { wallets }
        await viewModel.loadAndScope(using: scoper)

        XCTAssertEqual(scoper.requestedWalletIds, ["p-fallback"])
        XCTAssertEqual(appState.selectedWalletPublicId, "p-fallback")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "p-fallback")
    }

    /// A list response that was requested before an eviction
    /// must not restore the evicted wallet or let it be sent as a hint.
    func testLoadDiscardsListRequestedBeforeEviction() async {
        let appState = self.appState!
        let evicted = makeWallet(publicId: "p-evicted")
        let survivor = makeWallet(publicId: "p-survivor")
        appState.availableWallets = [evicted, survivor]
        appState.selectedWalletPublicId = "p-evicted"
        mockAPI.fetchWalletsHandler = {
            await MainActor.run { appState.evictWallet("p-evicted") }
            return [evicted, survivor]
        }
        let scoper = FakeWalletScoper()

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["p-survivor"])
        XCTAssertNil(appState.selectedWalletPublicId)
        XCTAssertFalse(scoper.requestedWalletIds.contains("p-evicted"))
    }

    /// A list response that was requested before a session
    /// change (logout or login) is dropped as well.
    func testLoadDiscardsListRequestedBeforeSessionChange() async {
        let appState = self.appState!
        appState.selectedWalletPublicId = "p-saved"
        let wallets = [makeWallet(publicId: "p-saved")]
        let calls = PickerCallCounter()
        mockAPI.fetchWalletsHandler = {
            _ = calls.next()
            await MainActor.run { appState.resetWalletsForSessionChange() }
            return wallets
        }
        let scoper = FakeWalletScoper()
        let viewModel = makeViewModel()

        await viewModel.loadAndScope(using: scoper)

        XCTAssertTrue(appState.availableWallets.isEmpty)
        XCTAssertEqual(appState.selectedWalletPublicId, "p-saved")
        XCTAssertTrue(scoper.requestedWalletIds.isEmpty)
        XCTAssertNotNil(viewModel.loadError)
        XCTAssertEqual(calls.value, 1, "A session change must not trigger a refetch")
    }

    /// Without any eviction or session change, a scope failure still
    /// rolls back a fallback selection that the load picked.
    func testScopeFailureRollsBackFallbackSelection() async {
        let wallets = [makeWallet(publicId: "p-first")]
        mockAPI.fetchWalletsHandler = { wallets }
        let scoper = FakeWalletScoper()
        scoper.result = false

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(scoper.requestedWalletIds, ["p-first"])
        XCTAssertNil(appState.selectedWalletPublicId)
    }

    /// A scope failure caused by a session teardown, such as a
    /// 401 logout, must keep the saved preference.
    func testScopeFailureAfterTeardownSkipsRollback() async {
        let wallets = [makeWallet(publicId: "p-first")]
        mockAPI.fetchWalletsHandler = { wallets }
        let appState = self.appState!
        let scoper = FakeWalletScoper()
        scoper.result = false
        scoper.onSelect = { _ in
            scoper.hasActiveWalletSession = false
            appState.resetWalletsForSessionChange()
        }

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(appState.selectedWalletPublicId, "p-first")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "p-first")
    }

    /// A session that is already logging out (no wallet list
    /// change yet) also skips the rollback.
    func testScopeFailureWhileLoggingOutSkipsRollback() async {
        let wallets = [makeWallet(publicId: "p-first")]
        mockAPI.fetchWalletsHandler = { wallets }
        let scoper = FakeWalletScoper()
        scoper.result = false
        scoper.hasActiveWalletSession = false

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(appState.selectedWalletPublicId, "p-first")
    }

    /// When the user picks another wallet while the refresh is
    /// awaited, the rollback must not overwrite that newer choice.
    func testScopeFailureAfterSelectionChangedSkipsRollback() async {
        let wallets = [makeWallet(publicId: "p-first"), makeWallet(publicId: "p-picked")]
        mockAPI.fetchWalletsHandler = { wallets }
        let appState = self.appState!
        let scoper = FakeWalletScoper()
        scoper.result = false
        scoper.onSelect = { _ in appState.selectedWalletPublicId = "p-picked" }

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(appState.selectedWalletPublicId, "p-picked")
    }

    /// An eviction of some other wallet during the awaited refresh
    /// says nothing about the attempted wallet. The attempt still owns
    /// the selection, so the failed fallback is rolled back instead of
    /// being persisted while the backend has a different scope.
    func testScopeFailureAfterUnrelatedEvictionStillRollsBack() async {
        let wallets = [makeWallet(publicId: "p-first"), makeWallet(publicId: "p-other")]
        mockAPI.fetchWalletsHandler = { wallets }
        let appState = self.appState!
        let scoper = FakeWalletScoper()
        scoper.result = false
        scoper.onSelect = { _ in appState.evictWallet("p-other") }

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(scoper.requestedWalletIds, ["p-first"])
        XCTAssertNil(appState.selectedWalletPublicId)
        XCTAssertNil(userDefaults.string(forKey: "selected_wallet_public_id"))
    }

    /// A session change (for example a new login) while the refresh is
    /// awaited still skips the rollback, even though the scoper reports
    /// an active session again.
    func testScopeFailureAfterSessionChangeSkipsRollback() async {
        let wallets = [makeWallet(publicId: "p-first")]
        mockAPI.fetchWalletsHandler = { wallets }
        let appState = self.appState!
        let scoper = FakeWalletScoper()
        scoper.result = false
        scoper.onSelect = { _ in appState.resetWalletsForSessionChange() }

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(appState.selectedWalletPublicId, "p-first")
    }

    /// An eviction empties the cache while the picker fetch is in
    /// flight. The stale response is dropped, and the picker fetches the
    /// list again instead of ending on "Wallets unavailable" with no
    /// Retry.
    func testLoadRefetchesWhenEvictionEmptiesCacheDuringFetch() async {
        let appState = self.appState!
        let evicted = makeWallet(publicId: "p-evicted")
        let survivor = makeWallet(publicId: "p-survivor")
        appState.availableWallets = [evicted]
        appState.selectedWalletPublicId = "p-evicted"
        let calls = PickerCallCounter()
        mockAPI.fetchWalletsHandler = {
            if calls.next() == 1 {
                await MainActor.run { appState.evictWallet("p-evicted") }
                return [evicted, survivor]
            }
            return [survivor]
        }
        let viewModel = makeViewModel()
        let scoper = FakeWalletScoper()

        await viewModel.loadAndScope(using: scoper)

        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["p-survivor"])
        XCTAssertEqual(appState.selectedWalletPublicId, "p-survivor")
        XCTAssertEqual(scoper.requestedWalletIds, ["p-survivor"])
        XCTAssertNil(viewModel.loadError)
        XCTAssertFalse(viewModel.isLoading)
    }

    /// When the refetch is stale as well, the empty picker ends in the
    /// load-error state, which offers Retry.
    func testLoadSurfacesRetryWhenListStaysStale() async {
        let appState = self.appState!
        let evicted = makeWallet(publicId: "p-evicted")
        appState.availableWallets = [evicted]
        appState.selectedWalletPublicId = "p-evicted"
        mockAPI.fetchWalletsHandler = {
            await MainActor.run { appState.evictWallet("p-evicted") }
            return [evicted]
        }
        let viewModel = makeViewModel()

        await viewModel.loadAndScope(using: FakeWalletScoper())

        XCTAssertTrue(appState.availableWallets.isEmpty)
        XCTAssertTrue(viewModel.shouldShowLoadError)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.currentLabel, "Wallets unavailable")
    }
}

/// Two pickers that auto-scope the same wallet share one request: the
/// second picker awaits the first one's result instead of sending its
/// own refresh.
extension WalletPickerViewModelTests {
    func testConcurrentPickersCoalesceAutomaticScopeForSameTarget() async {
        let wallets = [makeWallet(publicId: "p-b")]
        mockAPI.fetchWalletsHandler = { wallets }
        let scoper = FakeWalletScoper()
        let latch = ScopeLatch()
        scoper.hold = { await latch.hold() }
        let pickerA = makeViewModel()
        let pickerB = makeViewModel()

        let taskA = Task { await pickerA.loadAndScope(using: scoper) }
        await latch.waitUntilStarted()
        let taskB = Task { await pickerB.loadAndScope(using: scoper) }
        for _ in 0..<50 {
            await Task.yield()
        }
        latch.open()
        await taskA.value
        await taskB.value

        XCTAssertEqual(scoper.requestedWalletIds, ["p-b"])
        XCTAssertEqual(scoper.scopedWalletId, "p-b")
        XCTAssertEqual(appState.selectedWalletPublicId, "p-b")
        XCTAssertEqual(appState.committedWalletPublicId, "p-b")
    }

    /// Picker A's automatic scope to B fails transiently while picker B
    /// successfully scopes the same wallet. A must not roll back over
    /// B's committed success: the selection stays B and the backend
    /// is scoped to B.
    func testFailedAutomaticScopeDoesNotUndoLaterSuccessForSameTarget() async {
        let wallets = [makeWallet(publicId: "p-b")]
        mockAPI.fetchWalletsHandler = { wallets }
        let scoperA = FakeWalletScoper()
        scoperA.result = false
        let latch = ScopeLatch()
        scoperA.hold = { await latch.hold() }
        let scoperB = FakeWalletScoper()
        let pickerA = makeViewModel()
        let pickerB = makeViewModel()

        let taskA = Task { await pickerA.loadAndScope(using: scoperA) }
        await latch.waitUntilStarted()
        if await scoperB.selectActiveWallet("p-b") {
            pickerB.selectWallet("p-b")
        }
        latch.open()
        await taskA.value

        XCTAssertEqual(scoperA.requestedWalletIds, ["p-b"])
        XCTAssertEqual(scoperB.scopedWalletId, "p-b")
        XCTAssertEqual(appState.selectedWalletPublicId, "p-b")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "p-b")
        XCTAssertEqual(appState.committedWalletPublicId, "p-b")
    }

    /// Three pickers target the same wallet. A owns the first flight, B
    /// joins it, and that flight fails. The flight itself rolls the
    /// selection back once, as soon as the request returns, and frees its
    /// slot. C then retries the same wallet: it starts a new request
    /// instead of joining the finished flight. A and B, the waiters of the
    /// failed flight, are awaited only after C's request has started, and
    /// they must not clear the selection that C's newer flight is scoping.
    func testDelayedWaiterOfFailedFlightCannotClearNewerRetrySelection() async {
        let wallets = [makeWallet(publicId: "p-x")]
        mockAPI.fetchWalletsHandler = { wallets }
        let appState = self.appState!
        let scoper = FakeWalletScoper()
        scoper.result = false
        let firstFlight = ScopeLatch()
        scoper.hold = { await firstFlight.hold() }
        let pickerA = makeViewModel()
        let pickerB = makeViewModel()
        let pickerC = makeViewModel()

        let taskA = Task { await pickerA.loadAndScope(using: scoper) }
        await firstFlight.waitUntilStarted()
        let taskB = Task { await pickerB.loadAndScope(using: scoper) }
        for _ in 0..<50 {
            await Task.yield()
        }
        XCTAssertEqual(scoper.requestedWalletIds, ["p-x"], "B joins A's flight instead of sending its own request")

        let secondFlight = ScopeLatch()
        scoper.onSelect = { _ in
            scoper.result = true
            scoper.hold = { await secondFlight.hold() }
        }
        firstFlight.open()
        for _ in 0..<50 where appState.selectedWalletPublicId != nil {
            await Task.yield()
        }
        XCTAssertNil(appState.selectedWalletPublicId, "The failed flight rolls back once, when it returns")

        let taskC = Task { await pickerC.loadAndScope(using: scoper) }
        await secondFlight.waitUntilStarted()
        XCTAssertEqual(scoper.requestedWalletIds, ["p-x", "p-x"], "The retry starts a new request")
        XCTAssertEqual(appState.selectedWalletPublicId, "p-x")

        await taskA.value
        await taskB.value
        XCTAssertEqual(
            appState.selectedWalletPublicId,
            "p-x",
            "A late waiter of the failed flight must not clear the newer retry's selection"
        )

        secondFlight.open()
        await taskC.value
        XCTAssertEqual(appState.selectedWalletPublicId, "p-x")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "p-x")
        XCTAssertEqual(appState.committedWalletPublicId, "p-x")
        XCTAssertEqual(scoper.scopedWalletId, "p-x")
    }

    /// A rejected wallet is never auto-selected or sent, even when a
    /// later list response still contains it.
    func testRejectedWalletIsNeitherCachedNorScoped() async {
        let appState = self.appState!
        appState.evictWallet("p-rejected")
        let wallets = [makeWallet(publicId: "p-rejected"), makeWallet(publicId: "p-ok")]
        mockAPI.fetchWalletsHandler = { wallets }
        let scoper = FakeWalletScoper()

        await makeViewModel().loadAndScope(using: scoper)

        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["p-ok"])
        XCTAssertEqual(appState.selectedWalletPublicId, "p-ok")
        XCTAssertEqual(scoper.requestedWalletIds, ["p-ok"])
        let refused = await appState.scopeAutomatically(to: "p-rejected", using: scoper)
        XCTAssertFalse(refused)
        XCTAssertEqual(scoper.requestedWalletIds, ["p-ok"])
    }
}

/// Counts stubbed wallet fetches from inside the `@Sendable` handler.
private final class PickerCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}

/// Records the wallet ids the picker asks the backend to scope to.
/// ``onSelect`` runs while the scope request is awaited, so tests can
/// simulate a logout, an eviction, or a user pick at that point.
@MainActor
private final class FakeWalletScoper: WalletScopeSelecting {
    var hasActiveWalletSession = true
    var result = true
    var onSelect: ((String) -> Void)?
    var hold: (() async -> Void)?
    private(set) var requestedWalletIds: [String] = []
    private(set) var scopedWalletId: String?

    func selectActiveWallet(_ publicId: String) async -> Bool {
        requestedWalletIds.append(publicId)
        onSelect?(publicId)
        await hold?()
        if result {
            scopedWalletId = publicId
        }
        return result
    }
}

/// Holds a fake scope request until the test opens it, and lets the
/// test wait until the request has started.
@MainActor
private final class ScopeLatch {
    private var started = false
    private var isOpen = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        started = true
        startedWaiter?.resume()
        startedWaiter = nil
        if isOpen { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func open() {
        isOpen = true
        openWaiters.forEach { $0.resume() }
        openWaiters = []
    }
}
