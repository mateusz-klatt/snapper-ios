import SwiftUI
import XCTest
@testable import Snapper

@MainActor
final class AuthServiceTests: XCTestCase {

    var authService: AuthService!

    override func setUp() async throws {
        try await super.setUp()
        authService = AuthService(session: .shared)
    }

    override func tearDown() async throws {
        authService = nil
        try await super.tearDown()
    }

    func testLoginResponseDecoding() throws {
        let json = """
        {
            "sequence_id": 1,
            "public_id": "01961234-5678-7000-8000-000000000001",
            "timestamp": "2025-01-01T00:00:00Z",
            "session_id": "session-1",
            "payload": {
                "sequence_id": 1,
                "public_id": "01961234-5678-7000-8000-000000000002",
                "timestamp": "2025-01-01T00:00:00Z",
                "session_id": "session-1",
                "message": "Login successful",
                "expires_in": 900,
                "user": {
                    "sequence_id": 1,
                    "public_id": "01961234-5678-7000-8000-000000000003",
                    "timestamp": "2025-01-01T00:00:00Z",
                    "session_id": "session-1",
                    "username": "testuser",
                    "email": "test@example.com",
                    "role": "viewer",
                    "is_active": true,
                    "created_at": "2025-01-01T00:00:00Z",
                    "effective_permissions": ["read:market_data", "read:ai_reviews"],
                    "delegate_public_id": null
                }
            }
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(LoginResponse.self, from: json)

        XCTAssertEqual(response.payload.message, "Login successful")
        XCTAssertEqual(response.payload.expiresIn, 900)
        XCTAssertEqual(response.payload.user.username, "testuser")
        XCTAssertEqual(response.payload.user.email, "test@example.com")
        XCTAssertEqual(response.payload.user.role, .viewer)
        XCTAssertEqual(response.payload.user.effectivePermissions, [.readMarketData, .readAiReviews])
    }

    func testErrorResponseDecoding() throws {
        let json = """
        {
            "detail": "Invalid credentials"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let response = try decoder.decode(ErrorResponse.self, from: json)

        XCTAssertEqual(response.detail, "Invalid credentials")
    }

    func testHasPermissionUsesEffectiveSessionPermissions() {
        authService.currentUser = makeUser(
            role: .viewer,
            effectivePermissions: [.readMarketData]
        )

        XCTAssertTrue(authService.hasPermission(.readMarketData))
        XCTAssertFalse(authService.hasPermission(.manageUsers))
    }

    func testHasPermissionDoesNotInferCapabilitiesFromRole() {
        authService.currentUser = makeUser(role: .admin, effectivePermissions: [])
        XCTAssertFalse(authService.hasPermission(.manageUsers))
        XCTAssertFalse(authService.hasPermission(.configureSystem))

        authService.currentUser = makeUser(
            role: .viewer,
            effectivePermissions: [.manageUsers]
        )
        XCTAssertTrue(authService.hasPermission(.manageUsers))
    }

    func testViewerPermissionSetIsFullReadOnlyOperatorAccess() {
        let viewerPermissions = rolePermissions[.viewer] ?? []
        XCTAssertEqual(
            Set(viewerPermissions),
            Set([
                .readAccountState,
                .readAiIntegration,
                .readAiReviews,
                .readBacktests,
                .readMarketData,
                .readMarketViews,
                .readNotifications,
                .readOrders,
                .readPositions,
                .readProcesses,
                .readScopeGrants,
                .readSignals,
                .readStrategies,
                .readSystemStatus,
                .manageNotificationDevices,
                .manageSelfAccount,
                .initializePnlAnchors,
            ])
        )

        authService.currentUser = makeUser(
            role: .viewer,
            effectivePermissions: viewerPermissions
        )

        XCTAssertFalse(authService.hasPermission(.createOrders))
        XCTAssertFalse(authService.hasPermission(.cancelOrders))
        XCTAssertFalse(authService.hasPermission(.managePositions))
        XCTAssertFalse(authService.hasPermission(.manageProcesses))
        XCTAssertFalse(authService.hasPermission(.configureStrategies))
        XCTAssertFalse(authService.hasPermission(.startStrategies))
        XCTAssertFalse(authService.hasPermission(.stopStrategies))
        XCTAssertFalse(authService.hasPermission(.createBacktestComparisons))
        XCTAssertFalse(authService.hasPermission(.manageBacktests))
        XCTAssertFalse(authService.hasPermission(.manageRuntimeDiagnostics))
        XCTAssertFalse(authService.hasPermission(.manageAiIntegration))
    }

    func testOperatorAndAdminPermissionSetsRetainTradingMutations() {
        for role in [UserRole.operatorRole, .admin] {
            authService.currentUser = makeUser(
                role: role,
                effectivePermissions: rolePermissions[role] ?? []
            )

            XCTAssertTrue(authService.hasPermission(.createOrders))
            XCTAssertTrue(authService.hasPermission(.cancelOrders))
            XCTAssertTrue(authService.hasPermission(.managePositions))
            XCTAssertTrue(authService.hasPermission(.configureStrategies))
            XCTAssertTrue(authService.hasPermission(.createBacktestComparisons))
            XCTAssertTrue(authService.hasPermission(.manageRuntimeDiagnostics))
        }
    }

    func testAuditorReadsAdministrativePagesWithoutMutationPermissions() {
        authService.currentUser = makeUser(
            role: .auditor,
            effectivePermissions: rolePermissions[.auditor] ?? []
        )

        XCTAssertTrue(authService.canAccess("admin"))
        XCTAssertTrue(authService.canAccess("settings"))
        XCTAssertTrue(authService.hasPermission(.readAllScopes))
        XCTAssertFalse(authService.hasPermission(.manageSelfAccount))
        XCTAssertFalse(authService.hasPermission(.manageUsers))
        XCTAssertFalse(authService.hasPermission(.configureSystem))
        XCTAssertFalse(authService.hasPermission(.createOrders))
        XCTAssertFalse(authService.hasPermission(.impersonateOperator))
    }

    func testAiReviewPrincipalsRetainHistoricalComparisonAndDiagnosticsAccess() {
        for role in [UserRole.aiReviewer, .aiDelegate] {
            authService.currentUser = makeUser(
                role: role,
                effectivePermissions: rolePermissions[role] ?? []
            )

            XCTAssertTrue(authService.hasPermission(.createBacktestComparisons))
            XCTAssertTrue(authService.hasPermission(.manageRuntimeDiagnostics))
            XCTAssertFalse(authService.hasPermission(.configureStrategies))
            XCTAssertFalse(authService.hasPermission(.startStrategies))
            XCTAssertFalse(authService.hasPermission(.stopStrategies))
        }
    }

    func testCanAccessUsesGeneratedResourceRequirements() {
        authService.currentUser = makeUser(role: .viewer, effectivePermissions: [])

        XCTAssertTrue(authService.canAccess("overview"))
        XCTAssertFalse(authService.canAccess("settings"))

        authService.currentUser = makeUser(
            role: .viewer,
            effectivePermissions: [.configureSystem]
        )
        XCTAssertTrue(authService.canAccess("settings"))
    }

    func testCanAccessRejectsUnknownResource() {
        authService.currentUser = makeUser(
            role: .admin,
            effectivePermissions: rolePermissions[.admin] ?? []
        )

        XCTAssertFalse(authService.canAccess("unknown-resource"))
    }

    func testCanAccessFailsClosedWhenEffectivePermissionsAreMissing() {
        authService.currentUser = makeUser(
            role: .admin,
            effectivePermissions: nil
        )

        XCTAssertFalse(authService.hasPermission(.readMarketData))
        XCTAssertFalse(authService.canAccess("market"))
        XCTAssertTrue(authService.canAccess("overview"))
    }

    func testVenueAccountsRequiresReadAccountStateRegardlessOfRole() {
        for role in allUserRoles {
            authService.currentUser = makeUser(
                role: role,
                effectivePermissions: [.readAccountState]
            )
            XCTAssertTrue(authService.hasPermission(.readAccountState))
            XCTAssertTrue(authService.canAccess("accounts"))
        }

        authService.currentUser = makeUser(role: .admin, effectivePermissions: [])
        XCTAssertFalse(authService.hasPermission(.readAccountState))
        XCTAssertFalse(authService.canAccess("accounts"))
    }

    func testCanAccessAiIntegrationRequiresReadPermission() {
        for role in allUserRoles {
            authService.currentUser = makeUser(
                role: role,
                effectivePermissions: [.readAiIntegration]
            )
            XCTAssertTrue(authService.canAccess("ai-integration"))
        }

        authService.currentUser = makeUser(role: .admin, effectivePermissions: [])
        XCTAssertFalse(authService.canAccess("ai-integration"))
    }

    /// The AI-review entry gate opens only when a surface can render:
    /// ``read:ai_reviews`` for the audit list, or a delegate identity with
    /// ``read:signals`` and ``submit:ai_review_decision`` for the pending
    /// inbox. Full truth table: ``AiReviewPermissionContractTests``.
    func testCanAccessAiReviewRequiresARenderableSurface() {
        authService.currentUser = makeUser(
            role: .viewer,
            effectivePermissions: [.readAiReviews]
        )
        XCTAssertTrue(authService.canAccess("ai-reviews"))

        authService.currentUser = makeUser(
            role: .aiDelegate,
            effectivePermissions: [.submitAiReviewDecision, .readSignals],
            delegatePublicId: "delegate-1"
        )
        XCTAssertTrue(
            authService.canAccess("ai-reviews"),
            "a delegate must reach the inbox it is the audience for"
        )

        authService.currentUser = makeUser(
            role: .aiDelegate,
            effectivePermissions: [.submitAiReviewDecision]
        )
        XCTAssertFalse(
            authService.canAccess("ai-reviews"),
            "decision rights without a delegate inbox have nothing to show"
        )

        authService.currentUser = makeUser(
            role: .aiResearcher,
            effectivePermissions: [.readMarketData]
        )
        XCTAssertFalse(
            authService.canAccess("ai-reviews"),
            "holding neither permission still fails closed"
        )
    }

    func testCanAccessBacktestsRequiresActiveWallet() {
        authService.currentUser = makeUser(
            role: .viewer,
            effectivePermissions: [.readBacktests]
        )
        XCTAssertFalse(authService.canAccess("backtests"))

        authService.currentUser = makeUser(
            role: .viewer,
            activeWalletPublicId: "wallet-1",
            effectivePermissions: [.readBacktests]
        )
        XCTAssertTrue(authService.canAccess("backtests"))

        authService.currentUser = makeUser(
            role: .admin,
            activeWalletPublicId: "wallet-1",
            effectivePermissions: []
        )
        XCTAssertFalse(authService.canAccess("backtests"))
    }

    func testPermissionAndResourceChecksReturnFalseWithoutUser() {
        authService.currentUser = nil

        XCTAssertFalse(authService.hasPermission(.readMarketData))
        XCTAssertFalse(authService.canAccess("overview"))
    }

    func testUnknownRoleDecodesWithoutGrantingAccessOrPermissions() throws {
        let json = """
        {
          "sequence_id": 1,
          "public_id": "01961234-5678-7000-8000-000000000101",
          "timestamp": "2026-01-01T00:00:00Z",
          "session_id": "test-session",
          "username": "future",
          "role": "future_observer",
          "is_active": true,
          "created_at": "2026-01-01T00:00:00Z",
          "effective_permissions": [
            "read:market_data",
            "read:users",
            "manage:desk_memberships",
            "read:ai_reviews"
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let user = try decoder.decode(UserProfile.self, from: Data(json.utf8))

        XCTAssertEqual(user.role.rawValue, "future_observer")
        XCTAssertFalse(user.role.isKnown)
        XCTAssertFalse(user.hasPermission(.readMarketData))
        XCTAssertFalse(AdminViewModel.canReadUsers(user: user))
        XCTAssertFalse(DeskViewModel.canManageMemberships(user: user))

        authService.currentUser = user
        authService.isAuthenticated = true
        defer {
            authService.currentUser = nil
            authService.isAuthenticated = false
        }
        XCTAssertFalse(authService.canUseAuthenticatedFeatures)
        XCTAssertFalse(authService.hasPermission(.readMarketData))
        XCTAssertFalse(authService.canAccess("overview"))
        XCTAssertFalse(authService.canAccess("ai-reviews"))
    }

    func testUnknownRoleEncodesRoundTripAndKnownCasesReportKnown() throws {
        let unknown = UserRole(rawValue: "future_observer")
        let encoded = try JSONEncoder().encode(unknown)
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"future_observer\"")
        let decoded = try JSONDecoder().decode(UserRole.self, from: encoded)
        XCTAssertEqual(decoded, unknown)
        XCTAssertFalse(decoded.isKnown)
        for role in UserRole.allCases {
            XCTAssertTrue(role.isKnown)
            let roundTripped = try JSONDecoder().decode(UserRole.self, from: JSONEncoder().encode(role))
            XCTAssertEqual(roundTripped, role)
        }
    }

    func testRootViewRendersUnrecognizedRoleScreenForUnknownRole() throws {
        let suite = "AuthServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(userDefaults: defaults)
        appState.locale = .us
        authService.currentUser = makeUser(
            role: UserRole(rawValue: "future_observer"),
            effectivePermissions: [.readMarketData]
        )
        authService.isAuthenticated = true
        defer {
            authService.currentUser = nil
            authService.isAuthenticated = false
        }
        let controller = UIHostingController(
            rootView: RootView()
                .environment(appState)
                .environmentObject(authService)
        )
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let hosted = UIWindow(windowScene: scene)
        hosted.rootViewController = controller
        hosted.makeKeyAndVisible()
        defer {
            hosted.isHidden = true
            hosted.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        XCTAssertFalse(authService.canUseAuthenticatedFeatures)
        XCTAssertEqual(controller.view.window, hosted)
    }

    private func makeUser(
        role: UserRole,
        activeWalletPublicId: String? = nil,
        effectivePermissions: [Permission]? = [],
        delegatePublicId: String? = nil
    ) -> UserProfile {
        UserProfile(
            type: nil,
            sequenceId: 0,
            publicId: "01961234-5678-7000-8000-000000000099",
            timestamp: Date(timeIntervalSince1970: 0),
            sessionId: "test-session",
            topic: nil,
            username: "testuser",
            email: "test@example.com",
            role: role,
            isActive: true,
            createdAt: Date(timeIntervalSince1970: 0),
            operatorPublicIds: nil,
            primaryOperatorPublicId: nil,
            activeWalletPublicId: activeWalletPublicId,
            defaultLanguage: nil,
            effectivePermissions: effectivePermissions,
            delegatePublicId: delegatePublicId
        )
    }

    private var allUserRoles: [UserRole] {
        [.aiResearcher, .aiReviewer, .aiDelegate, .viewer, .auditor, .operatorRole, .admin]
    }

}
