import XCTest
@testable import Snapper

/// Cold-start session restore (issue #238).
///
/// Each test builds a brand-new ``AuthService`` with no in-memory user,
/// which is exactly the state after the app process is terminated and
/// relaunched. The persisted ``refresh_token`` cookie is simulated by
/// the mocked ``/auth/refresh`` response.
@MainActor
final class AuthServiceSessionRestoreTests: XCTestCase {

    private var authService: AuthService!
    private var appState: AppState!
    private var recorder: RestoreRequestRecorder!
    private var cookieStorage: HTTPCookieStorage!

    nonisolated private static let walletId = "01961234-5678-7000-8000-000000000238"

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        cookieStorage = session.configuration.httpCookieStorage

        let apiClient = MockAPIClient()
        apiClient.updateDefaultLanguageHandler = { _ in }
        appState = AppState(
            userDefaults: UserDefaults(suiteName: "test.AuthServiceSessionRestoreTests.\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { apiClient }
        )
        appState.locale = .us
        let state = appState!
        authService = AuthService(session: session, appStateProvider: { state })
        recorder = RestoreRequestRecorder()
        cookieStorage.setCookie(Self.makeRefreshCookie("persisted-cookie"))
    }

    override func tearDown() {
        authService = nil
        appState = nil
        recorder = nil
        cookieStorage = nil
        MockURLProtocol.requestHandler = nil
        super.tearDown()
    }

