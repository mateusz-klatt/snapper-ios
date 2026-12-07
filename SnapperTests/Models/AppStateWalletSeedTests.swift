import XCTest
@testable import Snapper

/// ``AppState/seedWalletCatalogIfEmpty(using:)`` is the device-preference
/// editor's catalog seed. It writes only into an empty cache, and a late
/// response never replaces a list that something else (the wallet picker)
/// stored while the seed request was in flight.
@MainActor
final class AppStateWalletSeedTests: XCTestCase {

    private var appState: AppState!
    private var mockAPI: MockAPIClient!
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        let suiteName = "AppStateWalletSeedTests-\(UUID().uuidString)"
        self.suiteName = suiteName
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        mockAPI = MockAPIClient()
        appState = AppState(userDefaults: defaults)
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        appState = nil
        mockAPI = nil
        try await super.tearDown()
    }

    func testSeedFillsAnEmptyCache() async {
        let wallets = [Self.wallet("w-a")]
        mockAPI.fetchWalletsHandler = { wallets }

        await appState.seedWalletCatalogIfEmpty(using: mockAPI)

        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["w-a"])
    }

    func testSeedSkipsTheRequestWhenTheCacheIsPopulated() async {
        let calls = SeedCallCounter()
        mockAPI.fetchWalletsHandler = {
            calls.increment()
            return []
        }
        appState.availableWallets = [Self.wallet("w-a")]

        await appState.seedWalletCatalogIfEmpty(using: mockAPI)

        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["w-a"])
    }

    /// The picker stores the list with the selected wallet while the
    /// seed request is in flight. The seed response arrives later and
    /// lacks that wallet. It must be dropped, so the P&L request key
    /// resolves and the P&L result is shown instead of a spinner.
    func testLateSeedDoesNotReplaceACachePopulatedWhileInFlight() async {
        let gate = SeedGate()
        let staleSeed = [Self.wallet("w-other")]
        mockAPI.fetchWalletsHandler = {
            await gate.enterAndWait()
            return staleSeed
        }
        let seed = Task { await appState.seedWalletCatalogIfEmpty(using: mockAPI) }
        await gate.waitUntilEntered()

        appState.availableWallets = [Self.wallet("w-selected")]
        appState.selectedWalletPublicId = "w-selected"
        let pnl = PnlTimelineViewModel(api: mockAPI, appState: appState)
        XCTAssertNotNil(pnl.currentRequestKey())

        gate.release()
        await seed.value

        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["w-selected"])
        XCTAssertEqual(pnl.currentRequestKey()?.walletPublicId, "w-selected")
    }

    /// An eviction while the seed is in flight drops the response, even
    /// though the cache is still empty.
    func testSeedDropsAResponseRequestedBeforeAnEviction() async {
        let gate = SeedGate()
        let wallets = [Self.wallet("w-evicted"), Self.wallet("w-a")]
        mockAPI.fetchWalletsHandler = {
            await gate.enterAndWait()
            return wallets
        }
        let seed = Task { await appState.seedWalletCatalogIfEmpty(using: mockAPI) }
        await gate.waitUntilEntered()

        appState.evictWallet("w-evicted")
        gate.release()
        await seed.value

        XCTAssertTrue(appState.availableWallets.isEmpty)
    }

    func testSeedFailureLeavesTheCacheEmpty() async {
        mockAPI.fetchWalletsHandler = { throw APIError.httpError(503) }

        await appState.seedWalletCatalogIfEmpty(using: mockAPI)

        XCTAssertTrue(appState.availableWallets.isEmpty)
    }

    private static func wallet(_ publicId: String) -> WalletInfo {
        return WalletInfo(
            type: "wallet_info",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-seed-test",
            topic: nil,
            label: publicId,
            description: nil,
            isPaper: true
        )
    }
}

/// Counts stubbed fetches from inside a `@Sendable` handler.
private final class SeedCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Holds a stubbed fetch until the test releases it, and lets the test
/// wait until the fetch has started. Continuations only, no delays.
private final class SeedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (enteredWaiter, resumeNow) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, Bool) in
                entered = true
                let waiter = self.enteredWaiter
                self.enteredWaiter = nil
                if released { return (waiter, true) }
                releaseWaiter = continuation
                return (waiter, false)
            }
            enteredWaiter?.resume()
            if resumeNow { continuation.resume() }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if entered { return true }
                enteredWaiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            let waiter = releaseWaiter
            releaseWaiter = nil
            return waiter
        }
        waiter?.resume()
    }
}
