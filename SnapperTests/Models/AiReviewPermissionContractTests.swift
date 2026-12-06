import XCTest
@testable import Snapper

/// Authorization contract for the AI-review surfaces, pinned in one
/// place so a backend regeneration or a UI refactor cannot silently move
/// the gates.
///
/// **Server truth this file mirrors** (`snapper.server.ai_review_routes`,
/// `snapper.application.ai_review.service`):
///
/// - `POST /api/ai-reviews/{id}/decision` is admitted by the
///   decision-capability projector — the dedicated
///   `submit:ai_review_decision` permission (plus a deliberate legacy
///   scope-v1 compatibility branch that no app session can reach). The
///   service then resolves the CALLER'S USER to an `ai_delegates` row and
///   answers `not_authorized` (403) when that resolution fails or when no
///   scope grant covers the review's wallet + instrument. Holding
///   `create:orders` grants nothing here.
/// - `GET /api/ai-reviews/pending` is gated by `read:signals` AND
///   additionally 422s (`not_a_delegate`) whenever the principal carries
///   no `delegate_public_id`, because the snapshot is KEYED on the
///   delegate identity rather than on a permission. A permission alone
///   can therefore never open the inbox.
/// - `GET /api/ai-reviews` (the audit list) is gated by
///   `read:ai_reviews` and is scoped by operator membership, NOT by the
///   delegate identity.
///
/// The screen-entry gate starts from the generated
/// `anyPermission([readAiReviews, submitAiReviewDecision])` and narrows it
/// to the surfaces that can render: the audit list, or the delegate inbox
/// with decision rights. This matches Android's `Capabilities`.
@MainActor
final class AiReviewPermissionContractTests: XCTestCase {

    /// The role × permission truth table, read from the GENERATED
    /// `rolePermissions`. A regeneration that changes any grant relevant
    /// to the AI-review surfaces fails here first, before any gating
    /// code silently changes meaning.
    ///
    /// `aiReviewer` and `aiDelegate` both hold the decision permission
    /// but neither holds `read:ai_reviews`: they act on reviews, they do
    /// not audit them. `viewer` and `operatorRole` are the mirror image.
    /// Only `admin` holds both.
    func testRoleGrantTruthTableForAiReviewSurfaces() {
        let expected: [UserRole: (submit: Bool, createOrders: Bool, readAudit: Bool, readSignals: Bool)] = [
            .aiReviewer: (submit: true, createOrders: false, readAudit: false, readSignals: true),
            .aiDelegate: (submit: true, createOrders: true, readAudit: false, readSignals: true),
            .viewer: (submit: false, createOrders: false, readAudit: true, readSignals: true),
            .auditor: (submit: false, createOrders: false, readAudit: true, readSignals: true),
            .operatorRole: (submit: false, createOrders: true, readAudit: true, readSignals: true),
            .admin: (submit: true, createOrders: true, readAudit: true, readSignals: true),
        ]

        for (role, row) in expected {
            let granted = Set(rolePermissions[role] ?? [])
            XCTAssertEqual(
                granted.contains(.submitAiReviewDecision),
                row.submit,
                "submit:ai_review_decision grant drifted for \(role)"
            )
            XCTAssertEqual(
                granted.contains(.createOrders),
                row.createOrders,
                "create:orders grant drifted for \(role)"
            )
            XCTAssertEqual(
                granted.contains(.readAiReviews),
                row.readAudit,
                "read:ai_reviews grant drifted for \(role)"
            )
            XCTAssertEqual(
                granted.contains(.readSignals),
                row.readSignals,
                "read:signals grant drifted for \(role)"
            )
        }
    }

    /// `create:orders` is NOT the decision gate. The backend moved the
    /// write onto the dedicated capability, so an order-creating
    /// principal that lacks it must not be offered the controls.
    func testCreateOrdersDoesNotImplyDecisionCapability() {
        let operatorPermissions = Set(rolePermissions[.operatorRole] ?? [])
        XCTAssertTrue(operatorPermissions.contains(.createOrders))
        XCTAssertFalse(
            operatorPermissions.contains(.submitAiReviewDecision),
            "an operator can place orders but must not be able to veto a review"
        )
    }

