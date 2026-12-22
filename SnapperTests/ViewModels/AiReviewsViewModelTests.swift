import XCTest
@testable import Snapper

private struct AiReviewsUnexpectedError: Error {}

@MainActor
final class AiReviewsViewModelTests: XCTestCase {

    private var mockAPI: MockAPIClient!
    private var appState: AppState!

    override func setUp() {
        super.setUp()
        mockAPI = MockAPIClient()
        appState = AppState(
            userDefaults: UserDefaults(suiteName: "AiReviewsViewModelTests-\(UUID().uuidString)")!,
            preferredLanguagesProvider: { ["en-US"] }
        )
    }

    override func tearDown() {
        mockAPI = nil
        appState = nil
        super.tearDown()
    }

    /// Non-delegate session (the pre-inbox behavior): audit list only.
    private func makeViewModel(canReadAudit: Bool = true) -> AiReviewsViewModel {
        return AiReviewsViewModel(
            api: mockAPI,
            appState: appState,
            delegatePublicId: { nil },
            canReadSignals: { false },
            canSubmitDecision: { false },
            canReadAudit: { canReadAudit }
        )
    }

    /// Delegate session with the inbox open.
    private func makeDelegateViewModel(
        delegatePublicId: String? = "delegate-1",
        canReadSignals: Bool = true,
        canSubmitDecision: Bool = true,
        canReadAudit: Bool = true
    ) -> AiReviewsViewModel {
        return AiReviewsViewModel(
            api: mockAPI,
            appState: appState,
            delegatePublicId: { delegatePublicId },
            canReadSignals: { canReadSignals },
            canSubmitDecision: { canSubmitDecision },
            canReadAudit: { canReadAudit }
        )
    }

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeReview(
        reviewPublicId: String,
        decision: String? = "approve",
        status: String = "resolved_approved"
    ) -> AdminAiReviewItem {
        return AdminAiReviewItem(
            reviewPublicId: reviewPublicId,
            strategyPublicId: "strategy-1",
            userPublicId: "user-1",
            operatorPublicId: "operator-1",
            walletPublicId: "wallet-1",
            instrumentPublicId: "instrument-1",
            selectedDelegatePublicId: "delegate-1",
            respondingDelegatePublicId: nil,
            instrument: nil,
            status: status,
            decision: decision,
            rationale: "momentum confirmed",
            resolutionMode: nil,
            dispatchVersion: 1,
            createdAt: Self.baseTimestamp,
            resolvedAt: Self.baseTimestamp,
            deadline: Self.baseTimestamp,
            signalEnvelope: nil
        )
    }

    private func makePending(
        reviewPublicId: String,
        instrument: String? = "BTC/USD",
        status: String = "pending"
    ) -> PendingReviewSummaryItem {
        return PendingReviewSummaryItem(
            reviewPublicId: reviewPublicId,
            selectedDelegatePublicId: "delegate-1",
            walletPublicId: "wallet-1",
            dispatchVersion: 1,
            status: status,
            deadline: Self.baseTimestamp.addingTimeInterval(3600),
            fanoutAfter: Self.baseTimestamp,
            instrument: instrument,
            signalEnvelope: nil,
            canDecide: true
        )
    }

    private func makeDecisionResponse(
        success: Bool,
        errorCode: String? = nil,
        message: String = "decision recorded"
    ) -> AiReviewDecisionResponse {
        return AiReviewDecisionResponse(
            success: success,
            errorCode: errorCode,
            message: message,
            details: JsonObject()
        )
    }