    func testColdStartRestoresSessionFromPersistedRefreshCookie() async throws {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "restored-ws-token")
        }
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)

        let restored = await authService.restoreSession()

        XCTAssertTrue(restored)
        XCTAssertTrue(authService.isAuthenticated)
        XCTAssertNil(authService.error)
        XCTAssertEqual(authService.currentUser?.username, "alice")
        XCTAssertEqual(
            authService.currentUser?.activeWalletPublicId,
            Self.walletId,
            "The wallet scope carried by the refresh session must survive the restart."
        )
        XCTAssertEqual(authService.getWsToken(), "restored-ws-token")
        XCTAssertEqual(recorder.paths, [Self.path(endingWith: AppConfig.Endpoints.refresh)])
        XCTAssertEqual(recorder.methods, ["POST"])
    }

    func testColdStartRestoreRejectedSessionStaysOnLogin() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Refresh token missing")
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.getWsToken())
        XCTAssertNil(
            authService.error,
            "A missing or expired session must not surface as a login error."
        )
        XCTAssertEqual(recorder.count, 1)
    }

    func testColdStartRestoreNetworkFailureStaysOnLogin() async {
        MockURLProtocol.requestHandler = { _ in
            throw MockURLProtocol.networkError()
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.error)
    }

    func testRestoreSessionDoesNothingWhenAlreadyAuthenticated() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "unexpected")
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let restored = await authService.restoreSession()

        XCTAssertTrue(restored)
        XCTAssertEqual(recorder.count, 0, "A live session must not rotate the refresh cookie again.")
        XCTAssertNil(authService.getWsToken())
    }

    func testConcurrentRestoreCallsShareOneRefreshRequest() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            Thread.sleep(forTimeInterval: 0.1)
            return Self.refreshSuccess(for: request, wsToken: "shared-ws-token")
        }

        let first = Task { @MainActor in await self.authService.restoreSession() }
        let second = Task { @MainActor in await self.authService.restoreSession() }
        let results = await [first.value, second.value]

        XCTAssertEqual(results, [true, true])
        XCTAssertEqual(
            recorder.count,
            1,
            "The refresh cookie is one-use; concurrent restores must not redeem it twice."
        )
        XCTAssertTrue(authService.isAuthenticated)
    }

    func testLogoutDuringRestoreDiscardsRestoredSession() async throws {
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 204,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, nil)
            }
            Thread.sleep(forTimeInterval: 0.2)
            return Self.refreshSuccess(for: request, wsToken: "late-ws-token")
        }

        let restore = Task { @MainActor in await self.authService.restoreSession() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await authService.logout()
        let restored = await restore.value

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.getWsToken())
    }

    /// Finding 1: a login that starts while the restore is in flight
    /// owns the session. The late restore response must neither
    /// replace the login's user nor store its rotated refresh cookie.
    func testLateRestoreAfterLoginKeepsLoginSessionAndCookies() async throws {
        let barrier = RequestBarrier()
        useHeldRefreshSession(barrier)
        storeRefreshCookie("persisted-cookie")
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.login) == true {
                return Self.loginSuccess(for: request)
            }
            return Self.refreshSuccess(for: request, wsToken: "late-ws-token", setCookie: "late-restore-cookie")
        }

        let restore = Task { @MainActor in await self.authService.restoreSession() }
        await barrier.waitUntilArrived()
        await authService.login(username: "bob", password: "secret")
        storeRefreshCookie("login-cookie")
        barrier.release()
        let restored = await restore.value

        XCTAssertTrue(restored, "The login that won still leaves the app signed in.")
        XCTAssertEqual(authService.currentUser?.username, "bob")
        XCTAssertNil(authService.getWsToken(), "The late restore must not install its ws_token.")
        XCTAssertEqual(
            refreshCookieValue(),
            "login-cookie",
            "A superseded restore must not overwrite the login's refresh cookie."
        )
    }

    /// Finding 1: a logout during the restore must not let the late
    /// response reinstall a valid refresh cookie.
    func testLateRestoreAfterLogoutDoesNotReinstallCookie() async throws {
        let barrier = RequestBarrier()
        useHeldRefreshSession(barrier)
        storeRefreshCookie("persisted-cookie")
        let storage = cookieStorage!
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                for cookie in storage.cookies ?? [] {
                    storage.deleteCookie(cookie)
                }
                return (Self.emptyResponse(for: request, statusCode: 204), nil)
            }
            return Self.refreshSuccess(for: request, wsToken: "late-ws-token", setCookie: "late-restore-cookie")
        }

        let restore = Task { @MainActor in await self.authService.restoreSession() }
        await barrier.waitUntilArrived()
        await authService.logout()
        barrier.release()
        let restored = await restore.value

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.getWsToken())
        XCTAssertNil(refreshCookieValue(), "A logged-out session must stay logged out across the late response.")
    }

    /// Blocker A: a logout whose request fails offline still deletes
    /// the local auth cookies, so the next launch sends no refresh and
    /// stays signed out.
    func testOfflineLogoutStaysSignedOutAfterRelaunch() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            throw MockURLProtocol.networkError()
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        await authService.logout()

        XCTAssertNil(refreshCookieValue(), "logout must clear the refresh cookie even when the request failed")
        XCTAssertTrue(
            cookieStorage.cookies?.isEmpty ?? true,
            "every cookie for the backend host (refresh, access, csrf) must be gone"
        )

        let state = appState!
        let relaunched = AuthService(session: currentSession(), appStateProvider: { state })
        let requestsBeforeRelaunch = recorder.count
        let restored = await relaunched.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertFalse(relaunched.isAuthenticated)
        XCTAssertEqual(recorder.count, requestsBeforeRelaunch, "the relaunch must not send a refresh")
    }

    /// Round 3, A(a): the sign-out is local before any `await`. While the
    /// server call has not completed (the app could be terminated right
    /// now), the cookies are already gone and a relaunch stays signed
    /// out. The logout request still carries the captured session
    /// cookie so the server can revoke it.
    func testLogoutClearsCookiesBeforeServerCallCompletes() async {
        let barrier = RequestBarrier()
        useHeldRefreshSession(barrier, heldEndpoint: AppConfig.Endpoints.logout)
        storeRefreshCookie("persisted-cookie")
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                return (Self.emptyResponse(for: request, statusCode: 204), nil)
            }
            return Self.refreshSuccess(for: request, wsToken: "revived-ws-token")
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let logout = Task { @MainActor in await self.authService.logout() }
        await barrier.waitUntilArrived()

        XCTAssertNil(refreshCookieValue(), "cookies must be cleared before the server call completes")
        let state = appState!
        let relaunched = AuthService(session: currentSession(), appStateProvider: { state })
        let restored = await relaunched.restoreSession()
        XCTAssertFalse(restored)
        XCTAssertFalse(relaunched.isAuthenticated)
        XCTAssertEqual(recorder.count, 0, "the relaunch must not send a refresh")

        barrier.release()
        await logout.value
        XCTAssertEqual(recorder.paths.count, 1)
        XCTAssertEqual(
            recorder.cookieHeaders,
            ["refresh_token=persisted-cookie"],
            "the logout request still carries the captured session cookie"
        )
        XCTAssertNil(refreshCookieValue())
    }

    /// Round 3, A(b): signing out of `staging.example.test` removes its
    /// own cookies and the `.example.test` domain cookie Foundation
    /// sends to it, but keeps the host-only `example.test` session.
    func testLogoutMatchesHostOnlyCookiesExactly() async throws {
        MockURLProtocol.requestHandler = { _ in throw MockURLProtocol.networkError() }
        let storage = cookieStorage!
        for cookie in storage.cookies ?? [] {
            storage.deleteCookie(cookie)
        }
        let parentSession = try XCTUnwrap(HTTPCookie(properties: [
            .name: "refresh_token", .value: "parent", .domain: "example.test", .path: "/api/auth"
        ]))
        let sharedDomain = try XCTUnwrap(HTTPCookie(properties: [
            .name: "shared", .value: "domain", .domain: ".example.test", .path: "/"
        ]))
        let stagingSession = try XCTUnwrap(HTTPCookie(properties: [
            .name: "refresh_token", .value: "staging", .domain: "staging.example.test", .path: "/api/auth"
        ]))
        [parentSession, sharedDomain, stagingSession].forEach { storage.setCookie($0) }
        let stagingURL = try XCTUnwrap(URL(string: "https://staging.example.test/api/auth/refresh"))
        let sentToStaging = Set((storage.cookies(for: stagingURL) ?? []).map(\.value))
        XCTAssertEqual(sentToStaging, ["domain", "staging"], "premise: what Foundation sends to staging")

        let state = appState!
        let service = AuthService(
            session: currentSession(),
            apiBaseURLProvider: { "https://staging.example.test/api" },
            appStateProvider: { state }
        )
        service.currentUser = Self.signedInUser()
        service.isAuthenticated = true
        await service.logout()

        let remaining = (storage.cookies ?? []).map { "\($0.domain)=\($0.value)" }
        XCTAssertEqual(remaining, ["example.test=parent"])
    }

    func testCookieHostMatching() throws {
        func cookie(_ domain: String) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.name: "c", .value: "v", .domain: domain, .path: "/"]))
        }
        XCTAssertTrue(AuthService.cookie(try cookie("staging.example.test"), appliesTo: "staging.example.test"))
        XCTAssertFalse(AuthService.cookie(try cookie("example.test"), appliesTo: "staging.example.test"))
        XCTAssertTrue(AuthService.cookie(try cookie(".example.test"), appliesTo: "staging.example.test"))
        XCTAssertTrue(AuthService.cookie(try cookie(".example.test"), appliesTo: "example.test"))
        XCTAssertFalse(AuthService.cookie(try cookie(".example.test"), appliesTo: "notexample.test"))
        XCTAssertFalse(AuthService.cookie(try cookie("staging.example.test"), appliesTo: "example.test"))
    }

    /// Cookies of other hosts survive a logout.
    func testLogoutKeepsCookiesOfOtherHosts() async {
        MockURLProtocol.requestHandler = { _ in throw MockURLProtocol.networkError() }
        let foreign = HTTPCookie(properties: [
            .name: "other",
            .value: "keep",
            .domain: "unrelated.example.org",
            .path: "/"
        ])!
        cookieStorage.setCookie(foreign)
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        await authService.logout()

        XCTAssertNil(refreshCookieValue())
        XCTAssertEqual(cookieStorage.cookies?.map(\.name), ["other"])
    }

    /// Without a stored refresh cookie the restore sends nothing.
    func testRestoreWithoutStoredCookieSendsNoRequest() async {
        let recorder = recorder!
        for cookie in cookieStorage.cookies ?? [] {
            cookieStorage.deleteCookie(cookie)
        }
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "unexpected")
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertEqual(recorder.count, 0)
    }

    /// Blocker B: the backend changes while the restore is in flight.
    /// The late success from the previous backend is not applied and
    /// leaves no WebSocket ticket behind.
    func testBackendChangeDuringRestoreDiscardsLateSuccess() async {
        let barrier = RequestBarrier()
        let backend = BackendBox(AppConfig.apiBaseURL)
        useHeldRefreshSession(barrier, baseURLProvider: { backend.value })
        storeRefreshCookie("persisted-cookie")
        MockURLProtocol.requestHandler = { request in
            Self.refreshSuccess(for: request, wsToken: "old-backend-ws-token", setCookie: "old-backend-cookie")
        }

        let restore = Task { @MainActor in await self.authService.restoreSession() }
        await barrier.waitUntilArrived()
        backend.value = "https://other-backend.example.com/api"
        barrier.release()
        let restored = await restore.value

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertNil(authService.getWsToken())
        let ticket = await authService.fetchFreshWsToken()
        XCTAssertNil(ticket, "no WebSocket ticket may survive from the previous backend")
        XCTAssertEqual(refreshCookieValue(), "persisted-cookie", "the old backend's rotated cookie must not be stored")
    }

    /// Blocker B: Save on the login screen invalidates a pending restore
    /// even before the new URL is read back.
    func testSavingBackendOnLoginScreenInvalidatesPendingRestore() async throws {
        let barrier = RequestBarrier()
        useHeldRefreshSession(barrier)
        storeRefreshCookie("persisted-cookie")
        MockURLProtocol.requestHandler = { request in
            Self.refreshSuccess(for: request, wsToken: "late-ws-token")
        }
        let suiteName = "test.AuthServiceSessionRestoreTests.backend.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = LoginViewModel(
            authService: authService,
            backendURLStore: BackendURLStore(userDefaults: defaults)
        )

        let restore = Task { @MainActor in await self.authService.restoreSession() }
        await barrier.waitUntilArrived()
        viewModel.saveBackendOverride(try XCTUnwrap(URL(string: "https://other-backend.example.com")))
        barrier.release()
        let restored = await restore.value

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.getWsToken())
    }

    /// Reset on the login screen invalidates a pending restore too.
    func testResettingBackendOnLoginScreenInvalidatesPendingRestore() async throws {
        let barrier = RequestBarrier()
        useHeldRefreshSession(barrier)
        storeRefreshCookie("persisted-cookie")
        MockURLProtocol.requestHandler = { request in
            Self.refreshSuccess(for: request, wsToken: "late-ws-token")
        }
        let suiteName = "test.AuthServiceSessionRestoreTests.reset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = LoginViewModel(
            authService: authService,
            backendURLStore: BackendURLStore(userDefaults: defaults)
        )

        let restore = Task { @MainActor in await self.authService.restoreSession() }
        await barrier.waitUntilArrived()
        viewModel.resetBackendOverride()
        barrier.release()
        let restored = await restore.value

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
    }

    /// Blocker B: the wallet-hint retry stays on the pinned backend and
    /// its result is discarded once the backend changed.
    func testWalletHintRetryStaysOnPinnedBackend() async {
        let recorder = recorder!
        let backend = BackendBox(AppConfig.apiBaseURL)
        let originalHost = URL(string: AppConfig.apiBaseURL)?.host
        let state = appState!
        state.selectedWalletPublicId = "w-gone"
        authService = AuthService(
            session: currentSession(),
            apiBaseURLProvider: { backend.value },
            appStateProvider: { state }
        )
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            if recorder.count == 1 {
                backend.value = "https://other-backend.example.com/api"
                return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
            }
            return Self.refreshSuccess(for: request, wsToken: "old-backend-ws-token")
        }

        let restored = await authService.restoreSession()

        XCTAssertEqual(recorder.hosts, [originalHost], "a superseded 404 must not trigger the retry at all")
        XCTAssertFalse(restored)
        XCTAssertNil(authService.getWsToken())
        XCTAssertEqual(state.selectedWalletPublicId, "w-gone", "a superseded response must not clear the selection")
    }

    /// The hintless retry goes to the pinned backend while the restore
    /// still owns the session.
    func testWalletHintRetryUsesPinnedBackendURL() async {
        let recorder = recorder!
        let state = appState!
        state.selectedWalletPublicId = "w-gone"
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            if recorder.count == 1 {
                return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
            }
            return Self.refreshSuccess(for: request, wsToken: "recovered-ws-token")
        }

        let restored = await authService.restoreSession()

        let host = URL(string: AppConfig.apiBaseURL)?.host
        XCTAssertTrue(restored)
        XCTAssertEqual(recorder.hosts, [host, host])
    }

    /// The fenced restore still sends the persisted cookie and, while it
    /// owns the session, stores the rotated one.
    func testRestoreSendsPersistedCookieAndStoresRotatedCookie() async throws {
        let recorder = recorder!
        storeRefreshCookie("persisted-cookie")
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "restored-ws-token", setCookie: "rotated-cookie")
        }

        let restored = await authService.restoreSession()

        XCTAssertTrue(restored)
        XCTAssertEqual(recorder.cookieHeaders, ["refresh_token=persisted-cookie"])
        XCTAssertEqual(refreshCookieValue(), "rotated-cookie")
    }

    /// Finding 4: a cold start with a stale persisted wallet goes
    /// through the wallet-not-found recovery and still restores.
    func testColdStartWithStaleWalletHintRetriesWithoutHint() async throws {
        let recorder = recorder!
        appState.selectedWalletPublicId = "w-gone"
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            if recorder.count == 1 {
                return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
            }
            return Self.refreshSuccess(for: request, wsToken: "recovered-ws-token")
        }

        let restored = await authService.restoreSession()

        XCTAssertTrue(restored)
        XCTAssertTrue(authService.isAuthenticated)
        XCTAssertEqual(authService.getWsToken(), "recovered-ws-token")
        XCTAssertEqual(recorder.walletHints, ["w-gone", nil])
        XCTAssertNil(appState.selectedWalletPublicId, "The rejected selection must be cleared.")
    }

    /// The persisted wallet is sent as the hint, so the restored scope
    /// matches the wallet the picker shows.
    func testColdStartSendsPersistedWalletAsHint() async throws {
        let recorder = recorder!
        appState.selectedWalletPublicId = Self.walletId
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "restored-ws-token")
        }

        let restored = await authService.restoreSession()

        XCTAssertTrue(restored)
        XCTAssertEqual(recorder.walletHints, [Self.walletId])
        XCTAssertEqual(appState.selectedWalletPublicId, Self.walletId)
    }

    /// Offline cold start: login is shown and the persisted cookie
    /// survives, so a later launch can still restore the session.
    func testOfflineColdStartKeepsPersistedCookie() async {
        storeRefreshCookie("persisted-cookie")
        MockURLProtocol.requestHandler = { _ in
            throw MockURLProtocol.networkError()
        }

        let restored = await authService.restoreSession()

        XCTAssertFalse(restored)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.error)
        XCTAssertEqual(refreshCookieValue(), "persisted-cookie")
    }

    /// #271: the first WebSocket handshake after a restore uses the
    /// ws_token the restore minted instead of rotating the cookie again.
    func testFirstHandshakeAfterRestoreReusesRestoredToken() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "restored-ws-token")
        }
        await authService.restoreSession()

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "restored-ws-token")
        XCTAssertEqual(recorder.count, 1, "The handshake must not rotate the refresh cookie again.")
    }

    /// The restored token is handed out once; a reconnect fetches anew.
    func testRestoredHandshakeTokenIsUsedOnlyOnce() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "ws-token-\(recorder.count)")
        }
        await authService.restoreSession()

        let first = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())
        let second = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(first.tokenValue, "ws-token-1")
        XCTAssertEqual(second.tokenValue, "ws-token-2")
    }

    /// A restored token that is about to expire is not reused.
    func testExpiringRestoredTokenIsNotReusedForHandshake() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(
                for: request,
                wsToken: "ws-token-\(recorder.count)",
                expiresAt: Date(timeIntervalSinceNow: 5)
            )
        }
        await authService.restoreSession()

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "ws-token-2")
    }

    /// #271: a transient refresh failure right after a restore is
    /// reported as unavailable, which the socket answers by
    /// reconnecting rather than logging out.
    func testTransientRefreshFailureAfterRestoreIsUnavailable() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            if recorder.count == 1 {
                return Self.refreshSuccess(for: request, wsToken: "restored-ws-token")
            }
            if recorder.count == 2 {
                return MockURLProtocol.errorResponse(statusCode: 503, message: "unavailable")
            }
            throw MockURLProtocol.networkError()
        }
        await authService.restoreSession()

        let serverError = await authService.refreshWsToken()
        let offline = await authService.refreshWsToken()

        XCTAssertEqual(serverError, .unavailable)
        XCTAssertEqual(offline, .unavailable)
        XCTAssertTrue(authService.isAuthenticated)
        XCTAssertEqual(authService.currentUser?.username, "alice")
    }

    /// A 401 is a confirmed rejection.
    func testRejectedRefreshAfterRestoreIsRejected() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            if recorder.count == 1 {
                return Self.refreshSuccess(for: request, wsToken: "restored-ws-token")
            }
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Invalid refresh token")
        }
        await authService.restoreSession()

        let fetch = await authService.refreshWsToken()

        XCTAssertEqual(fetch, .rejected)
    }

    /// Request timeouts and throttling are transient (#271): only other
    /// 4xx answers confirm that the session was rejected.
    func testTimeoutAndThrottleAreUnavailableButForbiddenIsRejected() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            switch recorder.count {
            case 1:
                return Self.refreshSuccess(for: request, wsToken: "restored-ws-token")
            case 2:
                return MockURLProtocol.errorResponse(statusCode: 408, message: "timeout")
            case 3:
                return MockURLProtocol.errorResponse(statusCode: 429, message: "slow down")
            default:
                return MockURLProtocol.errorResponse(statusCode: 403, message: "forbidden")
            }
        }
        await authService.restoreSession()

        let timedOut = await authService.refreshWsToken()
        let throttled = await authService.refreshWsToken()
        let forbidden = await authService.refreshWsToken()

        XCTAssertEqual(timedOut, .unavailable)
        XCTAssertEqual(throttled, .unavailable)
        XCTAssertEqual(forbidden, .rejected)
    }

    /// A refresh after the restore rotates the cookie, so the restored
    /// token is forgotten and the next handshake fetches a fresh one.
    func testRefreshAfterRestoreForgetsTheRestoredHandshakeToken() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "ws-token-\(recorder.count)")
        }
        await authService.restoreSession()

        let refreshed = await authService.refreshWsToken()
        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(refreshed.tokenValue, "ws-token-2")
        XCTAssertEqual(handshake.tokenValue, "ws-token-3", "The restored token must not outlive a rotation.")
        XCTAssertEqual(recorder.count, 3)
    }

    /// The restored token keeps the expiry the backend minted it with,
    /// so the handshake can be checked against the token's own lifetime.
    func testRestoredHandshakeTokenKeepsItsOwnExpiry() async {
        let expiresAt = Date(timeIntervalSinceNow: 600)
        MockURLProtocol.requestHandler = { request in
            Self.refreshSuccess(for: request, wsToken: "restored-ws-token", expiresAt: expiresAt)
        }
        await authService.restoreSession()

        let handshake = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(handshake.tokenValue, "restored-ws-token")
        let expiry = handshake.tokenExpiry?.timeIntervalSince1970 ?? 0
        XCTAssertEqual(expiry, expiresAt.timeIntervalSince1970, accuracy: 1)
    }

    /// A handshake pinned to a replaced session is superseded without a
    /// request and leaves the restored token to the current session.
    func testStalePinnedHandshakeLeavesTheRestoredTokenAlone() async {
        let recorder = recorder!
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.refreshSuccess(for: request, wsToken: "ws-token-\(recorder.count)")
        }
        await authService.restoreSession()
        let current = authService.sessionPin()
        let stale = SessionPin(epoch: current.epoch &- 1, generation: current.generation, baseURL: current.baseURL)

        let staleHandshake = await authService.handshakeWsToken(pinnedTo: stale)
        let currentHandshake = await authService.handshakeWsToken(pinnedTo: current)

        XCTAssertEqual(staleHandshake, .superseded)
        XCTAssertEqual(currentHandshake.tokenValue, "ws-token-1", "The current session still gets its restored token.")
        XCTAssertEqual(recorder.count, 1, "Neither handshake may rotate the refresh cookie.")
    }

    /// Without a session there is nothing to refresh.
    func testHandshakeFetchWithoutSessionIsRejected() async {
        let fetch = await authService.handshakeWsToken(pinnedTo: authService.sessionPin())

        XCTAssertEqual(fetch, .rejected)
    }


    /// Rebuild the service on a session whose refresh responses wait for
    /// ``barrier``. The response is held off the URLProtocol thread, so
    /// login and logout requests are still served meanwhile.
    private func useHeldRefreshSession(
        _ barrier: RequestBarrier,
        heldEndpoint: String = AppConfig.Endpoints.refresh,
        baseURLProvider: @escaping @MainActor () -> String = { AppConfig.apiBaseURL }
    ) {
        HeldRefreshURLProtocol.barrier = barrier
        HeldRefreshURLProtocol.heldEndpoint = heldEndpoint
        addTeardownBlock {
            HeldRefreshURLProtocol.barrier = nil
            HeldRefreshURLProtocol.heldEndpoint = AppConfig.Endpoints.refresh
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldRefreshURLProtocol.self]
        let session = URLSession(configuration: configuration)
        cookieStorage = session.configuration.httpCookieStorage
        let state = appState!
        authService = AuthService(
            session: session,
            apiBaseURLProvider: baseURLProvider,
            appStateProvider: { state }
        )
    }

    private func currentSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        configuration.httpCookieStorage = cookieStorage
        return URLSession(configuration: configuration)
    }

    private func storeRefreshCookie(_ value: String) {
        cookieStorage.setCookie(Self.makeRefreshCookie(value))
    }

    nonisolated private static func makeRefreshCookie(_ value: String) -> HTTPCookie {
        HTTPCookie(properties: [
            .name: "refresh_token",
            .value: value,
            .domain: URL(string: AppConfig.apiBaseURL)?.host ?? "localhost",
            .path: "/",
            .expires: Date(timeIntervalSinceNow: 7 * 24 * 3600)
        ])!
    }

    private func refreshCookieValue() -> String? {
        cookieStorage.cookies?.first { $0.name == "refresh_token" }?.value
    }

    nonisolated private static func emptyResponse(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }

    nonisolated private static func loginSuccess(for request: URLRequest) -> (HTTPURLResponse, Data?) {
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002390",
            "timestamp": "2026-12-05T10:00:00Z",
            "session_id": "session-login",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000002391",
                "timestamp": "2026-12-05T10:00:00Z",
                "session_id": "session-login",
                "message": "Login successful",
                "expires_in": 900,
                "user": [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000002392",
                    "timestamp": "2026-12-05T10:00:00Z",
                    "session_id": "session-login",
                    "username": "bob",
                    "role": "viewer",
                    "is_active": true,
                    "created_at": "2025-01-01T00:00:00Z"
                ]
            ]
        ]
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        )!
        return (response, try? JSONSerialization.data(withJSONObject: json))
    }

    private static func path(endingWith endpoint: String) -> String {
        URL(string: "\(AppConfig.apiBaseURL)\(endpoint)")?.path ?? endpoint
    }

    nonisolated private static func refreshSuccess(
        for request: URLRequest,
        wsToken: String,
        setCookie: String? = nil,
        expiresAt: Date = Date(timeIntervalSinceNow: 900)
    ) -> (HTTPURLResponse, Data?) {
        var headers = [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        if let setCookie {
            headers["Set-Cookie"] = "refresh_token=\(setCookie); Path=/; Max-Age=604800; HttpOnly"
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: headers
        )!
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002380",
            "timestamp": "2026-12-05T10:00:00Z",
            "session_id": "session-restore",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000002381",
                "timestamp": "2026-12-05T10:00:00Z",
                "session_id": "session-restore",
                "message": "Token refreshed",
                "ws_token": wsToken,
                "ws_token_exp": ISO8601DateFormatter().string(from: expiresAt),
                "csrf_token": "csrf",
                "user": [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000002382",
                    "timestamp": "2026-12-05T10:00:00Z",
                    "session_id": "session-restore",
                    "username": "alice",
                    "role": "viewer",
                    "is_active": true,
                    "created_at": "2025-01-01T00:00:00Z",
                    "active_wallet_public_id": walletId,
                    "effective_permissions": ["read:backtests"]
                ]
            ]
        ]
        return (response, try? JSONSerialization.data(withJSONObject: json))
    }

    private static func signedInUser() -> UserProfile {
        UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: "01961234-5678-7000-8000-000000002383",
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

/// Thread-safe record of requests seen by the URLProtocol handler,
/// which runs off the MainActor.
private final class RestoreRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.withLock { requests.append(request) }
    }

    var count: Int {
        lock.withLock { requests.count }
    }

    var paths: [String] {
        lock.withLock { requests.compactMap { $0.url?.path } }
    }

    var methods: [String] {
        lock.withLock { requests.compactMap { $0.httpMethod } }
    }

    var hosts: [String?] {
        lock.withLock { requests.map { $0.url?.host } }
    }

    var cookieHeaders: [String] {
        lock.withLock { requests.compactMap { $0.value(forHTTPHeaderField: "Cookie") } }
    }

    /// The ``active_wallet_public_id`` hint each request carried, or
    /// `nil` for a hintless refresh.
    var walletHints: [String?] {
        lock.withLock {
            requests.map { request in
                guard let body = Self.body(of: request),
                      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let payload = json["payload"] as? [String: Any] else {
                    return nil
                }
                return payload["active_wallet_public_id"] as? String
            }
        }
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

/// Deterministic barrier for a request served on the URLProtocol
/// thread: the test learns when the request has arrived and decides
/// when its response is delivered, so interleavings with login and
/// logout do not depend on sleeps.
private final class RequestBarrier: @unchecked Sendable {
    private let arrived = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)

    func arrive() {
        arrived.signal()
    }

    func waitForRelease() {
        _ = gate.wait(timeout: .now() + 10)
    }

    func waitUntilArrived() async {
        let arrived = self.arrived
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = arrived.wait(timeout: .now() + 10)
                continuation.resume()
            }
        }
    }

    func release() {
        gate.signal()
    }
}

