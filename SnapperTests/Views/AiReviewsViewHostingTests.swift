import SwiftUI
import XCTest
@testable import Snapper

/// Hosted-view coverage for the AI Reviews segment layout (#283). Each
/// test renders ``AiReviewsView`` in a real ``UIHostingController`` window
/// with an injected ViewModel, so the body runs for every combination of
/// the pending inbox and the decision history, and asserts which feeds
/// were requested.
@MainActor
final class AiReviewsViewHostingTests: XCTestCase {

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

    /// A delegate without `read:ai_reviews` renders the inbox alone, with
    /// no picker, and never requests the decision history.
    func testPendingOnlyRendersInboxWithoutRequestingHistory() async throws {
        let api = MockAPIClient()
        let calls = AiReviewsHostingCallCounter()
        let pending = [Self.makePending()]
        api.fetchAiReviewsHandler = {
            await calls.recordAudit()
            throw APIError.httpError(403)
        }
        api.fetchPendingAiReviewsHandler = {
            await calls.recordPending()
            return PendingReviewListResponse(items: pending, count: pending.count)
        }
        let viewModel = try makeViewModel(api: api, delegate: true, audit: false)

        let root = try await hostAndSettle(viewModel)

        XCTAssertNotNil(root.window)
        XCTAssertEqual(viewModel.segments, [.pending])
        XCTAssertEqual(viewModel.pending.map(\.reviewPublicId), ["r-1"])
        XCTAssertNil(viewModel.loadError)
        let auditCalls = await calls.audit
        let pendingCalls = await calls.pending
        XCTAssertEqual(auditCalls, 0)
        XCTAssertGreaterThan(pendingCalls, 0)
    }

    /// A non-delegate with `read:ai_reviews` renders the history alone.
    func testDecisionsOnlyRendersHistoryWithoutRequestingInbox() async throws {
        let api = MockAPIClient()
        let calls = AiReviewsHostingCallCounter()
        let reviews = [Self.makeReview()]
        api.fetchAiReviewsHandler = {
            await calls.recordAudit()
            return reviews
        }
        api.fetchPendingAiReviewsHandler = {
            await calls.recordPending()
            return PendingReviewListResponse(items: [], count: 0)
        }
        let viewModel = try makeViewModel(api: api, delegate: false, audit: true)

        let root = try await hostAndSettle(viewModel)

        XCTAssertNotNil(root.window)
        XCTAssertEqual(viewModel.segments, [.decisions])
        XCTAssertEqual(viewModel.reviews.map(\.reviewPublicId), ["audit-1"])
        let auditCalls = await calls.audit
        let pendingCalls = await calls.pending
        XCTAssertGreaterThan(auditCalls, 0)
        XCTAssertEqual(pendingCalls, 0)
    }

    /// A delegate that also holds `read:ai_reviews` gets the picker over
    /// both feeds.
    func testBothSegmentsRenderPickerOverBothFeeds() async throws {
        let api = MockAPIClient()
        let reviews = [Self.makeReview()]
        let pending = [Self.makePending()]
        api.fetchAiReviewsHandler = { reviews }
        api.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }
        let viewModel = try makeViewModel(api: api, delegate: true, audit: true)

        let root = try await hostAndSettle(viewModel)

