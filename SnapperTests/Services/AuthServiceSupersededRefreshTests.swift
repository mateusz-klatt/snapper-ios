import XCTest
@testable import Snapper

/// A refresh that loses the session to a logout, re-login or backend
/// change reports ``RefreshAttempt/superseded`` and never refreshes,
/// replays against or logs out the session that replaced it (issue
/// #256). A refusal of the session by the backend while the refresh
/// still owns it keeps logging out.
///
/// Refresh requests go through ``HoldingAuthTransport``, which holds
/// them until the test releases them and ignores cancellation, so a
/// late reply really reaches the app after a logout or re-login. The
/// service records when callers enter a refresh, so every interleaving
/// is driven explicitly instead of by timing.
@MainActor
final class AuthServiceSupersededRefreshTests: XCTestCase {

    nonisolated private static let backendBaseURL = "https://backend.example/api"
    nonisolated private static let otherBaseURL = "https://other.example/api"

    private var session: URLSession!
    private var cookieStorage: HTTPCookieStorage!
    private var appState: AppState!
    private var transport: HoldingAuthTransport!
    private var restHosts: AuthRequestLog!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthStubURLProtocol.self]
        session = URLSession(configuration: configuration)
        cookieStorage = session.configuration.httpCookieStorage
        cookieStorage.setCookie(Self.refreshCookie(value: "old-session-cookie", domain: "backend.example"))

        let apiClient = MockAPIClient()
        apiClient.updateDefaultLanguageHandler = { _ in }
        appState = AppState(
            userDefaults: UserDefaults(suiteName: "test.AuthServiceSupersededRefreshTests.\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { apiClient }
        )
        appState.locale = .us

        transport = HoldingAuthTransport(session: session)
        restHosts = AuthRequestLog()
        let hosts = restHosts!
        AuthStubURLProtocol.handler = { request in
            let path = request.url?.path() ?? ""
            if !path.contains("/auth/") {
                hosts.record(request.url?.host() ?? "")
            }
            if path.hasSuffix(AppConfig.Endpoints.logout) {
                return (Self.response(for: request, statusCode: 204), nil)
            }
            if path.hasSuffix(AppConfig.Endpoints.login) {
                return Self.authSuccess(for: request, username: "bob", setCookie: "new-session-cookie")
            }
            return (Self.response(for: request, statusCode: 401), Data(#"{"detail":"expired"}"#.utf8))
        }
    }

    override func tearDown() {
        AuthStubURLProtocol.handler = nil
        session = nil
        cookieStorage = nil
        appState = nil
        transport = nil
        restHosts = nil
        super.tearDown()
    }

    /// (a) A refresh is in flight for two REST calls, the user signs
    /// out and back in, and only then does the old refresh succeed. No
    /// caller logs out the new session, its cookies survive, and the
    /// old refresh's rotated cookie and token are never applied.
    func testSuccessfulRefreshSpanningLogoutAndReloginDoesNotLogOutNewSession() async {
        let url = Self.url(Self.backendBaseURL, AppConfig.Endpoints.refresh)
        let (response, body) = Self.authSuccess(for: URLRequest(url: url), username: "alice", setCookie: "rotated-cookie")
        await assertRefreshSpanningLogoutAndReloginKeepsNewSession(finalReply: .respond(response, body))
    }

    /// (b) As (a), but the old refresh ends with a transport error.
    func testFailedRefreshSpanningLogoutAndReloginDoesNotLogOutNewSession() async {
        await assertRefreshSpanningLogoutAndReloginKeepsNewSession(
            finalReply: .fail(URLError(.networkConnectionLost))
        )
    }

    private func assertRefreshSpanningLogoutAndReloginKeepsNewSession(
        finalReply: HeldAuthReply,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })

        let owner = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") } }
        let oldRefresh = await transport.heldRequests.next()
        let waiter = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "MSFT") } }
        await service.refreshEntries.wait(for: 2)

        await service.logout()
        await service.login(username: "bob", password: "secret")
        XCTAssertTrue(service.isAuthenticated, "Re-login must succeed", file: file, line: line)
        oldRefresh.release(finalReply)

        let ownerError = await owner.value
        let waiterError = await waiter.value

        XCTAssertTrue(ownerError is CancellationError, "Unexpected owner error: \(String(describing: ownerError))", file: file, line: line)
        XCTAssertTrue(waiterError is CancellationError, "Unexpected waiter error: \(String(describing: waiterError))", file: file, line: line)
        XCTAssertEqual(service.logoutCalls, 1, "Only the user's own logout may run.", file: file, line: line)
        XCTAssertTrue(service.isAuthenticated, "The new session must stay signed in.", file: file, line: line)
        XCTAssertEqual(service.currentUser?.username, "bob", file: file, line: line)
        XCTAssertNil(service.getWsToken(), "The old refresh's token must not be applied.", file: file, line: line)
        XCTAssertEqual(refreshCookieValues(), ["new-session-cookie"], file: file, line: line)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1, file: file, line: line)
    }

    /// (c) The user switches the backend while a REST 401 recovery
    /// waits for the old backend's refresh, which then fails in
    /// transport. The call fails without logging out, and the new
    /// backend's cookies stay intact.
    func testTransportErrorFromOldBackendRefreshDuringBackendSwitchDoesNotLogOut() async {
        await assertOldBackendRefreshKeepsSession(finalReply: .fail(URLError(.timedOut)))
    }

    /// (c) As above, but the old backend refuses the refresh with a
    /// 401 after the switch: a stale HTTP refusal is superseded too.
    func testStaleHTTPRefusalFromOldBackendDuringBackendSwitchDoesNotLogOut() async {
        let url = Self.url(Self.backendBaseURL, AppConfig.Endpoints.refresh)
        let refusal = Self.response(for: URLRequest(url: url), statusCode: 401)
        await assertOldBackendRefreshKeepsSession(finalReply: .respond(refusal, Data(#"{"detail":"revoked"}"#.utf8)))
    }

    private func assertOldBackendRefreshKeepsSession(
        finalReply: HeldAuthReply,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })

        let call = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") } }
        let oldRefresh = await transport.heldRequests.next()
        switchBackend(backend, service: service)
        oldRefresh.release(finalReply)

        let error = await call.value

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))", file: file, line: line)
        XCTAssertEqual(service.logoutCalls, 0, file: file, line: line)
        XCTAssertTrue(service.isAuthenticated, file: file, line: line)
        XCTAssertEqual(service.currentUser?.username, "alice", file: file, line: line)
        XCTAssertEqual(newBackendCookieValues(), ["new-backend-cookie"], file: file, line: line)
        XCTAssertEqual(refreshCookieValues().sorted(), ["new-backend-cookie", "old-session-cookie"], file: file, line: line)
    }

    /// A REST request sent to the old backend gets its 401 only after
    /// the backend switch. Its recovery belongs to the old session: no
    /// refresh is sent to the new backend and nobody logs out.
    func testStaleUnauthorizedResponseAfterBackendSwitchDoesNotRefreshOrLogOut() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })
        transport.setHeldRefreshLimit(0)
        let storage = cookieStorage!
        AuthStubURLProtocol.handler = { request in
            if request.url?.path().hasSuffix(AppConfig.Endpoints.refresh) == false {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        backend.value = Self.otherBaseURL
                        service.invalidatePendingRestore()
                        storage.setCookie(Self.refreshCookie(value: "new-backend-cookie", domain: "other.example"))
                    }
                }
            }
            return (Self.response(for: request, statusCode: 401), Data(#"{"detail":"expired"}"#.utf8))
        }

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))")
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
        XCTAssertEqual(service.logoutCalls, 0)
        XCTAssertTrue(service.isAuthenticated)
        XCTAssertEqual(newBackendCookieValues(), ["new-backend-cookie"])
    }

    /// (d) A caller that shares another caller's refresh gets
    /// ``WsTokenRefresh/superseded`` when a logout takes the session
    /// over, exactly like the caller that owns the request.
    func testSharedRefreshWaiterOfRefreshSupersededByLogoutGetsSuperseded() async {
        let service = makeService(baseURL: { Self.backendBaseURL })

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        let oldRefresh = await transport.heldRequests.next()
        let waiter = Task.immediate { @MainActor in await service.refreshWsToken() }
        XCTAssertEqual(service.refreshEntries.count, 2)

        await service.logout()
        oldRefresh.release(.fail(URLError(.networkConnectionLost)))

        let ownerOutcome = await owner.value
        let waiterOutcome = await waiter.value
        XCTAssertEqual(ownerOutcome, .superseded)
        XCTAssertEqual(waiterOutcome, .superseded)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
    }

    /// (d) A backend switch supersedes a shared refresh through the
    /// session epoch alone; the waiter gets
    /// ``WsTokenRefresh/superseded`` too, even though the old request
    /// failed in transport.
    func testSharedRefreshWaiterOfRefreshSupersededByBackendSwitchGetsSuperseded() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        let oldRefresh = await transport.heldRequests.next()
        let waiter = Task.immediate { @MainActor in await service.refreshWsToken() }
        switchBackend(backend, service: service)
        oldRefresh.release(.fail(URLError(.timedOut)))

        let ownerOutcome = await owner.value
        let waiterOutcome = await waiter.value
        XCTAssertEqual(ownerOutcome, .superseded)
        XCTAssertEqual(waiterOutcome, .superseded)
        XCTAssertTrue(service.isAuthenticated)
    }

    /// A wallet selection waiting on a refresh that a backend switch
    /// superseded must not start a new refresh with its wallet hint
    /// against the new backend, nor change the new session's scope.
    func testWalletHintWaiterDuringBackendSwitchSendsNoNewRefresh() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        transport.setHeldRefreshLimit(1)
        AuthStubURLProtocol.handler = { request in
            Self.authSuccess(for: request, username: "alice", setCookie: "wallet-cookie", activeWallet: "w-old-hint")
        }

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        let oldRefresh = await transport.heldRequests.next()
        let walletWaiter = Task.immediate { @MainActor in await service.selectActiveWallet("w-old-hint") }
        switchBackend(backend, service: service)
        oldRefresh.release(.fail(URLError(.timedOut)))

        let ownerOutcome = await owner.value
        let selected = await walletWaiter.value
        XCTAssertEqual(ownerOutcome, .superseded)
        XCTAssertFalse(selected)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1, "No refresh may carry the old hint.")
        XCTAssertNil(service.currentUser?.activeWalletPublicId)
        XCTAssertEqual(newBackendCookieValues(), ["new-backend-cookie"])
    }

    /// A wallet selection that starts after a backend switch can still
    /// find the old backend's refresh in the slot. When that refresh is
    /// superseded, the selection ends there instead of following it
    /// with a refresh of its own.
    func testWalletSelectionJoiningSupersededRefreshSendsNoNewRefresh() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        transport.setHeldRefreshLimit(1)
        AuthStubURLProtocol.handler = { request in
            Self.authSuccess(for: request, username: "alice", setCookie: "wallet-cookie", activeWallet: "w-new")
        }

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        let oldRefresh = await transport.heldRequests.next()
        switchBackend(backend, service: service)
        let walletWaiter = Task.immediate { @MainActor in await service.selectActiveWallet("w-new") }
        oldRefresh.release(.fail(URLError(.timedOut)))

        let ownerOutcome = await owner.value
        let selected = await walletWaiter.value
        XCTAssertEqual(ownerOutcome, .superseded)
        XCTAssertFalse(selected)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
    }

    /// The backend changes after a refresh task is created but before
    /// it starts. The task belongs to the old session, so it sends
    /// nothing, to either backend.
    func testRefreshQueuedBeforeBackendSwitchSendsNothing() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        transport.setHeldRefreshLimit(0)

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        switchBackend(backend, service: service)

        let outcome = await owner.value
        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
    }

    /// A REST caller that is cancelled while it waits for a shared
    /// refresh that then fails in transport neither logs out nor
    /// cancels the shared request; the wallet selection that owns it
    /// still gets its own result.
    func testCancelledRESTWaiterDoesNotLogOutOnTransportFailure() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })

        let walletOwner = Task.immediate { @MainActor in await service.selectActiveWallet("w-1") }
        let refresh = await transport.heldRequests.next()
        let restWaiter = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") } }
        await service.refreshEntries.wait(for: 1)
        restWaiter.cancel()
        refresh.release(.fail(URLError(.networkConnectionLost)))

        let selected = await walletOwner.value
        let restError = await restWaiter.value
        XCTAssertFalse(selected, "The wallet owner gets its own result.")
        XCTAssertTrue(restError is CancellationError, "Unexpected error: \(String(describing: restError))")
        XCTAssertEqual(service.logoutCalls, 0)
        XCTAssertTrue(service.isAuthenticated)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
    }

    /// A REST caller that owns the refresh request and is cancelled
    /// does not log out when the request then fails; the caller that
    /// shares the request still gets the failure.
    func testCancelledRESTOwnerDoesNotLogOutAndWaiterGetsResult() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })

        let restOwner = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") } }
        let refresh = await transport.heldRequests.next()
        let waiter = Task.immediate { @MainActor in await service.refreshWsToken() }
        restOwner.cancel()
        refresh.release(.fail(URLError(.networkConnectionLost)))

        let restError = await restOwner.value
        let waiterOutcome = await waiter.value
        XCTAssertTrue(restError is CancellationError, "Unexpected error: \(String(describing: restError))")
        XCTAssertEqual(waiterOutcome, .unavailable)
        XCTAssertEqual(service.logoutCalls, 0)
        XCTAssertTrue(service.isAuthenticated)
    }

    /// A logout that cancels the refresh before its task has started
    /// reports ``WsTokenRefresh/superseded`` without any request.
    func testRefreshCancelledByLogoutBeforeItStartsGetsSuperseded() async {
        let service = makeService(baseURL: { Self.backendBaseURL })

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        await service.logout()

        let outcome = await owner.value
        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
    }

    /// A refresh that starts while a logout is running belongs to the
    /// session being torn down, so it is superseded, not rejected.
    func testRefreshDuringLogoutGetsSuperseded() async {
        let service = makeService(baseURL: { Self.backendBaseURL })

        let logout = Task.immediate { @MainActor in await service.logout() }
        let outcome = await service.refreshWsToken()
        await logout.value

        XCTAssertEqual(outcome, .superseded)
    }

    /// (e) The backend refusing the refresh while it still owns the
    /// session ends the session, as before, after exactly one refresh.
    func testGenuineRefreshRejectionWhileOwnedStillLogsOut() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })
        transport.setHeldRefreshLimit(0)

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        guard case APIError.httpError(401)? = error as? APIError else {
            return XCTFail("Unexpected error: \(String(describing: error))")
        }
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
        XCTAssertEqual(service.logoutCalls, 1)
        XCTAssertFalse(service.isAuthenticated)
        XCTAssertNil(service.currentUser)
    }

    /// (e) The same refusal reported straight from the service.
    func testGenuineRefreshRejectionWhileOwnedReportsRejected() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        transport.setHeldRefreshLimit(0)
        AuthStubURLProtocol.handler = { request in
            (Self.response(for: request, statusCode: 403), Data(#"{"detail":"revoked"}"#.utf8))
        }

        let outcome = await service.refreshWsToken()

        XCTAssertEqual(outcome, .rejected)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
    }

    /// A stale pin is superseded even once its session has been signed
    /// out, so the caller does not treat it as a rejection.
    func testStalePinAfterSignOutIsSupersededNotRejected() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let pin = service.sessionPin()
        service.invalidatePendingRestore()
        service.currentUser = nil
        service.isAuthenticated = false

        let outcome = await service.refreshWsToken(pinnedTo: pin)

        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
    }

    /// No signed-in user is still a rejection.
    func testRefreshWithoutSignedInUserReportsRejected() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        service.currentUser = nil
        service.isAuthenticated = false

        let outcome = await service.refreshWsToken()

        XCTAssertEqual(outcome, .rejected)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
    }

    /// A refresh that succeeds while it still owns the session replays
    /// the request once; the pinned recovery changes nothing there.
    func testOwnedRefreshSuccessReplaysRequest() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })
        transport.setHeldRefreshLimit(0)
        let calls = AuthRequestLog()
        AuthStubURLProtocol.handler = { request in
            let path = request.url?.path() ?? ""
            if path.hasSuffix(AppConfig.Endpoints.refresh) {
                return Self.authSuccess(for: request, username: "alice", setCookie: "rotated-cookie")
            }
            if path.hasSuffix(AppConfig.Endpoints.logout) {
                return (Self.response(for: request, statusCode: 204), nil)
            }
            calls.record(path)
            return (Self.response(for: request, statusCode: 401), Data(#"{"detail":"expired"}"#.utf8))
        }

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        guard case APIError.httpError(401)? = error as? APIError else {
            return XCTFail("Unexpected error: \(String(describing: error))")
        }
        XCTAssertEqual(calls.count(ofSuffix: ""), 2, "The request is replayed exactly once.")
        XCTAssertEqual(service.logoutCalls, 1, "A second 401 for the current session still logs out.")
    }

    /// A backend switch right after the request took its session
    /// snapshot does not move the request: it goes to the pinned
    /// backend only, and its stale 401 neither refreshes nor logs out.
    func testBackendSwitchAfterPinningKeepsRequestOnPinnedBackend() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })
        transport.setHeldRefreshLimit(0)
        service.afterRequestContext = { [unowned self] in
            service.afterRequestContext = nil
            self.switchBackend(backend, service: service)
        }

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))")
        XCTAssertEqual(restHosts.count(ofSuffix: "other.example"), 0, "Nothing may reach the new backend.")
        XCTAssertEqual(restHosts.count(ofSuffix: "backend.example"), 1)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
        XCTAssertEqual(service.logoutCalls, 0)
        XCTAssertEqual(newBackendCookieValues(), ["new-backend-cookie"])
    }

    /// The session changes after the refresh succeeded but before the
    /// replay: the replay keeps the original pin, finds it stale and is
    /// refused without sending anything.
    func testReplayAfterSessionChangeIsRefused() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })
        transport.setHeldRefreshLimit(0)
        let hosts = restHosts!
        AuthStubURLProtocol.handler = { request in
            if request.url?.path().hasSuffix(AppConfig.Endpoints.refresh) == true {
                return Self.authSuccess(for: request, username: "alice", setCookie: "rotated-cookie")
            }
            hosts.record(request.url?.host() ?? "")
            return (Self.response(for: request, statusCode: 401), Data(#"{"detail":"expired"}"#.utf8))
        }
        service.afterRefresh = { [unowned self] _ in
            service.afterRefresh = nil
            self.switchBackend(backend, service: service)
        }

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))")
        XCTAssertEqual(restHosts.count(ofSuffix: "backend.example"), 1, "The replay must not be sent.")
        XCTAssertEqual(restHosts.count(ofSuffix: "other.example"), 0)
        XCTAssertEqual(service.logoutCalls, 0)
    }

    /// The session changes after the replay's session check passed but
    /// before its answer is used: the replay never reaches the new
    /// backend and its answer is refused.
    func testReplayAnswerAfterSessionChangeIsRefused() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })
        transport.setHeldRefreshLimit(0)
        let hosts = restHosts!
        AuthStubURLProtocol.handler = { request in
            if request.url?.path().hasSuffix(AppConfig.Endpoints.refresh) == true {
                return Self.authSuccess(for: request, username: "alice", setCookie: "rotated-cookie")
            }
            hosts.record(request.url?.host() ?? "")
            let status = hosts.count(ofSuffix: "") == 1 ? 401 : 200
            return (Self.response(for: request, statusCode: status), Data("[]".utf8))
        }
        service.afterReplayContext = { [unowned self] in
            service.afterReplayContext = nil
            self.switchBackend(backend, service: service)
        }

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))")
        XCTAssertEqual(restHosts.count(ofSuffix: "backend.example"), 2)
        XCTAssertEqual(restHosts.count(ofSuffix: "other.example"), 0, "Nothing may reach the new backend.")
        XCTAssertEqual(service.logoutCalls, 0)
    }

    /// A REST caller cancelled at the last moment before the logout
    /// gate does not log out.
    func testCancellationJustBeforeLogoutGateDoesNotLogOut() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })
        transport.setHeldRefreshLimit(0)
        let gate = TestGate()
        service.logoutGate = gate

        let call = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") } }
        await gate.waitUntilArrived()
        call.cancel()
        gate.open()
        _ = await call.value

        XCTAssertEqual(service.logoutCalls, 0)
        XCTAssertTrue(service.isAuthenticated)
        XCTAssertEqual(transport.log.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
    }

    /// A proactive reauth that a disconnect cancelled, and whose refresh
    /// only succeeds after the reconnect, leaves the replacement socket
    /// alone.
    func testCancelledProactiveReauthDoesNotDropReplacementSocket() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let first = FakeWebSocketTask()
        let replacement = FakeWebSocketTask()
        let manager = WebSocketManager(
            authService: service,
            taskFactory: FakeWebSocketTaskFactory(tasks: [first, replacement]),
            sleeper: FakeSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, _ in }
        )
        manager.connect()
        manager.handleRawMessage(Self.authCompleteFrame(expiration: Date(timeIntervalSinceNow: -1)))
        let refresh = await transport.heldRequests.next()

        manager.disconnect()
        manager.connect()
        let url = Self.url(Self.backendBaseURL, AppConfig.Endpoints.refresh)
        let (response, body) = Self.authSuccess(for: URLRequest(url: url), username: "alice", setCookie: "rotated-cookie")
        refresh.release(.respond(response, body))
        await service.refreshExits.wait(for: 1)

        XCTAssertEqual(replacement.cancelCount, 0, "The replacement socket must stay open.")
        XCTAssertEqual(manager.connectionState, .connecting)
        XCTAssertEqual(service.logoutCalls, 0)
        manager.disconnect()
    }

    /// A proactive reauth cancelled by a newer schedule on the same,
    /// still-live socket is ignored when its refresh answers: the
    /// socket stays open.
    func testCancelledProactiveReauthOnSameSocketIsIgnored() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let socket = FakeWebSocketTask()
        let manager = WebSocketManager(
            authService: service,
            taskFactory: FakeWebSocketTaskFactory(task: socket),
            sleeper: CancelledSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, _ in }
        )
        manager.connect()
        manager.handleRawMessage(Self.authCompleteFrame(expiration: Date(timeIntervalSinceNow: -1)))
        let refresh = await transport.heldRequests.next()

        manager.handleRawMessage(Self.authCompleteFrame(expiration: Date(timeIntervalSinceNow: 3600)))
        let url = Self.url(Self.backendBaseURL, AppConfig.Endpoints.refresh)
        let (response, body) = Self.authSuccess(for: URLRequest(url: url), username: "alice", setCookie: "rotated-cookie")
        refresh.release(.respond(response, body))
        await service.refreshExits.wait(for: 1)

        XCTAssertEqual(socket.cancelCount, 0, "A cancelled reauth must not drop the socket.")
        XCTAssertEqual(manager.connectionState, .connected)
        manager.disconnect()
    }

    /// A server-requested reauth whose socket was replaced by a
    /// reconnect is ignored when its refresh fails: no logout, and the
    /// replacement socket stays open.
    func testReauthForReplacedSocketIsIgnored() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let first = FakeWebSocketTask()
        let replacement = FakeWebSocketTask()
        let manager = WebSocketManager(
            authService: service,
            taskFactory: FakeWebSocketTaskFactory(tasks: [first, replacement]),
            sleeper: CancelledSleeper(),
            webSocketURLProvider: { "wss://backend.example/api/ws" },
            reconnectScheduler: { _, _ in }
        )
        manager.connect()
        manager.handleRawMessage(.string(#"{"type":"reauth_required"}"#))
        let refresh = await transport.heldRequests.next()

        manager.disconnect()
        manager.connect()
        refresh.release(.fail(URLError(.networkConnectionLost)))
        await service.refreshExits.wait(for: 1)

        XCTAssertEqual(service.logoutCalls, 0, "A refresh for a replaced socket must not log out.")
        XCTAssertEqual(replacement.cancelCount, 0)
        XCTAssertEqual(manager.connectionState, .connecting)
        manager.disconnect()
    }

    nonisolated private static func authCompleteFrame(expiration: Date) -> URLSessionWebSocketTask.Message {
        let json: [String: Any] = [
            "type": "auth_complete",
            "sequence_id": 5,
            "public_id": "01961234-5678-7000-8000-000000002564",
            "timestamp": "2026-12-05T10:00:00Z",
            "session_id": "session-256",
            "available_topics": [],
            "user_role": "viewer",
            "ws_token_exp": ISO8601DateFormatter().string(from: expiration)
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return .string(String(decoding: data, as: UTF8.self))
    }

    private func makeService(baseURL: @escaping @MainActor () -> String) -> ObservedAuthService {
        let state = appState!
        let transport = transport!
        let service = ObservedAuthService(
            session: session,
            apiBaseURLProvider: baseURL,
            appStateProvider: { state },
            authTransport: { request in try await transport.send(request) }
        )
        service.currentUser = Self.signedInUser()
        service.isAuthenticated = true
        return service
    }

    private func switchBackend(_ backend: SupersededBackendBox, service: AuthService) {
        backend.value = Self.otherBaseURL
        service.invalidatePendingRestore()
        cookieStorage.setCookie(Self.refreshCookie(value: "new-backend-cookie", domain: "other.example"))
    }

    private func refreshCookieValues() -> [String] {
        (cookieStorage.cookies ?? []).filter { $0.name == "refresh_token" }.map(\.value)
    }

    private func newBackendCookieValues() -> [String] {
        (cookieStorage.cookies(for: Self.url(Self.otherBaseURL, AppConfig.Endpoints.refresh)) ?? []).map(\.value)
    }

    /// Run ``call`` and return the error it threw, or `nil`.
    private static func outcome<T>(_ call: () async throws -> T) async -> Error? {
        do {
            _ = try await call()
            return nil
        } catch {
            return error
        }
    }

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

    nonisolated private static func response(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        )!
    }

    /// A body that decodes both as a refresh and as a login response.
    nonisolated private static func authSuccess(
        for request: URLRequest,
        username: String,
        setCookie: String,
        activeWallet: String? = nil
    ) -> (HTTPURLResponse, Data?) {
        let headers = [
            AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json,
            "Set-Cookie": "refresh_token=\(setCookie); Path=/; Max-Age=604800; HttpOnly"
        ]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
        var user: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002562",
            "timestamp": "2026-12-05T10:00:00Z",
            "session_id": "session-256",
            "username": username,
            "role": "viewer",
            "is_active": true,
            "created_at": "2025-01-01T00:00:00Z"
        ]
        if let activeWallet {
            user["active_wallet_public_id"] = activeWallet
        }
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000002560",
            "timestamp": "2026-12-05T10:00:00Z",
            "session_id": "session-256",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000002561",
                "timestamp": "2026-12-05T10:00:00Z",
                "session_id": "session-256",
                "message": "Token refreshed",
                "expires_in": 900,
                "ws_token": "ws-\(username)",
                "ws_token_exp": ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 900)),
                "csrf_token": "csrf",
                "user": user
            ]
        ]
        return (response, try? JSONSerialization.data(withJSONObject: json))
    }

    private static func signedInUser() -> UserProfile {
        UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: "01961234-5678-7000-8000-000000002563",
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

/// ``APIClient``'s 401 recovery acts only for the session pinned
/// before the request was sent.
@MainActor
final class APIClientPinnedRecoveryTests: XCTestCase {

    private var session: URLSession!
    private var restCalls: AuthRequestLog!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthStubURLProtocol.self]
        session = URLSession(configuration: configuration)
        restCalls = AuthRequestLog()
        let calls = restCalls!
        AuthStubURLProtocol.handler = { request in
            calls.record(request.url?.path() ?? "")
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"detail":"expired"}"#.utf8))
        }
    }

    override func tearDown() {
        AuthStubURLProtocol.handler = nil
        session = nil
        restCalls = nil
        super.tearDown()
    }

    /// A refreshed token is not used to replay the request once the
    /// pinned session has been replaced.
    func testTokenForReplacedSessionDoesNotReplay() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.token("fresh", expiresAt: Date().addingTimeInterval(900)))
        await auth.setSessionIsCurrent(false)
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { "https://backend.example/api" })

        do {
            _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
            XCTFail("A replay for a replaced session must not run")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        XCTAssertEqual(restCalls.count(ofSuffix: ""), 1, "The request must not be replayed.")
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
    }

    /// The refresh and the logout of a failed recovery both carry the
    /// pin taken before the request was sent.
    func testFailedRecoveryRefreshesAndLogsOutThePinnedSessionOnly() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { "https://backend.example/api" })

        _ = try? await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")

        let pin = auth.currentPin
        let refreshPins = await auth.refreshPins
        let logoutPins = await auth.logoutPins
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(refreshPins, [pin])
        XCTAssertEqual(logoutPins, [pin])
        XCTAssertEqual(logoutCalls, 1)
    }

    /// A REST caller cancelled while its refresh is pending does not
    /// log out when the refresh then fails.
    func testCancelledCallerDoesNotLogOutAfterFailedRefresh() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        let gate = TestGate()
        await auth.setRefreshBarrier { await gate.pass() }
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { "https://backend.example/api" })

        let call = Task { @MainActor () -> Error? in
            do {
                _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
                return nil
            } catch {
                return error
            }
        }
        await gate.waitUntilArrived()
        call.cancel()
        gate.open()
        let error = await call.value

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))")
        let logoutPins = await auth.logoutPins
        XCTAssertEqual(logoutPins, [], "The logout gate must not be reached.")
    }

    /// Once the pinned session has been replaced, a failed recovery
    /// does not log out.
    func testFailedRecoveryForReplacedSessionDoesNotLogOut() async {
        let auth = FakeAuthService()
        await auth.setNextOutcome(.rejected)
        await auth.setSessionIsCurrent(false)
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { "https://backend.example/api" })

        _ = try? await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")

        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
    }
}

