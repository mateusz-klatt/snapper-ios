import SwiftUI
import UIKit
import XCTest
@testable import Snapper

/// Hosted-view coverage for ``PositionsView`` and ``ReducePositionView``
/// (#270): gating on ``PositionsViewModel/canBeginReduce(for:)``,
/// close confirmation, ``ReducePositionView`` presentation, in-sheet
/// error alert, handover state, and reload on
/// ``OrderSubmitter/statusCheckRequests``.
@MainActor
final class PositionsViewHostingTests: XCTestCase {

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_796_000_000)

    private var window: UIWindow?
    private var defaultsSuite: (name: String, defaults: UserDefaults)?
    private var harness: OrderSubmitterHarness?

    override func tearDown() async throws {
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window?.rootViewController = nil
        window?.windowScene = nil
        window = nil
        harness = nil
        if let defaultsSuite {
            defaultsSuite.defaults.removePersistentDomain(forName: defaultsSuite.name)
        }
        defaultsSuite = nil
        try await super.tearDown()
    }

    /// Incrementing ``OrderSubmitter/statusCheckRequests`` reloads the
    /// hosted ``PositionsView``.
    func testStatusCheckRequestsReloadPositions() async throws {
        let harness = OrderSubmitterHarness()
        self.harness = harness
        await harness.submitter.activate()
        let firstLoad = expectation(description: "initial positions load")
        firstLoad.assertForOverFulfill = false
        let reloadAfterStatusCheck = expectation(description: "reload triggered by statusCheckRequests")
        reloadAfterStatusCheck.assertForOverFulfill = false
        let counter = PositionsHostingFetchCounter()
        let initial = [makePosition(publicId: "pos-1", quantity: 2.0)]
        let updated = [makePosition(publicId: "pos-1", quantity: 1.0)]
        harness.api.fetchPositionsHandler = {
            let count = await counter.increment()
            if count == 1 {
                firstLoad.fulfill()
                return initial
            }
            reloadAfterStatusCheck.fulfill()
            return updated
        }
        let appState = try makeAppState(api: harness.api)
        let viewModel = PositionsViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
        let auth = makeAuth(permissions: [.readPositions, .managePositions])

        let root = try host(
            PositionsView(viewModel: viewModel, submitter: harness.submitter),
            appState: appState,
            auth: auth
        )
        await fulfillment(of: [firstLoad], timeout: 5)

        harness.submitter.requestStatusCheck()
        await fulfillment(of: [reloadAfterStatusCheck], timeout: 5)

        XCTAssertNotNil(root.window)
        let totalLoads = await counter.value
        XCTAssertGreaterThanOrEqual(totalLoads, 2)
        XCTAssertEqual(viewModel.positions.map(\.quantity), [1.0])
    }

    /// Hosted ``PositionsView`` gates Close and Reduce actions via
    /// ``PositionsViewModel/canBeginReduce(for:)`` across wallet scope,
    /// unresolved orders, and permissions, and keeps the close
    /// confirmation flow consistent.
    func testHostedPositionsViewGatesReduceAndCloseActions() async throws {
        let harness = OrderSubmitterHarness()
        self.harness = harness
        await harness.submitter.activate()
        let position = makePosition(publicId: "pos-gate", quantity: 2.0)
        let loaded = expectation(description: "positions loaded")
        loaded.assertForOverFulfill = false
        harness.api.fetchPositionsHandler = {
            loaded.fulfill()
            return [position]
        }
        let appState = try makeAppState(api: harness.api)
        let viewModel = PositionsViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
        let auth = makeAuth(permissions: [.readPositions, .managePositions])

        let root = try host(
            PositionsView(viewModel: viewModel, submitter: harness.submitter),
            appState: appState,
            auth: auth
        )
        await fulfillment(of: [loaded], timeout: 5)
        try await Task.sleep(for: .milliseconds(100))
        root.layoutIfNeeded()

        XCTAssertNotNil(root.window)
        XCTAssertTrue(viewModel.canBeginReduce(for: position))
        XCTAssertEqual(
            PositionsView.closeConfirmationTitle(for: position, in: .en),
            "Close BTC/USD?"
        )
        XCTAssertEqual(
            PositionsView.closeSubmitMessage(for: position, locale: .us),
            "Submits a reduce-only market order for 2.0000 BTC/USD."
        )

        harness.session = OrderSubmitterHarness.session(wallet: "other-wallet")
        XCTAssertFalse(viewModel.canBeginReduce(for: position))

        harness.session = OrderSubmitterHarness.session(wallet: "wallet-1")
        XCTAssertTrue(viewModel.canBeginReduce(for: position))

        harness.api.createOrderWireHandler = { _, _ in
            .failure(.network(code: URLError.timedOut.rawValue))
        }
        let handedOver = await viewModel.submitClose(position: position, idempotencyKey: "host-close-handover")
        XCTAssertTrue(handedOver)
        XCTAssertEqual(harness.submitter.unresolved?.kind, .unknown)
        XCTAssertFalse(viewModel.canBeginReduce(for: position))
    }

    /// Hosted ``PositionsView`` renders read-only rows without manage
    /// permission and covers the non-manage row branch.
    func testHostedPositionsViewReadOnlyRendersPositionsWithoutManagePermission() async throws {
        let harness = OrderSubmitterHarness()
        self.harness = harness
        await harness.submitter.activate()
        let position = makePosition(publicId: "pos-ro", quantity: -1.5)
        let loaded = expectation(description: "read-only positions loaded")
        loaded.assertForOverFulfill = false
        harness.api.fetchPositionsHandler = {
            loaded.fulfill()
            return [position]
        }
        let appState = try makeAppState(api: harness.api)
        let viewModel = PositionsViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
        let auth = makeAuth(permissions: [.readPositions])

        let root = try host(
            PositionsView(viewModel: viewModel, submitter: harness.submitter),
            appState: appState,
            auth: auth
        )
        await fulfillment(of: [loaded], timeout: 5)
        try await Task.sleep(for: .milliseconds(100))
        root.layoutIfNeeded()

        XCTAssertNotNil(root.window)
        XCTAssertEqual(viewModel.filteredPositions.map(\.publicId), ["pos-ro"])
        XCTAssertFalse(auth.hasPermission(.managePositions))
    }

    /// Hosted ``ReducePositionView`` renders the form, runs the default
    /// `OrderSubmitter.shared` create gate, and presents the in-sheet
    /// error alert when `submitError` is populated.
    func testReducePositionViewInSheetErrorAlertAndDefaultGate() async throws {
        let position = makePosition(publicId: "pos-default", quantity: 2.0)
        let appState = try makeAppState(api: MockAPIClient())
        let auth = makeAuth(permissions: [.readPositions, .managePositions])
        var errorMessage: String? = "Sheet rejection"
        let binding = Binding<String?>(
            get: { errorMessage },
            set: { errorMessage = $0 }
        )
        let controller = try hostController(
            ReducePositionView(
                position: position,
                submitError: binding,
                onSubmitWithKey: { _, _ in false }
            ),
            appState: appState,
            auth: auth
        )
        let alert = try await waitForAlertController(on: controller, style: .alert)
        XCTAssertEqual(alert.message, "Sheet rejection")
        XCTAssertNotNil(controller.view.window)
    }

    /// Hosted ``ReducePositionView`` wired to ``PositionsViewModel``
    /// keeps `submitError` on first-attempt refusal and hands over cleanly
    /// on an unknown outcome so the sheet can dismiss.
    func testReducePositionViewHandoverClearsErrorAndClosesGate() async throws {
        let harness = OrderSubmitterHarness()
        self.harness = harness
        await harness.submitter.activate()
        let position = makePosition(publicId: "pos-sheet", quantity: 2.0)
        let appState = try makeAppState(api: harness.api)
        let viewModel = PositionsViewModel(api: harness.api, appState: appState, submitter: harness.submitter)
        let auth = makeAuth(permissions: [.readPositions, .managePositions])

        let sheetView = ReducePositionView(
            position: position,
            submitError: Binding(
                get: { viewModel.submitError },
                set: { viewModel.submitError = $0 }
            ),
            canStartReduce: {
                viewModel.canBeginReduce(for: position)
            },
            onSubmitWithKey: { quantity, idempotencyKey in
                await viewModel.submitMarketReduce(
                    position: position,
                    quantity: quantity,
                    idempotencyKey: idempotencyKey
                )
            }
        )
        let controller = try hostController(sheetView, appState: appState, auth: auth)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(controller.view.window)

        harness.api.createOrderWireHandler = { _, _ in
            .response(statusCode: 422, body: Data(#"{"detail":"Reduce rejected"}"#.utf8))
        }
        let refused = await viewModel.submitMarketReduce(
            position: position,
            quantity: 0.5,
            idempotencyKey: "sheet-key-1"
        )
        XCTAssertFalse(refused)
        let alert = try await waitForAlertController(on: controller, style: .alert)
        XCTAssertEqual(alert.message, "Couldn't submit the order. Try again.\nReduce rejected")
        controller.dismiss(animated: false)
        viewModel.submitError = nil

        harness.api.createOrderWireHandler = { _, _ in
            .failure(.network(code: URLError.timedOut.rawValue))
        }
        let handedOver = await viewModel.submitMarketReduce(
            position: position,
            quantity: 0.5,
            idempotencyKey: "sheet-key-1"
        )
        XCTAssertTrue(handedOver)
        XCTAssertNil(viewModel.submitError)
        XCTAssertFalse(viewModel.canBeginReduce(for: position))
    }

    private func makeAppState(api: MockAPIClient) throws -> AppState {
        let suite = "PositionsViewHostingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaultsSuite = (suite, defaults)
        let appState = AppState(userDefaults: defaults, apiClientProvider: { api })
        appState.locale = .us
        appState.availableWallets = [WalletInfoFixture.make(publicId: "wallet-1", label: "Main")]
        appState.selectedWalletPublicId = "wallet-1"
        return appState
    }

    private func makeAuth(permissions: [Permission]) -> AuthService {
        let auth = AuthService(session: .shared)
        auth.currentUser = try? UserProfileFixture.make(
            publicId: "user-0001",
            username: "alice",
            activeWallet: "wallet-1",
            permissions: permissions
        )
        auth.isAuthenticated = true
        return auth
    }

    @discardableResult
    private func host<Content: View>(
        _ content: Content,
        appState: AppState,
        auth: AuthService
    ) throws -> UIView {
        try hostController(content, appState: appState, auth: auth).view
    }

    private func hostController<Content: View>(
        _ content: Content,
        appState: AppState,
        auth: AuthService
    ) throws -> UIViewController {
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
        return controller
    }

    private func makePosition(
        publicId: String,
        quantity: Double = 1.0,
        walletPublicId: String? = "wallet-1"
    ) -> PositionSnapshot {
        PositionData(
            type: "position_data",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Self.baseTimestamp,
            sessionId: "session-270",
            topic: nil,
            instrument: "BTC/USD",
            instrumentPublicId: "inst-1",
            exchange: "kraken",
            mode: "live",
            quantity: quantity,
            averagePrice: 50_000,
            unrealizedPnl: 100,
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

    private func waitForAlertController(
        on presenter: UIViewController,
        style: UIAlertController.Style
    ) async throws -> UIAlertController {
        for _ in 0..<80 {
            if let alert = presenter.presentedViewController as? UIAlertController,
               alert.preferredStyle == style {
                return alert
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(
            presenter.presentedViewController as? UIAlertController,
            "Hosted view did not present UIAlertController"
        )
    }
}

private actor PositionsHostingFetchCounter {
    private(set) var value = 0
    func increment() -> Int {
        value += 1
        return value
    }
}
