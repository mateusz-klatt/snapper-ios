import Combine
import Foundation
import Observation
import os

/// ViewModel for `PositionsView` — extracted in v0.3.1. The View
/// becomes a thin List binder; the VM owns positions data, async
/// I/O, the four submit flows (market-reduce, bracket, trailing
/// stop, close-via-market-reduce), the wallet-scoped filter, and
/// the derived `canSubmitReduce` / `makeReduceCommand` helpers.
///
/// Sheet/alert presentation flags (`actionSheetPosition`,
/// `reduceModalPosition`, `bracketModalPosition`,
/// `trailingStopModalPosition`, `pendingClosePosition`) stay as
/// `@State` in the View per Q3 of the architect consensus —
/// they're SwiftUI-binding-bound presentation state.
@MainActor
@Observable
final class PositionsViewModel {

    var positions: [PositionSnapshot] = []
    var isLoading: Bool = false
    var loadError: APIError?
    var submitError: String?
    private(set) var isSubmittingReduce: Bool = false

    @ObservationIgnored private var observationTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var liveReloadTask: Task<Void, Never>?
    @ObservationIgnored private var lastReduceToken: Int = 0

    /// Observation-window debounce. 250ms picked to match
    /// ``OrdersViewModel.liveReloadDebounceNanos``; positions
    /// update path is `ExecutionData` arrival → REST fetch of
    /// `/api/positions` (no `positions.` ZMQ topic exists).
    @ObservationIgnored static let liveReloadDebounceNanos: UInt64 = 250_000_000

    private let api: APIClientProtocol
    private let appState: AppState
    private let submitter: OrderSubmitter

    private let logger = AppLogger.make(category: "PositionsViewModel")

    init(
        api: APIClientProtocol = APIClient.shared,
        appState: AppState = .shared,
        submitter: OrderSubmitter = .shared
    ) {
        self.api = api
        self.appState = appState
        self.submitter = submitter
    }

    /// Begin observing ``WSState.lastExecution`` for debounced REST
    /// reload. Self-cleaning re-entry — safe to call repeatedly.
    func startObservingLiveUpdates(from state: WSState) {
        stopObservingLiveUpdates()
        observationTasks = [
            Task { @MainActor [weak self, weak state] in
                guard let stream = state?.$lastExecution.values.dropFirst() else { return }
                for await _ in stream {
                    guard let self else { return }
                    self.scheduleDebouncedReload()
                }
            },
        ]
    }

    /// Cancel observation + pending debounce. Idempotent.
    func stopObservingLiveUpdates() {
        observationTasks.forEach { $0.cancel() }
        observationTasks.removeAll()
        liveReloadTask?.cancel()
        liveReloadTask = nil
    }

