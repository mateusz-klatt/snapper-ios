import XCTest
@testable import Snapper

/// End-to-end wiring of the Market Live dot: ``WebSocketManager``
/// connection state, subscriptions and permitted topics plus the
/// frames the ``MarketDataViewModel`` accepts for its selection, fed
/// through ``MarketStream/derive(_:now:)``.
@MainActor
final class MarketDataViewModelStreamTests: XCTestCase {

    private var mockAPI: MockAPIClient!
    private var manager: WebSocketManager!

    override func setUp() async throws {
        try await super.setUp()
        mockAPI = MockAPIClient()
        mockAPI.fetchExchangesHandler = { ["kraken"] }
        mockAPI.fetchInstrumentsHandler = { exchange in [Self.instrument(symbol: "BTC-USD", exchange: exchange)] }
        mockAPI.fetchCandlesHandler = { _, _, _, _, _ in [] }
        mockAPI.fetchCachedCandlesHandler = { _, _, _, _ in Self.emptyCachedCandles() }
        manager = WebSocketManager(
            authService: FakeAuthService(nextToken: "test-token"),
            taskFactory: FakeWebSocketTaskFactory(task: FakeWebSocketTask()),
            sleeper: FakeSleeper(),
            reconnectScheduler: { _, _ in }
        )
    }

    override func tearDown() async throws {
        manager.disconnect()
        mockAPI = nil
        manager = nil
        try await super.tearDown()
    }

    func testStreamFollowsConnectFrameSilenceDropAndDisconnect() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        XCTAssertEqual(viewModel.selectedInstrument?.symbol, "BTC-USD")
        XCTAssertEqual(state(of: viewModel), .disconnected, "Not started yet: no socket, no retry")
        XCTAssertNil(viewModel.streamLiveness.subscribedAt, "A subscription queued offline starts no window")

