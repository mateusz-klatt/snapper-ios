import XCTest
@testable import Snapper

/// ``AuthService/createContext(for:ifCurrent:identity:)``: a persisted
/// create's request is built only while its pin is current AND the
/// signed-in user is the record's user, in the same main-actor step that
/// builds the normalized URL, the CSRF token and the Cookie header
/// (snapper-ios #258).
@MainActor
final class AuthServiceCreateContextTests: XCTestCase {

    private let session = URLSession(configuration: .ephemeral)
    private var authService: AuthService!

    override func setUp() {
        super.setUp()
        let apiClient = MockAPIClient()
        apiClient.updateDefaultLanguageHandler = { _ in }
        let appState = AppState(
            userDefaults: UserDefaults(suiteName: "test.AuthServiceCreateContextTests.\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en"] },
            apiClientProvider: { apiClient }
        )
        appState.locale = .us
        authService = AuthService(
            session: session,
            apiBaseURLProvider: { "HTTPS://Backend.Example:443/%61pi/" },
            appStateProvider: { appState }
        )
        authService.currentUser = Self.user(publicId: PendingOrderFixture.identity)
        authService.isAuthenticated = true
    }

    override func tearDown() {
        authService = nil
        session.invalidateAndCancel()
        super.tearDown()
    }

    func testTheRecordsUserOnTheCurrentPinGetsABoundContext() throws {
        session.configuration.httpCookieStorage?.setCookie(try XCTUnwrap(HTTPCookie(properties: [
            .name: "access_token",
            .value: "alice-session",
            .domain: "backend.example",
            .path: "/",
        ])))
        let pin = authService.sessionPin()

        let context = authService.createContext(for: target(), ifCurrent: pin, identity: PendingOrderFixture.identity)

        XCTAssertEqual(context?.pin, pin)
        XCTAssertEqual(context?.url?.absoluteString, "https://backend.example/api\(AppConfig.Endpoints.orders)")
        XCTAssertEqual(context?.cookieHeader, "access_token=alice-session")
    }

    func testAnotherUserOnACurrentPinGetsNothing() {
        let pin = authService.sessionPin()
        authService.currentUser = Self.user(publicId: "user-0002")

        XCTAssertNil(authService.createContext(for: target(), ifCurrent: pin, identity: PendingOrderFixture.identity))
    }

    func testNoSignedInUserGetsNothing() {
        let pin = authService.sessionPin()
        authService.currentUser = nil

        XCTAssertNil(authService.createContext(for: target(), ifCurrent: pin, identity: PendingOrderFixture.identity))
    }

    func testAStalePinGetsNothing() {
        let stale = SessionPin(epoch: 99, generation: 99, baseURL: "HTTPS://Backend.Example:443/%61pi/")

        XCTAssertNil(authService.createContext(for: target(), ifCurrent: stale, identity: PendingOrderFixture.identity))
    }

    private func target() -> RequestTarget {
        var target = RequestTarget(
            endpoint: AppConfig.Endpoints.orders,
            method: "POST",
            cookieStorage: session.configuration.httpCookieStorage,
            clientBaseURL: { "" }
        )
        target.bindsSession = true
        return target
    }

    private static func user(publicId: String) -> UserProfile {
        UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: publicId,
            timestamp: Date(timeIntervalSince1970: 0),
            sessionId: "session-258",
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
