import XCTest
@testable import Snapper

/// WebSocket token renewal keeps the user signed in through transient
/// failures (#271). Only a confirmed session rejection logs out; an
/// offline, throttled or failing backend, or a handshake that missed the
/// server's deadline, drops the socket and reconnects with backoff.
@MainActor
final class WebSocketTokenRenewalTests: XCTestCase {

    private func frame(_ type: String, reason: String? = nil) -> URLSessionWebSocketTask.Message {
        var json: [String: Any] = ["type": type]
        if let reason {
            json["reason"] = reason
        }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return .string(String(data: data, encoding: .utf8)!)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func makeManager(
        auth: FakeAuthService,
        sockets: [FakeWebSocketTask],
        scheduler: ReconnectRecorder
    ) -> WebSocketManager {
        WebSocketManager(
            authService: auth,
            taskFactory: FakeWebSocketTaskFactory(tasks: sockets),
            sleeper: FakeSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, workItem in scheduler.items.append(workItem) }
        )
    }

    private func sentTokens(_ socket: FakeWebSocketTask) -> [String] {
        socket.sentMessages.compactMap { message in
            guard case .string(let text) = message,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  object["type"] as? String == "authenticate" else {
                return nil
            }
            return object["ws_token"] as? String
        }
    }

    func testTransientHandshakeTokenFailureReconnectsWithoutLogout() async {
        await assertTransientFailureKeepsSession(frameType: "auth_required")
    }

    func testTransientReauthTokenFailureReconnectsWithoutLogout() async {
        await assertTransientFailureKeepsSession(frameType: "reauth_required")
    }

    private func assertTransientFailureKeepsSession(frameType: String) async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.unavailable)
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame(frameType))
        await waitUntil { scheduler.items.count == 1 }

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0, "A transient token failure must not log the user out.")
        XCTAssertEqual(manager.connectionState, .disconnected)
        XCTAssertEqual(socket.cancelCount, 1)
        XCTAssertEqual(scheduler.items.count, 1, "The backoff reconnect takes over.")
        manager.disconnect()
    }

    /// Unlike redirect refusals, transient failures never stop the
    /// reconnect loop: the device may simply be offline for a while.
    func testRepeatedTransientFailuresKeepReconnecting() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.unavailable)
        let sockets = (0..<6).map { _ in FakeWebSocketTask() }
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: sockets, scheduler: scheduler)
        manager.connect()

        for round in 1...4 {
            manager.handleRawMessage(frame("auth_required"))
            await waitUntil { scheduler.items.count == round }
            XCTAssertEqual(scheduler.items.count, round)
            scheduler.items.last?.perform()
            await waitUntil { manager.connectionState == .connecting }
        }

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
        manager.disconnect()
    }

    func testRejectedHandshakeTokenStillLogsOut() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil {
            if case .authFailed = manager.connectionState { return true }
            return false
        }

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 1, "A confirmed rejection ends the session.")
        XCTAssertTrue(scheduler.items.isEmpty)
    }

    func testServerHandshakeTimeoutReconnectsWithoutLogout() async {
        let auth = FakeAuthService(nextToken: "t")
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 1 }

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0, "A missed handshake deadline is not a session rejection.")
        XCTAssertEqual(manager.connectionState, .disconnected)
        XCTAssertEqual(scheduler.items.count, 1)
        manager.disconnect()
    }

    /// The first handshake uses the token a cold-start restore minted,
    /// without rotating the refresh cookie again.
    func testHandshakeUsesTheRestoredTokenWithoutRefreshing() async {
        let auth = FakeAuthService(nextToken: "fresh")
        await auth.setStashedHandshakeToken("restored")
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(socket).isEmpty }

        XCTAssertEqual(sentTokens(socket), ["restored"])
        let fetchCalls = await auth.fetchCalls
        XCTAssertEqual(fetchCalls, 0, "The restored token must not trigger a second refresh.")
        manager.disconnect()
    }

    /// A token that arrives after its socket was replaced authenticates
    /// the replacement, so a fetch that keeps finishing just after the
    /// server's handshake deadline cannot loop forever.
    func testLateTokenIsCarriedToTheReplacementHandshake() async {
        let auth = FakeAuthService(nextToken: "late")
        let gate = Gate()
        await auth.setRefreshBarrier { await gate.wait() }
        let first = FakeWebSocketTask()
        let second = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [first, second], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { gate.isWaiting }
        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 1 }
        scheduler.items.last?.perform()
        await waitUntil { manager.connectionState == .connecting }
        await auth.setRefreshBarrier(nil)
        gate.open()
        try? await Task.sleep(nanoseconds: 20_000_000)

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(second).isEmpty }

        XCTAssertEqual(sentTokens(first), [], "The replaced socket must never send the late token.")
        XCTAssertEqual(sentTokens(second), ["late"])
        let fetchCalls = await auth.fetchCalls
        XCTAssertEqual(fetchCalls, 1, "The replacement reuses the carried token instead of fetching again.")
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
        manager.disconnect()
    }

    /// A carried token belongs to the session it was minted for: after a
    /// session change it is dropped and a fresh token is fetched.
    func testCarriedTokenIsDroppedAfterASessionChange() async {
        let auth = FakeAuthService(nextToken: "late")
        let gate = Gate()
        await auth.setRefreshBarrier { await gate.wait() }
        let first = FakeWebSocketTask()
        let second = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [first, second], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { gate.isWaiting }
        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 1 }
        scheduler.items.last?.perform()
        await waitUntil { manager.connectionState == .connecting }
        await auth.setRefreshBarrier(nil)
        gate.open()
        try? await Task.sleep(nanoseconds: 20_000_000)

        await auth.setCurrentPin(SessionPin(epoch: 1, generation: 0, baseURL: "fake"))
        await auth.setNextToken("fresh")
        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(second).isEmpty }

        XCTAssertEqual(sentTokens(second), ["fresh"])
        let fetchCalls = await auth.fetchCalls
        XCTAssertEqual(fetchCalls, 2)
        manager.disconnect()
    }

    /// An explicit disconnect forgets a carried token.
    func testDisconnectDropsTheCarriedToken() async {
        let auth = FakeAuthService(nextToken: "late")
        let gate = Gate()
        await auth.setRefreshBarrier { await gate.wait() }
        let first = FakeWebSocketTask()
        let second = FakeWebSocketTask()
        let third = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [first, second, third], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { gate.isWaiting }
        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 1 }
        scheduler.items.last?.perform()
        await waitUntil { manager.connectionState == .connecting }
        await auth.setRefreshBarrier(nil)
        gate.open()
        try? await Task.sleep(nanoseconds: 20_000_000)

        manager.disconnect()
        await auth.setNextToken("fresh")
        manager.connect()
        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(third).isEmpty }

        XCTAssertEqual(sentTokens(third), ["fresh"])
        manager.disconnect()
    }
}

/// Records scheduled reconnects so a test can run them by hand.
@MainActor
private final class ReconnectRecorder {
    var items: [DispatchWorkItem] = []
}

/// One-shot barrier a fake refresh awaits until the test opens it.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    private var waiting = false

    var isWaiting: Bool {
        lock.withLock { waiting }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if opened { return true }
                self.continuation = continuation
                waiting = true
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func open() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            opened = true
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume()
    }
}
