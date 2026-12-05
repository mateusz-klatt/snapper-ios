import XCTest
@testable import Snapper

@MainActor
final class LoginViewModelTests: XCTestCase {

    var mockAuthService: AuthService!
    var mockSession: URLSession!
    var injectedAppState: AppState!
    var loginLocaleMock: MockAPIClient!

    override func setUp() {
        super.setUp()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: configuration)

        loginLocaleMock = MockAPIClient()
        loginLocaleMock.updateDefaultLanguageHandler = { _ in }
        let mock = loginLocaleMock!
        injectedAppState = AppState(
            userDefaults: UserDefaults(suiteName: "test.LoginViewModelTests.\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { mock }
        )
        let state = injectedAppState!
        mockAuthService = AuthService(
            session: mockSession,
            appStateProvider: { state }
        )
    }

    override func tearDown() {
        mockAuthService = nil
        mockSession = nil
        injectedAppState = nil
        loginLocaleMock = nil
        MockURLProtocol.requestHandler = nil
        super.tearDown()
    }

    @MainActor
    func createViewModel() -> LoginViewModel {
        return LoginViewModel(authService: mockAuthService)
    }

    private func makeBackendDefaults() throws -> UserDefaults {
        let suiteName = "test.LoginViewModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    func testInitialState() async {
        let viewModel = await createViewModel()
        await MainActor.run {
            XCTAssertEqual(viewModel.username, "")
            XCTAssertEqual(viewModel.password, "")
            XCTAssertFalse(viewModel.isLoading)
            XCTAssertNil(viewModel.error)
            XCTAssertNil(viewModel.errorMessage(in: .en))
            XCTAssertFalse(viewModel.isAuthenticated)
        }
    }

    func testBackendDraftPrefillsBundledURLAndRestoresItAfterReset() throws {
        let store = BackendURLStore(userDefaults: try makeBackendDefaults())
        let bundledURL = AppConfig.AppConfiguration.load().baseURL
        let viewModel = LoginViewModel(authService: mockAuthService, backendURLStore: store)

        XCTAssertFalse(bundledURL.isEmpty)
        XCTAssertEqual(viewModel.backendDraft, bundledURL)
        XCTAssertEqual(viewModel.displayedBackendURL, bundledURL)
        XCTAssertFalse(viewModel.hasBackendOverride)

        let customURL = "https://custom.example.com"
        viewModel.backendDraft = customURL
        XCTAssertEqual(store.currentEffectiveURL().absoluteString, bundledURL)
        viewModel.saveBackendOverride(try XCTUnwrap(BackendURLStore.canonicalize(viewModel.backendDraft)))
        XCTAssertEqual(viewModel.displayedBackendURL, customURL)
        XCTAssertEqual(store.currentEffectiveURL().absoluteString, customURL)
        XCTAssertTrue(viewModel.hasBackendOverride)

        viewModel.backendDraft = "unfinished edit"
        viewModel.refillBackendDraft()
        XCTAssertEqual(viewModel.backendDraft, customURL)

        viewModel.resetBackendOverride()
        XCTAssertEqual(viewModel.backendDraft, bundledURL)
        XCTAssertEqual(viewModel.displayedBackendURL, bundledURL)
        XCTAssertEqual(store.currentEffectiveURL().absoluteString, bundledURL)
        XCTAssertFalse(viewModel.hasBackendOverride)
    }

    func testBackendDraftPrefillsPersistedOverride() throws {
        let defaults = try makeBackendDefaults()
        let customURL = "https://custom.example.com"
        defaults.set(customURL, forKey: BackendURLStore.userDefaultsKey)
        let store = BackendURLStore(userDefaults: defaults)
        let viewModel = LoginViewModel(authService: mockAuthService, backendURLStore: store)

        XCTAssertEqual(viewModel.backendDraft, customURL)
        XCTAssertEqual(viewModel.displayedBackendURL, customURL)
        XCTAssertTrue(viewModel.hasBackendOverride)
    }

    func testRefillBackendDraftReadsURLChangedAfterInit() throws {
        let store = BackendURLStore(userDefaults: try makeBackendDefaults())
        let viewModel = LoginViewModel(authService: mockAuthService, backendURLStore: store)
        let newURL = try XCTUnwrap(BackendURLStore.canonicalize("https://new.example.com"))
        store.saveOverride(newURL)

        viewModel.refillBackendDraft()

        XCTAssertEqual(viewModel.backendDraft, newURL.absoluteString)
        XCTAssertEqual(viewModel.displayedBackendURL, newURL.absoluteString)
        XCTAssertTrue(viewModel.hasBackendOverride)
    }