    /// The pending inbox needs the delegate IDENTITY as well as
    /// `read:signals`. Every permission-only combination fails closed,
    /// and an empty identity string is treated as absent.
    func testPendingInboxRequiresDelegateIdentityAndReadSignals() {
        XCTAssertTrue(
            AiReviewsViewModel.showsPendingInbox(delegatePublicId: "delegate-1", canReadSignals: true)
        )
        XCTAssertFalse(
            AiReviewsViewModel.showsPendingInbox(delegatePublicId: nil, canReadSignals: true),
            "read:signals alone cannot open a delegate-keyed snapshot (backend 422 not_a_delegate)"
        )
        XCTAssertFalse(
            AiReviewsViewModel.showsPendingInbox(delegatePublicId: "delegate-1", canReadSignals: false)
        )
        XCTAssertFalse(
            AiReviewsViewModel.showsPendingInbox(delegatePublicId: "", canReadSignals: true),
            "an empty identity is not an identity"
        )
        XCTAssertFalse(
            AiReviewsViewModel.showsPendingInbox(delegatePublicId: " \n", canReadSignals: true),
            "a blank identity is not an identity, matching Android's isNullOrBlank"
        )
        XCTAssertFalse(
            AiReviewsViewModel.showsPendingInbox(delegatePublicId: nil, canReadSignals: false)
        )
    }

    /// The ViewModel resolves the inbox predicate LIVE from the session
    /// so a re-login as a different principal, or a delegate row being
    /// revoked, takes effect without recreating the screen.
    func testViewModelResolvesInboxPredicateFromLiveSession() {
        let identity = MutableBox<String?>(nil)
        let signals = MutableBox<Bool>(false)
        let viewModel = AiReviewsViewModel(
            api: MockAPIClient(),
            appState: AppState(
                userDefaults: UserDefaults(suiteName: "AiReviewPermissionContractTests-\(UUID().uuidString)")!,
                preferredLanguagesProvider: { ["en-US"] }
            ),
            delegatePublicId: { identity.value },
            canReadSignals: { signals.value },
            canSubmitDecision: { false }
        )

        XCTAssertFalse(viewModel.showsPendingInbox)
        identity.value = "delegate-1"
        XCTAssertFalse(viewModel.showsPendingInbox, "identity without read:signals is not enough")
        signals.value = true
        XCTAssertTrue(viewModel.showsPendingInbox)
        identity.value = nil
        XCTAssertFalse(viewModel.showsPendingInbox, "losing the delegate row closes the inbox")
    }

    /// The decision controls are gated on `submit:ai_review_decision` —
    /// the ALIGNED contract. This matches the backend projector that
    /// admits the write; gating on anything else (historically
    /// `create:orders`) would offer buttons the server rejects, or hide
    /// buttons the server would accept.
    func testDecisionControlsGateOnSubmitAiReviewDecision() {
        let canSubmit = MutableBox<Bool>(false)
        let viewModel = AiReviewsViewModel(
            api: MockAPIClient(),
            appState: AppState(
                userDefaults: UserDefaults(suiteName: "AiReviewPermissionContractTests-\(UUID().uuidString)")!,
                preferredLanguagesProvider: { ["en-US"] }
            ),
            delegatePublicId: { "delegate-1" },
            canReadSignals: { true },
            canSubmitDecision: { canSubmit.value }
        )

        XCTAssertFalse(viewModel.canSubmitDecisions)
        canSubmit.value = true
        XCTAssertTrue(viewModel.canSubmitDecisions)
    }

    /// The screen-entry requirement is the generated any-of, distinct
    /// from both the inbox predicate and the decision gate. Pinning the
    /// generated value catches a regeneration that narrows it.
    func testScreenEntryRequirementIsGeneratedAnyPermission() throws {
        let requirement = try XCTUnwrap(resourceRequirements["ai-reviews"])
        guard case .anyPermission(let permissions) = requirement else {
            return XCTFail("ai-reviews must stay an any-of permission requirement")
        }
        XCTAssertEqual(Set(permissions), Set([.readAiReviews, .submitAiReviewDecision]))
    }

    /// The pure entry predicate: the audit permission opens the screen on
    /// its own; otherwise the session needs the delegate inbox (identity
    /// plus `read:signals`) AND `submit:ai_review_decision`.
    func testShowsEntryTruthTable() {
        let cases: [(audit: Bool, delegate: String?, signals: Bool, submit: Bool, expected: Bool)] = [
            (true, nil, false, false, true),
            (true, "delegate-1", true, true, true),
            (false, "delegate-1", true, true, true),
            (false, nil, true, true, false),
            (false, "", true, true, false),
            (false, "   ", true, true, false),
            (false, "delegate-1", false, true, false),
            (false, "delegate-1", true, false, false),
            (false, nil, false, true, false),
            (false, nil, false, false, false),
        ]
        for row in cases {
            XCTAssertEqual(
                AiReviewsViewModel.showsEntry(
                    canReadAudit: row.audit,
                    delegatePublicId: row.delegate,
                    canReadSignals: row.signals,
                    canSubmitDecision: row.submit
                ),
                row.expected,
                "audit=\(row.audit) delegate=\(row.delegate ?? "nil") signals=\(row.signals) submit=\(row.submit)"
            )
        }
    }

