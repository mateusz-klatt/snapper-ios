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

    nonisolated private static let walletId = "01961234-5678-7000-8000-000000000238"

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)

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
    }

    override func tearDown() {
        authService = nil
        appState = nil
        recorder = nil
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

    private static func path(endingWith endpoint: String) -> String {
        URL(string: "\(AppConfig.apiBaseURL)\(endpoint)")?.path ?? endpoint
    }

    nonisolated private static func refreshSuccess(for request: URLRequest, wsToken: String) -> (HTTPURLResponse, Data?) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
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
                "ws_token_exp": "2026-12-05T10:15:00Z",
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
}