    /// Prime a delegate VM with one audit row and one pending row, then
    /// install counting handlers so a post-mutation reload is observable
    /// without the feeds changing underneath.
    @discardableResult
    private func primeDelegate(
        viewModel: AiReviewsViewModel,
        pendingIds: [String] = ["r-1"]
    ) async -> AiReviewsReloadCounter {
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        let pending = pendingIds.map { makePending(reviewPublicId: $0) }
        mockAPI.fetchAiReviewsHandler = { reviews }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }
        await viewModel.load()
        let counter = AiReviewsReloadCounter()
        mockAPI.fetchPendingAiReviewsHandler = {
            await counter.increment()
            return PendingReviewListResponse(items: pending, count: pending.count)
        }
        return counter
    }

    func testInitialStateIsEmpty() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.reviews.isEmpty)
        XCTAssertTrue(viewModel.pending.isEmpty)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertNil(viewModel.loadError)
        XCTAssertNil(viewModel.pendingLoadError)
        XCTAssertNil(viewModel.currentSubmitAlert)
        XCTAssertFalse(viewModel.showsPendingInbox)
        XCTAssertFalse(viewModel.canSubmitDecisions)
    }

    func testLoadHappyPathPopulatesReviews() async {
        let viewModel = makeViewModel()
        let review = makeReview(reviewPublicId: "r-1")
        mockAPI.fetchAiReviewsHandler = { [review] }
        await viewModel.load()
        XCTAssertEqual(viewModel.reviews.count, 1)
        XCTAssertEqual(viewModel.reviews.first?.decision, "approve")
        XCTAssertNil(viewModel.loadError)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testLoadFailureSetsTypedLoadError() async {
        let viewModel = makeViewModel()
        mockAPI.fetchAiReviewsHandler = { throw APIError.httpError(503) }
        await viewModel.load()
        XCTAssertTrue(viewModel.reviews.isEmpty)
        guard case .httpError(let code) = viewModel.loadError else {
            return XCTFail("Expected httpError, got \(String(describing: viewModel.loadError))")
        }
        XCTAssertEqual(code, 503)
    }

    func testLoadNonAPIErrorFallsBackToInvalidResponse() async {
        let viewModel = makeViewModel()
        mockAPI.fetchAiReviewsHandler = { throw AiReviewsUnexpectedError() }
        await viewModel.load()
        guard case .invalidResponse = viewModel.loadError else {
            return XCTFail("Expected invalidResponse fallback, got \(String(describing: viewModel.loadError))")
        }
    }

    func testLoadClearsPreviousError() async {
        let viewModel = makeViewModel()
        mockAPI.fetchAiReviewsHandler = { throw APIError.httpError(500) }
        await viewModel.load()
        XCTAssertNotNil(viewModel.loadError)

        let review = makeReview(reviewPublicId: "r-1")
        mockAPI.fetchAiReviewsHandler = { [review] }
        await viewModel.load()
        XCTAssertNil(viewModel.loadError)
        XCTAssertEqual(viewModel.reviews.count, 1)
    }

    func testLoadFailurePreservesCachedData() async {
        let viewModel = makeViewModel()
        let review = makeReview(reviewPublicId: "r-1")
        mockAPI.fetchAiReviewsHandler = { [review] }
        await viewModel.load()
        XCTAssertEqual(viewModel.reviews.count, 1)

        mockAPI.fetchAiReviewsHandler = { throw APIError.httpError(503) }
        await viewModel.load()
        XCTAssertEqual(viewModel.reviews.count, 1, "Cached list must survive a failed refresh")
        XCTAssertNotNil(viewModel.loadError)
    }

    /// A non-delegate session must never touch the delegate-keyed
    /// endpoint — it would 422 server-side.
    func testNonDelegateSessionNeverFetchesPendingInbox() async {
        let viewModel = makeViewModel()
        let counter = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            await counter.increment()
            return PendingReviewListResponse(items: [], count: 0)
        }

        await viewModel.load()

        let calls = await counter.value
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(viewModel.pending.isEmpty)
        XCTAssertNil(viewModel.pendingLoadError)
    }

    func testDelegateSessionLoadsBothFeeds() async {
        let viewModel = makeDelegateViewModel()
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        let pending = [makePending(reviewPublicId: "r-1"), makePending(reviewPublicId: "r-2")]
        mockAPI.fetchAiReviewsHandler = { reviews }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }

        await viewModel.load()

        XCTAssertTrue(viewModel.showsPendingInbox)
        XCTAssertEqual(viewModel.reviews.count, 1)
        XCTAssertEqual(viewModel.pending.map(\.reviewPublicId), ["r-1", "r-2"])
        XCTAssertNil(viewModel.loadError)
        XCTAssertNil(viewModel.pendingLoadError)
    }

    /// A delegate that also holds `read:ai_reviews` can still see its
    /// audit fetch fail while the inbox loads fine. The two feeds must
    /// commit independently.
    func testPendingSurvivesAuditFetchFailure() async {
        let viewModel = makeDelegateViewModel()
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = { throw APIError.serverError("insufficient permissions") }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.pending.count, 1)
        XCTAssertNil(viewModel.pendingLoadError)
        XCTAssertNotNil(viewModel.loadError)
        XCTAssertTrue(viewModel.reviews.isEmpty)
    }

    /// Issue #283: a pure delegate (`submit:ai_review_decision` and
    /// `read:signals`, no `read:ai_reviews`) must never request the audit
    /// list, which would 403. It sees the inbox alone, with no Decisions
    /// segment and no load error.
    func testDelegateWithoutAuditPermissionNeverFetchesAuditList() async {
        let viewModel = makeDelegateViewModel(canReadAudit: false)
        let auditCalls = AiReviewsReloadCounter()
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = {
            await auditCalls.increment()
            throw APIError.httpError(403)
        }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }

        await viewModel.load()
        await viewModel.load()

        let calls = await auditCalls.value
        XCTAssertEqual(calls, 0, "GET /api/ai-reviews is never requested without read:ai_reviews")
        XCTAssertEqual(viewModel.pending.map(\.reviewPublicId), ["r-1"])
        XCTAssertNil(viewModel.loadError)
        XCTAssertNil(viewModel.pendingLoadError)
        XCTAssertTrue(viewModel.reviews.isEmpty)
        XCTAssertFalse(viewModel.showsDecisions)
        XCTAssertEqual(viewModel.segments, [.pending])
    }

    /// Admin and other non-delegate sessions holding `read:ai_reviews`
    /// keep the audit list exactly as before: it is fetched, and it is
    /// the only segment, so no picker is shown.
    func testAuditOnlySessionStillFetchesAuditList() async {
        let viewModel = makeViewModel()
        let auditCalls = AiReviewsReloadCounter()
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        mockAPI.fetchAiReviewsHandler = {
            await auditCalls.increment()
            return reviews
        }

        await viewModel.load()

        let calls = await auditCalls.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(viewModel.reviews.map(\.reviewPublicId), ["audit-1"])
        XCTAssertNil(viewModel.loadError)
        XCTAssertEqual(viewModel.segments, [.decisions])
    }

    /// A delegate that also holds `read:ai_reviews` gets both feeds and
    /// both segments.
    func testDelegateWithAuditPermissionGetsBothSegments() async {
        let viewModel = makeDelegateViewModel(canReadAudit: true)
        await primeDelegate(viewModel: viewModel)

        XCTAssertEqual(viewModel.segments, [.pending, .decisions])
        XCTAssertEqual(viewModel.reviews.map(\.reviewPublicId), ["audit-1"])
        XCTAssertEqual(viewModel.pending.map(\.reviewPublicId), ["r-1"])
    }

    /// A session with neither surface requests nothing at all.
    func testSessionWithoutAnySurfaceRequestsNothing() async {
        let viewModel = makeViewModel(canReadAudit: false)
        let calls = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = {
            await calls.increment()
            return []
        }
        mockAPI.fetchPendingAiReviewsHandler = {
            await calls.increment()
            return PendingReviewListResponse(items: [], count: 0)
        }

        await viewModel.load()

        let count = await calls.value
        XCTAssertEqual(count, 0)
        XCTAssertEqual(viewModel.segments, [])
        XCTAssertNil(viewModel.loadError)
    }

    /// Losing `read:ai_reviews` while the screen is open clears the audit
    /// rows and any audit error on the next load, without a request.
    func testLosingAuditPermissionClearsReviewsOnNextLoad() async {
        let canAudit = MutablePermission(true)
        let viewModel = AiReviewsViewModel(
            api: mockAPI,
            appState: appState,
            delegatePublicId: { "delegate-1" },
            canReadSignals: { true },
            canSubmitDecision: { true },
            canReadAudit: { canAudit.value }
        )
        await primeDelegate(viewModel: viewModel)
        XCTAssertEqual(viewModel.reviews.count, 1)
        XCTAssertEqual(viewModel.segments, [.pending, .decisions])

        let auditCalls = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = {
            await auditCalls.increment()
            throw APIError.httpError(403)
        }
        canAudit.value = false
        await viewModel.load()

        let calls = await auditCalls.value
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(viewModel.reviews.isEmpty)
        XCTAssertNil(viewModel.loadError)
        XCTAssertEqual(viewModel.segments, [.pending])
    }

    /// The segment set for every combination of the two surfaces.
    func testSegmentsForEachPermissionCombination() {
        XCTAssertEqual(AiReviewsViewModel.segments(showsPendingInbox: true, canReadAudit: true), [.pending, .decisions])
        XCTAssertEqual(AiReviewsViewModel.segments(showsPendingInbox: true, canReadAudit: false), [.pending])
        XCTAssertEqual(AiReviewsViewModel.segments(showsPendingInbox: false, canReadAudit: true), [.decisions])
        XCTAssertEqual(AiReviewsViewModel.segments(showsPendingInbox: false, canReadAudit: false), [])
    }

    /// The rendered segment follows the selection while it is available
    /// and otherwise falls back to the first available one.
    func testResolvedSegmentFallsBackToAnAvailableSegment() {
        XCTAssertEqual(AiReviewsViewModel.resolvedSegment(.pending, available: [.pending, .decisions]), .pending)
        XCTAssertEqual(AiReviewsViewModel.resolvedSegment(.decisions, available: [.pending, .decisions]), .decisions)
        XCTAssertEqual(AiReviewsViewModel.resolvedSegment(.decisions, available: [.pending]), .pending)
        XCTAssertEqual(AiReviewsViewModel.resolvedSegment(.pending, available: [.decisions]), .decisions)
        XCTAssertEqual(AiReviewsViewModel.resolvedSegment(.pending, available: []), .decisions)
    }

    func testPendingLoadErrorIsTypedAndKeepsCachedRows() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel)
        XCTAssertEqual(viewModel.pending.count, 1)

        mockAPI.fetchPendingAiReviewsHandler = { throw APIError.httpError(503) }
        await viewModel.load()

        guard case .httpError(let code) = viewModel.pendingLoadError else {
            return XCTFail("Expected httpError, got \(String(describing: viewModel.pendingLoadError))")
        }
        XCTAssertEqual(code, 503)
        XCTAssertEqual(viewModel.pending.count, 1, "a transient failure must not blank the inbox")
    }

    /// The 422 `not_a_delegate` shape is unreachable behind the gate but
    /// must degrade to a surfaced typed error, never a crash.
    func testPendingNotADelegateResponseIsSurfacedAsTypedError() async {
        let viewModel = makeDelegateViewModel()
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            throw APIError.serverError("ai-reviews endpoints require an AI_DELEGATE principal")
        }

        await viewModel.load()

        XCTAssertEqual(
            viewModel.pendingLoadError?.localizedDescription,
            "ai-reviews endpoints require an AI_DELEGATE principal"
        )
        XCTAssertTrue(viewModel.pending.isEmpty)
    }

    func testPendingNonAPIErrorFallsBackToInvalidResponse() async {
        let viewModel = makeDelegateViewModel()
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = { throw AiReviewsUnexpectedError() }

        await viewModel.load()

        guard case .invalidResponse = viewModel.pendingLoadError else {
            return XCTFail("Expected invalidResponse, got \(String(describing: viewModel.pendingLoadError))")
        }
    }

    /// Losing delegate mode clears the inbox rather than leaving stale
    /// rows the session can no longer act on.
    func testLosingDelegateModeClearsPendingOnNextLoad() async {
        let identity = MutableIdentity("delegate-1")
        let viewModel = AiReviewsViewModel(
            api: mockAPI,
            appState: appState,
            delegatePublicId: { identity.value },
            canReadSignals: { true },
            canSubmitDecision: { true },
            canReadAudit: { true }
        )
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }
        await viewModel.load()
        XCTAssertEqual(viewModel.pending.count, 1)

        identity.value = nil
        await viewModel.load()

        XCTAssertTrue(viewModel.pending.isEmpty)
        XCTAssertFalse(viewModel.showsPendingInbox)
    }

    func testDecisionSuccessDropsRowAndReloads() async {
        let viewModel = makeDelegateViewModel()
        let counter = await primeDelegate(viewModel: viewModel, pendingIds: ["r-1", "r-2"])
        let response = makeDecisionResponse(success: true)
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            return response
        }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: "  looks right  "
        )

        XCTAssertTrue(accepted)
        XCTAssertNil(viewModel.currentSubmitAlert)
        let calls = await recorder.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.decision, .approve)
        XCTAssertEqual(calls.first?.rationale, "looks right", "the rationale is trimmed before it is sent")
        let reloads = await counter.value
        XCTAssertEqual(reloads, 1, "an accepted decision reloads exactly once through the coordinator")
        XCTAssertFalse(viewModel.isInFlight("r-1"))
    }

    /// The idempotent retry is a SUCCESS: the review is resolved, so the
    /// row leaves the inbox exactly as it would on the first decision.
    func testDecisionAlreadyRecordedIsTreatedAsSuccess() async {
        let viewModel = makeDelegateViewModel()
        let counter = await primeDelegate(viewModel: viewModel)
        let response = makeDecisionResponse(
            success: true,
            errorCode: "decision_already_recorded",
            message: "decision already recorded"
        )
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in response }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )

        XCTAssertTrue(accepted)
        XCTAssertNil(viewModel.currentSubmitAlert)
        let reloads = await counter.value
        XCTAssertEqual(reloads, 1)
    }

    /// Defensive: a future backend that reports the idempotent retry with
    /// `success == false` must still resolve the row.
    func testDecisionAlreadyRecordedWithoutSuccessFlagStillAccepted() {
        let response = AiReviewDecisionResponse(
            success: false,
            errorCode: "decision_already_recorded",
            message: "decision already recorded",
            details: JsonObject()
        )
        XCTAssertEqual(AiReviewsViewModel.outcome(for: response), .accepted)
    }

    func testStaleDecisionOutcomesSurfaceSpecificMessagesAndReload() async {
        let cases: [(code: String, message: String)] = [
            ("review_already_resolved_by_peer", "Another delegate already resolved this review."),
            ("review_id_expired", "This review passed its deadline and timed out."),
            ("review_not_found", "This review no longer exists."),
        ]

        for testCase in cases {
            let viewModel = makeDelegateViewModel()
            let counter = await primeDelegate(viewModel: viewModel)
            let response = makeDecisionResponse(
                success: false,
                errorCode: testCase.code,
                message: "backend copy that must not be shown verbatim"
            )
            mockAPI.submitAiReviewDecisionHandler = { _, _, _ in response }

            let accepted = await viewModel.submitDecision(
                reviewPublicId: "r-1",
                decision: .reject,
                rationale: nil
            )

            XCTAssertFalse(accepted, "\(testCase.code) is not a success")
            XCTAssertEqual(viewModel.currentSubmitAlert?.message, testCase.message, "\(testCase.code) message")
            let reloads = await counter.value
            XCTAssertEqual(reloads, 1, "\(testCase.code) reconciles the stale snapshot")
        }
    }

    /// 403 is the one outcome only the backend can explain (not a
    /// delegate for THIS review, or no scope grant on the wallet +
    /// instrument), so its message is surfaced verbatim.
    func testNotAuthorizedSurfacesBackendMessageVerbatimWithoutReload() async {
        let viewModel = makeDelegateViewModel()
        let counter = await primeDelegate(viewModel: viewModel)
        let response = makeDecisionResponse(
            success: false,
            errorCode: "not_authorized",
            message: "no scope grant covers wallet-1 / instrument-1"
        )
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in response }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(viewModel.currentSubmitAlert?.message, "no scope grant covers wallet-1 / instrument-1")
        let reloads = await counter.value
        XCTAssertEqual(reloads, 0, "an authorization failure changed nothing to reconcile")
    }

    /// The backend's defensive 503 race default, and any code the client
    /// does not know, degrade to the generic template — never a raw code.
    func testUnknownErrorCodeUsesGenericTemplateAndNeverRetries() async {
        let viewModel = makeDelegateViewModel()
        let counter = await primeDelegate(viewModel: viewModel)
        let response = makeDecisionResponse(
            success: false,
            errorCode: "review_state_race",
            message: "transient race"
        )
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            return response
        }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(viewModel.currentSubmitAlert?.message, "Submit failed: transient race")
        let calls = await recorder.calls
        XCTAssertEqual(calls.count, 1, "a race outcome is NEVER auto-retried")
        let reloads = await counter.value
        XCTAssertEqual(reloads, 0)
    }

    func testThrownSubmitErrorSurfacesServerDetailAndKeepsRow() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel)
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            throw APIError.serverError("gateway timeout")
        }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(viewModel.currentSubmitAlert?.message, "Submit failed: gateway timeout")
        XCTAssertEqual(viewModel.pending.count, 1, "a failed write leaves the row in the inbox")
        XCTAssertFalse(viewModel.isInFlight("r-1"))
    }

    /// Execution-time re-resolution: the delegate identity is re-checked
    /// immediately before the request, so a revoked session cannot fire
    /// a write the server would reject.
    func testDecisionAbortsWhenDelegateIdentityLostBetweenRenderAndTap() async {
        let identity = MutableIdentity("delegate-1")
        let viewModel = AiReviewsViewModel(
            api: mockAPI,
            appState: appState,
            delegatePublicId: { identity.value },
            canReadSignals: { true },
            canSubmitDecision: { true },
            canReadAudit: { true }
        )
        await primeDelegate(viewModel: viewModel)
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        identity.value = nil
        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(viewModel.currentSubmitAlert?.message, "Your delegate access changed. Reload before deciding.")
        let calls = await recorder.calls
        XCTAssertTrue(calls.isEmpty, "the request is never sent once the identity is gone")
    }

    func testDecisionAbortsWhenSubmitPermissionLostBetweenRenderAndTap() async {
        let canSubmit = MutablePermission(true)
        let viewModel = AiReviewsViewModel(
            api: mockAPI,
            appState: appState,
            delegatePublicId: { "delegate-1" },
            canReadSignals: { true },
            canSubmitDecision: { canSubmit.value },
            canReadAudit: { true }
        )
        await primeDelegate(viewModel: viewModel)
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        canSubmit.value = false
        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .reject,
            rationale: nil
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(viewModel.currentSubmitAlert?.message, "Your delegate access changed. Reload before deciding.")
        let calls = await recorder.calls
        XCTAssertTrue(calls.isEmpty)
    }

    /// The in-flight guard is per REVIEW: a double-tap on one row cannot
    /// double-submit.
    func testInFlightGuardPreventsDoubleSubmitOnSameReview() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel)
        let gate = DecisionHandshake()
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            await gate.markStartedAndWait()
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let first = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        }
        await gate.awaitStarted()
        XCTAssertTrue(viewModel.isInFlight("r-1"))
        let second = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )
        await gate.release()
        let firstResult = await first.value

        XCTAssertFalse(second, "the second tap is rejected by the per-review guard")
        XCTAssertTrue(firstResult)
        let calls = await recorder.calls
        XCTAssertEqual(calls.count, 1, "the handler ran exactly once")
        XCTAssertFalse(viewModel.isInFlight("r-1"))
    }

    /// ...and it does NOT cross-block a different review.
    ///
    /// BOTH submissions are gated so the overlap is real rather than
    /// incidental, and membership is asserted after each controlled
    /// release: while r-1 is still writing, r-2 must remain in the inbox
    /// and be accepted on its own. A wholesale `inFlight.removeAll()` or
    /// a `pending` reset would pass the id-set assertion alone, so the
    /// intermediate states are what actually pin the per-review scoping.
    func testConcurrentDecisionsOnDifferentReviewsBothProceed() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1", "r-2"])
        let recorder = AiReviewDecisionRecorder()
        let gates = ["r-1": DecisionHandshake(), "r-2": DecisionHandshake()]
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            await gates[reviewPublicId]?.markStartedAndWait()
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let taskA = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        }
        await gates["r-1"]?.awaitStarted()
        XCTAssertTrue(viewModel.isInFlight("r-1"))
        XCTAssertFalse(viewModel.isInFlight("r-2"), "one row's write must not mark another in-flight")

        let taskB = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-2", decision: .reject, rationale: nil)
        }
        await gates["r-2"]?.awaitStarted()
        XCTAssertTrue(viewModel.isInFlight("r-1"), "r-1 is still writing while r-2 started")
        XCTAssertTrue(viewModel.isInFlight("r-2"))
        XCTAssertEqual(
            Set(viewModel.pending.map(\.reviewPublicId)),
            ["r-1", "r-2"],
            "neither row leaves the inbox until its own write is accepted"
        )

        await gates["r-1"]?.release()
        let okA = await taskA.value
        XCTAssertTrue(okA)
        XCTAssertFalse(viewModel.isInFlight("r-1"), "an accepted write clears only its own row")
        XCTAssertTrue(viewModel.isInFlight("r-2"), "the sibling write is untouched by r-1 completing")
        XCTAssertEqual(
            viewModel.pending.map(\.reviewPublicId),
            ["r-2"],
            "r-1 left the inbox; r-2 is still there mid-write"
        )

        await gates["r-2"]?.release()
        let okB = await taskB.value
        XCTAssertTrue(okB)
        XCTAssertFalse(viewModel.isInFlight("r-2"))
        XCTAssertTrue(viewModel.pending.isEmpty, "both decided rows are gone")
        let ids = await Set(recorder.calls.map(\.reviewPublicId))
        XCTAssertEqual(ids, ["r-1", "r-2"])
    }

    /// The serialized coordinator covers BOTH feeds: while one fetch pass
    /// is gated, a newer request coalesces and the newest response is the
    /// one that commits — a stale pass can never win.
    func testConcurrentReloadsCommitLatestNotStaleAcrossBothFeeds() async {
        let viewModel = makeDelegateViewModel()
        let handshake = DecisionHandshake()
        let staleReviews = [makeReview(reviewPublicId: "audit-stale")]
        let stalePending = [makePending(reviewPublicId: "stale")]
        let freshReviews = [makeReview(reviewPublicId: "audit-fresh")]
        let freshPending = [makePending(reviewPublicId: "fresh")]

        let pendingHandshake = DecisionHandshake()
        mockAPI.fetchAiReviewsHandler = {
            await handshake.markStartedAndWait()
            return staleReviews
        }
        /// BOTH feeds are gated. Left free-running, the stale pending
        /// fetch would resolve before the test ever swapped the handlers,
        /// and the assertion below would pass without proving anything
        /// about ordering.
        mockAPI.fetchPendingAiReviewsHandler = {
            await pendingHandshake.markStartedAndWait()
            return PendingReviewListResponse(items: stalePending, count: stalePending.count)
        }

        let first = Task { @MainActor in await viewModel.load() }
        await handshake.awaitStarted()
        await pendingHandshake.awaitStarted()
        mockAPI.fetchAiReviewsHandler = { freshReviews }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: freshPending, count: freshPending.count)
        }
        let second = Task { @MainActor in await viewModel.load() }
        await handshake.release()
        await pendingHandshake.release()
        _ = await first.value
        _ = await second.value

        XCTAssertEqual(viewModel.reviews.first?.reviewPublicId, "audit-fresh")
        XCTAssertEqual(
            viewModel.pending.first?.reviewPublicId,
            "fresh",
            "the pending feed rides the same serialized worker as the audit feed"
        )
    }

    /// A `decision_ack` pulse landing while the user's own write is still
    /// in flight reconciles through the coordinator instead of racing it:
    /// the write's own post-mutation reload still commits last.
    func testDecisionReloadCoexistsWithConcurrentPulseReload() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1", "r-2"])
        let gate = DecisionHandshake()
        let remaining = [makePending(reviewPublicId: "r-2")]
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: remaining, count: remaining.count)
        }
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            await gate.markStartedAndWait()
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let submitTask = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        }
        await gate.awaitStarted()
        await viewModel.load()
        await gate.release()
        let accepted = await submitTask.value

        XCTAssertTrue(accepted)
        XCTAssertEqual(
            viewModel.pending.map(\.reviewPublicId),
            ["r-2"],
            "the decided row is gone and the concurrent pulse did not resurrect it"
        )
    }

    func testOutcomeMappingCoversTheBackendErrorCodeTable() {
        XCTAssertEqual(
            AiReviewsViewModel.outcome(for: makeDecisionResponse(success: true)),
            .accepted
        )
        XCTAssertEqual(
            AiReviewsViewModel.outcome(
                for: makeDecisionResponse(success: false, errorCode: "review_already_resolved_by_peer")
            ),
            .resolvedByPeer
        )
        XCTAssertEqual(
            AiReviewsViewModel.outcome(
                for: makeDecisionResponse(success: false, errorCode: "review_id_expired")
            ),
            .expired
        )
        XCTAssertEqual(
            AiReviewsViewModel.outcome(
                for: makeDecisionResponse(success: false, errorCode: "review_not_found")
            ),
            .notFound
        )
        XCTAssertEqual(
            AiReviewsViewModel.outcome(
                for: makeDecisionResponse(success: false, errorCode: "not_authorized")
            ),
            .notAuthorized
        )
        XCTAssertEqual(
            AiReviewsViewModel.outcome(
                for: makeDecisionResponse(success: false, errorCode: "review_state_race")
            ),
            .failed
        )
        XCTAssertEqual(
            AiReviewsViewModel.outcome(for: makeDecisionResponse(success: false, errorCode: nil)),
            .failed
        )
    }

    func testNormalizedRationaleDropsBlankInput() {
        XCTAssertNil(AiReviewsViewModel.normalizedRationale(nil))
        XCTAssertNil(AiReviewsViewModel.normalizedRationale(""))
        XCTAssertNil(AiReviewsViewModel.normalizedRationale("   \n  "))
        XCTAssertEqual(AiReviewsViewModel.normalizedRationale("  ok  "), "ok")
    }

    func testDecisionIntentWireValues() {
        XCTAssertEqual(AiReviewDecisionIntent.approve.wireValue, "approve")
        XCTAssertEqual(AiReviewDecisionIntent.reject.wireValue, "reject")
        XCTAssertEqual(AiReviewDecisionIntent.allCases.count, 2)
    }

    /// Let queued MainActor work run. Bounded and finite: the mock's
    /// handlers return without suspending, so a feed's commit needs only
    /// a few hops to land — this never waits on wall-clock time.
    private func settle() async {
        for _ in 0..<50 {
            await Task.yield()
        }
    }

    /// A rationale exactly at the backend's column limit is sent; one
    /// character over is REFUSED locally, with no request at all. Sending
    /// it would return a plain validation 422 — a different shape from
    /// the decision route's error envelope — which the outcome table
    /// cannot classify, leaving the row unreconciled in the inbox.
    func testRationaleAtLimitIsSentAndOverLimitIsRefusedWithoutRequest() async {
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let atLimit = String(repeating: "a", count: AiReviewRationale.characterLimit)
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel)
        let acceptedAtLimit = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: atLimit
        )
        XCTAssertTrue(acceptedAtLimit)
        let atLimitCalls = await recorder.calls
        XCTAssertEqual(atLimitCalls.count, 1)
        XCTAssertEqual(atLimitCalls.first?.rationale?.count, 4096)

        let overLimit = String(repeating: "a", count: AiReviewRationale.characterLimit + 1)
        let secondViewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: secondViewModel)
        let acceptedOverLimit = await secondViewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: overLimit
        )

        XCTAssertFalse(acceptedOverLimit)
        /// The limit is rendered through the catalog template with an
        /// EXPLICIT locale, so the number carries its locale's grouping
        /// separator ("4,096" in English) rather than a bare 4096.
        XCTAssertEqual(
            secondViewModel.currentSubmitAlert?.message,
            "Rationale is too long (limit 4,096 characters)."
        )
        let afterCalls = await recorder.calls
        XCTAssertEqual(afterCalls.count, 1, "the over-limit rationale is never put on the wire")
        XCTAssertEqual(
            secondViewModel.pending.map(\.reviewPublicId),
            ["r-1"],
            "a locally refused decision leaves the row in the inbox to retry"
        )
    }

    /// The limit is counted in unicode scalars, matching Python's
    /// ``len()`` server-side. Grapheme counting would let an emoji-heavy
    /// rationale the backend rejects slip past the guard.
    func testRationaleLimitCountsUnicodeScalarsNotGraphemes() {
        XCTAssertFalse(AiReviewRationale.exceedsLimit(nil))
        XCTAssertFalse(AiReviewRationale.exceedsLimit(""))
        XCTAssertFalse(
            AiReviewRationale.exceedsLimit(String(repeating: "a", count: 4096))
        )
        XCTAssertTrue(
            AiReviewRationale.exceedsLimit(String(repeating: "a", count: 4097))
        )

        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        XCTAssertEqual(family.count, 1, "one grapheme cluster")
        XCTAssertEqual(family.unicodeScalars.count, 5, "five scalars — what the backend counts")
        let justOver = String(repeating: family, count: 820)
        XCTAssertEqual(justOver.count, 820, "grapheme counting would call this well under the limit")
        XCTAssertTrue(
            AiReviewRationale.exceedsLimit(justOver),
            "4100 scalars must be refused even though it is only 820 graphemes"
        )
    }

    /// The inbox must reach the screen on ITS OWN completion. A delegate
    /// whose audit request is slow (or hung) previously sat in front of an
    /// empty inbox for the whole duration, because the pending result was
    /// not committed until the audit await returned.
    func testPendingFeedCommitsWithoutWaitingForASlowAuditFeed() async {
        let viewModel = makeDelegateViewModel()
        let auditGate = DecisionHandshake()
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = {
            await auditGate.markStartedAndWait()
            return reviews
        }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }

        let task = Task { @MainActor in await viewModel.load() }
        await auditGate.awaitStarted()
        await settle()

        XCTAssertEqual(
            viewModel.pending.map(\.reviewPublicId),
            ["r-1"],
            "the inbox committed while the audit request is still in flight"
        )
        XCTAssertTrue(viewModel.reviews.isEmpty, "the audit feed genuinely has not committed yet")

        await auditGate.release()
        await task.value
        XCTAssertEqual(viewModel.reviews.count, 1)
        XCTAssertEqual(viewModel.pending.count, 1)
    }

    /// ...and symmetrically, an operator's audit list is not held back by
    /// a slow inbox.
    func testAuditFeedCommitsWithoutWaitingForASlowPendingFeed() async {
        let viewModel = makeDelegateViewModel()
        let pendingGate = DecisionHandshake()
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = { reviews }
        mockAPI.fetchPendingAiReviewsHandler = {
            await pendingGate.markStartedAndWait()
            return PendingReviewListResponse(items: pending, count: pending.count)
        }

        let task = Task { @MainActor in await viewModel.load() }
        await pendingGate.awaitStarted()
        await settle()

        XCTAssertEqual(viewModel.reviews.map(\.reviewPublicId), ["audit-1"])
        XCTAssertTrue(viewModel.pending.isEmpty)

        await pendingGate.release()
        await task.value
        XCTAssertEqual(viewModel.pending.count, 1)
    }

    /// A snapshot already in flight when the decision lands can still
    /// carry the decided row. It must NOT resurrect it — and the filter
    /// must release once the server catches up, so a genuinely re-opened
    /// review can come back.
    func testStaleSnapshotCannotResurrectADecidedRowAndFilterReleases() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1", "r-2"])
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )
        XCTAssertTrue(accepted)
        XCTAssertEqual(
            viewModel.pending.map(\.reviewPublicId),
            ["r-2"],
            "the post-decision reload still served the decided row; it must stay gone"
        )

        await viewModel.load()
        XCTAssertEqual(
            viewModel.pending.map(\.reviewPublicId),
            ["r-2"],
            "a repeated lagging snapshot still cannot resurrect it"
        )

        let caughtUp = [makePending(reviewPublicId: "r-2")]
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: caughtUp, count: caughtUp.count)
        }
        await viewModel.load()
        XCTAssertEqual(viewModel.pending.map(\.reviewPublicId), ["r-2"])

        let reopened = [makePending(reviewPublicId: "r-1"), makePending(reviewPublicId: "r-2")]
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: reopened, count: reopened.count)
        }
        await viewModel.load()
        XCTAssertEqual(
            Set(viewModel.pending.map(\.reviewPublicId)),
            ["r-1", "r-2"],
            "the filter released once the server stopped serving the row, so a genuine re-open returns"
        )
    }

    /// A reject confirmation the user leaves open outlives its row. Once
    /// the row is gone the write must be refused locally rather than
    /// firing at a review that is no longer the caller's to decide.
    func testDecisionForARowNoLongerPendingIsRefusedWithoutRequest() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1"])
        let recorder = AiReviewDecisionRecorder()
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, decision, rationale in
            await recorder.record(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale)
            return AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "ghost",
            decision: .reject,
            rationale: nil
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(viewModel.currentSubmitAlert?.message, "This review no longer exists.")
        let calls = await recorder.calls
        XCTAssertTrue(calls.isEmpty, "no request is issued for a row that left the inbox")
    }

    /// Two rows failing concurrently produce TWO alerts. With a single
    /// shared slot the second would overwrite the first, and dismissing
    /// would clear a failure the user never saw.
    func testConcurrentFailuresQueueIndependentlyAndDismissOneAtATime() async throws {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1", "r-2"])
        let gates = ["r-1": DecisionHandshake(), "r-2": DecisionHandshake()]
        mockAPI.submitAiReviewDecisionHandler = { reviewPublicId, _, _ in
            await gates[reviewPublicId]?.markStartedAndWait()
            throw APIError.serverError("\(reviewPublicId) exploded")
        }

        let taskA = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        }
        await gates["r-1"]?.awaitStarted()
        let taskB = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-2", decision: .reject, rationale: nil)
        }
        await gates["r-2"]?.awaitStarted()
        await gates["r-1"]?.release()
        _ = await taskA.value
        await gates["r-2"]?.release()
        _ = await taskB.value

        XCTAssertEqual(viewModel.submitAlerts.count, 2, "neither failure overwrote the other")
        XCTAssertEqual(viewModel.submitAlerts.map(\.reviewPublicId), ["r-1", "r-2"])
        XCTAssertEqual(
            viewModel.currentSubmitAlert?.message,
            "Submit failed: r-1 exploded",
            "the oldest unacknowledged failure is presented first"
        )

        let first = try XCTUnwrap(viewModel.currentSubmitAlert)
        viewModel.dismissSubmitAlert(first)
        XCTAssertEqual(
            viewModel.currentSubmitAlert?.message,
            "Submit failed: r-2 exploded",
            "dismissing one alert reveals the queued sibling"
        )
        XCTAssertEqual(viewModel.submitAlerts.count, 1)

        viewModel.dismissSubmitAlert(try XCTUnwrap(viewModel.currentSubmitAlert))
        XCTAssertNil(viewModel.currentSubmitAlert)
        XCTAssertTrue(viewModel.submitAlerts.isEmpty)
    }

    /// Dismissing an alert that is no longer current (a stale handle) must
    /// not pop somebody else's alert.
    func testDismissingAStaleAlertHandleIsANoOp() async throws {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1"])
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            throw APIError.serverError("boom")
        }
        _ = await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        let alert = try XCTUnwrap(viewModel.currentSubmitAlert)
        viewModel.dismissSubmitAlert(alert)
        XCTAssertTrue(viewModel.submitAlerts.isEmpty)

        _ = await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        XCTAssertEqual(viewModel.submitAlerts.count, 1)
        viewModel.dismissSubmitAlert(alert)
        XCTAssertEqual(
            viewModel.submitAlerts.count,
            1,
            "the already-dismissed handle must not consume the newer alert"
        )
    }

    /// Work started on screen keeps running after the screen goes away —
    /// cancelling a decision mid-write would be worse — but it must not
    /// commit to a ViewModel nobody is looking at.
    func testEndedSessionSuppressesFeedCommits() async {
        let viewModel = makeDelegateViewModel()
        let token = viewModel.beginSession()
        let gate = DecisionHandshake()
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = {
            await gate.markStartedAndWait()
            return reviews
        }
        mockAPI.fetchPendingAiReviewsHandler = {
            await gate.markStartedAndWait()
            return PendingReviewListResponse(items: pending, count: pending.count)
        }

        let task = Task { @MainActor in await viewModel.load() }
        await gate.awaitStarted()
        viewModel.endSession(token: token)
        await gate.release()
        await task.value

        XCTAssertTrue(viewModel.reviews.isEmpty, "a departed screen must not commit its audit feed")
        XCTAssertTrue(viewModel.pending.isEmpty, "nor its inbox")
    }

    func testEndedSessionSuppressesSubmitAlerts() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1"])
        let token = viewModel.beginSession()
        let gate = DecisionHandshake()
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            await gate.markStartedAndWait()
            throw APIError.serverError("late failure")
        }

        let task = Task { @MainActor in
            await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        }
        await gate.awaitStarted()
        viewModel.endSession(token: token)
        await gate.release()
        _ = await task.value

        XCTAssertNil(
            viewModel.currentSubmitAlert,
            "an alert must not be raised on a screen the user already left"
        )
    }

    /// A teardown from a PREVIOUS appearance must not deactivate the
    /// current one — the token is what distinguishes them.
    func testStaleSessionTeardownDoesNotDeactivateTheCurrentAppearance() async {
        let viewModel = makeDelegateViewModel()
        let stale = viewModel.beginSession()
        let current = viewModel.beginSession()
        XCTAssertNotEqual(stale, current)

        viewModel.endSession(token: stale)

        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }
        await viewModel.load()

        XCTAssertEqual(
            viewModel.pending.count,
            1,
            "the live appearance still commits after a stale teardown"
        )
    }

    /// THE regression: a view that disappears while its INITIAL load is
    /// still in flight must still tear its session down.
    ///
    /// The teardown used to be installed only after the initial load
    /// returned, so cancelling during that first await ran no teardown at
    /// all — the session stayed active and the unstructured reload worker
    /// committed into a screen the user had already left. Gate the load,
    /// cancel, and the session must already be closed BEFORE the gate is
    /// released; the response that lands afterwards must commit nothing.
    func testDisappearanceDuringInitialLoadEndsSessionAndSuppressesCommit() async {
        let viewModel = makeDelegateViewModel()
        let manager = makeWebSocketManager()
        let gate = DecisionHandshake()
        let reviews = [makeReview(reviewPublicId: "audit-1")]
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = {
            await gate.markStartedAndWait()
            return reviews
        }
        mockAPI.fetchPendingAiReviewsHandler = {
            await gate.markStartedAndWait()
            return PendingReviewListResponse(items: pending, count: pending.count)
        }

        let task = Task { @MainActor in await viewModel.runSession(observing: manager) }
        await gate.awaitStarted()
        XCTAssertTrue(viewModel.isSessionActive, "the appearance is open while the first load runs")

        task.cancel()
        await settle()
        XCTAssertFalse(
            viewModel.isSessionActive,
            "teardown must run even though the initial load never returned"
        )

        await gate.release()
        await task.value

        XCTAssertTrue(
            viewModel.reviews.isEmpty,
            "the audit response landed after the user left and must not commit"
        )
        XCTAssertTrue(viewModel.pending.isEmpty, "nor the inbox response")
    }

    /// A session that completes normally still tears down on cancel, and
    /// the live observer it started is stopped by the same teardown.
    func testRunSessionStopsLiveObservationOnTeardown() async throws {
        let viewModel = makeDelegateViewModel()
        let manager = makeWebSocketManager()
        let counter = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = { await counter.increment(); return [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: [], count: 0)
        }

        let task = Task { @MainActor in await viewModel.runSession(observing: manager) }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(viewModel.isSessionActive)
        let baseline = await counter.value

        task.cancel()
        await task.value
        await settle()
        XCTAssertFalse(viewModel.isSessionActive)

        manager.state.lastAiReviewActivityAt = Date()
        try await Task.sleep(nanoseconds: 500_000_000)
        let after = await counter.value
        XCTAssertEqual(
            after,
            baseline,
            "a pulse after teardown must not reload — the observer was stopped with the session"
        )
    }

    /// An unacknowledged failure belongs to the appearance that raised
    /// it. A retained ViewModel must not ambush the next visit with an
    /// alert from a visit the user already walked away from.
    func testAlertsDoNotSurviveIntoTheNextSession() async {
        let viewModel = makeDelegateViewModel()
        let token = viewModel.beginSession()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1"])
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            throw APIError.serverError("boom")
        }
        _ = await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)
        XCTAssertEqual(viewModel.submitAlerts.count, 1)

        viewModel.endSession(token: token)
        XCTAssertTrue(viewModel.submitAlerts.isEmpty, "leaving the screen dismisses its alerts")
        XCTAssertNil(viewModel.currentSubmitAlert)

        viewModel.beginSession()
        XCTAssertNil(
            viewModel.currentSubmitAlert,
            "the new appearance starts clean instead of replaying the old failure"
        )
    }

    /// A re-appearance re-opens the session so the screen works again
    /// after having been closed.
    func testBeginSessionReactivatesCommitsAfterATeardown() async {
        let viewModel = makeDelegateViewModel()
        let token = viewModel.beginSession()
        viewModel.endSession(token: token)
        let pending = [makePending(reviewPublicId: "r-1")]
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            PendingReviewListResponse(items: pending, count: pending.count)
        }

        await viewModel.load()
        XCTAssertTrue(viewModel.pending.isEmpty, "closed screen commits nothing")

        viewModel.beginSession()
        await viewModel.load()
        XCTAssertEqual(viewModel.pending.count, 1, "re-appearing restores commits")
    }

    /// Home's badge is a snapshot taken at Home load. The accepted
    /// decision bumps a shared invalidation tick so the badge refetches
    /// instead of counting a review the user already resolved.
    func testAcceptedDecisionBumpsTheBadgeInvalidationTick() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1"])
        let before = appState.aiReviewDecisionTick
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            AiReviewDecisionResponse(
                success: true, errorCode: nil, message: "ok", details: JsonObject()
            )
        }

        let accepted = await viewModel.submitDecision(
            reviewPublicId: "r-1",
            decision: .approve,
            rationale: nil
        )

        XCTAssertTrue(accepted)
        XCTAssertEqual(appState.aiReviewDecisionTick, before + 1)
    }

    /// A failed decision changed nothing server-side, so the badge is
    /// still accurate and must not be invalidated.
    func testFailedDecisionLeavesTheBadgeInvalidationTickAlone() async {
        let viewModel = makeDelegateViewModel()
        await primeDelegate(viewModel: viewModel, pendingIds: ["r-1"])
        let before = appState.aiReviewDecisionTick
        mockAPI.submitAiReviewDecisionHandler = { _, _, _ in
            AiReviewDecisionResponse(
                success: false,
                errorCode: "not_authorized",
                message: "no scope grant",
                details: JsonObject()
            )
        }

        _ = await viewModel.submitDecision(reviewPublicId: "r-1", decision: .approve, rationale: nil)

        XCTAssertEqual(appState.aiReviewDecisionTick, before)
    }

    private func makeWebSocketManager() -> WebSocketManager {
        return WebSocketManager(
            authService: FakeAuthService(nextToken: "t"),
            taskFactory: FakeWebSocketTaskFactory(task: FakeWebSocketTask()),
            sleeper: FakeSleeper()
        )
    }

    /// An ai_review activity pulse arriving after the startup reconciliation
    /// settles triggers exactly one additional debounced ``load()``.
    func testLiveAiReviewPulseTriggersOneReload() async throws {
        let viewModel = makeViewModel()
        let manager = makeWebSocketManager()
        let counter = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = { await counter.increment(); return [] }

        let token = viewModel.startObservingLiveUpdates(from: manager)
        try await Task.sleep(nanoseconds: 500_000_000)
        let baseline = await counter.value
        manager.state.lastAiReviewActivityAt = Date()
        try await Task.sleep(nanoseconds: 500_000_000)

        let after = await counter.value
        XCTAssertEqual(after, baseline + 1, "one ai_review pulse triggers exactly one reload")
        viewModel.stopObservingLiveUpdates(token: token)
    }

    /// In delegate mode the SAME pulse must also refresh the pending
    /// inbox — a peer's decision_ack removes the row without the user
    /// touching anything.
    func testLiveAiReviewPulseAlsoReloadsPendingInboxInDelegateMode() async throws {
        let viewModel = makeDelegateViewModel()
        let manager = makeWebSocketManager()
        let counter = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = { [] }
        mockAPI.fetchPendingAiReviewsHandler = {
            await counter.increment()
            return PendingReviewListResponse(items: [], count: 0)
        }

        let token = viewModel.startObservingLiveUpdates(from: manager)
        try await Task.sleep(nanoseconds: 500_000_000)
        let baseline = await counter.value
        manager.state.lastAiReviewActivityAt = Date()
        try await Task.sleep(nanoseconds: 500_000_000)

        let after = await counter.value
        XCTAssertEqual(after, baseline + 1)
        viewModel.stopObservingLiveUpdates(token: token)
    }

    /// Stopping observation before the debounce fires leaves no pending
    /// reload.
    func testStopLeavesNoPendingReload() async throws {
        let viewModel = makeViewModel()
        let manager = makeWebSocketManager()
        let counter = AiReviewsReloadCounter()
        mockAPI.fetchAiReviewsHandler = { await counter.increment(); return [] }

        let token = viewModel.startObservingLiveUpdates(from: manager)
        try await Task.sleep(nanoseconds: 100_000_000)
        manager.state.lastAiReviewActivityAt = Date()
        try await Task.sleep(nanoseconds: 50_000_000)
        viewModel.stopObservingLiveUpdates(token: token)
        try await Task.sleep(nanoseconds: 500_000_000)

        let count = await counter.value
        XCTAssertEqual(count, 0, "stop before the debounce window must cancel the pending reload")
    }
}

private actor AiReviewsReloadCounter {
    var value: Int = 0
    func increment() { value += 1 }
}

private actor AiReviewDecisionRecorder {
    struct Call {
        let reviewPublicId: String
        let decision: AiReviewDecisionIntent
        let rationale: String?
    }

    var calls: [Call] = []

    func record(reviewPublicId: String, decision: AiReviewDecisionIntent, rationale: String?) {
        calls.append(Call(reviewPublicId: reviewPublicId, decision: decision, rationale: rationale))
    }
}

/// Deterministic interleave gate — no fixed sleeps. The handler signals
/// that it started and blocks until the test releases it.
private actor DecisionHandshake {
    private var started = false
    private var released = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStartedAndWait() async {
        started = true
        for waiter in startedWaiters { waiter.resume() }
        startedWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func awaitStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

private final class MutableIdentity: @unchecked Sendable {
    var value: String?

    init(_ value: String?) {
        self.value = value
    }
}

private final class MutablePermission: @unchecked Sendable {
    var value: Bool

    init(_ value: Bool) {
        self.value = value
    }
}