    private func scheduleDebouncedReload() {
        liveReloadTask?.cancel()
        liveReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.liveReloadDebounceNanos)
            guard !Task.isCancelled, let self else { return }
            await self.load()
        }
    }

    var filteredPositions: [PositionSnapshot] {
        return Self.filter(
            positions: positions,
            selectedWalletPublicId: appState.selectedWalletPublicId
        )
    }

    var stalePositionsForSelectedWallet: [PositionSnapshot] {
        guard let wallet = appState.selectedWalletPublicId else { return [] }
        return positions.filter { $0.walletPublicId == wallet && $0.hasStaleMark }
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            positions = try await api.fetchPositions()
            loadError = nil
        } catch let error as APIError {
            logger.error("Failed to fetch positions: \(error.localizedDescription, privacy: .public)")
            loadError = error
        } catch {
            logger.error("Failed to fetch positions: \(error.localizedDescription, privacy: .public)")
            loadError = .invalidResponse
        }
    }

    /// Whether a reduce or close order may start for ``position`` in the
    /// current session: the position has valid identifiers and non-zero
    /// size, its wallet is the session's verified active wallet, no
    /// reduce/close is already running on this view model, and the
    /// ``OrderSubmitter`` create gate is open.
    func canBeginReduce(for position: PositionSnapshot) -> Bool {
        guard !isSubmittingReduce,
              Self.canSubmitReduce(position: position),
              let walletId = position.walletPublicId,
              let session = submitter.currentSession(),
              !session.scope.wallet.isEmpty,
              session.scope.wallet == walletId else {
            return false
        }
        return submitter.canStartCreate
    }

    /// Close ``position`` in full via a reduce-only market order routed
    /// through ``OrderSubmitter``.
    @discardableResult
    func submitClose(
        position: PositionSnapshot,
        idempotencyKey: String = UUID().uuidString,
        provenance: EnvelopeMinter.Provenance? = nil
    ) async -> Bool {
        await submitMarketReduce(
            position: position,
            quantity: abs(position.quantity),
            idempotencyKey: idempotencyKey,
            provenance: provenance
        )
    }

    /// Submit a reduce-only market order (partial reduce or full close)
    /// through ``OrderSubmitter`` (snapper-ios #270): write-ahead reserve
    /// in the namespace's single slot, body-carried ``idempotency_key``,
    /// session/scope/wallet verification, and banner hand-over on an
    /// unknown, 409 or parked outcome.
    ///
    /// A result is published only while the session's namespace is still
    /// the one the order was initiated in; the submitter settles the
    /// persisted record under its captured namespace either way.
    @discardableResult
    func submitMarketReduce(
        position: PositionSnapshot,
        quantity: Double,
        idempotencyKey: String = UUID().uuidString,
        provenance: EnvelopeMinter.Provenance? = nil
    ) async -> Bool {
        let language = appState.locale.catalogLanguage
        guard
            let walletId = position.walletPublicId, !walletId.isEmpty,
            let instrumentId = position.instrumentPublicId, !instrumentId.isEmpty
        else {
            logger.error("Refusing to submit reduce/close: position missing instrument or wallet public id")
            submitError = LocaleStrings.localized("positions.error.missingIdentifiers", in: language)
            return false
        }
        guard abs(position.quantity) > 1e-12, quantity.isFinite, quantity > 0, !instrumentId.isEmpty else {
            submitError = LocaleStrings.localized("trading.order.error.invalidQuantity", in: language)
            return false
        }
        guard !isSubmittingReduce,
              let session = submitter.currentSession(),
              !session.scope.wallet.isEmpty,
              session.scope.wallet == walletId,
              submitter.canStartCreate else {
            submitError = LocaleStrings.localized("trading.order.error.blocked", in: language)
            return false
        }
        guard let command = Self.makeReduceCommand(
            position: position,
            quantity: quantity,
            idempotencyKey: idempotencyKey,
            provenance: provenance
        ),
        let wire = try? OrderWire.encode(command) else {
            submitError = LocaleStrings.localized("trading.order.error.saveFailed", in: language)
            return false
        }
        lastReduceToken += 1
        let review = OrderReview(
            token: lastReduceToken,
            body: command.payload,
            wire: wire,
            session: session
        )
        submitError = nil
        isSubmittingReduce = true
        defer { isSubmittingReduce = false }
        let result = await submitter.send(review)
        guard submitter.isCurrent(review.session.namespace) else { return false }
        switch result {
        case .created:
            await load()
            return true
        case .alreadySubmitted, .unknown, .notSent:
            return true
        case .rejected(let statusCode, let message):
            logger.error("Reduce/close rejected with status \(statusCode, privacy: .public)")
            guard submitter.canStartCreate else {
                return true
            }
            submitError = OrdersViewModel.rejectionMessage(message, language: language)
            return false
        case .saveFailed(let storageUnsupported):
            submitError = LocaleStrings.localized(
                storageUnsupported ? "trading.order.error.storageUnsupported" : "trading.order.error.saveFailed",
                in: language
            )
            return false
        case .blocked:
            submitError = LocaleStrings.localized("trading.order.error.blocked", in: language)
            return false
        }
    }

    @discardableResult
    func submitBracket(
        position: PositionSnapshot,
        slPrice: Double?,
        tpPrice: Double?,
        idempotencyKey: String
    ) async -> Bool {
        guard let cycleId = position.positionCyclePublicId else {
            submitError = LocaleStrings.localized("trading.bracket.error.noActiveCycle", in: appState.locale.catalogLanguage)
            return false
        }
        do {
            let command = AttachBracketSheetViewModel.makeCommand(
                positionCyclePublicId: cycleId,
                slPrice: slPrice,
                tpPrice: tpPrice,
                idempotencyKey: idempotencyKey
            )
            _ = try await api.createBracket(command: command)
            await load()
            return true
        } catch {
            logger.error("Failed to submit bracket: \(error.localizedDescription, privacy: .public)")
            submitError = LocaleStrings.localized("trading.bracket.error.attachFailed", in: appState.locale.catalogLanguage)
            return false
        }
    }

    @discardableResult
    func submitTrailingStop(
        position: PositionSnapshot,
        trailingPct: Double,
        minLockPct: Double?,
        idempotencyKey: String
    ) async -> Bool {
        guard let cycleId = position.positionCyclePublicId else {
            submitError = LocaleStrings.localized("trading.trailingStop.error.noActiveCycle", in: appState.locale.catalogLanguage)
            return false
        }
        do {
            let command = AttachTrailingStopSheetViewModel.makeCommand(
                positionCyclePublicId: cycleId,
                trailingPct: trailingPct,
                minLockPct: minLockPct,
                idempotencyKey: idempotencyKey
            )
            _ = try await api.createTrailingStop(command: command)
            await load()
            return true
        } catch {
            logger.error("Failed to submit trailing stop: \(error.localizedDescription, privacy: .public)")
            submitError = LocaleStrings.localized("trading.trailingStop.error.attachFailed", in: appState.locale.catalogLanguage)
            return false
        }
    }
    /// Backward-compatible test contract.
    /// Pure wallet-match helper. `nil` selection passes through every
    /// row, and `nil` row-side wallet passes through so legacy /
    /// system rows are never silently dropped.
    static func walletMatches(rowWalletId: String?, selected: String?) -> Bool {
        guard let selected else { return true }
        guard let rowWalletId else { return true }
        return rowWalletId == selected
    }

    static func filter(
        positions: [PositionSnapshot],
        selectedWalletPublicId: String?
    ) -> [PositionSnapshot] {
        return positions.filter { position in
            walletMatches(
                rowWalletId: position.walletPublicId,
                selected: selectedWalletPublicId
            )
        }
    }

    /// Decision helper for the error-state branch — returns `true`
    /// when the body should render the "couldn't load" variant
    /// instead of either the generic empty state or the cached list.
    /// We only surface the error variant when there is nothing else
    /// to show.
    static func shouldShowLoadError(
        filteredCount: Int,
        loadError: APIError?,
        isLoading: Bool
    ) -> Bool {
        guard !isLoading else { return false }
        guard loadError != nil else { return false }
        return filteredCount == 0
    }

    /// PnL Phase 2: bracket / trailing-stop attachment needs an open
    /// cycle AND a truthful entry price — the backend rejects a plan
    /// whose SL/TP sanity cannot be validated with 422, so the UI must
    /// not offer the action (an opposing-shard aggregate has an
    /// honest-NULL entry).
    static func canAttachPlan(position: PositionSnapshot) -> Bool {
        position.positionCyclePublicId != nil && position.averagePrice != nil
    }

    /// Reduce / close eligibility: backend rejects `CreateOrderBody`
    /// with empty `instrumentPublicId` or `walletPublicId` so the UI
    /// must hide the trading actions for legacy / system rows that
    /// arrive without those ids. PnL Phase 2 additionally requires a
    /// quantity strictly beyond the TradeService zero-snap epsilon —
    /// a net-zero aggregate of opposing paper strategy shards stays
    /// ACTIVE on the surface but has nothing to reduce.
    static func canSubmitReduce(position: PositionSnapshot) -> Bool {
        guard
            let walletId = position.walletPublicId, !walletId.isEmpty,
            let instrumentId = position.instrumentPublicId, !instrumentId.isEmpty,
            abs(position.quantity) > 1e-12
        else {
            return false
        }
        return true
    }

    /// Build the iOS-side `CreateOrderCommand` envelope for a
    /// reduce-only market order on the given position, carrying a
    /// non-empty ``idempotencyKey``.
    @MainActor
    static func makeReduceCommand(
        position: PositionSnapshot,
        quantity: Double,
        idempotencyKey: String = UUID().uuidString,
        provenance: EnvelopeMinter.Provenance? = nil
    ) -> CreateOrderCommand? {
        guard
            !idempotencyKey.isEmpty,
            quantity.isFinite, quantity > 0,
            let walletId = position.walletPublicId, !walletId.isEmpty,
            let instrumentId = position.instrumentPublicId, !instrumentId.isEmpty
        else {
            return nil
        }
        let envelope = provenance ?? EnvelopeMinter.shared.next(.control)
        let side: String = position.quantity > 0 ? "sell" : "buy"
        return CreateOrderCommand(
            type: "create_order_command",
            sequenceId: envelope.sequenceId,
            publicId: envelope.publicId,
            timestamp: envelope.timestamp,
            sessionId: envelope.sessionId,
            topic: nil,
            payload: CreateOrderBody(
                instrument: position.instrument,
                instrumentPublicId: instrumentId,
                exchange: position.exchange,
                mode: position.mode,
                side: side,
                orderType: "market",
                quantity: quantity,
                price: nil,
                stopPrice: nil,
                timeInForce: "GTC",
                postOnly: false,
                leverage: nil,
                reduceOnly: true,
                walletPublicId: walletId,
                operatorPublicId: nil,
                idempotencyKey: idempotencyKey,
                aiReviewPublicId: nil
            )
        )
    }
}
