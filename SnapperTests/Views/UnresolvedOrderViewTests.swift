import SwiftUI
import XCTest
@testable import Snapper

/// The shell banner, the review rows, the logout warning and the
/// localization of every new string (snapper-ios #258). Views are hosted
/// in a real window so their bodies run.
@MainActor
final class UnresolvedOrderViewTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        try await super.tearDown()
    }

    private let createdAt = Date(timeIntervalSince1970: 1_796_000_000)
    private let summary = OrderSummary(instrument: "BTC/USD", side: "buy", quantity: 0.5)

    private func order(
        _ kind: UnresolvedOrder.Kind,
        canRetry: Bool = false,
        isParked: Bool = false,
        issue: UnresolvedOrder.Issue? = nil
    ) -> UnresolvedOrder {
        UnresolvedOrder(
            kind: kind,
            createdAt: createdAt,
            wallet: "wallet-1",
            walletLabel: "Main",
            summary: summary,
            canRetry: canRetry,
            isParked: isParked,
            issue: issue
        )
    }

    private func host<Content: View>(_ content: Content) throws {
        let suite = "UnresolvedOrderViewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let appState = AppState(userDefaults: defaults)
        appState.locale = .us
        let controller = UIHostingController(rootView: content
            .environment(appState)
            .environment(\.locale, appState.locale.nativeLocale))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = UIWindow(windowScene: scene)
        hosted.rootViewController = controller
        hosted.makeKeyAndVisible()
        window = hosted
        controller.view.layoutIfNeeded()
        defaults.removePersistentDomain(forName: suite)
    }

    func testActionsPerState() {
        typealias Banner = UnresolvedOrderBanner
        XCTAssertEqual(Banner.actions(for: order(.unknown, canRetry: true), canCheckOrders: true), [.checkOrders, .retry, .dismiss])
        XCTAssertEqual(Banner.actions(for: order(.unknown, isParked: true), canCheckOrders: true), [.checkOrders, .dismiss])
        XCTAssertEqual(Banner.actions(for: order(.unknown, canRetry: true), canCheckOrders: false), [.retry, .dismiss])
        XCTAssertEqual(Banner.actions(for: order(.alreadySubmitted), canCheckOrders: true), [.checkOrders, .dismiss])
        XCTAssertEqual(Banner.actions(for: order(.unreadable), canCheckOrders: false), [.dismiss])
        XCTAssertEqual(Banner.actions(for: order(.stuck(created: true)), canCheckOrders: true), [.checkOrders, .clearRecord])
        XCTAssertEqual(Banner.actions(for: order(.stuck(created: false)), canCheckOrders: false), [.clearRecord])
        XCTAssertEqual(Banner.actions(for: order(.unavailable), canCheckOrders: true), [.checkAgain])
        XCTAssertEqual(Banner.actions(for: order(.busy, canRetry: true), canCheckOrders: true), [], "Busy offers nothing")
    }

    func testTitlesAndLines() {
        typealias Banner = UnresolvedOrderBanner
        XCTAssertEqual(Banner.titleKey(for: .unknown), "orders.pending.unknown.title")
        XCTAssertEqual(Banner.titleKey(for: .unreadable), "orders.pending.unknown.title")
        XCTAssertEqual(Banner.titleKey(for: .unavailable), "orders.pending.unknown.title")
        XCTAssertEqual(Banner.titleKey(for: .alreadySubmitted), "orders.pending.alreadySubmitted.title")
        XCTAssertEqual(Banner.titleKey(for: .busy), "orders.pending.busy.title")
        XCTAssertEqual(Banner.titleKey(for: .stuck(created: true)), "orders.pending.stuck.title")

        let now = createdAt.addingTimeInterval(300)
        let unknown = Banner.lines(for: order(.unknown, isParked: true, issue: .saveFailed), language: .en, locale: .us, now: now)
        XCTAssertEqual(unknown.first, "Buy 0.5 BTC/USD · Main")
        XCTAssertTrue(unknown[1].hasPrefix("Sent "), unknown[1])
        XCTAssertTrue(unknown[1].contains("5"), "The age is relative: \(unknown[1])")
        XCTAssertEqual(unknown[2], "The app couldn't confirm whether this order was placed. Check Orders before you retry.")
        XCTAssertEqual(unknown[3], "Retry is only available in the account, desk and wallet this order was reviewed in.")
        XCTAssertEqual(unknown[4], "Couldn't save the order on this device, so it wasn't sent. Try again.")

        XCTAssertEqual(Banner.lines(for: order(.busy), language: .en, locale: .us, now: now), ["Buy 0.5 BTC/USD · Main"])
        XCTAssertEqual(
            Banner.lines(for: order(.alreadySubmitted), language: .en, locale: .us, now: now).last,
            "This order was already submitted. Check Orders."
        )
        XCTAssertEqual(
            Banner.lines(for: order(.stuck(created: true), issue: .clearFailed), language: .en, locale: .us, now: now).suffix(2),
            [
                "The order was placed, but its record on this device couldn't be cleared.",
                "Couldn't update the order record on this device. Try again.",
            ]
        )
        XCTAssertEqual(
            Banner.lines(for: order(.stuck(created: false), issue: .storageUnsupported), language: .en, locale: .us, now: now).suffix(2),
            [
                "The order wasn't placed, but its record on this device couldn't be cleared.",
                "This device's storage couldn't save the order safely, so it wasn't sent.",
            ]
        )
        let bare = UnresolvedOrder(kind: .unreadable, createdAt: nil, wallet: nil, walletLabel: nil, summary: nil, canRetry: false, isParked: false, issue: nil)
        XCTAssertEqual(
            Banner.lines(for: bare, language: .en, locale: .us, now: now),
            ["A saved order on this device can't be read. It may have been placed. Check Orders."]
        )
        let unavailable = UnresolvedOrder(kind: .unavailable, createdAt: nil, wallet: nil, walletLabel: nil, summary: nil, canRetry: false, isParked: false, issue: nil)
        XCTAssertEqual(
            Banner.lines(for: unavailable, language: .en, locale: .us, now: now),
            ["Saved orders on this device can't be read right now, so new orders are paused."]
        )
        let polish = Banner.lines(for: order(.unknown), language: .pl, locale: .pl, now: now)
        XCTAssertTrue(polish[0].hasPrefix("Kup"), polish[0])
    }

    func testActionTitlesResolve() {
        let all: [UnresolvedOrderBanner.Action] = [.checkOrders, .retry, .dismiss, .clearRecord, .checkAgain]
        for action in all {
            XCTAssertNotEqual(LocaleStrings.localized(action.titleKey, in: .en), action.titleKey)
        }
    }

    func testTheBannerRendersEveryState() throws {
        let kinds: [UnresolvedOrder.Kind] = [.unknown, .alreadySubmitted, .busy, .stuck(created: true), .unreadable, .unavailable]
        let orders = kinds.map { order($0, canRetry: $0 == .unknown) }
        let createdAt = createdAt
        try host(VStack {
            ForEach(Array(orders.enumerated()), id: \.offset) { _, order in
                UnresolvedOrderBanner(
                    order: order,
                    language: .en,
                    locale: .us,
                    canCheckOrders: true,
                    now: createdAt,
                    onCheckOrders: {},
                    onRetry: {},
                    onDismiss: {},
                    onCheckAgain: {}
                )
            }
        })
        XCTAssertNotNil(window)
    }

    func testReviewRowsListTheOrderAndWallet() {
        let body = CreateOrderBody(
            instrument: "BTC/USD",
            instrumentPublicId: "inst-1",
            exchange: "kraken",
            mode: "live",
            side: "sell",
            orderType: "stop_limit",
            quantity: 0.000_123_45,
            price: 101_250.5,
            stopPrice: 100_000,
            timeInForce: "GTC",
            postOnly: false,
            leverage: 3,
            reduceOnly: true,
            walletPublicId: "wallet-1",
            operatorPublicId: nil,
            idempotencyKey: "k",
            aiReviewPublicId: nil
        )
        let rows = NewOrderSheet.reviewRows(body, walletLabel: "Main", language: .en)
        XCTAssertEqual(rows.map(\.labelKey), [
            "trading.order.instrumentLabel",
            "trading.order.sideLabel",
            "trading.order.orderTypeLabel",
            "trading.order.quantityLabel",
            "trading.order.priceLabel",
            "trading.order.stopPriceLabel",
            "trading.order.leverageLabel",
            "trading.order.reduceOnlyLabel",
            "wallet.picker.label",
        ])
        XCTAssertEqual(rows.map(\.value), [
            "BTC/USD · kraken", "Sell", "Stop limit", "0.00012345", "101250.5", "100000", "3×", "Yes", "Main",
        ])
        let market = NewOrderSheet.reviewRows(OrderSubmitterHarness.body(), walletLabel: nil, language: .en)
        XCTAssertEqual(market.count, 5)
        XCTAssertEqual(market.last?.value, "wallet-1", "Without a label the wallet ID is shown")
    }

    func testTheSheetRendersTheFormAndTheReview() throws {
        let viewModel = NewOrderSheetViewModel(
            exchanges: ["kraken"],
            walletPublicId: "wallet-1",
            walletIsPaper: false,
            api: MockAPIClient(),
            idempotencyKey: "k",
            sessionProvider: { OrderSubmitterHarness.session() },
            createGate: { true }
        )
        try host(NewOrderSheet(viewModel: viewModel, onCancel: {}, onConfirm: { _ in true }, errorMessage: { "Refused" }))
        viewModel.selectedInstrument = InstrumentDetailData(
            type: "instrument_detail", sequenceId: 1, publicId: "e", timestamp: createdAt, sessionId: "s", topic: nil,
            instrumentPublicId: "inst-1", symbolPublicId: "sym-1", symbol: "BTC/USD", exchange: "kraken", canTrade: true,
            canMarketData: true, instrumentResolved: true, instrumentKind: "spot", expiryAt: nil
        )
        viewModel.orderType = "market"
        viewModel.quantityText = "0.5"
        XCTAssertTrue(viewModel.beginReview())
        window?.rootViewController?.view.layoutIfNeeded()
        XCTAssertNotNil(viewModel.review)
    }

    func testTheLogoutWarningAppearsOnlyWithAnUnresolvedOrder() {
        XCTAssertEqual(SettingsView.logoutMessage(hasUnresolvedOrder: false, language: .en), "Are you sure you want to logout?")
        XCTAssertEqual(
            SettingsView.logoutMessage(hasUnresolvedOrder: true, language: .en),
            "Are you sure you want to logout?\n\nAn order's outcome is still unknown. Its record stays on this device and appears again when you sign back in to this account."
        )
    }

    func testTheWalletScopeNoticeNamesTheWallet() throws {
        XCTAssertEqual(
            OrdersWalletScopeNotice.message(label: "Main", language: .en),
            "Showing wallet Main, where the unresolved order was placed."
        )
        try host(OrdersWalletScopeNotice(label: "Main", language: .en) {})
        XCTAssertNotNil(window)
    }

    /// A signed-in session loads and scopes its wallets wherever the
    /// shell opens, so a cold launch straight onto Orders has a verified
    /// wallet; signed out, nothing is fetched.
    func testTheShellLoadsAndScopesWalletsWhenASessionIsEstablished() async throws {
        let api = MockAPIClient()
        api.fetchWalletsHandler = { [WalletInfoFixture.make(publicId: "wallet-1", label: "Main")] }
        let suite = "UnresolvedOrderViewTests.scope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(userDefaults: defaults, apiClientProvider: { api })
        let scoper = RecordingWalletScoper()

        try host(Color.clear.modifier(SessionWalletScope(identity: nil, appState: appState, scoper: scoper)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(appState.availableWallets.isEmpty, "Signed out: no wallet fetch")

        try host(Color.clear.modifier(SessionWalletScope(identity: "user-0001", appState: appState, scoper: scoper)))
        for _ in 0..<200 where scoper.requested.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["wallet-1"])
        XCTAssertEqual(appState.selectedWalletPublicId, "wallet-1")
        XCTAssertEqual(scoper.requested, ["wallet-1"])
    }

    /// Hosting ``MainTabView`` itself triggers ``SessionWalletScope`` when
    /// a session is established, even when the visible tab has no toolbar
    /// ``WalletPicker`` (such as Alerts).
    func testMainTabViewScopesWalletsWhenSessionIsEstablished() async throws {
        let api = MockAPIClient()
        api.fetchWalletsHandler = { [WalletInfoFixture.make(publicId: "wallet-1", label: "Main")] }
        let suite = "UnresolvedOrderViewTests.mainTab.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(userDefaults: defaults, apiClientProvider: { api })
        appState.locale = .us
        let auth = MainTabViewTestAuthService(session: .shared, appStateProvider: { appState })
        let webSocket = WebSocketManager(
            authService: auth,
            taskFactory: FakeWebSocketTaskFactory(task: FakeWebSocketTask()),
            sleeper: FakeSleeper()
        )
        let coordinator = NavigationCoordinator()

        let controller = UIHostingController(rootView: MainTabView()
            .environment(appState)
            .environmentObject(auth as AuthService)
            .environmentObject(webSocket)
            .environmentObject(coordinator)
            .environment(\.locale, appState.locale.nativeLocale))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = UIWindow(windowScene: scene)
        hosted.rootViewController = controller
        hosted.makeKeyAndVisible()
        window = hosted
        controller.view.layoutIfNeeded()

        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(appState.availableWallets.isEmpty, "Signed out: no wallet fetch")
        XCTAssertTrue(auth.requestedWallets.isEmpty)

        let scoped = expectation(description: "MainTabView scopes wallet on session establishment")
        auth.onSelectWallet = { _ in scoped.fulfill() }
        auth.currentUser = UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: "user-0001",
            timestamp: createdAt,
            sessionId: "session-main-tab-scope",
            topic: nil,
            username: "alice",
            email: nil,
            role: .viewer,
            isActive: true,
            createdAt: createdAt,
            operatorPublicIds: nil,
            primaryOperatorPublicId: nil,
            activeWalletPublicId: nil,
            defaultLanguage: nil,
            effectivePermissions: [.readNotifications],
            delegatePublicId: nil
        )
        auth.isAuthenticated = true

        await fulfillment(of: [scoped], timeout: 60)
        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["wallet-1"])
        XCTAssertEqual(appState.selectedWalletPublicId, "wallet-1")
        XCTAssertEqual(appState.committedWalletPublicId, "wallet-1")
        XCTAssertEqual(auth.requestedWallets, ["wallet-1"])
    }

    func testCheckOrdersNeedsTheOrdersTabAndReadOrders() {
        XCTAssertTrue(MainTabView.canCheckOrders(availableTabs: ["home", "orders"], hasReadOrders: true))
        XCTAssertFalse(MainTabView.canCheckOrders(availableTabs: ["home"], hasReadOrders: true))
        XCTAssertFalse(MainTabView.canCheckOrders(availableTabs: ["orders"], hasReadOrders: false))
    }

    /// Every string the pending-order flow adds resolves in every
    /// supported language, and none falls back to its key.
    func testEveryNewStringIsLocalizedInEveryLanguage() {
        let keys = [
            "trading.order.review", "trading.order.reviewTitle", "trading.order.confirm", "trading.order.edit",
            "trading.order.confirmHint", "trading.order.error.saveFailed", "trading.order.error.storageUnsupported",
            "trading.order.error.blocked", "orders.pending.unknown.title", "orders.pending.unknown.message",
            "orders.pending.alreadySubmitted.title", "orders.pending.alreadySubmitted.message", "orders.pending.busy.title",
            "orders.pending.stuck.title", "orders.pending.stuck.created", "orders.pending.stuck.rejected",
            "orders.pending.unreadable.message", "orders.pending.unavailable.message", "orders.pending.parked.message",
            "orders.pending.age", "orders.pending.action.checkOrders", "orders.pending.action.dismiss",
            "orders.pending.action.clearRecord", "orders.pending.action.checkAgain", "orders.pending.dismiss.title",
            "orders.pending.dismiss.message", "orders.pending.error.clearFailed", "settings.logout.pendingOrderWarning",
            "orders.walletFilter.pendingOrder", "orders.walletFilter.showSelected",
        ]
        for language in CatalogLanguage.allCases {
            for key in keys {
                let value = LocaleStrings.localized(key, in: language)
                XCTAssertNotEqual(value, key, "\(key) is missing in \(language)")
                XCTAssertFalse(value.isEmpty, "\(key) is empty in \(language)")
            }
            XCTAssertTrue(LocaleStrings.localized("orders.pending.age", in: language).contains("%@"))
        }
        XCTAssertEqual(LocaleStrings.localized("orders.pending.action.dismiss", in: .pl), "Odrzuć")
    }
}

/// Records the wallets the shell asks the backend session to scope to.
@MainActor
private final class RecordingWalletScoper: WalletScopeSelecting {
    let hasActiveWalletSession = true
    private(set) var requested: [String] = []

    func selectActiveWallet(_ publicId: String) async -> Bool {
        requested.append(publicId)
        return true
    }
}

/// Limits ``MainTabView`` to the Alerts tab (which hosts no ``WalletPicker``)
/// and records ``SessionWalletScope`` scoping requests.
@MainActor
private final class MainTabViewTestAuthService: AuthService {
    var requestedWallets: [String] = []
    var onSelectWallet: ((String) -> Void)?

    override func canAccess(_ resource: String) -> Bool {
        return resource == "notifications"
    }

    override func selectActiveWallet(_ publicId: String) async -> Bool {
        requestedWallets.append(publicId)
        onSelectWallet?(publicId)
        return true
    }
}
