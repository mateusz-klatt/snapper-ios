import SwiftUI
import XCTest
@testable import Snapper

/// Wallet switching from the Orders tab. ``OrdersView`` hosts the shared
/// ``WalletPicker`` in its toolbar, as ``PositionsView`` does. A manual
/// pick goes through ``WalletPickerViewModel/pickWallet(_:using:)``: the
/// selection changes only after the backend confirms the scope, a wallet
/// outside the visible list is never sent, and the Orders list follows
/// the new selection.
@MainActor
final class OrdersWalletPickerTests: XCTestCase {

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_700_000_000)

    private var window: UIWindow?
    private var defaultsSuite: (name: String, defaults: UserDefaults)?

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

    /// The Orders screen alone loads the wallet list, which only the
    /// toolbar ``WalletPicker`` does, so the picker is part of Orders.
    func testOrdersToolbarHostsTheWalletPicker() async throws {
        let api = MockAPIClient()
        let walletsLoaded = expectation(description: "wallet list fetched by the Orders picker")
        walletsLoaded.assertForOverFulfill = false
        let wallets = [Self.wallet("w-a"), Self.wallet("w-b")]
        api.fetchWalletsHandler = {
            walletsLoaded.fulfill()
            return wallets
        }
        api.fetchOrdersHandler = { [] }
        api.fetchExecutionsHandler = { [] }
        let appState = try makeAppState(api: api)

        let root = try host(OrdersView(), appState: appState)
        await fulfillment(of: [walletsLoaded], timeout: 5)

        XCTAssertNotNil(root.window)
        XCTAssertEqual(appState.selectedWalletPublicId, "w-a", "The first visible wallet is selected on load")
    }

    /// Switching the wallet from Orders scopes the backend first, then
    /// changes the selection; the hosted Orders screen's `.task(id:)`
    /// restarts and runs a new fetch for the new wallet.
    func testSwitchingWalletInOrdersRescopesTheOrderList() async throws {
        let api = MockAPIClient()
        let fetchLog = FetchWalletLog()
        let reloaded = expectation(description: "Orders reloads after the wallet switch")
        reloaded.assertForOverFulfill = false
        let firstLoad = expectation(description: "first Orders load")
        firstLoad.assertForOverFulfill = false
        let orders = [
            Self.order("o-a", wallet: "w-a"),
            Self.order("o-b", wallet: "w-b"),
            Self.order("o-legacy", wallet: nil),
        ]
        let appState = try makeAppState(api: api)
        appState.availableWallets = [Self.wallet("w-a"), Self.wallet("w-b")]
        appState.selectedWalletPublicId = "w-a"
        api.fetchOrdersHandler = {
            let selected = await MainActor.run { appState.selectedWalletPublicId }
            let count = fetchLog.record(selected)
            if count == 1 { firstLoad.fulfill() }
            if count >= 2 && selected == "w-b" { reloaded.fulfill() }
            return orders
        }
        api.fetchExecutionsHandler = { [] }
        api.fetchWalletsHandler = { throw APIError.httpError(503) }

        let root = try host(OrdersView(), appState: appState)
        await fulfillment(of: [firstLoad], timeout: 5)
        XCTAssertEqual(fetchLog.recordedWallets, ["w-a"])
        XCTAssertEqual(
            OrdersViewModel.filterOpen(orders: orders, selectedWalletPublicId: appState.selectedWalletPublicId).map(\.publicId),
            ["o-a", "o-legacy"]
        )

        let picker = WalletPickerViewModel(api: api, appState: appState)
        let scoper = RecordingScoper(result: true)
        let switched = await picker.pickWallet("w-b", using: scoper)

        XCTAssertTrue(switched)
        XCTAssertEqual(scoper.requestedWalletIds, ["w-b"])
        XCTAssertEqual(appState.selectedWalletPublicId, "w-b")
        XCTAssertEqual(appState.committedWalletPublicId, "w-b")
        await fulfillment(of: [reloaded], timeout: 5)
        XCTAssertEqual(fetchLog.recordedWallets, ["w-a", "w-b"])
        XCTAssertEqual(
            OrdersViewModel.filterOpen(orders: orders, selectedWalletPublicId: appState.selectedWalletPublicId).map(\.publicId),
            ["o-b", "o-legacy"]
        )
        XCTAssertNotNil(root.window)
    }

    /// A switch the backend refuses leaves Orders on the current wallet:
    /// neither the selection nor the committed scope changes.
    func testRefusedSwitchKeepsOrdersOnTheCurrentWallet() async throws {
        let api = MockAPIClient()
        let orders = [Self.order("o-a", wallet: "w-a"), Self.order("o-b", wallet: "w-b")]
        api.fetchOrdersHandler = { orders }
        api.fetchExecutionsHandler = { [] }
        let appState = try makeAppState(api: api)
        appState.availableWallets = [Self.wallet("w-a"), Self.wallet("w-b")]
        appState.selectedWalletPublicId = "w-a"
        appState.recordCommittedWalletScope("w-a")
        let ordersViewModel = OrdersViewModel(api: api, appState: appState)
        await ordersViewModel.load()

        let picker = WalletPickerViewModel(api: api, appState: appState)
        let scoper = RecordingScoper(result: false)
        let switched = await picker.pickWallet("w-b", using: scoper)

        XCTAssertFalse(switched)
        XCTAssertEqual(scoper.requestedWalletIds, ["w-b"])
        XCTAssertEqual(appState.selectedWalletPublicId, "w-a")
        XCTAssertEqual(appState.committedWalletPublicId, "w-a")
        XCTAssertEqual(ordersViewModel.filteredOpen.map(\.publicId), ["o-a"])
    }

    /// A wallet that left the visible list after the menu rendered is
    /// never sent as a hint, and the selection stays where it was.
    func testPickOfInvisibleWalletIsNeverSent() async throws {
        let api = MockAPIClient()
        let appState = try makeAppState(api: api)
        appState.availableWallets = [Self.wallet("w-a")]
        appState.selectedWalletPublicId = "w-a"

        let picker = WalletPickerViewModel(api: api, appState: appState)
        let scoper = RecordingScoper(result: true)
        let switched = await picker.pickWallet("w-gone", using: scoper)

        XCTAssertFalse(switched)
        XCTAssertTrue(scoper.requestedWalletIds.isEmpty)
        XCTAssertEqual(appState.selectedWalletPublicId, "w-a")
        XCTAssertNil(appState.committedWalletPublicId)
    }

    private func makeAppState(api: MockAPIClient) throws -> AppState {
        let suite = "OrdersWalletPickerTests.\(UUID().uuidString)"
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
            .environment(\.locale, appState.locale.nativeLocale))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hostedWindow = UIWindow(windowScene: scene)
        hostedWindow.rootViewController = controller
        hostedWindow.makeKeyAndVisible()
        window?.isHidden = true
        window = hostedWindow
        controller.view.layoutIfNeeded()
        return controller.view
    }

    private static func wallet(_ publicId: String) -> WalletInfo {
        return WalletInfo(
            type: "wallet_info",
            sequenceId: 1,
            publicId: publicId,
            timestamp: baseTimestamp,
            sessionId: "session-orders-wallet-test",
            topic: nil,
            label: publicId,
            description: nil,
            isPaper: true
        )
    }

    private static func order(_ publicId: String, wallet: String?) -> OrderStatus {
        return OrderData(
            type: "order_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: baseTimestamp,
            sessionId: "session-orders-wallet-test",
            topic: nil,
            exchangeOrderId: nil,
            clientOrderId: "cli-\(publicId)",
            instrument: "BTCUSD",
            exchange: "kraken",
            mode: nil,
            side: "buy",
            status: "open",
            orderType: "limit",
            size: 1.0,
            filledSize: 0.0,
            price: 50000.0,
            averagePrice: nil,
            reason: nil,
            timeInForce: nil,
            error: nil,
            createdAt: baseTimestamp,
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
}

/// Records the selected wallet active during each stubbed orders fetch.
private final class FetchWalletLog: @unchecked Sendable {
    private let lock = NSLock()
    private var wallets: [String?] = []

    func record(_ wallet: String?) -> Int {
        lock.withLock {
            wallets.append(wallet)
            return wallets.count
        }
    }

    var recordedWallets: [String?] {
        lock.withLock { wallets }
    }
}

/// Records the wallet ids a manual pick asks the backend to scope to and
/// answers with a fixed result.
@MainActor
private final class RecordingScoper: WalletScopeSelecting {
    let hasActiveWalletSession = true
    let result: Bool
    private(set) var requestedWalletIds: [String] = []

    init(result: Bool) {
        self.result = result
    }

    func selectActiveWallet(_ publicId: String) async -> Bool {
        requestedWalletIds.append(publicId)
        return result
    }
}
