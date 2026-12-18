import SwiftUI
import XCTest
@testable import Snapper

/// Hosted-view coverage for the Home trader status pill and the Orders
/// per-segment empty state. Each view is rendered in a real
/// ``UIHostingController`` window so its body runs, and the computed
/// properties that drive it (``TraderStatusPill/label``,
/// ``OrdersEmptyStateOverlay/isVisible``) are asserted directly.
@MainActor
final class ParityViewHostingTests: XCTestCase {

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

    func testTraderStatusPillLabelsAndRunningState() throws {
        let stopped = TraderStatusPill(rawStatus: "not_running", language: .en)
        let running = TraderStatusPill(rawStatus: "running", language: .en)
        let polish = TraderStatusPill(rawStatus: "not_running", language: .pl)

        XCTAssertEqual(stopped.label, "Stopped")
        XCTAssertFalse(stopped.isRunning)
        XCTAssertEqual(running.label, "Running")
        XCTAssertTrue(running.isRunning)
        XCTAssertEqual(polish.label, "Zatrzymany")

        let appState = try makeAppState(api: MockAPIClient())
        let root = try host(VStack { stopped; running }, appState: appState)
        XCTAssertNotNil(root.window, "The pills must render in a live window")
    }

    /// Home renders the trader pill from the fetched system status.
    func testHomeRendersTraderStatusPillFromSystemStatus() async throws {
        let api = MockAPIClient()
        let fetched = expectation(description: "system status fetched")
        fetched.assertForOverFulfill = false
        let status = makeSystemStatus(traderStatus: "not_running")
        api.fetchSystemStatusHandler = {
            fetched.fulfill()
            return status
        }
        api.fetchPositionsHandler = { [] }
        api.fetchOrdersHandler = { [] }
        api.fetchWalletsHandler = { throw APIError.httpError(503) }
        let appState = try makeAppState(api: api)

        let root = try host(HomeView(), appState: appState)
        await fulfillment(of: [fetched], timeout: 5)
        try await Task.sleep(for: .milliseconds(100))
        root.layoutIfNeeded()

        XCTAssertNotNil(root.window, "Home must stay hosted after the status loads")
        XCTAssertEqual(HomeView.traderStatusLabel(status.trader.status, language: .en), "Stopped")
    }

    func testEmptyStateOverlayHiddenWithoutViewModel() throws {
        let overlay = OrdersEmptyStateOverlay(viewModel: nil, segment: .open)
        XCTAssertFalse(overlay.isVisible)
        _ = try host(overlay, appState: makeAppState(api: MockAPIClient()))
    }

    /// A settled, empty load shows the empty state on every segment.
    func testEmptyStateOverlayVisibleForEverySegmentAfterEmptyLoad() async throws {
        let api = MockAPIClient()
        api.fetchOrdersHandler = { [] }
        api.fetchExecutionsHandler = { [] }
        let appState = try makeAppState(api: api)
        let viewModel = OrdersViewModel(api: api, appState: appState)
        await viewModel.load()

        for segment in OrdersSegment.allCases {
            let overlay = OrdersEmptyStateOverlay(viewModel: viewModel, segment: segment)
            XCTAssertTrue(overlay.isVisible, "\(segment) must show its empty state")
            _ = try host(overlay, appState: appState)
        }
    }

    /// A failed load shows the error banner instead of "No open orders".
    func testEmptyStateOverlayHiddenAfterFailedLoad() async throws {
        let api = MockAPIClient()
        api.fetchOrdersHandler = { throw APIError.httpError(503) }
        api.fetchExecutionsHandler = { [] }
        let appState = try makeAppState(api: api)
        let viewModel = OrdersViewModel(api: api, appState: appState)
        await viewModel.load()

        let overlay = OrdersEmptyStateOverlay(viewModel: viewModel, segment: .open)
        XCTAssertFalse(overlay.isVisible)
        _ = try host(overlay, appState: appState)
    }