    func testSavingBundledBackendDraftClearsPersistedOverride() throws {
        let defaults = try makeBackendDefaults()
        defaults.set("https://custom.example.com", forKey: BackendURLStore.userDefaultsKey)
        let store = BackendURLStore(userDefaults: defaults)
        let bundledURL = store.bundledBaseURL().absoluteString
        guard let canonicalDefault = BackendURLStore.canonicalize(bundledURL) else {
            throw XCTSkip("The bundled URL cannot be saved under this build's URL policy.")
        }
        let viewModel = LoginViewModel(authService: mockAuthService, backendURLStore: store)
        viewModel.backendDraft = " \(canonicalDefault.absoluteString)/ "

        viewModel.saveBackendOverride(try XCTUnwrap(BackendURLStore.canonicalize(viewModel.backendDraft)))

        XCTAssertNil(defaults.string(forKey: BackendURLStore.userDefaultsKey))
        XCTAssertFalse(viewModel.hasBackendOverride)
        XCTAssertEqual(store.currentEffectiveURL().absoluteString, bundledURL)
        XCTAssertEqual(viewModel.backendDraft, bundledURL)
    }

    func testIsLoginEnabledWhenFieldsEmpty() async {
        let viewModel = await createViewModel()
        await MainActor.run {
            viewModel.username = ""
            viewModel.password = ""
            XCTAssertFalse(viewModel.isLoginEnabled)
        }
    }

    func testIsLoginEnabledWhenUsernameEmpty() async {
        let viewModel = await createViewModel()
        await MainActor.run {
            viewModel.username = ""
            viewModel.password = "password123"
            XCTAssertFalse(viewModel.isLoginEnabled)
        }
    }

    func testIsLoginEnabledWhenPasswordEmpty() async {
        let viewModel = await createViewModel()
        await MainActor.run {
            viewModel.username = "testuser"
            viewModel.password = ""
            XCTAssertFalse(viewModel.isLoginEnabled)
        }
    }

    func testIsLoginEnabledWhenBothFieldsFilled() async {
        let viewModel = await createViewModel()
        await MainActor.run {
            viewModel.username = "testuser"
            viewModel.password = "password123"
            XCTAssertTrue(viewModel.isLoginEnabled)
        }
    }

    func testIsLoginDisabledWhenLoading() async {
        let viewModel = await createViewModel()
        await MainActor.run {
            viewModel.username = "testuser"
            viewModel.password = "password123"
            viewModel.isLoading = true
            XCTAssertFalse(viewModel.isLoginEnabled)
        }
    }

    func testLoginSuccess() async {
        let viewModel = await createViewModel()
        let expectedLoginURL = viewModel.displayedBackendURL + AppConfig.apiPrefix + AppConfig.Endpoints.login

        var requestCount = 0
        MockURLProtocol.requestHandler = { request in
            requestCount += 1

            if requestCount == 1 {
                XCTAssertEqual(request.url?.absoluteString, expectedLoginURL)

                let json: [String: Any] = [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000000600",
                    "timestamp": "2025-01-01T00:00:00Z",
                    "session_id": "session-1",
                    "payload": [
                        "sequence_id": 1,
                        "public_id": "01961234-5678-7000-8000-000000000601",
                        "timestamp": "2025-01-01T00:00:00Z",
                        "session_id": "session-1",
                        "message": "Login successful",
                        "expires_in": 900,
                        "user": [
                            "sequence_id": 1,
                            "public_id": "01961234-5678-7000-8000-000000000602",
                            "timestamp": "2025-01-01T00:00:00Z",
                            "session_id": "session-1",
                            "username": "testuser",
                            "email": "test@example.com",
                            "role": "viewer",
                            "is_active": true,
                            "created_at": "2025-01-01T00:00:00Z"
                        ]
                    ]
                ]
                return MockURLProtocol.jsonResponse(statusCode: 200, json: json)
            } else {

                let json: [String: Any] = [
                    "sequence_id": 2,
                    "public_id": "01961234-5678-7000-8000-000000000700",
                    "timestamp": "2025-11-22T11:00:00Z",
                    "session_id": "session-1",
                    "payload": [
                        "sequence_id": 2,
                        "public_id": "01961234-5678-7000-8000-000000000701",
                        "timestamp": "2025-11-22T11:00:00Z",
                        "session_id": "session-1",
                        "message": "Token refreshed",
                        "ws_token": "ws_token_value",
                        "ws_token_exp": "2025-11-22T11:00:00Z",
                        "csrf_token": "csrf_value",
                        "user": [
                            "sequence_id": 1,
                            "public_id": "01961234-5678-7000-8000-000000000702",
                            "timestamp": "2025-01-01T00:00:00Z",
                            "session_id": "session-1",
                            "username": "testuser",
                            "email": "test@example.com",
                            "role": "viewer",
                            "is_active": true,
                            "created_at": "2025-01-01T00:00:00Z"
                        ]
                    ]
                ]
                return MockURLProtocol.jsonResponse(statusCode: 200, json: json)
            }
        }

        await MainActor.run {
            viewModel.username = "testuser"
            viewModel.password = "password123"
        }

        await viewModel.login()

        await MainActor.run {
            XCTAssertTrue(viewModel.isAuthenticated)
            XCTAssertNil(viewModel.error)
            XCTAssertNil(viewModel.errorMessage(in: .en))
            XCTAssertFalse(viewModel.isLoading)
            XCTAssertEqual(
                viewModel.password,
                "",
                "Plaintext password must be cleared from the view model after a successful login — the privacy policy promises this."
            )
        }
    }

