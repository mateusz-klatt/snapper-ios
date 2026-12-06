import XCTest
@testable import Snapper

/// Review and Confirm in ``NewOrderSheetViewModel`` (snapper-ios #258):
/// the gate, the captured session, the wire encoded once, the arm delay
/// and the one-shot review token.
@MainActor
final class NewOrderReviewTests: XCTestCase {

    private var gateOpen = true
    private var session: OrderSession? = OrderSubmitterHarness.session()

    private func makeViewModel(wallet: String = "wallet-1") -> NewOrderSheetViewModel {
        let viewModel = NewOrderSheetViewModel(
            exchanges: ["kraken"],
            walletPublicId: wallet,
            walletIsPaper: false,
            api: MockAPIClient(),
            idempotencyKey: "review-key",
            sessionProvider: { [unowned self] in self.session },
            createGate: { [unowned self] in self.gateOpen }
        )
        viewModel.selectedInstrument = InstrumentDetailData(
            type: "instrument_detail",
            sequenceId: 1,
            publicId: "envelope-id",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            sessionId: "session-test",
            topic: nil,
            instrumentPublicId: "inst-1",
            symbolPublicId: "sym-1",
            symbol: "BTC/USD",
            exchange: "kraken",
            canTrade: true,
            canMarketData: true,
            instrumentResolved: true,
            instrumentKind: "spot",
            expiryAt: nil
        )
        viewModel.orderType = "market"
        viewModel.quantityText = "0.5"
        return viewModel
    }

    func testReviewFreezesTheBodyWireAndSession() throws {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.canReview)

        XCTAssertTrue(viewModel.beginReview())

        let review = try XCTUnwrap(viewModel.review)
        XCTAssertEqual(review.token, 1)
        XCTAssertEqual(review.idempotencyKey, "review-key")
        XCTAssertEqual(review.session, session)
        XCTAssertFalse(viewModel.confirmArmed, "Confirm starts inert")
        XCTAssertFalse(viewModel.canReview)
        let summary = try XCTUnwrap(OrderSummary.decode(review.wire))
        XCTAssertEqual(summary, OrderSummary(instrument: "BTC/USD", side: "buy", quantity: 0.5))
        let text = try XCTUnwrap(String(data: review.wire, encoding: .utf8))
        XCTAssertTrue(text.contains(#""wallet_public_id":"wallet-1""#), "The wire always carries the wallet")
        XCTAssertFalse(viewModel.beginReview(), "A shown review is not replaced")
    }

    func testReviewIsRefusedWhileTheGateIsClosed() {
        gateOpen = false
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.canReview)
        XCTAssertFalse(viewModel.beginReview())
        XCTAssertNil(viewModel.review)
    }

    func testReviewIsRefusedWithoutASessionOrInAnotherWallet() {
        session = nil
        XCTAssertFalse(makeViewModel().beginReview())
        session = OrderSubmitterHarness.session(wallet: "wallet-2")
        XCTAssertFalse(makeViewModel().beginReview(), "The sheet's wallet must be the session's")
        XCTAssertFalse(makeViewModel(wallet: "wallet-1").beginReview())
    }

    func testConfirmIsInertUntilArmedAndSpendsTheToken() async throws {
        let viewModel = makeViewModel()
        viewModel.beginReview()
        let token = try XCTUnwrap(viewModel.review?.token)
        var confirmed: [OrderReview] = []

        let early = await viewModel.confirm(token: token) { confirmed.append($0); return true }
        XCTAssertFalse(early, "Confirm before the arm delay does nothing")

        viewModel.armConfirm(token: token + 1)
        XCTAssertFalse(viewModel.confirmArmed, "Another review's token cannot arm this one")
        viewModel.armConfirm(token: token)
        XCTAssertTrue(viewModel.confirmArmed)

        let wrongToken = await viewModel.confirm(token: token + 1) { confirmed.append($0); return true }
        XCTAssertFalse(wrongToken)
        let first = await viewModel.confirm(token: token) { confirmed.append($0); return true }
        XCTAssertTrue(first)
        viewModel.armConfirm(token: token)
        XCTAssertFalse(viewModel.confirmArmed, "A spent token cannot be re-armed")
        let second = await viewModel.confirm(token: token) { confirmed.append($0); return true }
        XCTAssertFalse(second)
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(confirmed.first?.token, token)
    }

    func testAFailedConfirmReturnsToTheFormAndAFreshReviewKeepsTheKey() async throws {
        let viewModel = makeViewModel()
        viewModel.beginReview()
        let token = try XCTUnwrap(viewModel.review?.token)
        viewModel.armConfirm(token: token)

        let result = await viewModel.confirm(token: token) { _ in false }

        XCTAssertFalse(result)
        XCTAssertNil(viewModel.review)
        XCTAssertFalse(viewModel.isSubmitting)
        XCTAssertTrue(viewModel.beginReview())
        XCTAssertEqual(viewModel.review?.token, token + 1)
        XCTAssertEqual(viewModel.review?.idempotencyKey, "review-key")
    }

    func testEditReturnsToTheFormButNotWhileSubmitting() async throws {
        let viewModel = makeViewModel()
        viewModel.beginReview()
        viewModel.editOrder()
        XCTAssertNil(viewModel.review)
        XCTAssertFalse(viewModel.confirmArmed)

        viewModel.beginReview()
        let token = try XCTUnwrap(viewModel.review?.token)
        viewModel.armConfirm(token: token)
        _ = await viewModel.confirm(token: token) { _ in
            viewModel.editOrder()
            XCTAssertNotNil(viewModel.review, "Edit is inert while the order is sent")
            return true
        }
    }

    func testTheArmDelayIs600Milliseconds() {
        XCTAssertEqual(NewOrderSheetViewModel.confirmArmDelay, .milliseconds(600))
    }
}