/// ``AuthService`` that counts logouts and records each caller entering
/// a ws_token refresh. The record happens before the real call, which
/// then runs on the main actor without suspending until it awaits the
/// network or a shared refresh, so a test resumed by the record sees the
/// caller already parked.
@MainActor
private final class ObservedAuthService: AuthService {
    private(set) var logoutCalls = 0
    let refreshEntries = RefreshEntries()
    /// Recorded just before a refresh answers its caller, which then
    /// acts on the answer without suspending.
    let refreshExits = RefreshEntries()
    /// Runs right after a refresh produced its answer.
    var afterRefresh: ((WsTokenRefresh) -> Void)?
    /// Runs right after a request's session snapshot was taken.
    var afterRequestContext: (() -> Void)?
    /// Runs right after a replay's session check passed.
    var afterReplayContext: (() -> Void)?
    /// Awaited by ``logoutIfCurrent(_:)`` before its own checks.
    var logoutGate: TestGate?

    override func refreshWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh {
        refreshEntries.record()
        let outcome = await super.refreshWsToken(pinnedTo: pin)
        afterRefresh?(outcome)
        refreshExits.record()
        return outcome
    }

    override func requestContext(for target: RequestTarget) -> RequestContext {
        let context = super.requestContext(for: target)
        afterRequestContext?()
        return context
    }

