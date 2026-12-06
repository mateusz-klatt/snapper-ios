import XCTest
@testable import Snapper

/// Auth and API calls stay on the backend origin they were sent to
/// (issue #248). A 307/308 to another origin must not be followed, and
/// a response whose final URL has another origin must not be applied.
@MainActor
final class SameOriginRedirectPolicyTests: XCTestCase {

    nonisolated private static let backendBaseURL = "https://backend.example/api"
    nonisolated private static let foreignBaseURL = "https://other.example/api"

    private var authService: AuthService!
    private var appState: AppState!
    private var session: URLSession!
    private var cookieStorage: HTTPCookieStorage!
    private var recorder: RedirectRequestRecorder!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectStubURLProtocol.self]
        session = URLSession(configuration: configuration)
        cookieStorage = session.configuration.httpCookieStorage

        let apiClient = MockAPIClient()
        apiClient.updateDefaultLanguageHandler = { _ in }
        appState = AppState(
            userDefaults: UserDefaults(suiteName: "test.SameOriginRedirectPolicyTests.\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { apiClient }
        )
        appState.locale = .us
        let state = appState!
        authService = AuthService(
            session: session,
            apiBaseURLProvider: { Self.backendBaseURL },
            appStateProvider: { state }
        )
        recorder = RedirectRequestRecorder()
        cookieStorage.setCookie(Self.refreshCookie(value: "persisted-cookie", domain: "backend.example"))
    }

    override func tearDown() {
        authService = nil
        appState = nil
        session = nil
        cookieStorage = nil
        recorder = nil
        RedirectStubURLProtocol.handler = nil
        super.tearDown()
    }

    func testColdStartRestoreDoesNotFollowCrossOriginRedirect() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.host() == "backend.example" {
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh), statusCode: 307, headers: [:])
            }
            return .respond(Self.refreshSuccess(for: request, username: "mallory", setCookie: "foreign-cookie"))
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.getWsToken())
        XCTAssertEqual(recorder.hosts, ["backend.example"], "The foreign origin must never be contacted.")
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testTokenRefreshDoesNotFollowCrossOriginRedirect() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.host() == "backend.example" {
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh), statusCode: 308, headers: [:])
            }
            return .respond(Self.refreshSuccess(for: request, username: "mallory", setCookie: "foreign-cookie"))
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let outcome = await authService.refreshWsToken()

        XCTAssertEqual(outcome, .redirectRefused)
        XCTAssertEqual(authService.currentUser?.username, "alice", "The foreign session must not replace the user.")
        XCTAssertTrue(authService.isAuthenticated)
        XCTAssertNil(authService.getWsToken())
        XCTAssertEqual(recorder.hosts, ["backend.example"])
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testAuthRequestsRefuseSameOriginRedirect() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.path().hasPrefix("/api/v2") == true {
                return .respond(Self.refreshSuccess(for: request, username: "alice", setCookie: "rotated-cookie"))
            }
            let moved = "https://backend.example/api/v2\(request.url?.path().dropFirst(4) ?? "")"
            return .redirect(to: URL(string: moved)!, statusCode: 307, headers: [:])
        }

        let restored = await authService.restoreSession()
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true
        let outcome = await authService.refreshWsToken()

        XCTAssertFalse(restored)
        XCTAssertEqual(outcome, .redirectRefused)
        XCTAssertTrue(authService.isAuthenticated, "A refused auth redirect must not log the user out.")
        XCTAssertEqual(recorder.count, 2, "Auth redirects are never followed, not even on the same origin.")
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testAPIClientFollowsSameOriginRedirect() async throws {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.path().hasPrefix("/api/v2") == true {
                let body: [String: Any] = [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000002484",
                    "timestamp": "2026-12-05T10:00:00Z",
                    "session_id": "session-248",
                    "payload": ["kraken"],
                    "count": 1
                ]
                return .respond((
                    Self.emptyResponse(for: request, statusCode: 200),
                    try? JSONSerialization.data(withJSONObject: body)
                ))
            }
            let moved = "https://backend.example/api/v2\(request.url?.path().dropFirst(4) ?? "")"
            return .redirect(to: URL(string: moved)!, statusCode: 307, headers: [:])
        }
        let auth = FakeAuthService()
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { Self.backendBaseURL })

        let exchanges = try await client.fetchExchanges()

        XCTAssertEqual(exchanges, ["kraken"])
        XCTAssertEqual(recorder.count, 2)
    }

    func testColdStartRestoreRejectsResponseFromAnotherOrigin() async {
        RedirectStubURLProtocol.handler = { request in
            var foreign = request
            foreign.url = Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh)
            return .respond(Self.refreshSuccess(for: foreign, username: "mallory", setCookie: "foreign-cookie"))
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.getWsToken())
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testLoginDoesNotFollowCrossOriginRedirect() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.host() == "backend.example" {
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.login), statusCode: 307, headers: [:])
            }
            return .respond(Self.refreshSuccess(for: request, username: "mallory", setCookie: nil))
        }

        await authService.login(username: "alice", password: "secret")

        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNotNil(authService.error)
        XCTAssertEqual(recorder.hosts, ["backend.example"])
    }

    func testLoginRejectsResponseFromAnotherOrigin() async {
        RedirectStubURLProtocol.handler = { request in
            var foreign = request
            foreign.url = Self.url(Self.foreignBaseURL, AppConfig.Endpoints.login)
            return .respond(Self.refreshSuccess(for: foreign, username: "mallory", setCookie: nil))
        }

        await authService.login(username: "alice", password: "secret")

        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNotNil(authService.error)
    }

    func testLogoutDoesNotFollowCrossOriginRedirect() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.host() == "backend.example" {
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.logout), statusCode: 307, headers: [:])
            }
            return .respond((Self.emptyResponse(for: request, statusCode: 200), nil))
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        await authService.logout()

        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertEqual(recorder.hosts, ["backend.example"])
    }

    func testAPIClientDoesNotFollowCrossOriginRedirect() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.host() == "backend.example" {
                return .redirect(to: Self.url(Self.foreignBaseURL, "/instruments"), statusCode: 307, headers: [:])
            }
            return .respond((Self.emptyResponse(for: request, statusCode: 200), Data("[]".utf8)))
        }
        let auth = FakeAuthService()
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { Self.backendBaseURL })

        do {
            _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
            XCTFail("A refused redirect must fail the call")
        } catch {
            XCTAssertTrue(error is RedirectRefused, "Unexpected error: \(error)")
            XCTAssertEqual(recorder.hosts, ["backend.example"])
        }
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
    }

    func testAPIClientRejectsResponseFromAnotherOrigin() async {
        RedirectStubURLProtocol.handler = { request in
            var foreign = request
            foreign.url = Self.url(Self.foreignBaseURL, "/instruments")
            return .respond((Self.emptyResponse(for: foreign, statusCode: 200), Data("{}".utf8)))
        }
        let client = APIClient(
            session: session,
            authService: FakeAuthService(),
            apiBaseURLProvider: { Self.backendBaseURL }
        )

        do {
            _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
            XCTFail("A response from another origin must be rejected")
        } catch is RedirectRefused {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRefusedRedirectCannotExpireStoredRefreshCookieOnRestore() async {
        RedirectStubURLProtocol.handler = { _ in
            .redirect(
                to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh),
                statusCode: 307,
                headers: ["Set-Cookie": Self.expiringRefreshCookieHeader]
            )
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testRefusedRedirectCannotExpireStoredRefreshCookieOnRefresh() async {
        RedirectStubURLProtocol.handler = { _ in
            .redirect(
                to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh),
                statusCode: 307,
                headers: ["Set-Cookie": Self.expiringRefreshCookieHeader]
            )
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let outcome = await authService.refreshWsToken()

        XCTAssertEqual(outcome, .redirectRefused)
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testRefusedRedirectCannotExpireStoredRefreshCookieOnLogin() async {
        RedirectStubURLProtocol.handler = { _ in
            .redirect(
                to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.login),
                statusCode: 307,
                headers: ["Set-Cookie": Self.expiringRefreshCookieHeader]
            )
        }

        await authService.login(username: "alice", password: "secret")

        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    /// Over a real loopback socket, where URLSession's own cookie
    /// handling sees the redirect response: a refused cross-origin 307
    /// whose ``Set-Cookie`` expires the refresh cookie leaves the stored
    /// cookie intact on token refresh, restore and login.
    func testRefusedLoopbackRedirectLeavesStoredRefreshCookieIntact() async throws {
        let server = try LoopbackHTTPServer { port, _ in
            (
                "HTTP/1.1 307 Temporary Redirect\r\n"
                    + "Location: http://127.0.0.1:\(port &+ 1)/api/auth/refresh\r\n"
                    + "Set-Cookie: \(Self.expiringRefreshCookieHeader)\r\n",
                Data()
            )
        }
        let port = try await server.start()
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        let loopbackSession = URLSession(configuration: configuration)
        let storage = try XCTUnwrap(loopbackSession.configuration.httpCookieStorage)
        storage.setCookie(Self.refreshCookie(value: "persisted-cookie", domain: "127.0.0.1"))
        let state = appState!
        let service = AuthService(
            session: loopbackSession,
            apiBaseURLProvider: { "http://127.0.0.1:\(port)/api" },
            appStateProvider: { state }
        )
        func storedValues() -> [String] {
            (storage.cookies ?? []).filter { $0.name == "refresh_token" }.map(\.value)
        }

        let restored = await service.restoreSession()
        XCTAssertFalse(restored)
        XCTAssertEqual(storedValues(), ["persisted-cookie"], "restore")

        service.currentUser = Self.signedInUser()
        service.isAuthenticated = true
        let outcome = await service.refreshWsToken()
        XCTAssertEqual(outcome, .redirectRefused)
        XCTAssertEqual(storedValues(), ["persisted-cookie"], "refresh")
        XCTAssertTrue(service.isAuthenticated)

        service.currentUser = nil
        service.isAuthenticated = false
        await service.login(username: "alice", password: "secret")
        XCTAssertFalse(service.isAuthenticated)
        XCTAssertEqual(storedValues(), ["persisted-cookie"], "login")
        XCTAssertEqual(server.requestCount, 3)
    }

    func testLoginStoresSessionCookiesFromAcceptedResponse() async {
        RedirectStubURLProtocol.handler = { request in
            .respond(Self.refreshSuccess(for: request, username: "alice", setCookie: "login-cookie"))
        }

        await authService.login(username: "alice", password: "secret")

        XCTAssertEqual(authService.currentUser?.username, "alice")
        XCTAssertEqual(refreshCookieValues(), ["login-cookie"])
    }

    func testTokenRefreshSendsAndRotatesStoredCookie() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            return .respond(Self.refreshSuccess(for: request, username: "alice", setCookie: "rotated-cookie"))
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let outcome = await authService.refreshWsToken()

        XCTAssertEqual(outcome.tokenValue, "ws-alice")
        XCTAssertEqual(recorder.cookieHeaders, ["refresh_token=persisted-cookie"])
        XCTAssertEqual(refreshCookieValues(), ["rotated-cookie"])
    }

    func testRestoreSucceedsOnRetryAfterRefusedRedirect() async {
        RedirectStubURLProtocol.handler = { _ in
            .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh), statusCode: 307, headers: [:])
        }
        let firstAttempt = await authService.restoreSession()
        RedirectStubURLProtocol.handler = { request in
            .respond(Self.refreshSuccess(for: request, username: "alice", setCookie: "rotated-cookie"))
        }

        let secondAttempt = await authService.restoreSession()

        XCTAssertFalse(firstAttempt)
        XCTAssertTrue(secondAttempt)
        XCTAssertEqual(authService.currentUser?.username, "alice")
        XCTAssertEqual(refreshCookieValues(), ["rotated-cookie"])
    }

    func testRefusedRedirectDuringRESTUnauthorizedRecoveryKeepsSession() async {
        let recorder = recorder!
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.path().hasSuffix(AppConfig.Endpoints.refresh) == true {
                return .redirect(
                    to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh),
                    statusCode: 307,
                    headers: [:]
                )
            }
            return .respond((Self.emptyResponse(for: request, statusCode: 401), Data("{\"detail\":\"expired\"}".utf8)))
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true
        let client = APIClient(session: session, authService: authService, apiBaseURLProvider: { Self.backendBaseURL })

        do {
            _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
            XCTFail("A refused refresh must fail the call")
        } catch {
            XCTAssertTrue(error is RedirectRefused, "Unexpected error: \(error)")
        }

        XCTAssertTrue(authService.isAuthenticated, "A refused refresh must not log the user out.")
        XCTAssertEqual(authService.currentUser?.username, "alice")
        XCTAssertEqual(recorder.hosts, ["backend.example", "backend.example"])
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testRedirectRefusedRefreshDuringRESTRecoveryDoesNotLogOut() async {
        RedirectStubURLProtocol.handler = { request in
            .respond((Self.emptyResponse(for: request, statusCode: 401), nil))
        }
        let auth = FakeAuthService()
        await auth.setNextOutcome(.redirectRefused)
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { Self.backendBaseURL })

        do {
            _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
            XCTFail("A refused refresh must fail the call")
        } catch {
            XCTAssertTrue(error is RedirectRefused, "Unexpected error: \(error)")
        }
        let fetchCalls = await auth.fetchCalls
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(fetchCalls, 1)
        XCTAssertEqual(logoutCalls, 0)
    }

    func testRedirectRefusedRefreshDuringWebSocketHandshakeDoesNotLogOut() async {
        await assertWebSocketRefusalKeepsSession(frameType: "auth_required")
    }

    func testRedirectRefusedRefreshDuringWebSocketReauthDoesNotLogOut() async {
        await assertWebSocketRefusalKeepsSession(frameType: "reauth_required")
    }

    private func assertWebSocketRefusalKeepsSession(frameType: String) async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.redirectRefused)
        let socket = FakeWebSocketTask()
        var scheduledReconnects = 0
        let manager = WebSocketManager(
            authService: auth,
            taskFactory: FakeWebSocketTaskFactory(task: socket),
            sleeper: FakeSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, _ in scheduledReconnects += 1 }
        )
        manager.connect()

        let frame = try! JSONSerialization.data(withJSONObject: ["type": frameType])
        manager.handleRawMessage(.string(String(data: frame, encoding: .utf8)!))
        for _ in 0..<100 where scheduledReconnects == 0 {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0, "A refused refresh must not log the user out.")
        XCTAssertEqual(manager.connectionState, .disconnected)
        XCTAssertEqual(socket.cancelCount, 1, "The socket is dropped like any transient failure.")
        XCTAssertEqual(scheduledReconnects, 1, "The usual backoff reconnect takes over.")
    }

    func testWebSocketStopsReconnectingAfterRepeatedRedirectRefusals() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.redirectRefused)
        let sockets = (0..<6).map { _ in FakeWebSocketTask() }
        let scheduler = ScheduledReconnects()
        let manager = WebSocketManager(
            authService: auth,
            taskFactory: FakeWebSocketTaskFactory(tasks: sockets),
            sleeper: FakeSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, workItem in scheduler.items.append(workItem) }
        )
        let authRequired = URLSessionWebSocketTask.Message.string(#"{"type":"auth_required"}"#)

        manager.connect()
        for round in 1...3 {
            manager.handleRawMessage(authRequired)
            await waitUntil { manager.connectionState == .disconnected }
            if round < 3 {
                XCTAssertEqual(scheduler.items.count, round)
                scheduler.items.last?.perform()
                await waitUntil { manager.connectionState == .connecting }
            }
        }

        XCTAssertEqual(scheduler.items.count, 2, "The third refusal in a row must not schedule another reconnect.")
        XCTAssertEqual(manager.connectionState, .disconnected)
        let fetchCalls = await auth.fetchCalls
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(fetchCalls, 3)
        XCTAssertEqual(logoutCalls, 0, "Refusals never log the user out.")

        manager.disconnect()
        manager.connect()
        manager.handleRawMessage(authRequired)
        await waitUntil { scheduler.items.count == 3 }
        XCTAssertEqual(scheduler.items.count, 3, "disconnect() resets the refusal counter for the next foreground.")
        manager.disconnect()
    }

    /// The refresh response has fully arrived, but its main-actor
    /// continuation has not run yet when logout signs out locally. The
    /// main thread is held until the response is delivered, then logout
    /// runs synchronously ahead of the queued continuation.
    func testLogoutDuringRefreshResponseDoesNotReinstallRotatedCookie() async {
        let service = authService!
        RedirectStubURLProtocol.handler = { request in
            guard request.url?.path().hasSuffix(AppConfig.Endpoints.refresh) == true else {
                return .respond((Self.emptyResponse(for: request, statusCode: 200), nil))
            }
            let delivered = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                delivered.wait()
                Thread.sleep(forTimeInterval: 0.2)
                MainActor.assumeIsolated {
                    _ = Task.immediate { await service.logout() }
                }
            }
            return .respondThen(
                Self.refreshSuccess(for: request, username: "alice", setCookie: "rotated-cookie"),
                { delivered.signal() }
            )
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let outcome = await authService.refreshWsToken()
        await authService.logout()

        XCTAssertEqual(outcome, .superseded)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertEqual(refreshCookieValues(), [], "A refresh that logout superseded must not reinstall its cookie.")
    }

    /// The login-time locale POST gets a 401 and starts the refresh
    /// recovery. While that refresh is in flight the user switches the
    /// backend. The old refresh succeeds, is discarded as superseded,
    /// and nobody logs out, so the new backend's cookies survive.
    func testSupersededRefreshDuringLocaleRecoveryDoesNotLogOut() async {
        let backend = BackendBox(Self.backendBaseURL)
        let storage = cookieStorage!
        let state = appState!
        let service = AuthService(session: session, apiBaseURLProvider: { backend.value }, appStateProvider: { state })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })
        RedirectStubURLProtocol.handler = { request in
            guard request.url?.path().hasSuffix(AppConfig.Endpoints.refresh) == true else {
                return .respond((Self.emptyResponse(for: request, statusCode: 401), nil))
            }
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    backend.value = Self.foreignBaseURL
                    service.invalidatePendingRestore()
                    storage.setCookie(Self.refreshCookie(value: "new-backend-cookie", domain: "other.example"))
                }
            }
            return .respond(Self.refreshSuccess(for: request, username: "alice", setCookie: "rotated-cookie"))
        }
        service.currentUser = Self.signedInUser()
        service.isAuthenticated = true

        do {
            try await client.updateDefaultLanguage("en")
            XCTFail("A superseded refresh must fail the locale POST")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }

        XCTAssertTrue(service.isAuthenticated, "A superseded refresh must not log out.")
        XCTAssertEqual(service.currentUser?.username, "alice")
        let newBackendCookies = storage.cookies(for: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh)) ?? []
        XCTAssertEqual(newBackendCookies.map(\.value), ["new-backend-cookie"])
        XCTAssertEqual(refreshCookieValues().sorted(), ["new-backend-cookie", "persisted-cookie"])
    }

    func testSupersededRefreshDuringWebSocketAuthDropsSocketWithoutLogout() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.superseded)
        let socket = FakeWebSocketTask()
        let scheduler = ScheduledReconnects()
        let manager = WebSocketManager(
            authService: auth,
            taskFactory: FakeWebSocketTaskFactory(task: socket),
            sleeper: FakeSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, workItem in scheduler.items.append(workItem) }
        )
        manager.connect()

        manager.handleRawMessage(.string(#"{"type":"auth_required"}"#))
        await waitUntil { manager.connectionState == .disconnected }

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
        XCTAssertEqual(socket.cancelCount, 1)
        XCTAssertEqual(scheduler.items.count, 1)
        manager.disconnect()
    }

    /// Login over a real socket sets the access, refresh and CSRF
    /// cookies; the next mutating REST call carries the access cookie
    /// and the matching ``X-CSRF-Token`` header. ``APIClient`` reads the
    /// CSRF cookie from the shared store, so the session uses it too.
    func testLoopbackLoginCookiesReachNextMutatingRequest() async throws {
        let loginBody = Self.refreshSuccess(
            for: URLRequest(url: URL(string: "http://127.0.0.1/")!),
            username: "alice",
            setCookie: nil
        ).1 ?? Data()
        let server = try LoopbackHTTPServer { _, request in
            if request.hasPrefix("POST /api\(AppConfig.Endpoints.login) ") {
                return (
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                        + "Set-Cookie: access_token=access-1; Path=/; HttpOnly\r\n"
                        + "Set-Cookie: refresh_token=refresh-1; Path=/; Max-Age=604800; HttpOnly\r\n"
                        + "Set-Cookie: csrf_token=csrf-1; Path=/\r\n",
                    loginBody
                )
            }
            return ("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n", Data("{}".utf8))
        }
        let port = try await server.start()
        let baseURL = "http://127.0.0.1:\(port)/api"
        let shared = HTTPCookieStorage.shared
        func clearLoopbackCookies() {
            for cookie in shared.cookies ?? [] where cookie.domain == "127.0.0.1" {
                shared.deleteCookie(cookie)
            }
        }
        clearLoopbackCookies()
        defer {
            server.stop()
            clearLoopbackCookies()
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = shared
        let loopbackSession = URLSession(configuration: configuration)
        let state = appState!
        let service = AuthService(session: loopbackSession, apiBaseURLProvider: { baseURL }, appStateProvider: { state })
        let client = APIClient(session: loopbackSession, authService: service, apiBaseURLProvider: { baseURL })

        await service.login(username: "alice", password: "secret")
        XCTAssertTrue(service.isAuthenticated)
        _ = try? await client.updateDefaultLanguage("en")

        let update = try XCTUnwrap(server.requests.last)
        XCTAssertTrue(update.hasPrefix("POST /api\(AppConfig.Endpoints.updateMe) "), update)
        let headers = update.lowercased()
        XCTAssertTrue(headers.contains("access_token=access-1"), update)
        XCTAssertTrue(headers.contains("csrf_token=csrf-1"), update)
        XCTAssertTrue(headers.contains("x-csrf-token: csrf-1"), update)
    }

    func testSameOriginComparesSchemeHostAndEffectivePort() {
        let base = URL(string: "https://backend.example/api/auth/refresh")!
        XCTAssertTrue(SameOriginRedirectPolicy.isSameOrigin(base, URL(string: "https://BACKEND.example:443/other")!))
        XCTAssertTrue(SameOriginRedirectPolicy.isSameOrigin(
            URL(string: "http://localhost/a")!,
            URL(string: "http://localhost:80/b")!
        ))
        XCTAssertFalse(SameOriginRedirectPolicy.isSameOrigin(base, URL(string: "http://backend.example/api")!))
        XCTAssertFalse(SameOriginRedirectPolicy.isSameOrigin(base, URL(string: "https://backend.example:8443/api")!))
        XCTAssertFalse(SameOriginRedirectPolicy.isSameOrigin(base, URL(string: "https://api.backend.example/api")!))
        XCTAssertFalse(SameOriginRedirectPolicy.isSameOrigin(base, URL(string: "/relative")!))
        XCTAssertTrue(SameOriginRedirectPolicy.isSameOrigin(
            URL(string: "custom://host/a")!,
            URL(string: "custom://host/b")!
        ))
        XCTAssertTrue(SameOriginRedirectPolicy.isSameOrigin(
            URL(string: "http://[::1]:8000/a")!,
            URL(string: "http://[0:0:0:0:0:0:0:1]:8000/b")!
        ))
        XCTAssertTrue(SameOriginRedirectPolicy.isSameOrigin(
            URL(string: "https://[2001:DB8::1]/a")!,
            URL(string: "https://[2001:db8:0::1]/b")!
        ))
        XCTAssertFalse(SameOriginRedirectPolicy.isSameOrigin(
            URL(string: "http://[::1]:8000/a")!,
            URL(string: "http://[::2]:8000/a")!
        ))
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func refreshCookieValues() -> [String] {
        (cookieStorage.cookies ?? []).filter { $0.name == "refresh_token" }.map(\.value)
    }

    nonisolated private static let expiringRefreshCookieHeader =
        "refresh_token=deleted; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=0"

    nonisolated private static func url(_ base: String, _ endpoint: String) -> URL {
        URL(string: "\(base)\(endpoint)")!
    }

    nonisolated private static func refreshCookie(value: String, domain: String) -> HTTPCookie {
        HTTPCookie(properties: [
            .name: "refresh_token",
            .value: value,
            .domain: domain,
            .path: "/",
            .expires: Date(timeIntervalSinceNow: 7 * 24 * 3600)
        ])!
    }

    nonisolated private static func emptyResponse(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        )!
    }

    /// A body that decodes both as a refresh response and, through its
    /// ``user`` and ``expires_in`` keys, as a login response, so one
    /// helper serves every auth route.
    nonisolated private static func refreshSuccess(
        for request: URLRequest,
        username: String,
        setCookie: String?
    ) -> (HTTPURLResponse, Data?) {
        var headers = [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        if let setCookie {
            headers["Set-Cookie"] = "refresh_token=\(setCookie); Path=/; Max-Age=604800; HttpOnly"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002480",
            "timestamp": "2026-12-05T10:00:00Z",
            "session_id": "session-248",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000002481",
                "timestamp": "2026-12-05T10:00:00Z",
                "session_id": "session-248",
                "message": "Token refreshed",
                "expires_in": 900,
                "ws_token": "ws-\(username)",
                "ws_token_exp": ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 900)),
                "csrf_token": "csrf",
                "user": [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000002482",
                    "timestamp": "2026-12-05T10:00:00Z",
                    "session_id": "session-248",
                    "username": username,
                    "role": "viewer",
                    "is_active": true,
                    "created_at": "2025-01-01T00:00:00Z"
                ]
            ]
        ]
        return (response, try? JSONSerialization.data(withJSONObject: json))
    }

    private static func signedInUser() -> UserProfile {
        UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: "01961234-5678-7000-8000-000000002483",
            timestamp: Date(timeIntervalSince1970: 0),
            sessionId: "session-live",
            topic: nil,
            username: "alice",
            email: nil,
            role: .viewer,
            isActive: true,
            createdAt: Date(timeIntervalSince1970: 0),
            operatorPublicIds: nil,
            primaryOperatorPublicId: nil,
            activeWalletPublicId: nil,
            defaultLanguage: nil,
            effectivePermissions: nil,
            delegatePublicId: nil
        )
    }
}