        manager.handleRawMessage(authComplete(availableTopics: ["market.", "system.heartbeats."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        XCTAssertTrue(viewModel.streamInputs().topicsSubscribed)
        XCTAssertTrue(viewModel.streamInputs().topicsPermitted)
        XCTAssertEqual(state(of: viewModel), .reconnecting, "Subscribed, first market frame still due")

        manager.handleRawMessage(heartbeat())
        manager.handleRawMessage(tick(instrument: "ETH-USD", sequence: 1))
        await settle()
        XCTAssertNil(viewModel.streamLiveness.lastFrameAt, "Heartbeats and other instruments are not market frames")

        manager.handleRawMessage(tick(instrument: "BTC-USD", sequence: 1))
        await waitUntil { viewModel.streamLiveness.lastFrameAt != nil }
        guard let lastFrameAt = viewModel.streamLiveness.lastFrameAt else {
            return XCTFail("The selected market's tick must be accepted")
        }
        XCTAssertEqual(state(of: viewModel), .live)
        XCTAssertEqual(MarketStream.derive(viewModel.streamInputs(), now: lastFrameAt.addingTimeInterval(31)), .stale)

        manager.handleRawMessage(candle(sequence: 1))
        await waitUntil { viewModel.streamLiveness.lastFrameAt != lastFrameAt }
        XCTAssertEqual(state(of: viewModel), .live, "Candles for the selection count too")

        manager.forceHandleDisconnectionForTesting()
        XCTAssertTrue(manager.isReconnectScheduled)
        XCTAssertEqual(state(of: viewModel), .reconnecting)

        manager.disconnect()
        XCTAssertFalse(manager.isReconnectScheduled)
        XCTAssertEqual(state(of: viewModel), .disconnected)
    }

    func testDeniedMarketTopicsAreOffline() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }

        manager.handleRawMessage(authComplete(availableTopics: ["system.heartbeats."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        manager.handleRawMessage(tick(instrument: "BTC-USD", sequence: 1))
        await waitUntil { viewModel.streamLiveness.lastFrameAt != nil }

        XCTAssertFalse(viewModel.streamInputs().topicsPermitted)
        XCTAssertEqual(state(of: viewModel), .disconnected)
    }

    /// The server denies both market topics: grey Offline, not orange
    /// Reconnecting, on the open socket, through the dropped socket's
    /// scheduled retry, the next attempt and its replay. A later
    /// acknowledgement that accepts them recovers: Reconnecting, then
    /// Live on the first frame.
    func testAllDeniedMarketTopicsAreOfflineThroughRetriesUntilAckRecovers() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        manager.handleRawMessage(authComplete(availableTopics: ["market.", "system.heartbeats."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        XCTAssertEqual(state(of: viewModel), .reconnecting)

        manager.handleRawMessage(subscriptionAck(status: "denied", accepted: [], denied: marketTopics(viewModel)))
        XCTAssertTrue(viewModel.streamInputs().topicsDenied)
        XCTAssertEqual(state(of: viewModel), .disconnected)

        manager.forceHandleDisconnectionForTesting()
        XCTAssertTrue(manager.isReconnectScheduled)
        XCTAssertEqual(state(of: viewModel), .disconnected, "A held denial is Offline, not Reconnecting")

        manager.connect()
        XCTAssertEqual(manager.connectionState, .connecting)
        XCTAssertEqual(state(of: viewModel), .disconnected)

        manager.handleRawMessage(authComplete(availableTopics: ["market.", "system.heartbeats."]))
        await settle()
        XCTAssertTrue(viewModel.streamInputs().topicsDenied)
        XCTAssertEqual(state(of: viewModel), .disconnected, "Still Offline until an acknowledgement accepts a topic")

        manager.handleRawMessage(subscriptionAck(status: "subscribed", accepted: marketTopics(viewModel), denied: []))
        XCTAssertFalse(viewModel.streamInputs().topicsDenied)
        XCTAssertEqual(state(of: viewModel), .reconnecting)

        manager.handleRawMessage(tick(instrument: "BTC-USD", sequence: 1))
        await waitUntil { viewModel.streamLiveness.lastFrameAt != nil }
        XCTAssertEqual(state(of: viewModel), .live)
    }

    /// A partial denial is Offline on the open socket because only one
    /// market topic is subscribed, but a plain drop afterwards is still
    /// Reconnecting: it is not an all-topics denial.
    func testPartialDenialIsOfflineButADropStillShowsReconnecting() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        manager.handleRawMessage(authComplete(availableTopics: ["market."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        let topics = marketTopics(viewModel)

        manager.handleRawMessage(subscriptionAck(status: "partial", accepted: [topics[1]], denied: [topics[0]]))
        XCTAssertFalse(viewModel.streamInputs().topicsDenied)
        XCTAssertFalse(viewModel.streamInputs().topicsSubscribed)
        XCTAssertEqual(state(of: viewModel), .disconnected)

        manager.forceHandleDisconnectionForTesting()
        XCTAssertEqual(state(of: viewModel), .reconnecting)
    }

    /// A selection change unsubscribes the denied topics, so the new
    /// selection starts without the denial; ``stop()`` clears it too.
    func testSelectionChangeAndStopClearTheDenial() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        manager.handleRawMessage(authComplete(availableTopics: ["market."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        let denied = marketTopics(viewModel)
        manager.handleRawMessage(subscriptionAck(status: "denied", accepted: [], denied: denied))
        XCTAssertEqual(state(of: viewModel), .disconnected)

        await viewModel.selectTimeframe(.fifteenMinutes)
        XCTAssertFalse(viewModel.streamInputs().topicsDenied)
        XCTAssertFalse(manager.isDenied(denied))
        XCTAssertEqual(state(of: viewModel), .reconnecting)

        manager.handleRawMessage(subscriptionAck(status: "denied", accepted: [], denied: marketTopics(viewModel)))
        XCTAssertEqual(state(of: viewModel), .disconnected)
        let deniedAgain = marketTopics(viewModel)
        viewModel.stop()
        XCTAssertFalse(manager.isDenied(deniedAgain))
        XCTAssertFalse(viewModel.streamInputs().topicsDenied)
    }

    /// A late denial for the subscription a timeframe change replaced
    /// lands on the shared tick topic: the dot is Offline for that
    /// window, because only the candle topic counts as subscribed, but
    /// it is not an all-topics denial, and the newer acknowledgement
    /// clears it back to Reconnecting.
    func testLateDenialAfterTimeframeChangeIsClearedByTheNewerAck() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        manager.handleRawMessage(authComplete(availableTopics: ["market."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        let old = marketTopics(viewModel)

        await viewModel.selectTimeframe(.fifteenMinutes)
        manager.handleRawMessage(subscriptionAck(status: "denied", accepted: [], denied: old))
        XCTAssertFalse(viewModel.streamInputs().topicsDenied)
        XCTAssertFalse(viewModel.streamInputs().topicsSubscribed)
        XCTAssertEqual(state(of: viewModel), .disconnected)

        manager.handleRawMessage(subscriptionAck(status: "subscribed", accepted: marketTopics(viewModel), denied: []))
        XCTAssertTrue(viewModel.streamInputs().topicsSubscribed)
        XCTAssertEqual(state(of: viewModel), .reconnecting)
    }

    func testSelectionChangeStartsNewLivenessWindow() async {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        await viewModel.start()
        defer { viewModel.stop() }
        manager.handleRawMessage(authComplete(availableTopics: ["market."]))
        await waitUntil { viewModel.streamLiveness.subscribedAt != nil }
        manager.handleRawMessage(tick(instrument: "BTC-USD", sequence: 1))
        await waitUntil { viewModel.streamLiveness.lastFrameAt != nil }

        await viewModel.selectTimeframe(.fifteenMinutes)

        XCTAssertNil(viewModel.streamLiveness.lastFrameAt)
        XCTAssertNotNil(viewModel.streamLiveness.subscribedAt)
        XCTAssertEqual(state(of: viewModel), .reconnecting)

        viewModel.stop()
        XCTAssertNil(viewModel.streamLiveness.subscribedAt)
        XCTAssertFalse(viewModel.streamInputs().topicsSubscribed)
        XCTAssertEqual(state(of: viewModel), .disconnected)
    }

    func testManagerPermissionAndSubscriptionQueries() {
        XCTAssertFalse(manager.isPermitted("market.kraken.BTC-USD.ticks"))
        manager.subscribe(topics: ["market.kraken.BTC-USD.ticks"])
        XCTAssertFalse(manager.isSubscribed(to: ["market.kraken.BTC-USD.ticks"]), "Queued while offline is not confirmed")

        manager.handleRawMessage(authComplete(availableTopics: ["system.heartbeats.", "market."]))
        XCTAssertTrue(manager.isPermitted("system.heartbeats."))
        XCTAssertTrue(manager.isPermitted("market.kraken.BTC-USD.ticks"))
        XCTAssertFalse(manager.isPermitted("orders.events."))
        XCTAssertTrue(manager.isSubscribed(to: ["market.kraken.BTC-USD.ticks"]))
        XCTAssertTrue(manager.isSubscribed(to: []))

        manager.unsubscribe(topics: ["market.kraken.BTC-USD.ticks"])
        XCTAssertFalse(manager.isSubscribed(to: ["market.kraken.BTC-USD.ticks"]))
    }

    func testInputsWithoutSelectionAreOffline() {
        let viewModel = MarketDataViewModel(api: mockAPI, webSocketManager: manager)
        let inputs = viewModel.streamInputs()
        XCTAssertFalse(inputs.hasSelection)
        XCTAssertEqual(MarketStream.derive(inputs, now: Date()), .disconnected)
    }

    private func state(of viewModel: MarketDataViewModel) -> MarketStreamState {
        return MarketStream.derive(viewModel.streamInputs(), now: Date())
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Condition not met in time")
    }

    private func settle() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func frame(_ json: [String: Any]) -> URLSessionWebSocketTask.Message {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return .string(String(decoding: data, as: UTF8.self))
    }

    private func envelope(type: String, sequence: Int, extra: [String: Any]) -> [String: Any] {
        var json: [String: Any] = [
            "type": type,
            "sequence_id": sequence,
            "public_id": "pub-\(type)-\(sequence)",
            "timestamp": "2025-11-22T10:00:00Z",
            "session_id": "session-market",
        ]
        json.merge(extra) { _, new in new }
        return json
    }

    private func authComplete(availableTopics: [String]) -> URLSessionWebSocketTask.Message {
        return frame(envelope(type: "auth_complete", sequence: 1, extra: [
            "available_topics": availableTopics,
            "user_role": "operator",
            "ws_token_exp": "2099-01-01T00:00:00Z",
        ]))
    }

    private func marketTopics(_ viewModel: MarketDataViewModel) -> [String] {
        return [
            MarketTopic.candle(exchange: "kraken", instrument: "BTC-USD", timeframe: viewModel.selectedTimeframe),
            MarketTopic.tick(exchange: "kraken", instrument: "BTC-USD"),
        ]
    }

    private func subscriptionAck(status: String, accepted: [String], denied: [String]) -> URLSessionWebSocketTask.Message {
        return frame(envelope(type: "subscription_success", sequence: 2, extra: [
            "action": "subscribe",
            "status": status,
            "topics": accepted,
            "denied_topics": denied,
            "active_subscriptions": accepted,
        ]))
    }

    private func heartbeat() -> URLSessionWebSocketTask.Message {
        return frame(envelope(type: "heartbeat", sequence: 7, extra: [
            "component": "feed_kraken",
            "sequence": 7,
            "status": "ok",
            "lag_ms": 3,
        ]))
    }

    private func tick(instrument: String, sequence: Int) -> URLSessionWebSocketTask.Message {
        return frame(envelope(type: "tick", sequence: sequence, extra: [
            "exchange": "kraken",
            "instrument": instrument,
            "volume": 1.0,
            "last": 50_000.0,
        ]))
    }

    private func candle(sequence: Int) -> URLSessionWebSocketTask.Message {
        return frame(envelope(type: "candle", sequence: sequence, extra: [
            "exchange": "kraken",
            "instrument": "BTC-USD",
            "timeframe": "1m",
            "open_at": "2025-11-22T10:00:00Z",
            "open": 50_000.0,
            "high": 50_100.0,
            "low": 49_900.0,
            "close": 50_050.0,
            "volume": 2.0,
        ]))
    }

    nonisolated private static func instrument(symbol: String, exchange: String) -> InstrumentDetailData {
        return InstrumentDetailData(
            type: "instrument_detail_data",
            sequenceId: 1,
            publicId: "inst-\(symbol)",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-test",
            topic: nil,
            instrumentPublicId: "instpid-\(symbol)",
            symbolPublicId: "sympid-\(symbol)",
            symbol: symbol,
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
