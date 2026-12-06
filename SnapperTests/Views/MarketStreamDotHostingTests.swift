import SwiftUI
import XCTest
@testable import Snapper

/// Hosted coverage for the Market Live dot reacting to the server's
/// subscribe acknowledgement on a socket that stays up.
///
/// ``MarketDataView`` holds ``WebSocketManager`` as an
/// ``@EnvironmentObject`` and passes ``MarketDataViewModel/streamInputs()``
/// to ``MarketStatusRow`` once per body pass; the row's one-second
/// ``TimelineView`` only re-derives from that captured value. A denial
/// or an accepting acknowledgement with no connection change and no
/// frame must therefore publish from the manager, or the dot would
/// keep its old colour. ``StreamDotHost`` reproduces exactly that
/// composition without the rest of the screen and records the inputs
/// of each body pass. SwiftUI does not expose accessibility
/// identifiers to a unit-test host, so the test asserts the
/// ``MarketStreamState/dotAccessibilityIdentifier`` derived from the
/// captured inputs, which is what the row's timeline renders.
@MainActor
final class MarketStreamDotHostingTests: XCTestCase {

    private var window: UIWindow?
    private var defaultsSuite: (name: String, defaults: UserDefaults)?
    private var manager: WebSocketManager!
    private var mockAPI: MockAPIClient!

    override func setUp() async throws {
        try await super.setUp()
        mockAPI = MockAPIClient()
        mockAPI.fetchExchangesHandler = { ["kraken"] }
        mockAPI.fetchInstrumentsHandler = { exchange in [Self.instrument(exchange: exchange)] }
        mockAPI.fetchCandlesHandler = { _, _, _, _, _ in [] }
        mockAPI.fetchCachedCandlesHandler = { _, _, _, _ in Self.emptyCachedCandles() }
        manager = WebSocketManager(
            authService: FakeAuthService(nextToken: "t"),
            taskFactory: FakeWebSocketTaskFactory(task: FakeWebSocketTask()),
            sleeper: FakeSleeper(),
            reconnectScheduler: { _, _ in }
        )
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window?.windowScene = nil
        window = nil
        if let defaultsSuite {
            defaultsSuite.defaults.removePersistentDomain(forName: defaultsSuite.name)
        }
        defaultsSuite = nil
        manager.disconnect()
        manager = nil
        mockAPI = nil
        try await super.tearDown()
    }

    /// Mirrors how ``MarketDataView`` feeds ``MarketStatusRow``: the
    /// manager is an environment object and the inputs are captured
    /// once per body pass.
    private struct StreamDotHost: View {
        @EnvironmentObject var webSocketManager: WebSocketManager
        let viewModel: MarketDataViewModel
        let recorder: InputsRecorder

        var body: some View {
            let inputs = viewModel.streamInputs()
            recorder.latest = inputs
            return MarketStatusRow(isDelayed: false, streamInputs: inputs, isLoading: false, loadError: nil)
        }
    }

    /// Inputs captured by the latest ``StreamDotHost`` body pass.
    @MainActor
    private final class InputsRecorder {
        var latest: MarketStreamInputs?

        /// Dot identifier the row's timeline derives from the captured
        /// inputs right now.
        var dotIdentifier: String? {
            latest.map { MarketStream.derive($0, now: Date()).dotAccessibilityIdentifier }
        }
    }

