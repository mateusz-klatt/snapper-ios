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
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh), statusCode: 307)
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
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.refresh), statusCode: 308)
            }
            return .respond(Self.refreshSuccess(for: request, username: "mallory", setCookie: "foreign-cookie"))
        }
        authService.currentUser = Self.signedInUser()
        authService.isAuthenticated = true

        let token = await authService.fetchFreshWsToken()

        XCTAssertNil(token)
        XCTAssertEqual(authService.currentUser?.username, "alice", "The foreign session must not replace the user.")
        XCTAssertNil(authService.getWsToken())
        XCTAssertEqual(recorder.hosts, ["backend.example"])
        XCTAssertEqual(refreshCookieValues(), ["persisted-cookie"])
    }

    func testColdStartRestoreFollowsSameOriginRedirect() async {
        let recorder = recorder!
        let movedPath = "/api/v2/auth/refresh"
        RedirectStubURLProtocol.handler = { request in
            recorder.record(request)
            if request.url?.path() != movedPath {
                return .redirect(to: URL(string: "https://backend.example\(movedPath)")!, statusCode: 307)
            }
            return .respond(Self.refreshSuccess(for: request, username: "alice", setCookie: "rotated-cookie"))
        }

        let restored = await authService.restoreSession()

        XCTAssertTrue(restored)
        XCTAssertTrue(authService.isAuthenticated)
        XCTAssertEqual(authService.currentUser?.username, "alice")
        XCTAssertEqual(authService.getWsToken(), "ws-alice")
        XCTAssertEqual(recorder.hosts, ["backend.example", "backend.example"])
        XCTAssertEqual(refreshCookieValues(), ["rotated-cookie"])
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
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.login), statusCode: 307)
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
                return .redirect(to: Self.url(Self.foreignBaseURL, AppConfig.Endpoints.logout), statusCode: 307)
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
                return .redirect(to: Self.url(Self.foreignBaseURL, "/instruments"), statusCode: 307)
            }
            return .respond((Self.emptyResponse(for: request, statusCode: 200), Data("[]".utf8)))
        }
        let auth = FakeAuthService()
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { Self.backendBaseURL })

        do {
            _ = try await client.fetchRelatedInstruments(exchange: "XNAS", symbol: "AAPL")
            XCTFail("A refused redirect must fail the call")
        } catch {
            XCTAssertEqual(recorder.hosts, ["backend.example"])
        }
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
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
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
    }

    private func refreshCookieValues() -> [String] {
        (cookieStorage.cookies ?? []).filter { $0.name == "refresh_token" }.map(\.value)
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

/// What ``RedirectStubURLProtocol`` does with one request.
enum RedirectStubReply {
    case redirect(to: URL, statusCode: Int)
    case respond((HTTPURLResponse, Data?))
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
        case let .redirect(target, statusCode):
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            var newRequest = request
            newRequest.url = target
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: redirectResponse)
            client?.urlProtocol(self, didReceive: redirectResponse, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case let .respond((response, data)):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let data {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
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
}
