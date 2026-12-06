import XCTest
@testable import Snapper

/// The server's ``subscription_success`` acknowledgement: accepted
/// topics confirm the subscription, denied ones stop counting as
/// subscribed, and an all-topics denial holds through reconnect
/// retries until a later acknowledgement accepts a topic, the topics
/// are unsubscribed, or the client is stopped. The replay still asks
/// for denied topics. Mirrors Android's ``LiveConnection.acknowledge``.
@MainActor
final class WebSocketManagerSubscriptionAckTests: XCTestCase {

    nonisolated private static let candle = "market.kraken.BTC-USD.candles.1m"
    nonisolated private static let tick = "market.kraken.BTC-USD.ticks"
    nonisolated private static let market = [candle, tick]

    private func makeManager(tasks: [FakeWebSocketTask]) -> WebSocketManager {
        return WebSocketManager(
            authService: FakeAuthService(nextToken: "t"),
            taskFactory: FakeWebSocketTaskFactory(tasks: tasks),
            sleeper: FakeSleeper(),
            reconnectScheduler: { _, _ in }
        )
    }

    private func frame(_ json: [String: Any]) -> URLSessionWebSocketTask.Message {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return .string(String(decoding: data, as: UTF8.self))
    }

    private func authComplete(availableTopics: [String] = ["market.", "system.heartbeats."]) -> URLSessionWebSocketTask.Message {
        return frame([
            "type": "auth_complete",
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000000281",
            "timestamp": "2025-11-22T10:00:00Z",
            "session_id": "session-ack",
            "available_topics": availableTopics,
            "user_role": "operator",
            "ws_token_exp": "2099-01-01T00:00:00Z",
        ])
    }

    private func ack(
        action: String = "subscribe",
        status: String,
        accepted: [String],
        denied: [String]
    ) -> URLSessionWebSocketTask.Message {
        return frame([
            "type": "subscription_success",
            "sequence_id": 2,
            "public_id": "01961234-5678-7000-8000-000000000282",
            "timestamp": "2025-11-22T10:00:01.123456Z",
            "session_id": "session-ack",
            "action": action,
            "status": status,
            "topics": accepted,
            "denied_topics": denied,
            "active_subscriptions": accepted,
        ])
    }

    nonisolated private static func requestsMarket(_ message: URLSessionWebSocketTask.Message) -> Bool {
        guard case .string(let text) = message,
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              json["type"] as? String == "subscribe",
              let topics = json["topics"] as? [String] else { return false }
        return Set(market).isSubset(of: Set(topics))
    }

    private func connectedManager(tasks: [FakeWebSocketTask]) -> WebSocketManager {
        let manager = makeManager(tasks: tasks)
        manager.connect()
        manager.handleRawMessage(authComplete())
        manager.subscribe(topics: Self.market)
        return manager
    }

