import XCTest
@testable import Snapper

/// State derivation behind the Market screen's Live dot: connect,
/// first frame, 30 s of silence, reconnect, disconnect, denied
/// topics, plus the liveness watermarks and the label and dot
/// mapping.
final class MarketStreamStateTests: XCTestCase {

    private static let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func inputs(
        connection: WebSocketManager.ConnectionState = .connected,
        isReconnectScheduled: Bool = false,
        hasSelection: Bool = true,
        topicsSubscribed: Bool = true,
        topicsPermitted: Bool = true,
        topicsDenied: Bool = false,
        liveness: MarketStreamLiveness = MarketStreamLiveness()
    ) -> MarketStreamInputs {
        return MarketStreamInputs(
            connection: connection,
            isReconnectScheduled: isReconnectScheduled,
            hasSelection: hasSelection,
            topicsSubscribed: topicsSubscribed,
            topicsPermitted: topicsPermitted,
            topicsDenied: topicsDenied,
            subscribedAt: liveness.subscribedAt,
            lastFrameAt: liveness.lastFrameAt
        )
    }

    private func subscribed(frameAfter seconds: TimeInterval? = nil) -> MarketStreamLiveness {
        var liveness = MarketStreamLiveness()
        liveness.subscribe(at: Self.start)
        if let seconds {
            liveness.accept(sessionId: "s", topic: "t", sequence: 1, at: Self.start.addingTimeInterval(seconds))
        }
        return liveness
    }

    private func derive(_ inputs: MarketStreamInputs, at seconds: TimeInterval) -> MarketStreamState {
        return MarketStream.derive(inputs, now: Self.start.addingTimeInterval(seconds))
    }

    func testThresholdMatchesHomeHeartbeatStaleThreshold() {
        XCTAssertEqual(MarketStream.staleThreshold, 30)
    }

    func testNoSelectionIsOfflineInEveryConnectionState() {
        let states: [WebSocketManager.ConnectionState] = [.connected, .connecting, .authenticating, .disconnected]
        for state in states {
            XCTAssertEqual(derive(inputs(connection: state, isReconnectScheduled: true, hasSelection: false), at: 0), .disconnected)
        }
    }

    func testConnectingAndAuthenticatingAreReconnecting() {
        XCTAssertEqual(derive(inputs(connection: .connecting), at: 0), .reconnecting)
        XCTAssertEqual(derive(inputs(connection: .authenticating), at: 0), .reconnecting)
    }

    func testSubscribedAwaitingFirstFrameIsReconnectingUntilThreshold() {
        let waiting = inputs(liveness: subscribed())
        XCTAssertEqual(derive(waiting, at: 0), .reconnecting)
        XCTAssertEqual(derive(waiting, at: 30), .reconnecting)
        XCTAssertEqual(derive(waiting, at: 30.5), .stale)
    }

    func testFrameMakesStreamLive() {
        XCTAssertEqual(derive(inputs(liveness: subscribed(frameAfter: 2)), at: 3), .live)
    }

    func testThirtySecondsOfSilenceIsStale() {
        let streaming = inputs(liveness: subscribed(frameAfter: 2))
        XCTAssertEqual(derive(streaming, at: 32), .live)
        XCTAssertEqual(derive(streaming, at: 32.5), .stale)
    }

    func testNewFrameAfterStaleIsLiveAgain() {
        var liveness = subscribed(frameAfter: 0)
        XCTAssertEqual(derive(inputs(liveness: liveness), at: 40), .stale)
        liveness.accept(sessionId: "s", topic: "t", sequence: 2, at: Self.start.addingTimeInterval(40))
        XCTAssertEqual(derive(inputs(liveness: liveness), at: 41), .live)
    }

    func testDroppedSocketWithScheduledRetryIsReconnecting() {
        let liveness = subscribed(frameAfter: 1)
        XCTAssertEqual(derive(inputs(connection: .disconnected, isReconnectScheduled: true, liveness: liveness), at: 2), .reconnecting)
    }

    func testDisconnectedWithoutRetryIsOffline() {
        let liveness = subscribed(frameAfter: 1)
        XCTAssertEqual(derive(inputs(connection: .disconnected, liveness: liveness), at: 2), .disconnected)
    }

    func testErrorAndAuthFailedAreOffline() {
        let liveness = subscribed(frameAfter: 1)
        XCTAssertEqual(derive(inputs(connection: .error("x"), isReconnectScheduled: true, liveness: liveness), at: 2), .disconnected)
        XCTAssertEqual(derive(inputs(connection: .authFailed("x"), liveness: liveness), at: 2), .disconnected)
    }

    func testDeniedTopicsAreOfflineEvenWithFrames() {
        let liveness = subscribed(frameAfter: 1)
        XCTAssertEqual(derive(inputs(topicsPermitted: false, liveness: liveness), at: 2), .disconnected)
    }