    /// Entry-gate behavior end to end through `AuthService.canAccess`.
    func testEntryGateFollowsServerPermissionsAndDelegateIdentity() {
        let authService = AuthService(session: .shared)

        authService.currentUser = Self.makeUser(
            role: .viewer,
            delegatePublicId: nil,
            effectivePermissions: [.readAiReviews]
        )
        XCTAssertTrue(authService.canAccess("ai-reviews"), "read:ai_reviews alone opens the audit list")

        authService.currentUser = Self.makeUser(
            role: .aiReviewer,
            delegatePublicId: nil,
            effectivePermissions: [.submitAiReviewDecision, .readSignals]
        )
        XCTAssertFalse(
            authService.canAccess("ai-reviews"),
            "a non-delegate with decision rights has no surface to render"
        )

        authService.currentUser = Self.makeUser(
            role: .aiDelegate,
            delegatePublicId: "delegate-1",
            effectivePermissions: [.submitAiReviewDecision, .readSignals]
        )
        XCTAssertTrue(authService.canAccess("ai-reviews"), "a delegate with inbox and decision rights opens the inbox")

        authService.currentUser = Self.makeUser(
            role: .aiDelegate,
            delegatePublicId: "delegate-1",
            effectivePermissions: [.submitAiReviewDecision]
        )
        XCTAssertFalse(
            authService.canAccess("ai-reviews"),
            "a delegate without read:signals cannot load the inbox"
        )

        authService.currentUser = Self.makeUser(
            role: .aiDelegate,
            delegatePublicId: "",
            effectivePermissions: [.submitAiReviewDecision, .readSignals]
        )
        XCTAssertFalse(authService.canAccess("ai-reviews"), "an empty delegate identity is no delegate")

        authService.currentUser = Self.makeUser(
            role: .aiDelegate,
            delegatePublicId: "delegate-1",
            effectivePermissions: [.readSignals]
        )
        XCTAssertFalse(
            authService.canAccess("ai-reviews"),
            "being a delegate does not by itself satisfy the entry requirement"
        )

        authService.currentUser = Self.makeUser(
            role: .admin,
            delegatePublicId: nil,
            effectivePermissions: []
        )
        XCTAssertFalse(authService.canAccess("ai-reviews"), "the role never gates; only effective permissions do")
    }

    /// Issue #283: the Decisions segment follows `read:ai_reviews` in the
    /// server effective permissions, never the role. A pure delegate sees
    /// only Pending, an admin without a delegate row only Decisions, and an
    /// admin-role session whose effective permissions omit the grant no
    /// Decisions at all.
    func testSegmentsFollowEffectivePermissionsNotRole() {
        let authService = AuthService(session: .shared)
        let viewModel = AiReviewsViewModel(
            api: MockAPIClient(),
            appState: AppState(
                userDefaults: UserDefaults(suiteName: "AiReviewPermissionContractTests-\(UUID().uuidString)")!,
                preferredLanguagesProvider: { ["en-US"] }
            ),
            delegatePublicId: { authService.currentUser?.delegatePublicId },
            canReadSignals: { authService.hasPermission(.readSignals) },
            canSubmitDecision: { authService.hasPermission(.submitAiReviewDecision) },
            canReadAudit: { authService.hasPermission(.readAiReviews) }
        )

        authService.currentUser = Self.makeUser(
            role: .aiDelegate,
            delegatePublicId: "delegate-1",
            effectivePermissions: [.submitAiReviewDecision, .readSignals]
        )
        XCTAssertEqual(viewModel.segments, [.pending], "a pure delegate sees only its inbox")

        authService.currentUser = Self.makeUser(
            role: .admin,
            delegatePublicId: nil,
            effectivePermissions: rolePermissions[.admin] ?? []
        )
        XCTAssertEqual(viewModel.segments, [.decisions], "an admin keeps the decision history")

        authService.currentUser = Self.makeUser(
            role: .admin,
            delegatePublicId: "delegate-1",
            effectivePermissions: [.submitAiReviewDecision, .readSignals]
        )
        XCTAssertEqual(viewModel.segments, [.pending], "the admin role alone does not grant the history")
    }

    private static func makeUser(
        role: UserRole,
        delegatePublicId: String?,
        effectivePermissions: [Permission]
    ) -> UserProfile {
        return UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: "user-1",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-test",
            topic: nil,
            username: "principal",
            email: nil,
            role: role,
            isActive: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            operatorPublicIds: nil,
            primaryOperatorPublicId: nil,
            activeWalletPublicId: nil,
            defaultLanguage: nil,
            effectivePermissions: effectivePermissions,
            delegatePublicId: delegatePublicId
        )
    }
}

/// Minimal mutable cell so a test can flip what the ViewModel's live
/// permission closures observe between assertions.
private final class MutableBox<Value>: @unchecked Sendable {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}