    func testLoginInvalidCredentials() async {
        let viewModel = await createViewModel()

        MockURLProtocol.requestHandler = { request in
            MockURLProtocol.errorResponse(statusCode: 401, message: "Invalid credentials")
        }

        await MainActor.run {
            viewModel.username = "wronguser"
            viewModel.password = "wrongpass"
        }

        await viewModel.login()

        await MainActor.run {
            XCTAssertFalse(viewModel.isAuthenticated)
            XCTAssertEqual(viewModel.error, .serverDetail("Invalid credentials"))
            XCTAssertEqual(viewModel.errorMessage(in: .en), "Invalid credentials")
            XCTAssertFalse(viewModel.isLoading)
            XCTAssertEqual(
                viewModel.password,
                "",
                "Plaintext password must be cleared from the view model on auth failure too — the privacy policy promises 'success or failure'."
            )
        }
    }

    func testLoginNetworkError() async {
        let viewModel = await createViewModel()

        MockURLProtocol.requestHandler = { request in
            throw MockURLProtocol.networkError()
        }

        await MainActor.run {
            viewModel.username = "testuser"
            viewModel.password = "password123"
        }

        await viewModel.login()

        await MainActor.run {
            XCTAssertFalse(viewModel.isAuthenticated)
            if case .network = viewModel.error {
                /// network case carries the underlying error description.
            } else {
                XCTFail("Expected .network LoginViewError case, got \(String(describing: viewModel.error))")
            }
            let message = viewModel.errorMessage(in: .en)
            XCTAssertNotNil(message)
            XCTAssertTrue(message?.contains("Network") ?? false || message?.contains("errors.login.network") ?? false,
                          "Expected Network-tagged message, got: \(String(describing: message))")
            XCTAssertFalse(viewModel.isLoading)
        }
    }

    func testLoadingStateDuringLogin() async {
        let viewModel = await createViewModel()

        MockURLProtocol.requestHandler = { request in
            Thread.sleep(forTimeInterval: 0.1)
            return MockURLProtocol.jsonResponse(statusCode: 200, json: [
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000000800",
                "timestamp": "2025-01-01T00:00:00Z",
                "session_id": "session-1",
                "payload": [
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000000801",
                    "timestamp": "2025-01-01T00:00:00Z",
                    "session_id": "session-1",
                    "message": "Login successful",
                    "expires_in": 900,
                    "user": [
                        "sequence_id": 1,
                        "public_id": "01961234-5678-7000-8000-000000000802",
                        "timestamp": "2025-01-01T00:00:00Z",
                        "session_id": "session-1",
                        "username": "testuser",
                        "email": "test@example.com",
                        "role": "viewer",
                        "is_active": true,
                        "created_at": "2025-01-01T00:00:00Z"
                    ]
                ]
            ])
        }

        await MainActor.run {
            viewModel.username = "testuser"
            viewModel.password = "password123"
        }

        let loginTask = Task {
            await viewModel.login()
        }

        try? await Task.sleep(nanoseconds: 10_000_000)
        await MainActor.run {
            XCTAssertTrue(viewModel.isLoading)
        }

        await loginTask.value
        await MainActor.run {
            XCTAssertFalse(viewModel.isLoading)
        }
    }
}