    /// Rows in a segment hide its empty state.
    func testEmptyStateOverlayHiddenWhenSegmentHasRows() async throws {
        let api = MockAPIClient()
        let order = makeOrder(publicId: "ord-open")
        api.fetchOrdersHandler = { [order] }
        api.fetchExecutionsHandler = { [] }
        let appState = try makeAppState(api: api)
        let viewModel = OrdersViewModel(api: api, appState: appState)
        await viewModel.load()

        XCTAssertFalse(OrdersEmptyStateOverlay(viewModel: viewModel, segment: .open).isVisible)
        XCTAssertTrue(OrdersEmptyStateOverlay(viewModel: viewModel, segment: .fills).isVisible)
    }

    /// The Market status row renders the stream dot in every state,
    /// and the loading spinner and snapshot error still take its place.
    func testMarketStatusRowRendersStreamDotAndPrecedence() throws {
        let appState = try makeAppState(api: MockAPIClient())
        let now = Date()
        let live = MarketStreamInputs(
            connection: .connected, isReconnectScheduled: false, hasSelection: true,
            topicsSubscribed: true, topicsPermitted: true, topicsDenied: false, subscribedAt: now, lastFrameAt: now
        )
        let offline = MarketStreamInputs(
            connection: .disconnected, isReconnectScheduled: false, hasSelection: true,
            topicsSubscribed: false, topicsPermitted: false, topicsDenied: false, subscribedAt: nil, lastFrameAt: nil
        )
        XCTAssertEqual(MarketStream.derive(live, now: now), .live)
        XCTAssertEqual(MarketStream.derive(offline, now: now), .disconnected)

        let root = try host(VStack {
            MarketStatusRow(isDelayed: true, streamInputs: live, isLoading: false, loadError: nil)
            MarketStatusRow(isDelayed: false, streamInputs: offline, isLoading: false, loadError: nil)
            MarketStatusRow(isDelayed: false, streamInputs: live, isLoading: true, loadError: nil)
            MarketStatusRow(isDelayed: false, streamInputs: live, isLoading: false, loadError: .httpError(503))
            ForEach([MarketStreamState.live, .stale, .reconnecting, .disconnected], id: \.labelKey) { state in
                MarketStreamIndicator(state: state, language: appState.locale.catalogLanguage)
            }
        }, appState: appState)
        XCTAssertNotNil(root.window, "The status rows must render in a live window")

        XCTAssertEqual(MarketStreamIndicator.color(for: .live), .brandGreen)
        XCTAssertEqual(MarketStreamIndicator.color(for: .stale), .orange)
        XCTAssertEqual(MarketStreamIndicator.color(for: .reconnecting), .orange)
        XCTAssertEqual(MarketStreamIndicator.color(for: .disconnected), .gray)
        XCTAssertEqual(MarketStreamState.live.label(in: appState.locale.catalogLanguage), "Live")
    }

    private func makeAppState(api: MockAPIClient) throws -> AppState {
        let suite = "ParityViewHostingTests.\(UUID().uuidString)"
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

    private func makeSystemStatus(traderStatus: String) -> SystemStatus {
        return SystemStatusData(
            type: "system_status",
            sequenceId: 1,
            publicId: "status-1",
            timestamp: Self.baseTimestamp,
            sessionId: "session-parity-test",
            topic: nil,
            trader: ProcessStatus(
                status: traderStatus,
                pid: nil,
                startedAt: nil,
                command: nil,
                exitCode: nil,
                error: nil
            ),
            backtests: [:],
            strategies: nil
        )
    }

    private func makeOrder(publicId: String) -> OrderStatus {
        return OrderData(
            type: "order_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-parity-test",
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
            createdAt: Self.baseTimestamp,
            updatedAt: nil,
            leverage: nil,
            reduceOnly: nil,
            walletPublicId: nil,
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
