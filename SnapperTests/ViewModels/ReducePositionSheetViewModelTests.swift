import XCTest
@testable import Snapper

/// Form state, create-gate check, re-entry guard and idempotency-key
/// rotation for ``ReducePositionSheetViewModel`` (snapper-ios #270).
@MainActor
final class ReducePositionSheetViewModelTests: XCTestCase {

    private static let baseTimestamp = Date(timeIntervalSince1970: 1_796_000_000)

    private func makePosition(quantity: Double = 2.0) -> PositionSnapshot {
        PositionData(
            type: "position_data",
            sequenceId: 1,
            publicId: "pos-reduce",
            timestamp: Self.baseTimestamp,
            sessionId: "session-270",
            topic: nil,
            instrument: "BTC/USD",
            instrumentPublicId: "inst-1",
            exchange: "kraken",
            mode: "live",
            quantity: quantity,
            averagePrice: 50_000,
            unrealizedPnl: 10,
            realizedPnl: 0,
            markPrice: nil,
            markedAt: nil,
            markAsOf: nil,
            markStale: nil,
            sourceVenueEventId: nil,
            positionCyclePublicId: "cycle-1",
            walletPublicId: "wallet-1",
            canProtect: nil,
            financing: nil,
            isDust: nil,
            quantityDecimals: nil,
            priceDecimals: nil
        )
    }

    func testInitialStateDefaultsToHalfOfAbsoluteQuantity() {
        let longVM = ReducePositionSheetViewModel(
            position: makePosition(quantity: 2.0),
            idempotencyKey: "init-long",
            createGate: { true }
        )
        XCTAssertEqual(longVM.maxQuantity, 2.0)
        XCTAssertEqual(longVM.quantity, 1.0)
        XCTAssertEqual(longVM.idempotencyKey, "init-long")
        XCTAssertTrue(longVM.canSubmit)

        let shortVM = ReducePositionSheetViewModel(
            position: makePosition(quantity: -3.0),
            idempotencyKey: "init-short",
            createGate: { true }
        )
        XCTAssertEqual(shortVM.maxQuantity, 3.0)
        XCTAssertEqual(shortVM.quantity, 1.5)
        XCTAssertTrue(shortVM.canSubmit)
    }

    func testRetryWithUnchangedQuantityReusesIdempotencyKey() async {
        let viewModel = ReducePositionSheetViewModel(
            position: makePosition(quantity: 2.0),
            idempotencyKey: "stable-key",
            createGate: { true }
        )
        var captured: [(Double, String)] = []

        let first = await viewModel.submit { quantity, key in
            captured.append((quantity, key))
            return false
        }
        let second = await viewModel.submit { quantity, key in
            captured.append((quantity, key))
            return true
        }

        XCTAssertFalse(first)
        XCTAssertTrue(second)
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0].0, 1.0)
        XCTAssertEqual(captured[0].1, "stable-key")
        XCTAssertEqual(captured[1].0, 1.0)
        XCTAssertEqual(captured[1].1, "stable-key")
    }

    func testChangingQuantityAfterAttemptRotatesIdempotencyKey() async {
        let viewModel = ReducePositionSheetViewModel(
            position: makePosition(quantity: 2.0),
            idempotencyKey: "first-key",
            createGate: { true }
        )
        var keys: [String] = []

        _ = await viewModel.submit { _, key in
            keys.append(key)
            return false
        }
        viewModel.applyRatio(0.75)
        XCTAssertEqual(viewModel.quantity, 1.5)
        _ = await viewModel.submit { _, key in
            keys.append(key)
            return true
        }

        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], "first-key")
        XCTAssertNotEqual(keys[1], "first-key")
        XCTAssertFalse(keys[1].isEmpty)
    }

    @MainActor
    private final class GateBox {
        var isOpen = false
    }

    func testClosedCreateGateBlocksSubmit() async {
        let gate = GateBox()
        let viewModel = ReducePositionSheetViewModel(
            position: makePosition(quantity: 2.0),
            idempotencyKey: "gated-key",
            createGate: { gate.isOpen }
        )
        var invoked = false

        XCTAssertFalse(viewModel.canSubmit)
        let blocked = await viewModel.submit { _, _ in
            invoked = true
            return true
        }
        XCTAssertFalse(blocked)
        XCTAssertFalse(invoked)

        gate.isOpen = true
        XCTAssertTrue(viewModel.canSubmit)
    }

    func testDefaultCreateGateReadsOrderSubmitter() {
        let viewModel = ReducePositionSheetViewModel(position: makePosition(quantity: 2.0))
        XCTAssertEqual(viewModel.canSubmit, OrderSubmitter.shared.canStartCreate)
    }

    func testInvalidQuantityAndConcurrentReEntryAreRejected() async {
        let gate = SendGate()
        let viewModel = ReducePositionSheetViewModel(
            position: makePosition(quantity: 2.0),
            idempotencyKey: "reentry-key",
            createGate: { true }
        )
        viewModel.quantity = 0
        XCTAssertFalse(viewModel.canSubmit)
        viewModel.quantity = 2.5
        XCTAssertFalse(viewModel.canSubmit)
        viewModel.applyRatio(1.0)
        XCTAssertTrue(viewModel.canSubmit)

        var callCount = 0
        let task = Task { @MainActor in
            await viewModel.submit { _, _ in
                callCount += 1
                await gate.markStartedAndWait()
                return true
            }
        }
        await gate.awaitStarted()
        XCTAssertTrue(viewModel.isSubmitting)
        let duplicate = await viewModel.submit { _, _ in
            callCount += 1
            return true
        }
        XCTAssertFalse(duplicate)
        await gate.release()
        let first = await task.value
        XCTAssertTrue(first)
        XCTAssertEqual(callCount, 1)
    }
}
