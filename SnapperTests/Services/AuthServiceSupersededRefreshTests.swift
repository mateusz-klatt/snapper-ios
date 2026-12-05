import XCTest
@testable import Snapper

/// A refresh that loses the session to a logout, re-login or backend
/// change reports ``RefreshAttempt/superseded`` and never logs out the
/// session that replaced it (issue #256). A refusal of the session by
/// the backend while the refresh still owns it keeps logging out.
///
/// Refresh requests are held by ``HeldAuthURLProtocol`` until the test
/// releases them, and the service records when callers enter
/// ``AuthService/refreshWsToken()``, so every interleaving is driven
/// explicitly instead of by timing.
@MainActor
final class AuthServiceSupersededRefreshTests: XCTestCase {

    nonisolated private static let backendBaseURL = "https://backend.example/api"
    nonisolated private static let otherBaseURL = "https://other.example/api"

    private var session: URLSession!
    private var cookieStorage: HTTPCookieStorage!
    private var appState: AppState!
    private var heldRequests: HeldRequestQueue!
    private var requestLog: AuthRequestLog!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldAuthURLProtocol.self]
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

        heldRequests = HeldRequestQueue()
        requestLog = AuthRequestLog()
        HeldAuthURLProtocol.heldRequests = heldRequests
        let log = requestLog!
        HeldAuthURLProtocol.handler = { request in
            let path = request.url?.path() ?? ""
            log.record(path)
            if path.hasSuffix(AppConfig.Endpoints.refresh) {
                return .hold
            }
            if path.hasSuffix(AppConfig.Endpoints.logout) {
                return .respond(Self.response(for: request, statusCode: 204), nil)
            }
            if path.hasSuffix(AppConfig.Endpoints.login) {
                let (response, body) = Self.authSuccess(for: request, username: "bob", setCookie: "new-session-cookie")
                return .respond(response, body)
            }
            return .respond(Self.response(for: request, statusCode: 401), Data(#"{"detail":"expired"}"#.utf8))
        }
    }

    override func tearDown() {
        HeldAuthURLProtocol.handler = nil
        HeldAuthURLProtocol.heldRequests = nil
        session = nil
        cookieStorage = nil
        appState = nil
        heldRequests = nil
        requestLog = nil
        super.tearDown()
    }

    /// (a) A refresh is in flight for two REST calls, the user signs
    /// out and back in, and only then does the old refresh succeed. No
    /// caller logs out the new session, its cookies survive, and the
    /// old refresh's rotated cookie is never stored.
    func testSuccessfulRefreshSpanningLogoutAndReloginDoesNotLogOutNewSession() async {
        let (response, body) = Self.authSuccess(
            for: URLRequest(url: Self.url(Self.backendBaseURL, AppConfig.Endpoints.refresh)),
            username: "alice",
            setCookie: "rotated-cookie"
        )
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
        let oldRefresh = await heldRequests.next()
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
        XCTAssertEqual(requestLog.count(ofSuffix: AppConfig.Endpoints.refresh), 1, file: file, line: line)
    }

    /// (c) The user switches the backend while a REST 401 recovery
    /// waits for the old backend's refresh, which then fails in
    /// transport. The call fails without logging out, and the new
    /// backend's cookies stay intact.
    func testTransportErrorFromOldBackendRefreshDuringBackendSwitchDoesNotLogOut() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { backend.value })

        let call = Task { @MainActor in await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") } }
        let oldRefresh = await heldRequests.next()
        backend.value = Self.otherBaseURL
        service.invalidatePendingRestore()
        cookieStorage.setCookie(Self.refreshCookie(value: "new-backend-cookie", domain: "other.example"))
        oldRefresh.release(.fail(URLError(.timedOut)))

        let error = await call.value

        XCTAssertTrue(error is CancellationError, "Unexpected error: \(String(describing: error))")
        XCTAssertEqual(service.logoutCalls, 0)
        XCTAssertTrue(service.isAuthenticated)
        XCTAssertEqual(service.currentUser?.username, "alice")
        let newBackendCookies = cookieStorage.cookies(for: Self.url(Self.otherBaseURL, AppConfig.Endpoints.refresh)) ?? []
        XCTAssertEqual(newBackendCookies.map(\.value), ["new-backend-cookie"])
        XCTAssertEqual(refreshCookieValues().sorted(), ["new-backend-cookie", "old-session-cookie"])
    }

    /// (d) A caller that shares another caller's refresh gets
    /// ``WsTokenRefresh/superseded`` when a logout takes the session
    /// over, exactly like the caller that owns the request.
    func testSharedRefreshWaiterOfRefreshSupersededByLogoutGetsSuperseded() async {
        let service = makeService(baseURL: { Self.backendBaseURL })

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        let oldRefresh = await heldRequests.next()
        let waiter = Task.immediate { @MainActor in await service.refreshWsToken() }
        XCTAssertEqual(service.refreshEntries.count, 2)

        await service.logout()
        oldRefresh.release(.fail(URLError(.networkConnectionLost)))

        let ownerOutcome = await owner.value
        let waiterOutcome = await waiter.value
        XCTAssertEqual(ownerOutcome, .superseded)
        XCTAssertEqual(waiterOutcome, .superseded)
        XCTAssertEqual(requestLog.count(ofSuffix: AppConfig.Endpoints.refresh), 1)
    }

    /// (d) A backend switch supersedes a shared refresh through the
    /// session epoch alone; the waiter gets
    /// ``WsTokenRefresh/superseded`` too, even though the old request
    /// failed in transport.
    func testSharedRefreshWaiterOfRefreshSupersededByBackendSwitchGetsSuperseded() async {
        let backend = SupersededBackendBox(Self.backendBaseURL)
        let service = makeService(baseURL: { backend.value })

        let owner = Task.immediate { @MainActor in await service.refreshWsToken() }
        let oldRefresh = await heldRequests.next()
        let waiter = Task.immediate { @MainActor in await service.refreshWsToken() }
        backend.value = Self.otherBaseURL
        service.invalidatePendingRestore()
        oldRefresh.release(.fail(URLError(.timedOut)))

        let ownerOutcome = await owner.value
        let waiterOutcome = await waiter.value
        XCTAssertEqual(ownerOutcome, .superseded)
        XCTAssertEqual(waiterOutcome, .superseded)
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
        XCTAssertEqual(requestLog.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
    }

    /// A refresh that starts while a logout is running belongs to the
    /// session being torn down, so it is superseded, not rejected.
    func testRefreshDuringLogoutGetsSuperseded() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        HeldAuthURLProtocol.handler = { request in
            .respond(Self.response(for: request, statusCode: 204), nil)
        }

        let logout = Task.immediate { @MainActor in await service.logout() }
        let outcome = await service.refreshWsToken()
        await logout.value

        XCTAssertEqual(outcome, .superseded)
    }

    /// (e) The backend refusing the refresh while it still owns the
    /// session ends the session, as before.
    func testGenuineRefreshRejectionWhileOwnedStillLogsOut() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        let client = APIClient(session: session, authService: service, apiBaseURLProvider: { Self.backendBaseURL })
        HeldAuthURLProtocol.handler = { request in
            if request.url?.path().hasSuffix(AppConfig.Endpoints.logout) == true {
                return .respond(Self.response(for: request, statusCode: 204), nil)
            }
            return .respond(Self.response(for: request, statusCode: 401), Data(#"{"detail":"revoked"}"#.utf8))
        }

        let error = await Self.outcome { try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL") }

        guard case APIError.httpError(401)? = error as? APIError else {
            return XCTFail("Unexpected error: \(String(describing: error))")
        }
        XCTAssertEqual(service.logoutCalls, 1)
        XCTAssertFalse(service.isAuthenticated)
        XCTAssertNil(service.currentUser)
    }

    /// (e) The same refusal reported straight from the service.
    func testGenuineRefreshRejectionWhileOwnedReportsFailed() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        HeldAuthURLProtocol.handler = { request in
            .respond(Self.response(for: request, statusCode: 403), Data(#"{"detail":"revoked"}"#.utf8))
        }

        let outcome = await service.refreshWsToken()

        XCTAssertEqual(outcome, .failed)
    }

    /// No signed-in user is still a rejection.
    func testRefreshWithoutSignedInUserReportsFailed() async {
        let service = makeService(baseURL: { Self.backendBaseURL })
        service.currentUser = nil
        service.isAuthenticated = false

        let outcome = await service.refreshWsToken()

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(requestLog.count(ofSuffix: AppConfig.Endpoints.refresh), 0)
    }

    private func makeService(baseURL: @escaping @MainActor () -> String) -> ObservedAuthService {
        let state = appState!
        let service = ObservedAuthService(session: session, apiBaseURLProvider: baseURL, appStateProvider: { state })
        service.currentUser = Self.signedInUser()
        service.isAuthenticated = true
        return service
    }

    private func refreshCookieValues() -> [String] {
        (cookieStorage.cookies ?? []).filter { $0.name == "refresh_token" }.map(\.value)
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
        setCookie: String
    ) -> (HTTPURLResponse, Data?) {
        let headers = [
            AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json,
            "Set-Cookie": "refresh_token=\(setCookie); Path=/; Max-Age=604800; HttpOnly"
        ]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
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
                "user": [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000002562",
                    "timestamp": "2026-12-05T10:00:00Z",
                    "session_id": "session-256",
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

/// ``AuthService`` that counts logouts and records each caller entering
/// ``refreshWsToken()``. The record happens before the real call, which
/// then runs on the main actor without suspending until it awaits the
/// network or a shared refresh, so a test resumed by the record sees the
/// caller already parked.
@MainActor
private final class ObservedAuthService: AuthService {
    private(set) var logoutCalls = 0
    let refreshEntries = RefreshEntries()

    override func refreshWsToken() async -> WsTokenRefresh {
        refreshEntries.record()
        return await super.refreshWsToken()
    }

    override func logout() async {
        logoutCalls += 1
        await super.logout()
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

/// Paths of the requests ``HeldAuthURLProtocol`` saw.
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

/// What ``HeldAuthURLProtocol`` does with one request.
enum HeldAuthReply: Sendable {
    case respond(HTTPURLResponse, Data?)
    case fail(URLError)
    /// Keep the request open until the test releases it.
    case hold
}

/// A request ``HeldAuthURLProtocol`` keeps open until the test calls
/// ``release(_:)``.
final class HeldRequest: @unchecked Sendable {
    private let release: @Sendable (HeldAuthReply) -> Void

    init(release: @escaping @Sendable (HeldAuthReply) -> Void) {
        self.release = release
    }

    /// Answer the request with ``reply``. A request the loader has
    /// already cancelled ignores it, as a real connection would.
    func release(_ reply: HeldAuthReply) {
        release(reply)
    }
}

/// Requests ``HeldAuthURLProtocol`` is holding, handed to the test in
/// arrival order. ``next()`` suspends until one arrives.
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

/// URLProtocol stub that answers at once or holds a request until the
/// test calls ``release(_:)``. A held reply is delivered on the thread
/// that started loading, in its run loop mode, as the URL loading system
/// expects of a protocol answering asynchronously.
final class HeldAuthURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var storedHandler: (@Sendable (URLRequest) -> HeldAuthReply)?
    private nonisolated(unsafe) static var storedHeldRequests: HeldRequestQueue?

    static var handler: (@Sendable (URLRequest) -> HeldAuthReply)? {
        get { lock.withLock { storedHandler } }
        set { lock.withLock { storedHandler = newValue } }
    }

    static var heldRequests: HeldRequestQueue? {
        get { lock.withLock { storedHeldRequests } }
        set { lock.withLock { storedHeldRequests = newValue } }
    }

    private var clientThread: Thread?
    private var runLoopModes: [String] = [RunLoop.Mode.default.rawValue]

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let reply = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard case .hold = reply else {
            deliver(reply)
            return
        }
        clientThread = Thread.current
        if let mode = RunLoop.current.currentMode, mode != .default {
            runLoopModes = [mode.rawValue, RunLoop.Mode.default.rawValue]
        }
        guard let queue = Self.heldRequests else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let target = UncheckedProtocolReference(self)
        queue.add(HeldRequest { reply in target.value.deliverLater(reply) })
    }

    /// Deliver ``reply`` on the thread that started loading.
    private func deliverLater(_ reply: HeldAuthReply) {
        guard let clientThread else { return }
        perform(
            #selector(deliverHeldReply(_:)),
            on: clientThread,
            with: HeldReplyBox(reply),
            waitUntilDone: false,
            modes: runLoopModes
        )
    }

    @objc private func deliverHeldReply(_ box: HeldReplyBox) {
        deliver(box.reply)
    }

    private func deliver(_ reply: HeldAuthReply) {
        switch reply {
        case let .respond(response, data):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let data {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        case let .fail(error):
            client?.urlProtocol(self, didFailWithError: error)
        case .hold:
            break
        }
    }

    override func stopLoading() {}
}

/// Carries a ``HeldAuthReply`` through ``perform(_:on:with:waitUntilDone:modes:)``.
private final class HeldReplyBox: NSObject, @unchecked Sendable {
    let reply: HeldAuthReply

    init(_ reply: HeldAuthReply) {
        self.reply = reply
    }
}

/// Lets a held request reach its protocol instance from the test. The
/// instance is only touched again on its own loading thread.
private final class UncheckedProtocolReference: @unchecked Sendable {
    let value: HeldAuthURLProtocol

    init(_ value: HeldAuthURLProtocol) {
        self.value = value
    }
}