    override func replayContext(for target: RequestTarget, ifCurrent pin: SessionPin) -> RequestContext? {
        let context = super.replayContext(for: target, ifCurrent: pin)
        if context != nil {
            afterReplayContext?()
        }
        return context
    }

    override func logoutIfCurrent(_ pin: SessionPin) async {
        await logoutGate?.pass()
        await super.logoutIfCurrent(pin)
    }

    override func logout() async {
        logoutCalls += 1
        await super.logout()
    }
}

/// One-shot barrier: ``pass()`` records the arrival and waits until the
/// test calls ``open()``.
@MainActor
final class TestGate {
    private var arrived = false
    private var arrivalWaiter: CheckedContinuation<Void, Never>?
    private var opener: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func pass() async {
        arrived = true
        arrivalWaiter?.resume()
        arrivalWaiter = nil
        guard !isOpen else { return }
        await withCheckedContinuation { opener = $0 }
    }

    func waitUntilArrived() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrivalWaiter = $0 }
    }

    func open() {
        isOpen = true
        opener?.resume()
        opener = nil
    }
}

/// Main-actor counter a test can await until it reaches a target.
@MainActor
private final class RefreshEntries {
    private(set) var count = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func record() {
        count += 1
        let ready = waiters.filter { $0.target <= count }
        waiters.removeAll { $0.target <= count }
        ready.forEach { $0.continuation.resume() }
    }

