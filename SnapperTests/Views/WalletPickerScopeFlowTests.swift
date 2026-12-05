import XCTest
@testable import Snapper

/// End-to-end tests of the picker's load-and-scope flow. Each test drives
/// ``WalletPicker.refreshWallets(viewModel:scoper:)``, the entry point
/// that both the appearance task and the Retry button call, against a
/// real ``AuthService`` on a stubbed URL session and a ``MockAPIClient``
/// wallet list. The tests cover the parts of the flow that service-only
/// tests miss: Retry scoping, late list responses, and the rollback
/// after a logout.
@MainActor
final class WalletPickerScopeFlowTests: XCTestCase {

    private var appState: AppState!
    private var userDefaults: UserDefaults!
    private var mockAPI: MockAPIClient!
    private var authService: AuthService!

    override func setUp() async throws {
        try await super.setUp()
        let suiteName = "WalletPickerScopeFlowTests-\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        userDefaults.removePersistentDomain(forName: suiteName)
        self.userDefaults = userDefaults
        let mockAPI = MockAPIClient()
        mockAPI.updateDefaultLanguageHandler = { _ in }
        self.mockAPI = mockAPI
        let appState = AppState(
            userDefaults: userDefaults,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { mockAPI }
        )
        self.appState = appState
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        authService = AuthService(
            session: URLSession(configuration: configuration),
            appStateProvider: { appState }
        )
        authService.currentUser = Self.testUser()
        authService.isAuthenticated = true
    }

    override func tearDown() async throws {
        MockURLProtocol.requestHandler = nil
        authService = nil
        appState = nil
        mockAPI = nil
        userDefaults = nil
        try await super.tearDown()
    }

