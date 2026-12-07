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

    private static let reLoginPin = SessionPin(epoch: 7, generation: 0, baseURL: "fake")

    /// Wait until ``FakeAuthService/logoutIfCurrent(_:)`` was called.
    private func waitForLogoutRequest(_ auth: FakeAuthService) async {
        for _ in 0..<500 {
            if await !auth.logoutPins.isEmpty { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func isAuthFailed(_ manager: WebSocketManager) -> Bool {
        if case .authFailed = manager.connectionState { return true }
        return false
    }

    /// Hold the first handshake's refresh, time its socket out and open
    /// the replacement, so the token the held refresh returns is late.
    private func holdHandshakeAcrossTimeout(
        manager: WebSocketManager,
        auth: FakeAuthService,
        gate: Gate,
        scheduler: ReconnectRecorder
    ) async {
        await auth.setRefreshBarrier { await gate.wait() }
        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { gate.isWaiting }
        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 1 }
        scheduler.items.last?.perform()
        await waitUntil { manager.connectionState == .connecting }
    }

    /// A re-login that lands after `auth_required` but before the
    /// handshake task runs must not be logged out by the old session's
    /// rejection: the pin is captured with the frame, the fetch is
    /// pinned to it, and the stale outcome only reconnects.
    func testReLoginDuringHandshakeHopIsNotLoggedOut() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let original = auth.currentPin
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        auth.replaceSessionPin(Self.reLoginPin)
        await waitUntil { scheduler.items.count == 1 }

        let handshakePins = await auth.handshakePins
        XCTAssertEqual(handshakePins, [original], "The handshake is pinned to the session that received auth_required.")
        let logoutCalls = await auth.logoutCalls
        let logoutPins = await auth.logoutPins
        XCTAssertEqual(logoutCalls, 0, "A rejection for the old session must not log out the new one.")
        XCTAssertEqual(logoutPins, [])
        XCTAssertFalse(isAuthFailed(manager), "The new session must not be wedged in .authFailed.")
        XCTAssertEqual(manager.connectionState, .disconnected)
        manager.disconnect()
    }

    /// The same for `reauth_required`.
    func testReLoginDuringReauthHopIsNotLoggedOut() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let original = auth.currentPin
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("reauth_required"))
        auth.replaceSessionPin(Self.reLoginPin)
        await waitUntil { scheduler.items.count == 1 }

        let refreshPins = await auth.refreshPins
        XCTAssertEqual(refreshPins, [original])
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
        XCTAssertFalse(isAuthFailed(manager))
        manager.disconnect()
    }

    /// A server `auth_failed` pins the session with the frame; a
    /// re-login that lands before the logout task runs is left alone.
    func testReLoginDuringServerRejectionHopIsNotLoggedOut() async {
        let auth = FakeAuthService(nextToken: "t")
        let original = auth.currentPin
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_failed", reason: "invalid_credentials"))
        auth.replaceSessionPin(Self.reLoginPin)
        await waitForLogoutRequest(auth)

        let logoutPins = await auth.logoutPins
        XCTAssertEqual(logoutPins, [original], "The logout is pinned to the rejected session.")
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0, "The session that replaced it stays signed in.")
    }

    /// A rejected handshake and a server `auth_failed` for the same
    /// socket sign out once: the frame tears the manager down before
    /// the held refresh resumes, so the refresh no longer owns the
    /// socket.
    func testRejectedHandshakeAndServerRejectionLogOutOnce() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let gate = Gate()
        await auth.setRefreshBarrier { await gate.wait() }
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { gate.isWaiting }
        manager.handleRawMessage(frame("auth_failed", reason: "invalid_credentials"))
        gate.open()
        await waitForLogoutRequest(auth)
        let fetchCalls = await auth.fetchCalls
        XCTAssertEqual(fetchCalls, 1)
        try? await Task.sleep(nanoseconds: 20_000_000)

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 1, "Two failure paths for one session must log out once.")
        XCTAssertTrue(isAuthFailed(manager))
    }

    /// The reverse order: once a rejected handshake has torn the
    /// manager down, a late server `auth_failed` is ignored.
    func testServerRejectionAfterRejectedHandshakeDoesNotLogOutAgain() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        manager.handleRawMessage(frame("auth_required"))
        await waitForLogoutRequest(auth)
        manager.handleRawMessage(frame("auth_failed", reason: "invalid_credentials"))
        try? await Task.sleep(nanoseconds: 20_000_000)

        let logoutCalls = await auth.logoutCalls
        let logoutPins = await auth.logoutPins
        XCTAssertEqual(logoutCalls, 1)
        XCTAssertEqual(logoutPins.count, 1, "The late frame must not even request a logout.")
    }

    /// The teardown cancels the proactive renewal that found the
    /// rejection; the pinned logout must still run.
    func testProactiveReauthRejectionStillLogsOut() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let socket = FakeWebSocketTask()
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: [socket], scheduler: scheduler)
        manager.connect()

        let json: [String: Any] = [
            "type": "auth_complete",
            "sequence_id": 10,
            "public_id": "01961234-5678-7000-8000-000000000010",
            "timestamp": "2025-11-22T10:00:00Z",
            "session_id": "session-1",
            "available_topics": [String](),
            "user_role": "viewer",
            "ws_token_exp": "2025-11-22T11:00:00Z",
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        manager.handleRawMessage(.string(String(data: data, encoding: .utf8)!))
        await waitForLogoutRequest(auth)

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 1, "A rejected proactive renewal ends the session.")
        XCTAssertTrue(isAuthFailed(manager))
    }

    /// A carried token keeps its own expiry: one that has expired, or
    /// has no more than ``HandshakeTokenLifetime/minimumRemaining``
    /// left, is never sent; the replacement fetches a fresh one.
    func testExpiredOrNearExpiryCarriedTokenIsNeverSent() async {
        for lifetime: TimeInterval in [-5, 10, HandshakeTokenLifetime.minimumRemaining] {
            let auth = FakeAuthService(nextToken: "late")
            await auth.setNextTokenLifetime(lifetime)
            let gate = Gate()
            let first = FakeWebSocketTask()
            let second = FakeWebSocketTask()
            let scheduler = ReconnectRecorder()
            let manager = makeManager(auth: auth, sockets: [first, second], scheduler: scheduler)
            manager.connect()
            await holdHandshakeAcrossTimeout(manager: manager, auth: auth, gate: gate, scheduler: scheduler)
            await auth.setRefreshBarrier(nil)
            gate.open()
            try? await Task.sleep(nanoseconds: 20_000_000)

            await auth.setNextTokenLifetime(900)
            await auth.setNextToken("fresh")
            manager.handleRawMessage(frame("auth_required"))
            await waitUntil { !self.sentTokens(second).isEmpty }

            XCTAssertEqual(sentTokens(second), ["fresh"], "A token with \(lifetime) s left must not be carried.")
            let fetchCalls = await auth.fetchCalls
            XCTAssertEqual(fetchCalls, 2)
            manager.disconnect()
        }
    }

    /// A disconnect cancels the handshake in flight, so its late token
    /// is not carried into the connection that follows, even though
    /// that connection reconnects again.
    func testDisconnectCancelsTheHandshakeSoItsLateTokenIsNotCarried() async {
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
        manager.disconnect()
        manager.connect()
        await auth.setRefreshBarrier(nil)
        gate.open()
        try? await Task.sleep(nanoseconds: 20_000_000)

        await auth.setNextToken("fresh")
        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(second).isEmpty }

        XCTAssertEqual(sentTokens(first), [])
        XCTAssertEqual(sentTokens(second), ["fresh"], "A handshake from before the disconnect must not stash its token.")
        manager.disconnect()
    }

    /// A carried token authenticates one replacement only. When that
    /// one times out too, the next handshake fetches a fresh token.
    func testCarriedTokenIsUsedAtMostOnce() async {
        let auth = FakeAuthService(nextToken: "late")
        let gate = Gate()
        let sockets = (0..<3).map { _ in FakeWebSocketTask() }
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: sockets, scheduler: scheduler)
        manager.connect()
        await holdHandshakeAcrossTimeout(manager: manager, auth: auth, gate: gate, scheduler: scheduler)
        await auth.setRefreshBarrier(nil)
        gate.open()
        try? await Task.sleep(nanoseconds: 20_000_000)

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(sockets[1]).isEmpty }
        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 2 }
        scheduler.items.last?.perform()
        await waitUntil { manager.connectionState == .connecting }
        await auth.setNextToken("fresh")
        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(sockets[2]).isEmpty }

        XCTAssertEqual(sentTokens(sockets[1]), ["late"])
        XCTAssertEqual(sentTokens(sockets[2]), ["fresh"], "The carried token must not be sent twice.")
        let fetchCalls = await auth.fetchCalls
        XCTAssertEqual(fetchCalls, 2)
        manager.disconnect()
    }

    /// Two handshakes whose fetches coalesce get the same token. The
    /// newer one cancels the older, so only the newer sends it and the
    /// older never carries it for a later handshake.
    func testCoalescedHandshakesNeverCarryASentToken() async {
        let auth = FakeAuthService(nextToken: "late")
        let gate = Gate()
        let sockets = (0..<3).map { _ in FakeWebSocketTask() }
        let scheduler = ReconnectRecorder()
        let manager = makeManager(auth: auth, sockets: sockets, scheduler: scheduler)
        manager.connect()
        await holdHandshakeAcrossTimeout(manager: manager, auth: auth, gate: gate, scheduler: scheduler)

        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { gate.waiterCount == 2 }
        await auth.setRefreshBarrier(nil)
        gate.open()
        await waitUntil { !self.sentTokens(sockets[1]).isEmpty }
        try? await Task.sleep(nanoseconds: 20_000_000)

        manager.handleRawMessage(frame("auth_failed", reason: "timeout"))
        await waitUntil { scheduler.items.count == 2 }
        scheduler.items.last?.perform()
        await waitUntil { manager.connectionState == .connecting }
        await auth.setNextToken("fresh")
        manager.handleRawMessage(frame("auth_required"))
        await waitUntil { !self.sentTokens(sockets[2]).isEmpty }

        XCTAssertEqual(sentTokens(sockets[1]), ["late"])
        XCTAssertEqual(sentTokens(sockets[2]), ["fresh"], "A token the newer handshake sent must never be carried.")
        manager.disconnect()
    }
}

/// Records scheduled reconnects so a test can run them by hand.
@MainActor
private final class ReconnectRecorder {
    var items: [DispatchWorkItem] = []
}

/// One-shot barrier fake refreshes await until the test opens it. Every
/// waiter is held, so coalesced handshakes can be released together.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var opened = false

    var isWaiting: Bool {
        waiterCount > 0
    }

    var waiterCount: Int {
        lock.withLock { continuations.count }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if opened { return true }
                continuations.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func open() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            let pending = continuations
            continuations = []
            return pending
        }
        pending.forEach { $0.resume() }
    }
}
