import XCTest
@testable import Snapper

/// One session refresh after a fresh sign-in (#267).
///
/// Login returns an unscoped session and no ws_token. Right after it,
/// the first WebSocket handshake needs a ws_token and the wallet picker
/// scopes the session to the persisted wallet. Both used to rotate the
/// refresh cookie, about half a second apart. These tests drive the
/// real ``AuthService`` through ``AuthService/login(username:password:)``,
/// a real ``WebSocketManager`` handshake and the picker's automatic
/// scope, and count the ``/auth/refresh`` requests.
@MainActor
final class AuthServiceLoginRefreshTests: XCTestCase {

    private var authService: AuthService!
    private var appState: AppState!
    private var recorder: LoginRefreshRecorder!

    nonisolated private static let walletId = "01961234-5678-7000-8000-000000000267"

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        let apiClient = MockAPIClient()
        apiClient.updateDefaultLanguageHandler = { _ in }
        appState = AppState(
            userDefaults: UserDefaults(suiteName: "test.AuthServiceLoginRefreshTests.\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { apiClient }
        )
        appState.locale = .us
        let state = appState!
        authService = AuthService(session: session, appStateProvider: { state })
        let recorder = LoginRefreshRecorder()
        self.recorder = recorder
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.login) == true {
                return Self.loginSuccess(for: request)
            }
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                return (Self.jsonResponse(for: request), nil)
            }
            let hint = recorder.recordRefresh(request)
            return Self.refreshSuccess(
                for: request,
                wsToken: "ws-token-\(recorder.refreshCount)",
                activeWalletPublicId: hint
            )
        }
    }

    override func tearDown() {
        authService = nil
        appState = nil
        recorder = nil
        MockURLProtocol.requestHandler = nil
        super.tearDown()
    }

    /// The order seen in the field: the socket asks for `auth_required`
    /// first, and the picker scopes once its wallet list has loaded.
    func testLoginThenHandshakeThenWalletScopeRefreshesOnce() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        XCTAssertTrue(authService.isAuthenticated)

        let socket = FakeWebSocketTask()
        let manager = makeManager(socket: socket)
        manager.connect()
        manager.handleRawMessage(Self.frame("auth_required"))
        await waitUntil { !Self.sentTokens(socket).isEmpty }
        let scoped = await appState.scopeAutomatically(to: Self.walletId, using: authService)

        XCTAssertTrue(scoped)
        XCTAssertEqual(Self.sentTokens(socket), ["ws-token-1"])
        XCTAssertEqual(recorder.refreshCount, 1, "Login plus the first handshake must rotate the session once.")
        XCTAssertEqual(recorder.walletHints, [Self.walletId])
        XCTAssertEqual(authService.currentUser?.activeWalletPublicId, Self.walletId)
        XCTAssertEqual(appState.committedWalletPublicId, Self.walletId)
        manager.disconnect()
    }

    /// The other order: the picker scope starts first. Whether its
    /// refresh is still in flight or already done when the socket asks
    /// for a token, the handshake gets that rotation's token.
    func testWalletScopeStartedBeforeHandshakeRefreshesOnce() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")

        let state = appState!
        let auth = authService!
        let recorder = recorder!
        let scope = Task { @MainActor in await state.scopeAutomatically(to: Self.walletId, using: auth) }
        await waitUntil { recorder.refreshCount == 1 }
        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())
        let scoped = await scope.value

        XCTAssertTrue(scoped)
        XCTAssertEqual(handshake.tokenValue, "ws-token-1")
        XCTAssertEqual(recorder.refreshCount, 1)
        XCTAssertEqual(recorder.walletHints, [Self.walletId])
    }

    /// The rotation itself keeps the token, not the caller that waits for
    /// it (#300). A cancelled caller never gets the result, so this fails
    /// whenever keeping the token depends on the caller resuming first.
    func testWalletScopeTokenIsKeptWithoutItsCaller() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        let auth = authService!
        let recorder = recorder!
        let gate = HeldRequestGate()
        MockURLProtocol.requestHandler = { request in
            let hint = recorder.recordRefresh(request)
            let count = recorder.refreshCount
            if count == 1 {
                gate.holdUntilOpen()
            }
            return Self.refreshSuccess(
                for: request,
                wsToken: "ws-token-\(count)",
                activeWalletPublicId: hint ?? Self.walletId
            )
        }
        let scope = Task { @MainActor in await auth.selectActiveWallet(Self.walletId) }
        await waitUntil { gate.hasArrived }
        scope.cancel()
        gate.open()
        let scoped = await scope.value

        let first = await auth.handshakeWsToken(pinnedTo: auth.sessionPin())
        let second = await auth.handshakeWsToken(pinnedTo: auth.sessionPin())

        XCTAssertFalse(scoped, "A cancelled caller reports no result.")
        XCTAssertEqual(first.tokenValue, "ws-token-1")
        XCTAssertEqual(second.tokenValue, "ws-token-2", "The kept token is used once.")
        XCTAssertEqual(recorder.walletHints, [Self.walletId, nil])
    }

    /// A scope that completed before the socket connected leaves its
    /// token for the first handshake, which spends it once; the next
    /// handshake rotates again.
    func testCompletedWalletScopeTokenIsUsedOnceByTheFirstHandshake() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        let scoped = await appState.scopeAutomatically(to: Self.walletId, using: authService)

        let first = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())
        let second = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertTrue(scoped)
        XCTAssertEqual(first.tokenValue, "ws-token-1")
        XCTAssertEqual(second.tokenValue, "ws-token-2")
        XCTAssertEqual(recorder.walletHints, [Self.walletId, nil])
    }

    /// After the first handshake a wallet switch keeps nothing, so a
    /// reconnect never reuses a token that was minted for a scope.
    func testWalletScopeAfterFirstHandshakeKeepsNoToken() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        _ = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())
        let switched = await authService.selectActiveWallet("w-other")

        let reconnect = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertTrue(switched)
        XCTAssertEqual(reconnect.tokenValue, "ws-token-3")
        XCTAssertEqual(recorder.walletHints, [Self.walletId, "w-other", nil])
    }

    /// A scope that completes for a session that was signed out in the
    /// meantime keeps nothing for the next login's handshake.
    func testLogoutClearsTheFirstHandshakeSlot() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        let pin = authService.sessionPin()
        await authService.logout()

        let handshake = await authService.handshakeWsToken(pinnedTo: pin)

        XCTAssertEqual(handshake, .superseded)
        XCTAssertEqual(recorder.refreshCount, 0)
    }

    /// Without a persisted selection there is nothing to scope to yet,
    /// so the handshake refresh carries no hint.
    func testHandshakeWithoutPersistedSelectionSendsNoHint() async {
        appState.selectedWalletPublicId = nil
        await authService.login(username: "bob", password: "secret")

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "ws-token-1")
        XCTAssertEqual(recorder.walletHints, [nil])
        XCTAssertNil(authService.currentUser?.activeWalletPublicId)
    }

    /// A wallet the backend already rejected in this session is never
    /// sent as a hint, and a handshake never turns that into a rejection
    /// that would sign the user out.
    func testHandshakeNeverSendsARejectedWalletAsHint() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        appState.evictWallet(Self.walletId)
        appState.selectedWalletPublicId = Self.walletId

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "ws-token-1")
        XCTAssertEqual(recorder.walletHints, [nil])
    }

    /// Once the session carries a wallet scope, a reconnect handshake
    /// keeps it and sends no hint.
    func testHandshakeOfScopedSessionSendsNoHint() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        _ = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        let reconnect = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(reconnect.tokenValue, "ws-token-2")
        XCTAssertEqual(recorder.walletHints, [Self.walletId, nil])
    }

    /// A stale persisted wallet goes through the same wallet-not-found
    /// recovery as the cold-start restore: the selection is cleared and
    /// the handshake still gets a token, without a logout.
    func testHandshakeWithStaleHintRecoversWithoutHint() async {
        appState.selectedWalletPublicId = "w-gone"
        await authService.login(username: "bob", password: "secret")
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            let hint = recorder.recordRefresh(request)
            if hint != nil {
                return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
            }
            return Self.refreshSuccess(for: request, wsToken: "recovered", activeWalletPublicId: nil)
        }

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "recovered")
        XCTAssertEqual(recorder.walletHints, ["w-gone", nil])
        XCTAssertNil(appState.selectedWalletPublicId)
        XCTAssertTrue(authService.isAuthenticated)
    }

    /// The picker scopes a stale saved wallet first and its 404
    /// recovery is still in flight when the socket asks for a token. The
    /// handshake joins that rotation and gets the token the hintless
    /// retry recovered: no logout and no third refresh.
    func testHandshakeJoiningPickerWalletRecoveryUsesRecoveredToken() async {
        let gate = HeldRequestGate()
        await loginWithStaleWalletRecovery(gate: gate) { request in
            Self.refreshSuccess(for: request, wsToken: "recovered", activeWalletPublicId: nil)
        }
        let state = appState!
        let auth = authService!
        let scope = Task { @MainActor in await state.scopeAutomatically(to: "w-gone", using: auth) }
        await waitUntil { gate.hasArrived }
        let socket = FakeWebSocketTask()
        let manager = makeManager(socket: socket)
        manager.connect()
        manager.handleRawMessage(Self.frame("auth_required"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        gate.open()
        let scoped = await scope.value
        await waitUntil { !Self.sentTokens(socket).isEmpty }

        XCTAssertFalse(scoped, "The recovered session does not carry the rejected wallet.")
        XCTAssertEqual(Self.sentTokens(socket), ["recovered"])
        XCTAssertEqual(recorder.walletHints, ["w-gone", nil], "The joined handshake must not refresh a third time.")
        XCTAssertNil(appState.selectedWalletPublicId)
        XCTAssertTrue(authService.isAuthenticated, "A recovered session must not be logged out.")
        if case .authFailed = manager.connectionState {
            XCTFail("The handshake must not end in authFailed.")
        }
        manager.disconnect()
    }

    /// The same join when the hintless retry fails transiently: the
    /// handshake reports ``WsTokenRefresh/unavailable`` (a reconnect),
    /// never a rejection that would log out.
    func testHandshakeJoiningPickerWalletRecoveryKeepsTransientFailure() async {
        let handshake = await joinPickerWalletRecovery { _ in
            MockURLProtocol.errorResponse(statusCode: 503, message: "unavailable")
        }

        XCTAssertEqual(handshake, .unavailable)
        XCTAssertEqual(recorder.walletHints, ["w-gone", nil])
        XCTAssertTrue(authService.isAuthenticated)
    }

    /// A genuine refusal of the hintless retry is still a rejection.
    func testHandshakeJoiningPickerWalletRecoveryKeepsGenuineRejection() async {
        let handshake = await joinPickerWalletRecovery { _ in
            MockURLProtocol.errorResponse(statusCode: 401, message: "Refresh token revoked")
        }

        XCTAssertEqual(handshake, .rejected)
        XCTAssertEqual(recorder.walletHints, ["w-gone", nil])
    }

    /// A token a wallet scope kept for the first handshake is not used
    /// once it fails ``HandshakeTokenLifetime``.
    func testExpiredPickerTokenIsNotUsedForTheFirstHandshake() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            let hint = recorder.recordRefresh(request)
            return Self.refreshSuccess(
                for: request,
                wsToken: "ws-token-\(recorder.refreshCount)",
                activeWalletPublicId: hint ?? Self.walletId,
                expiresAt: Date(timeIntervalSinceNow: recorder.refreshCount == 1 ? 5 : 900)
            )
        }
        _ = await appState.scopeAutomatically(to: Self.walletId, using: authService)

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "ws-token-2")
        XCTAssertEqual(recorder.refreshCount, 2)
    }

    /// Changing the backend on the login screen drops a kept token.
    func testInvalidatePendingRestoreClearsTheKeptToken() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        _ = await appState.scopeAutomatically(to: Self.walletId, using: authService)
        authService.invalidatePendingRestore()

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "ws-token-2")
        XCTAssertEqual(recorder.refreshCount, 2)
    }

    /// A token kept for one login's first handshake is never seen by the
    /// next login's handshake.
    func testNewLoginNeverSeesThePreviousSessionsKeptToken() async {
        appState.selectedWalletPublicId = Self.walletId
        await authService.login(username: "bob", password: "secret")
        _ = await appState.scopeAutomatically(to: Self.walletId, using: authService)
        await authService.logout()
        await authService.login(username: "bob", password: "secret")

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "ws-token-2")
        XCTAssertEqual(recorder.walletHints, [Self.walletId, Self.walletId])
    }

    /// Log in with the stale saved wallet `w-gone`. Its hinted refresh is
    /// held at ``gate`` and then refused with 404 "wallet not found"; the
    /// hintless retry is answered by ``retry``.
    private func loginWithStaleWalletRecovery(
        gate: HeldRequestGate,
        retry: @escaping @Sendable (URLRequest) -> (HTTPURLResponse, Data?)
    ) async {
        appState.selectedWalletPublicId = "w-gone"
        await authService.login(username: "bob", password: "secret")
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                return (Self.jsonResponse(for: request), nil)
            }
            guard recorder.recordRefresh(request) != nil else {
                return retry(request)
            }
            gate.holdUntilOpen()
            return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
        }
    }

    /// Run the picker's scope of the stale wallet and join it with the
    /// first handshake while the 404 recovery is in flight.
    private func joinPickerWalletRecovery(
        retry: @escaping @Sendable (URLRequest) -> (HTTPURLResponse, Data?)
    ) async -> WsTokenRefresh {
        let gate = HeldRequestGate()
        await loginWithStaleWalletRecovery(gate: gate, retry: retry)
        let state = appState!
        let auth = authService!
        let scope = Task { @MainActor in await state.scopeAutomatically(to: "w-gone", using: auth) }
        await waitUntil { gate.hasArrived }
        let handshake = Task { @MainActor in await auth.handshakeWsToken(pinnedTo: auth.sessionPin()) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        gate.open()
        _ = await scope.value
        return await handshake.value
    }

    private func makeManager(socket: FakeWebSocketTask) -> WebSocketManager {
        WebSocketManager(
            authService: authService,
            taskFactory: FakeWebSocketTaskFactory(tasks: [socket]),
            sleeper: FakeSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, _ in }
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<2000 where !condition() {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private static func frame(_ type: String) -> URLSessionWebSocketTask.Message {
        let data = try! JSONSerialization.data(withJSONObject: ["type": type])
        return .string(String(data: data, encoding: .utf8)!)
    }

    private static func sentTokens(_ socket: FakeWebSocketTask) -> [String] {
        socket.sentMessages.compactMap { message in
            guard case .string(let text) = message,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  object["type"] as? String == "authenticate" else {
                return nil
            }
            return object["ws_token"] as? String
        }
    }

    nonisolated private static func loginSuccess(for request: URLRequest) -> (HTTPURLResponse, Data?) {
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002670",
            "timestamp": "2026-12-06T10:00:00Z",
            "session_id": "session-login",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000002671",
                "timestamp": "2026-12-06T10:00:00Z",
                "session_id": "session-login",
                "message": "Login successful",
                "expires_in": 900,
                "user": user(activeWalletPublicId: nil)
            ]
        ]
        return (jsonResponse(for: request), try? JSONSerialization.data(withJSONObject: json))
    }

    nonisolated private static func refreshSuccess(
        for request: URLRequest,
        wsToken: String,
        activeWalletPublicId: String?,
        expiresAt: Date = Date(timeIntervalSinceNow: 900)
    ) -> (HTTPURLResponse, Data?) {
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002672",
            "timestamp": "2026-12-06T10:00:00Z",
            "session_id": "session-login",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000002673",
                "timestamp": "2026-12-06T10:00:00Z",
                "session_id": "session-login",
                "message": "Token refreshed",
                "ws_token": wsToken,
                "ws_token_exp": ISO8601DateFormatter().string(from: expiresAt),
                "csrf_token": "csrf",
                "user": user(activeWalletPublicId: activeWalletPublicId)
            ]
        ]
        return (jsonResponse(for: request), try? JSONSerialization.data(withJSONObject: json))
    }

    nonisolated private static func user(activeWalletPublicId: String?) -> [String: Any] {
        var user: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002674",
            "timestamp": "2026-12-06T10:00:00Z",
            "session_id": "session-login",
            "username": "bob",
            "role": "viewer",
            "is_active": true,
            "created_at": "2025-01-01T00:00:00Z"
        ]
        if let activeWalletPublicId {
            user["active_wallet_public_id"] = activeWalletPublicId
        }
        return user
    }

    nonisolated private static func jsonResponse(for request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        )!
    }
}

/// Thread-safe record of the ``/auth/refresh`` requests the URLProtocol
/// handler saw, which runs off the main actor.
private final class LoginRefreshRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var hints: [String?] = []

    /// Record one refresh request and return the wallet hint it carried.
    func recordRefresh(_ request: URLRequest) -> String? {
        let hint = Self.walletHint(of: request)
        lock.withLock { hints.append(hint) }
        return hint
    }

    var refreshCount: Int {
        lock.withLock { hints.count }
    }

    /// The ``active_wallet_public_id`` hint of each refresh, or `nil`
    /// for a hintless one.
    var walletHints: [String?] {
        lock.withLock { hints }
    }

    private static func walletHint(of request: URLRequest) -> String? {
        guard let body = body(of: request),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let payload = json["payload"] as? [String: Any] else {
            return nil
        }
        return payload["active_wallet_public_id"] as? String
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// Holds one request on the URLProtocol thread until the test opens the
/// gate, so a handshake can join the refresh while it is in flight.
private final class HeldRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var arrived = false

    var hasArrived: Bool {
        lock.withLock { arrived }
    }

    func holdUntilOpen() {
        lock.withLock { arrived = true }
        gate.wait()
    }

    func open() {
        gate.signal()
    }
}
