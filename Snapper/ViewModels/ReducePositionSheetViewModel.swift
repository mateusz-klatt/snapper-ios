import Foundation
import Observation

/// ViewModel for ``ReducePositionView`` (snapper-ios #270).
///
/// Mirrors ``AttachBracketSheetViewModel`` and
/// ``AttachTrailingStopSheetViewModel``: owns the reduction quantity,
/// preset selection, submit re-entry guard, create-gate check and
/// idempotency-key lifecycle across in-sheet retries.
///
/// The initial key is kept across retries of the same quantity within
/// one sheet presentation (for example after a first-attempt refusal or
/// a local save failure), rotated when the user picks a different
/// quantity after an attempt, and minted fresh whenever the sheet is
/// re-opened.
@MainActor
@Observable
final class ReducePositionSheetViewModel {

    let maxQuantity: Double
    var quantity: Double
    var isSubmitting: Bool = false

    private(set) var idempotencyKey: String
    private var lastSubmittedQuantity: Double?
    private let createGate: @MainActor () -> Bool

    init(
        position: PositionSnapshot,
        idempotencyKey: String = UUID().uuidString,
        createGate: @escaping @MainActor () -> Bool = { OrderSubmitter.shared.canStartCreate }
    ) {
        let maximum = position.quantity.isFinite ? abs(position.quantity) : 0
        self.maxQuantity = maximum
        self.quantity = maximum * 0.5
        self.idempotencyKey = idempotencyKey
        self.createGate = createGate
    }

    var canSubmit: Bool {
        Self.canSubmit(
            quantity: quantity,
            maxQuantity: maxQuantity,
            isSubmitting: isSubmitting,
            gateOpen: createGate()
        )
    }

    func applyRatio(_ ratio: Double) {
        guard !isSubmitting else { return }
        quantity = maxQuantity * ratio
    }

    /// Submit via the parent-injected closure. Re-entry-guarded so a
    /// double-tap cannot start two parallel submissions; keeps the key
    /// when retrying the same quantity and rotates it when the quantity
    /// changed since the previous attempt.
    @discardableResult
    func submit(
        via onSubmit: (Double, String) async -> Bool
    ) async -> Bool {
        guard !isSubmitting, canSubmit else { return false }
        let requestedQuantity = quantity
        if let previous = lastSubmittedQuantity, previous != requestedQuantity {
            idempotencyKey = UUID().uuidString
        }
        lastSubmittedQuantity = requestedQuantity
        isSubmitting = true
        defer { isSubmitting = false }
        return await onSubmit(requestedQuantity, idempotencyKey)
    }

    static func canSubmit(
        quantity: Double,
        maxQuantity: Double,
        isSubmitting: Bool,
        gateOpen: Bool = true
    ) -> Bool {
        guard !isSubmitting, gateOpen else { return false }
        return quantity.isFinite && maxQuantity.isFinite && quantity > 0 && quantity <= maxQuantity
    }
}