    func testDenialAndAcceptingAckRepaintTheDotWithoutConnectionChangeOrFrame() async throws {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        manager.handleRawMessage(authComplete())
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        let topics = marketTopics(viewModel)

        let recorder = InputsRecorder()
        let root = try host(StreamDotHost(viewModel: viewModel, recorder: recorder))
        let orange = await waitForDot("market.stream.dot.orange", recorder: recorder, root: root)
        XCTAssertTrue(orange, "Subscribed, first frame due: Reconnecting")

        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: topics))
        let grey = await waitForDot("market.stream.dot.grey", recorder: recorder, root: root)
        XCTAssertTrue(grey, "A denial ack alone must turn the dot grey Offline")
        XCTAssertEqual(manager.connectionState, .connected)
        XCTAssertNil(viewModel.streamLiveness.lastFrameAt)

        manager.handleRawMessage(ack(status: "subscribed", accepted: topics, denied: []))
        let left = await waitForDot("market.stream.dot.orange", recorder: recorder, root: root)
        XCTAssertTrue(left, "An accepting ack alone must take the dot out of grey")
        XCTAssertNotEqual(recorder.dotIdentifier, "market.stream.dot.grey")
    }

    private func host<Content: View>(_ content: Content) throws -> UIView {
        let suite = "MarketStreamDotHostingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaultsSuite = (suite, defaults)
        let appState = AppState(userDefaults: defaults, apiClientProvider: { [mockAPI] in mockAPI! })
        appState.locale = .us
        let controller = UIHostingController(rootView: content
            .environment(appState)
            .environmentObject(manager)
            .environment(\.locale, appState.locale.nativeLocale))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hostedWindow = UIWindow(windowScene: scene)
        hostedWindow.rootViewController = controller
        hostedWindow.makeKeyAndVisible()
        window = hostedWindow
        controller.view.layoutIfNeeded()
        return controller.view
    }

    /// Lets SwiftUI run its render passes for up to two seconds,
    /// longer than the row's one-second timeline, until the inputs of
    /// the latest body pass derive ``identifier``.
    private func waitForDot(_ identifier: String, recorder: InputsRecorder, root: UIView) async -> Bool {
        for _ in 0..<100 {
            root.setNeedsLayout()
            root.layoutIfNeeded()
            if recorder.dotIdentifier == identifier { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Condition not met in time")
    }

    private func marketTopics(_ viewModel: MarketDataViewModel) -> [String] {
        return [
            MarketTopic.candle(exchange: "kraken", instrument: "BTC-USD", timeframe: viewModel.selectedTimeframe),
            MarketTopic.tick(exchange: "kraken", instrument: "BTC-USD"),
        ]
    }

    private func frame(_ json: [String: Any]) -> URLSessionWebSocketTask.Message {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return .string(String(decoding: data, as: UTF8.self))
    }

    private func authComplete() -> URLSessionWebSocketTask.Message {
        return frame([
            "type": "auth_complete",
            "sequence_id": 1,
            "public_id": "pub-auth",
            "timestamp": "2025-11-22T10:00:00Z",
            "session_id": "session-dot",
            "available_topics": ["market."],
            "user_role": "operator",
            "ws_token_exp": "2099-01-01T00:00:00Z",
        ])
    }

    private func ack(status: String, accepted: [String], denied: [String]) -> URLSessionWebSocketTask.Message {
        return frame([
            "type": "subscription_success",
            "sequence_id": 2,
            "public_id": "pub-ack",
            "timestamp": "2025-11-22T10:00:01Z",
            "session_id": "session-dot",
            "action": "subscribe",
            "status": status,
            "topics": accepted,
            "denied_topics": denied,
            "active_subscriptions": accepted,
        ])
    }

    nonisolated private static func instrument(exchange: String) -> InstrumentDetailData {
        return InstrumentDetailData(
            type: "instrument_detail_data",
            sequenceId: 1,
            publicId: "inst-BTC-USD",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-test",
            topic: nil,
            instrumentPublicId: "instpid-BTC-USD",
            symbolPublicId: "sympid-BTC-USD",
            symbol: "BTC-USD",
            exchange: exchange,
            canTrade: true,
            canMarketData: true,
            instrumentResolved: true,
            instrumentKind: "spot",
            expiryAt: nil
        )
    }

    nonisolated private static func emptyCachedCandles() -> CachedCandlesResponse {
        return CachedCandlesResponse(
            type: "cached_candles_response",
            sequenceId: 1,
            publicId: "cached-stub",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-test",
            topic: nil,
            payload: CachedCandlesPayload(candles: [], sampleCount: 0, isWarm: true, source: "cache")
        )
    }
}