    /// The first list fetch fails, and Retry then finds that the saved
    /// wallet is gone. The fallback wallet must become the backend scope
    /// as well as the persisted selection.
    func testRetryScopesBackendToFallbackSelection() async throws {
        appState.selectedWalletPublicId = "w-gone"
        let viewModel = WalletPickerViewModel(api: mockAPI, appState: appState)
        let requests = RecordedRequests()
        MockURLProtocol.requestHandler = { request in
            requests.append(request)
            return try Self.refreshResponse(for: request, activeWalletPublicId: "w-fallback")
        }

        mockAPI.fetchWalletsHandler = { throw APIError.httpError(503) }
        await WalletPicker.refreshWallets(viewModel: viewModel, scoper: authService)
        XCTAssertTrue(viewModel.shouldShowLoadError)
        XCTAssertTrue(requests.hints().isEmpty, "A failed list load must not send any wallet hint")

        let wallets = [Self.wallet("w-fallback"), Self.wallet("w-second")]
        mockAPI.fetchWalletsHandler = { wallets }
        await WalletPicker.refreshWallets(viewModel: viewModel, scoper: authService)

        XCTAssertEqual(requests.hints(), ["w-fallback"])
        XCTAssertEqual(authService.currentUser?.activeWalletPublicId, "w-fallback")
        XCTAssertEqual(appState.selectedWalletPublicId, "w-fallback")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "w-fallback")
    }

    /// The picker's list fetch starts before a refresh 404 evicts the
    /// selected wallet, and its response arrives after the hintless retry.
    /// The eviction empties the cache. That stale response must not
    /// restore the evicted wallet, and the rejected hint must not be sent
    /// again. The picker must not end on an empty list without Retry:
    /// it fetches the current list and scopes to the surviving wallet.
    func testLateListResponseCannotRestoreEvictedWallet() async throws {
        let evicted = Self.wallet("w-evicted")
        let survivor = Self.wallet("w-survivor")
        appState.availableWallets = [evicted]
        appState.selectedWalletPublicId = "w-evicted"
        let viewModel = WalletPickerViewModel(api: mockAPI, appState: appState)
        let gate = FetchGate()
        let fetches = RecordedRequests()
        mockAPI.fetchWalletsHandler = {
            await gate.enterAndWait()
            let index = fetches.append(URLRequest(url: URL(string: "https://example.invalid/wallets")!))
            return index == 1 ? [evicted, survivor] : [survivor]
        }
        let requests = RecordedRequests()
        MockURLProtocol.requestHandler = { request in
            let index = requests.append(request)
            if index == 1 {
                return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
            }
            let scoped: String? = index == 2 ? nil : "w-survivor"
            return try Self.refreshResponse(for: request, activeWalletPublicId: scoped)
        }

        let service = authService!
        let pickerTask = Task { @MainActor in
            await WalletPicker.refreshWallets(viewModel: viewModel, scoper: service)
        }
        await gate.waitUntilEntered()
        let selected = await authService.selectActiveWallet("w-evicted")
        XCTAssertFalse(selected)
        XCTAssertTrue(appState.availableWallets.isEmpty, "The eviction empties the cache")

        gate.release()
        await pickerTask.value

        XCTAssertEqual(fetches.count, 2, "The stale list is dropped and the current list is fetched once more")
        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["w-survivor"])
        XCTAssertEqual(appState.selectedWalletPublicId, "w-survivor")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "w-survivor")
        XCTAssertNil(viewModel.loadError)
        XCTAssertEqual(requests.hints(), ["w-evicted", "w-survivor"], "The rejected hint is never sent again")
        XCTAssertEqual(authService.currentUser?.activeWalletPublicId, "w-survivor")
        XCTAssertTrue(authService.isAuthenticated)
    }

    /// Same race, but the second wallet GET still returns the rejected
    /// wallet (for example from an HTTP cache). The rejected wallet must
    /// be neither cached nor sent again as a hint.
    func testRefetchStillContainingRejectedWalletIsNeitherCachedNorSent() async throws {
        let evicted = Self.wallet("w-evicted")
        let survivor = Self.wallet("w-survivor")
        appState.availableWallets = [evicted]
        appState.selectedWalletPublicId = "w-evicted"
        let viewModel = WalletPickerViewModel(api: mockAPI, appState: appState)
        let gate = FetchGate()
        let fetches = RecordedRequests()
        mockAPI.fetchWalletsHandler = {
            await gate.enterAndWait()
            fetches.append(URLRequest(url: URL(string: "https://example.invalid/wallets")!))
            return [evicted, survivor]
        }
        let requests = RecordedRequests()
        MockURLProtocol.requestHandler = { request in
            let index = requests.append(request)
            if index == 1 {
                return MockURLProtocol.errorResponse(statusCode: 404, message: "wallet not found")
            }
            let scoped: String? = index == 2 ? nil : "w-survivor"
            return try Self.refreshResponse(for: request, activeWalletPublicId: scoped)
        }

        let service = authService!
        let pickerTask = Task { @MainActor in
            await WalletPicker.refreshWallets(viewModel: viewModel, scoper: service)
        }
        await gate.waitUntilEntered()
        let selected = await authService.selectActiveWallet("w-evicted")
        XCTAssertFalse(selected)

        gate.release()
        await pickerTask.value

        XCTAssertEqual(fetches.count, 2)
        XCTAssertEqual(appState.availableWallets.map(\.publicId), ["w-survivor"])
        XCTAssertEqual(appState.selectedWalletPublicId, "w-survivor")
        XCTAssertEqual(requests.hints(), ["w-evicted", "w-survivor"], "The rejected hint is never sent again")
        XCTAssertEqual(authService.currentUser?.activeWalletPublicId, "w-survivor")
        let resent = await authService.selectActiveWallet("w-evicted")
        XCTAssertFalse(resent)
        XCTAssertEqual(requests.hints(), ["w-evicted", "w-survivor"])
    }

    /// A 401 on the appearance refresh logs out, and the logout empties
    /// the wallet list. The picker must not treat that as a reason to
    /// roll back and delete the valid saved preference.
    func testAppearance401KeepsSavedPreference() async throws {
        appState.selectedWalletPublicId = "w-saved"
        let viewModel = WalletPickerViewModel(api: mockAPI, appState: appState)
        let wallets = [Self.wallet("w-other"), Self.wallet("w-saved")]
        mockAPI.fetchWalletsHandler = { wallets }
        let requests = RecordedRequests()
        let logoutCount = RecordedRequests()
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                logoutCount.append(request)
                return MockURLProtocol.errorResponse(statusCode: 200, message: "logged out")
            }
            requests.append(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Invalid refresh token")
        }

        await WalletPicker.refreshWallets(viewModel: viewModel, scoper: authService)

        XCTAssertEqual(requests.hints(), ["w-saved"])
        XCTAssertEqual(logoutCount.count, 1)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertTrue(appState.availableWallets.isEmpty)
        XCTAssertEqual(appState.selectedWalletPublicId, "w-saved")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "w-saved")
    }

    /// A 401 that arrives after the load replaced an invisible saved
    /// wallet with a fallback keeps the fallback. The teardown is not
    /// evidence against the fallback wallet.
    func testAppearance401AfterFallbackKeepsFallbackPreference() async throws {
        appState.selectedWalletPublicId = "w-gone"
        let viewModel = WalletPickerViewModel(api: mockAPI, appState: appState)
        let wallets = [Self.wallet("w-fallback")]
        mockAPI.fetchWalletsHandler = { wallets }
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix(AppConfig.Endpoints.logout) == true {
                return MockURLProtocol.errorResponse(statusCode: 200, message: "logged out")
            }
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Invalid refresh token")
        }

        await WalletPicker.refreshWallets(viewModel: viewModel, scoper: authService)

        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertEqual(appState.selectedWalletPublicId, "w-fallback")
        XCTAssertEqual(userDefaults.string(forKey: "selected_wallet_public_id"), "w-fallback")
    }

    private static func wallet(_ publicId: String) -> WalletInfo {
        return WalletInfo(
            type: "wallet_info",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Date(timeIntervalSince1970: 0),
            sessionId: "session-wallet",
            topic: nil,
            label: publicId,
            description: nil,
            isPaper: false
        )
    }

    private static func testUser() -> UserProfile {
        return UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: "01961234-5678-7000-8000-000000000090",
            timestamp: Date(timeIntervalSince1970: 0),
            sessionId: "session-picker-flow",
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

    private nonisolated static func refreshResponse(
        for request: URLRequest,
        activeWalletPublicId: String?
    ) throws -> (HTTPURLResponse, Data?) {
        var user: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000000790",
            "timestamp": "2025-01-01T00:00:00Z",
            "session_id": "session-picker-flow",
            "username": "alice",
            "role": "viewer",
            "is_active": true,
            "created_at": "2025-01-01T00:00:00Z",
            "effective_permissions": ["read:backtests"]
        ]
        if let activeWalletPublicId {
            user["active_wallet_public_id"] = activeWalletPublicId
        }
        let json: [String: Any] = [
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000000791",
            "timestamp": "2025-11-22T11:00:00Z",
            "session_id": "session-picker-flow",
            "payload": [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000000792",
                "timestamp": "2025-11-22T11:00:00Z",
                "session_id": "session-picker-flow",
                "message": "Token refreshed",
                "ws_token": "picker-ws-token",
                "ws_token_exp": "2025-11-22T11:15:00Z",
                "csrf_token": "csrf",
                "user": user
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        )!
        return (response, data)
    }
}

/// Thread-safe log of the refresh requests the stubbed session received.
/// ``hints()`` returns the wallet hint of each request that carried one.
private final class RecordedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Data] = []

    @discardableResult
    func append(_ request: URLRequest) -> Int {
        let body = Self.readBody(from: request)
        return lock.withLock {
            bodies.append(body)
            return bodies.count
        }
    }

    var count: Int {
        lock.withLock { bodies.count }
    }

    func hints() -> [String] {
        let snapshot = lock.withLock { bodies }
        return snapshot.compactMap { body in
            guard !body.isEmpty,
                  let envelope = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let payload = envelope["payload"] as? [String: Any] else {
                return nil
            }
            return payload["active_wallet_public_id"] as? String
        }
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// Holds a stubbed wallet fetch in flight until the test releases it,
/// and lets the test wait until that fetch has started.
private final class FetchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            entered = true
            defer { enteredWaiter = nil }
            return enteredWaiter
        }
        waiter?.resume()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                releaseWaiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if entered { return true }
                enteredWaiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { releaseWaiter = nil }
            return releaseWaiter
        }
        waiter?.resume()
    }
}