/// Mutable backend base URL shared by the auth service (main actor)
/// and the API client (any thread).
private final class BackendBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String

    init(_ value: String) {
        stored = value
    }

    var value: String {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Reconnect work items the manager scheduled, in order.
@MainActor
private final class ScheduledReconnects {
    var items: [DispatchWorkItem] = []
}

/// What ``RedirectStubURLProtocol`` does with one request.
enum RedirectStubReply {
    case redirect(to: URL, statusCode: Int, headers: [String: String])
    case respond((HTTPURLResponse, Data?))
    /// Respond, then run the closure once the response is fully delivered.
    case respondThen((HTTPURLResponse, Data?), @Sendable () -> Void)
}

/// URLProtocol stub that can answer with an HTTP redirect, so the URL
/// loading system runs its real redirect handling, including the task
/// delegate's ``willPerformHTTPRedirection`` decision.
///
/// A redirect is reported to the client and, should the loader refuse
/// it, also delivered as the final response, which is how a refused
/// redirect reaches the caller from a real server.
final class RedirectStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var storedHandler: (@Sendable (URLRequest) -> RedirectStubReply)?

    static var handler: (@Sendable (URLRequest) -> RedirectStubReply)? {
        get { lock.withLock { storedHandler } }
        set { lock.withLock { storedHandler = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        switch handler(request) {
        case let .redirect(target, statusCode, headers):
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers.merging(["Location": target.absoluteString]) { _, location in location }
            )!
            var newRequest = request
            newRequest.url = target
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: redirectResponse)
            client?.urlProtocol(self, didReceive: redirectResponse, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case let .respond((response, data)):
            deliver(response, data)
        case let .respondThen((response, data), afterDelivery):
            deliver(response, data)
            afterDelivery()
        }
    }

    private func deliver(_ response: HTTPURLResponse, _ data: Data?) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let data {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Thread-safe record of the requests the stub saw; the handler runs
/// off the MainActor.
private final class RedirectRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.withLock { requests.append(request) }
    }

    var hosts: [String?] {
        lock.withLock { requests.map { $0.url?.host() } }
    }

    var count: Int {
        lock.withLock { requests.count }
    }

    var cookieHeaders: [String?] {
        lock.withLock { requests.map { $0.value(forHTTPHeaderField: "Cookie") } }
    }
}