    func wait(for target: Int) async {
        guard count < target else { return }
        await withCheckedContinuation { continuation in
            waiters.append((target, continuation))
        }
    }
}

/// Mutable backend base URL shared by the auth service (main actor)
/// and the API client (any thread).
private final class SupersededBackendBox: @unchecked Sendable {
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

/// Paths of the requests a stub saw.
private final class AuthRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func record(_ path: String) {
        lock.withLock { paths.append(path) }
    }

    func count(ofSuffix suffix: String) -> Int {
        lock.withLock { paths.filter { $0.hasSuffix(suffix) }.count }
    }
}

/// How a held refresh request is answered.
enum HeldAuthReply: Sendable {
    case respond(HTTPURLResponse, Data?)
    case fail(URLError)
}

/// A refresh request ``HoldingAuthTransport`` keeps open until the test
/// calls ``release(_:)``.
final class HeldRequest: @unchecked Sendable {
    private let deliver: @Sendable (HeldAuthReply) -> Void

    init(deliver: @escaping @Sendable (HeldAuthReply) -> Void) {
        self.deliver = deliver
    }

    func release(_ reply: HeldAuthReply) {
        deliver(reply)
    }
}

/// Requests being held, handed to the test in arrival order. ``next()``
/// suspends until one arrives.
final class HeldRequestQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [HeldRequest] = []
    private var waiter: CheckedContinuation<HeldRequest, Never>?

    func add(_ request: HeldRequest) {
        let continuation: CheckedContinuation<HeldRequest, Never>? = lock.withLock {
            guard let waiter else {
                held.append(request)
                return nil
            }
            self.waiter = nil
            return waiter
        }
        continuation?.resume(returning: request)
    }

    func next() async -> HeldRequest {
        await withCheckedContinuation { continuation in
            let ready: HeldRequest? = lock.withLock {
                guard !held.isEmpty else {
                    waiter = continuation
                    return nil
                }
                return held.removeFirst()
            }
            if let ready {
                continuation.resume(returning: ready)
            }
        }
    }
}