/// ``MockURLProtocol`` variant that holds every refresh response until
/// the installed ``RequestBarrier`` is released. Custom protocols share
/// one loading thread, so the wait happens on a background queue
/// instead of blocking that thread.
private final class HeldRefreshURLProtocol: MockURLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedBarrier: RequestBarrier?
    nonisolated(unsafe) private static var storedEndpoint: String?

    static var barrier: RequestBarrier? {
        get { lock.withLock { storedBarrier } }
        set { lock.withLock { storedBarrier = newValue } }
    }

    /// Endpoint whose responses are held; the refresh endpoint unless a
    /// test asks for another one.
    static var heldEndpoint: String {
        get { lock.withLock { storedEndpoint } ?? AppConfig.Endpoints.refresh }
        set { lock.withLock { storedEndpoint = newValue } }
    }

    override func startLoading() {
        guard request.url?.path.hasSuffix(Self.heldEndpoint) == true,
              let barrier = Self.barrier else {
            super.startLoading()
            return
        }
        barrier.arrive()
        DispatchQueue.global().async {
            barrier.waitForRelease()
            self.deliverHeldResponse()
        }
    }

    private func deliverHeldResponse() {
        super.startLoading()
    }
}

/// Mutable backend URL shared between a test and the service's
/// ``apiBaseURLProvider``, standing in for ``BackendURLStore``.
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