    func testAllDeniedHoldsThroughRetryAndReplayUntilLaterAckAccepts() async {
        let first = FakeWebSocketTask()
        let second = FakeWebSocketTask()
        let manager = connectedManager(tasks: [first, second])
        XCTAssertTrue(manager.isSubscribed(to: Self.market))
        XCTAssertFalse(manager.isDenied(Self.market))

        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))
        XCTAssertTrue(manager.isDenied(Self.market))
        XCTAssertFalse(manager.isSubscribed(to: Self.market))
        XCTAssertEqual(manager.connectionState, .connected, "A denial does not drop the socket")

        manager.forceHandleDisconnectionForTesting()
        XCTAssertTrue(manager.isReconnectScheduled)
        XCTAssertTrue(manager.isDenied(Self.market), "The denial holds while a retry is scheduled")

        manager.connect()
        XCTAssertEqual(manager.connectionState, .connecting)
        XCTAssertTrue(manager.isDenied(Self.market))

        manager.handleRawMessage(authComplete())
        let replayed = await second.waitUntilSentMessage(where: Self.requestsMarket)
        XCTAssertTrue(replayed, "The replay still asks for the denied market topics")
        XCTAssertTrue(manager.isDenied(Self.market), "The denial holds until an acknowledgement accepts a topic")
        XCTAssertFalse(manager.isSubscribed(to: Self.market))

        manager.handleRawMessage(ack(status: "subscribed", accepted: Self.market, denied: []))
        XCTAssertFalse(manager.isDenied(Self.market))
        XCTAssertTrue(manager.isSubscribed(to: Self.market))
        manager.disconnect()
    }

    func testPartialDenialIsNotAnAllTopicsDenial() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])

        manager.handleRawMessage(ack(status: "partial", accepted: [Self.candle], denied: [Self.tick]))

        XCTAssertFalse(manager.isDenied(Self.market))
        XCTAssertTrue(manager.isDenied([Self.tick]))
        XCTAssertTrue(manager.isSubscribed(to: [Self.candle]))
        XCTAssertFalse(manager.isSubscribed(to: Self.market), "Both market topics must be accepted")
        manager.disconnect()
    }

    func testLaterAckAcceptingOneTopicEndsTheAllTopicsDenial() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])
        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))
        XCTAssertTrue(manager.isDenied(Self.market))

        manager.handleRawMessage(ack(status: "partial", accepted: [Self.tick], denied: [Self.candle]))

        XCTAssertFalse(manager.isDenied(Self.market))
        XCTAssertTrue(manager.isSubscribed(to: [Self.tick]))
        XCTAssertFalse(manager.isSubscribed(to: Self.market))
        manager.disconnect()
    }

    func testUnsubscribeAndDisconnectClearTheDenial() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])
        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))
        manager.unsubscribe(topics: Self.market)
        XCTAssertFalse(manager.isDenied(Self.market))

        manager.subscribe(topics: Self.market)
        XCTAssertTrue(manager.isSubscribed(to: Self.market), "A fresh subscription starts without the old denial")
        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))
        manager.disconnect()
        XCTAssertFalse(manager.isDenied(Self.market))
    }

    func testAckAfterUnsubscribeDoesNotResurrectADenial() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])
        manager.unsubscribe(topics: Self.market)

        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))

        XCTAssertFalse(manager.isDenied(Self.market))
        manager.disconnect()
    }

    func testReplayDropsDenialOfTopicsNoLongerPermitted() {
        let manager = connectedManager(tasks: [FakeWebSocketTask(), FakeWebSocketTask()])
        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))
        manager.forceHandleDisconnectionForTesting()
        manager.connect()

        manager.handleRawMessage(authComplete(availableTopics: ["system.heartbeats."]))

        XCTAssertFalse(manager.isDenied(Self.market))
        XCTAssertFalse(manager.isPermitted(Self.tick))
        manager.disconnect()
    }

    /// A default-topic acknowledgement after a market denial, such as
    /// the heartbeat subscribe on ``auth_complete`` or ``reauth_ok``,
    /// accepts only its own topics: the market denial must hold.
    func testDefaultTopicAckDoesNotClearTheMarketDenial() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])
        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))

        manager.handleRawMessage(ack(status: "subscribed", accepted: ["system.heartbeats."], denied: []))
        XCTAssertTrue(manager.isDenied(Self.market))
        XCTAssertFalse(manager.isSubscribed(to: Self.market))

        manager.handleRawMessage(ack(status: "partial", accepted: ["system.heartbeats."], denied: ["orders.events."]))
        XCTAssertTrue(manager.isDenied(Self.market))
        XCTAssertFalse(manager.isDenied(["orders.events."]), "Topics never subscribed are not recorded")
        manager.disconnect()
    }

    /// Acknowledgements carry no request id, so one in flight for a
    /// replaced subscription cannot be told apart from the current
    /// one. On a timeframe change the tick topic is unsubscribed and
    /// subscribed again; a late denial for the old request then denies
    /// the tick topic of the new subscription until the newer
    /// acknowledgement arrives and clears it. The old candle topic is
    /// no longer subscribed, so its denial is ignored, and the window
    /// is never an all-topics denial of the new selection.
    func testLateAckForReplacedSubscriptionIsClearedByTheNewerAck() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])
        let newCandle = "market.kraken.BTC-USD.candles.15m"
        manager.unsubscribe(topics: Self.market)
        manager.subscribe(topics: [newCandle, Self.tick])

        manager.handleRawMessage(ack(status: "denied", accepted: [], denied: Self.market))
        XCTAssertTrue(manager.isDenied([Self.tick]), "The late denial hits the shared tick topic")
        XCTAssertFalse(manager.isDenied([Self.candle]), "The replaced candle topic is ignored")
        XCTAssertFalse(manager.isDenied([newCandle, Self.tick]))
        XCTAssertFalse(manager.isSubscribed(to: [newCandle, Self.tick]))

        manager.handleRawMessage(ack(status: "subscribed", accepted: [newCandle, Self.tick], denied: []))
        XCTAssertFalse(manager.isDenied([Self.tick]))
        XCTAssertTrue(manager.isSubscribed(to: [newCandle, Self.tick]))
        manager.disconnect()
    }

    func testUnsubscribeAckMalformedAckAndEmptyQueryChangeNothing() {
        let manager = connectedManager(tasks: [FakeWebSocketTask()])

        manager.handleRawMessage(ack(action: "unsubscribe", status: "no_topics", accepted: [], denied: Self.market))
        XCTAssertFalse(manager.isDenied(Self.market))
        XCTAssertTrue(manager.isSubscribed(to: Self.market))

        manager.handleRawMessage(frame(["type": "subscription_success", "status": "denied"]))
        XCTAssertFalse(manager.isDenied(Self.market))
        XCTAssertTrue(manager.isSubscribed(to: Self.market))

        XCTAssertFalse(manager.isDenied([]))
        manager.disconnect()
    }
}