/// ``AuthService/AuthTransport`` for these tests. Refresh requests, up
/// to a limit, are held until the test releases them, and the wait
/// ignores cancellation, so a reply released after a logout still
/// reaches the app the way a late server answer would. Every other
/// request, and refreshes past the limit, go to the stubbed session.
final class HoldingAuthTransport: @unchecked Sendable {
    let heldRequests = HeldRequestQueue()
    fileprivate let log = AuthRequestLog()
    private let session: URLSession
    private let lock = NSLock()
    private var heldRefreshLimit = Int.max

    init(session: URLSession) {
        self.session = session
    }

    func setHeldRefreshLimit(_ limit: Int) {
        lock.withLock { heldRefreshLimit = limit }
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url?.path() ?? ""
        log.record(path)
        guard path.hasSuffix(AppConfig.Endpoints.refresh), claimHold() else {
            return try await session.authData(for: request)
        }
        let queue = heldRequests
        return try await withCheckedThrowingContinuation { continuation in
            queue.add(HeldRequest { reply in
                switch reply {
                case let .respond(response, data):
                    continuation.resume(returning: (data ?? Data(), response))
                case let .fail(error):
                    continuation.resume(throwing: error)
                }
            })
        }
    }

    private func claimHold() -> Bool {
        lock.withLock {
            guard heldRefreshLimit > 0 else { return false }
            heldRefreshLimit -= 1
            return true
        }
    }
}