        XCTAssertNotNil(root.window)
        XCTAssertEqual(viewModel.segments, [.pending, .decisions])
        XCTAssertEqual(viewModel.reviews.count, 1)
        XCTAssertEqual(viewModel.pending.count, 1)
    }

    /// A session with neither surface renders the empty history and
    /// requests nothing.
    func testNeitherSegmentRendersEmptyHistoryWithoutRequests() async throws {
        let api = MockAPIClient()
        let calls = AiReviewsHostingCallCounter()
        api.fetchAiReviewsHandler = {
            await calls.recordAudit()
            return []
        }
        api.fetchPendingAiReviewsHandler = {
            await calls.recordPending()
            return PendingReviewListResponse(items: [], count: 0)
        }
        let viewModel = try makeViewModel(api: api, delegate: false, audit: false)

        let root = try await hostAndSettle(viewModel)

        XCTAssertNotNil(root.window)
        XCTAssertEqual(viewModel.segments, [])
        XCTAssertTrue(viewModel.reviews.isEmpty)
        XCTAssertNil(viewModel.loadError)
        let auditCalls = await calls.audit
        let pendingCalls = await calls.pending
        XCTAssertEqual(auditCalls, 0)
        XCTAssertEqual(pendingCalls, 0)
    }

    /// The default ViewModel reads the shared session's effective
    /// permissions. With nobody signed in it holds neither grant, so it
    /// shows no segment.
    func testDefaultViewModelReadsSharedSessionPermissions() {
        let viewModel = AiReviewsViewModel()

        XCTAssertFalse(viewModel.showsDecisions)
        XCTAssertFalse(viewModel.showsPendingInbox)
        XCTAssertFalse(viewModel.canSubmitDecisions)
        XCTAssertEqual(viewModel.segments, [])
    }

    private func makeViewModel(api: MockAPIClient, delegate: Bool, audit: Bool) throws -> AiReviewsViewModel {
        let appState = try makeAppState(api: api)
        return AiReviewsViewModel(
            api: api,
            appState: appState,
            delegatePublicId: { delegate ? "delegate-1" : nil },
            canReadSignals: { delegate },
            canSubmitDecision: { delegate },
            canReadAudit: { audit }
        )
    }

    private func hostAndSettle(_ viewModel: AiReviewsViewModel) async throws -> UIView {
        let appState = try makeAppState(api: MockAPIClient())
        let root = try host(NavigationStack { AiReviewsView(viewModel: viewModel) }, appState: appState)
        var attempts = 0
        while attempts < 50, viewModel.isLoading || !hasSettled(viewModel) {
            attempts += 1
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(100))
        root.layoutIfNeeded()
        return root
    }

    /// Whether the injected ViewModel's first load has committed the feeds
    /// its session can see.
    private func hasSettled(_ viewModel: AiReviewsViewModel) -> Bool {
        let pendingReady = !viewModel.showsPendingInbox || !viewModel.pending.isEmpty
        let auditReady = !viewModel.showsDecisions || !viewModel.reviews.isEmpty
        return pendingReady && auditReady
    }

    private func makeAppState(api: MockAPIClient) throws -> AppState {
        let suite = "AiReviewsViewHostingTests.\(UUID().uuidString)"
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

    private static func makeReview() -> AdminAiReviewItem {
        return AdminAiReviewItem(
            reviewPublicId: "audit-1",
            strategyPublicId: "strategy-1",
            userPublicId: "user-1",
            operatorPublicId: "operator-1",
            walletPublicId: "wallet-1",
            instrumentPublicId: "instrument-1",
            selectedDelegatePublicId: "delegate-1",
            respondingDelegatePublicId: nil,
            instrument: nil,
            status: "resolved_approved",
            decision: "approve",
            rationale: "momentum confirmed",
            resolutionMode: nil,
            dispatchVersion: 1,
            createdAt: baseTimestamp,
            resolvedAt: baseTimestamp,
            deadline: baseTimestamp,
            signalEnvelope: nil
        )
    }

    private static func makePending() -> PendingReviewSummaryItem {
        return PendingReviewSummaryItem(
            reviewPublicId: "r-1",
            selectedDelegatePublicId: "delegate-1",
            walletPublicId: "wallet-1",
            dispatchVersion: 1,
            status: "pending",
            deadline: baseTimestamp.addingTimeInterval(3600),
            fanoutAfter: baseTimestamp,
            instrument: "BTC/USD",
            signalEnvelope: nil,
            canDecide: true
        )
    }
}

/// Counts requests per feed across the mock's `@Sendable` handlers.
private actor AiReviewsHostingCallCounter {
    private(set) var audit = 0
    private(set) var pending = 0

    func recordAudit() {
        audit += 1
    }

    func recordPending() {
        pending += 1
    }
}