    /// An all-topics denial is Offline in every connection state,
    /// including the attempts and scheduled retries that are otherwise
    /// Reconnecting. Mirrors Android's ``MarketStream.derive`` rows.
    func testAllTopicsDenialIsOfflineThroughRetries() {
        let liveness = subscribed(frameAfter: 1)
        let rows: [(WebSocketManager.ConnectionState, Bool)] = [
            (.connected, false),
            (.connecting, false),
            (.authenticating, false),
            (.disconnected, true),
            (.disconnected, false),
            (.error("x"), true),
        ]
        for (connection, retry) in rows {
            let denied = inputs(
                connection: connection,
                isReconnectScheduled: retry,
                topicsSubscribed: false,
                topicsDenied: true,
                liveness: liveness
            )
            XCTAssertEqual(derive(denied, at: 2), .disconnected, "\(connection) retry=\(retry)")
        }
    }

    /// Without a held denial the same attempts and retries stay
    /// Reconnecting, so a plain network drop is unchanged.
    func testWithoutDenialAttemptsAndRetriesStayReconnecting() {
        let liveness = subscribed(frameAfter: 1)
        XCTAssertEqual(derive(inputs(connection: .connecting, topicsSubscribed: false, liveness: liveness), at: 2), .reconnecting)
        XCTAssertEqual(derive(inputs(connection: .authenticating, topicsSubscribed: false, liveness: liveness), at: 2), .reconnecting)
        XCTAssertEqual(
            derive(inputs(connection: .disconnected, isReconnectScheduled: true, topicsSubscribed: false, liveness: liveness), at: 2),
            .reconnecting
        )
    }

    func testConnectedButNotSubscribedIsOffline() {
        XCTAssertEqual(derive(inputs(topicsSubscribed: false, liveness: subscribed(frameAfter: 1)), at: 2), .disconnected)
        XCTAssertEqual(derive(inputs(liveness: MarketStreamLiveness()), at: 2), .disconnected)
    }

    func testLivenessIgnoresFramesWithoutSubscription() {
        var liveness = MarketStreamLiveness()
        XCTAssertFalse(liveness.accept(sessionId: "s", topic: "t", sequence: 1, at: Self.start))
        XCTAssertNil(liveness.lastFrameAt)
    }

    func testLivenessIgnoresReplayedSequences() {
        var liveness = subscribed(frameAfter: 0)
        XCTAssertFalse(liveness.accept(sessionId: "s", topic: "t", sequence: 1, at: Self.start.addingTimeInterval(40)))
        XCTAssertFalse(liveness.accept(sessionId: "s", topic: "t", sequence: 0, at: Self.start.addingTimeInterval(40)))
        XCTAssertEqual(liveness.lastFrameAt, Self.start)
        XCTAssertTrue(liveness.accept(sessionId: "other", topic: "t", sequence: 1, at: Self.start.addingTimeInterval(41)))
        XCTAssertTrue(liveness.accept(sessionId: "s", topic: "t2", sequence: 1, at: Self.start.addingTimeInterval(42)))
        XCTAssertEqual(liveness.lastFrameAt, Self.start.addingTimeInterval(42))
    }

    func testResubscribeAndResetClearWatermarks() {
        var liveness = subscribed(frameAfter: 0)
        liveness.subscribe(at: Self.start.addingTimeInterval(10))
        XCTAssertNil(liveness.lastFrameAt)
        XCTAssertEqual(liveness.subscribedAt, Self.start.addingTimeInterval(10))
        XCTAssertTrue(liveness.accept(sessionId: "s", topic: "t", sequence: 1, at: Self.start.addingTimeInterval(11)))
        liveness.reset()
        XCTAssertNil(liveness.subscribedAt)
        XCTAssertNil(liveness.lastFrameAt)
        XCTAssertFalse(liveness.accept(sessionId: "s", topic: "t", sequence: 5, at: Self.start))
    }

    func testDotTokensAndIdentifiers() {
        XCTAssertEqual(MarketStreamState.live.dotAccessibilityIdentifier, "market.stream.dot.green")
        XCTAssertEqual(MarketStreamState.stale.dotAccessibilityIdentifier, "market.stream.dot.orange")
        XCTAssertEqual(MarketStreamState.reconnecting.dotAccessibilityIdentifier, "market.stream.dot.orange")
        XCTAssertEqual(MarketStreamState.disconnected.dotAccessibilityIdentifier, "market.stream.dot.grey")
    }

    func testLabelsResolveFromCatalog() {
        XCTAssertEqual(MarketStreamState.live.label(in: .en), "Live")
        XCTAssertEqual(MarketStreamState.stale.label(in: .en), "Stale")
        XCTAssertEqual(MarketStreamState.reconnecting.label(in: .en), "Reconnecting")
        XCTAssertEqual(MarketStreamState.disconnected.label(in: .en), "Offline")
        XCTAssertEqual(MarketStreamState.disconnected.label(in: .pl), "Brak połączenia")
        XCTAssertEqual(MarketStreamState.reconnecting.label(in: .de), "Verbindet erneut")
    }
}