/// URLProtocol stub that answers every request at once.
final class AuthStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var storedHandler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data?))?

    static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data?))? {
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
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let data {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Sleeper whose sleep is always cancelled, so a scheduled proactive
/// reauth never fires.
private actor CancelledSleeper: Sleeper {
    func sleep(seconds: TimeInterval) async throws {
        throw CancellationError()
    }
}

/// REST requests leave cookies to URLSession, so every hop of a request
/// carries exactly the cookies that apply to its own URL.
final class APIClientCookieHandlingTests: XCTestCase {

    /// A same-origin redirect out of ``/api`` does not carry a cookie
    /// scoped to ``/api``: URLSession picks the cookies per hop.
    func testSameOriginRedirectDoesNotCarryPathScopedCookieOutsideItsPath() async throws {
        let server = try LoopbackHTTPServer { port, request in
            if request.hasPrefix("GET /api/") {
                return (
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(port)/other/instruments\r\n",
                    Data()
                )
            }
            return ("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n", Data("{}".utf8))
        }
        let port = try await server.start()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        let jar = try XCTUnwrap(session.configuration.httpCookieStorage)
        jar.setCookie(try XCTUnwrap(HTTPCookie(properties: [
            .name: "api_scoped",
            .value: "only-for-api",
            .domain: "127.0.0.1",
            .path: "/api"
        ])))
        let client = APIClient(
            session: session,
            authService: FakeAuthService(),
            apiBaseURLProvider: { "http://127.0.0.1:\(port)/api" }
        )

        _ = try? await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")

        let requests = server.requests
        XCTAssertEqual(requests.count, 2, "The same-origin redirect is followed once.")
        XCTAssertTrue(requests.first?.contains("api_scoped=only-for-api") == true, requests.first ?? "")
        XCTAssertFalse(requests.last?.contains("api_scoped") == true, requests.last ?? "")
    }
}
