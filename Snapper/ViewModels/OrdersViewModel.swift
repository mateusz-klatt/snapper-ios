import Combine
import Foundation
import Observation
import os

/// ViewModel for `OrdersView` — extracted in v0.3.1 as part of the
/// MVVM rollout. The VM owns the orders + executions data, the
/// parallel `async let` load, the submit / cancel flows, and the
/// derived filtered collections; the View becomes a thin Picker /
/// List binder over `$viewModel.X`.
///
/// Architecture rules in `docs/architecture-mvvm.md`. New-order
/// presentation identity also owns the asynchronous submit lifetime;
/// cancel confirmation remains local View state.
@MainActor
@Observable
final class OrdersViewModel {

    /// Immutable sheet identity and selected-wallet snapshot, separate from an order retry key.
    struct NewOrderPresentation: Identifiable, Equatable, Sendable {
        let id: UUID
        let exchanges: [String]
        let walletPublicId: String
        let walletIsPaper: Bool
    }

    var orders: [OrderStatus] = []
    var executions: [ExecutionRecord] = []
    /// Number of ``reload(presentationID:)`` fetches still running.
    /// Pull-to-refresh, debounced WebSocket reloads, cancel and
    /// post-submit refreshes can overlap; counting them keeps
    /// ``isLoading`` true until the last one finishes.
    private(set) var inFlightReloads = 0

    /// True while any orders/executions fetch is in flight. Derived
    /// from ``inFlightReloads`` so an early finisher cannot clear it
    /// while another fetch is still pending, which would flash the
    /// empty state over a list that is about to fill.
    var isLoading: Bool {
        return inFlightReloads > 0
    }
    var errorMessage: String?
    var submitError: String?
    private(set) var newOrderPresentation: NewOrderPresentation?

    @ObservationIgnored private var observationTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var liveReloadTask: Task<Void, Never>?

    /// Observation-window debounce. 250ms picked to coalesce a
    /// single market-sweep burst (typical Kraken 5-fill cascade
    /// arrives within ~150ms) into one REST reload while staying
    /// inside the 300ms "feels instant" window for the user. See
    /// ``testLiveReloadCoalescesBurst``.
    @ObservationIgnored static let liveReloadDebounceNanos: UInt64 = 250_000_000

    private let api: APIClientProtocol
    private let appState: AppState
    private let submitter: OrderSubmitter

    private let logger = AppLogger.make(category: "OrdersViewModel")

    init(
        api: APIClientProtocol = APIClient.shared,
        appState: AppState = .shared,
        submitter: OrderSubmitter = .shared
    ) {
        self.api = api
        self.appState = appState
        self.submitter = submitter
    }

    /// Begin observing live ``WSState`` frames for debounced REST
    /// reload.
    ///
    /// Calling ``startObservingLiveUpdates(from:)`` while a prior
    /// observation is in flight is safe: the first line cancels the
    /// prior tasks via ``stopObservingLiveUpdates()`` before
    /// installing new ones. This makes the SwiftUI `.task(id:)`
    /// restart path race-safe even when the previous body's
    /// ``onCancel:`` async stop hop has not completed.
    func startObservingLiveUpdates(from state: WSState) {
        stopObservingLiveUpdates()
        observationTasks = [
            Task { @MainActor [weak self, weak state] in
                guard let stream = state?.$lastOrderEvent.values.dropFirst() else { return }
                for await _ in stream {
                    guard let self else { return }
                    self.scheduleDebouncedReload()
                }
            },
            Task { @MainActor [weak self, weak state] in
                guard let stream = state?.$lastExecution.values.dropFirst() else { return }
                for await _ in stream {
                    guard let self else { return }
                    self.scheduleDebouncedReload()
                }
            },
        ]
    }

    /// Cancel all observation tasks and any pending debounced
    /// reload. Idempotent.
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
    var filteredOpen: [OrderStatus] {
        return Self.filterOpen(
            orders: orders,
            selectedWalletPublicId: appState.selectedWalletPublicId
        )
    }

    var filteredRecent: [OrderStatus] {
        return Self.filterRecent(
            orders: orders,
            selectedWalletPublicId: appState.selectedWalletPublicId
        )
    }

    var filteredFills: [ExecutionRecord] {
        return Self.filterFills(
            executions: executions,
            selectedWalletPublicId: appState.selectedWalletPublicId
        )
    }

    /// Whether ``segment`` has no rows for the current wallet scope.
    func isSegmentEmpty(_ segment: OrdersSegment) -> Bool {
        switch segment {
        case .open: return filteredOpen.isEmpty
        case .recent: return filteredRecent.isEmpty
        case .fills: return filteredFills.isEmpty
        }
    }

    /// Unique exchange identifiers derived from the orders +
    /// executions already loaded. Powers `NewOrderSheet`'s exchange
    /// picker bootstrap when the user has no other venue catalog
    /// in scope. Falls back to `["kraken"]` so the form stays
    /// usable on a fresh app launch.
    var derivedExchanges: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for order in orders {
            if seen.insert(order.exchange).inserted {
                ordered.append(order.exchange)
            }
        }
        for execution in executions {
            if seen.insert(execution.exchange).inserted {
                ordered.append(execution.exchange)
            }
        }
        return ordered.isEmpty ? ["kraken"] : ordered
    }

    /// Resolves the user's selected wallet against the live
    /// `appState.availableWallets` cache. A persisted public id
    /// pointing at a wallet that no longer exists falls through
    /// to `nil` so the `+` button gate disables instead of
    /// presenting a sheet that cannot build a valid order body.
    var resolvedWallet: WalletInfo? {
        guard let id = appState.selectedWalletPublicId else { return nil }
        return appState.availableWallets.first { $0.publicId == id }
    }

    /// Whether the `+` button may open a new order: a resolved wallet
    /// and an open create gate (no unresolved order in this session).
    var canBeginNewOrder: Bool {
        resolvedWallet != nil && submitter.canStartCreate
    }

    /// Freeze the selected wallet and a fresh lifetime before the sheet
    /// can submit. Refused while the create gate is closed.
    @discardableResult
    func beginNewOrderPresentation() -> NewOrderPresentation? {
        guard let wallet = resolvedWallet, submitter.canStartCreate else { return nil }
        let presentation = NewOrderPresentation(
            id: UUID(),
            exchanges: derivedExchanges,
            walletPublicId: wallet.publicId,
            walletIsPaper: wallet.isPaper
        )
        newOrderPresentation = presentation
        submitError = nil
        return presentation
    }

    /// A retained dismissal callback can end only its own original presentation.
    func endNewOrderPresentation(id: UUID) {
        guard newOrderPresentation?.id == id else { return }
        newOrderPresentation = nil
    }

    func load() async {
        _ = await reload(presentationID: nil)
    }

    /// Fetch first, then publish only while the submitting presentation still owns the result.
    ///
    /// The one fetch path for every caller (initial load, pull-to-refresh,
    /// WebSocket reload, cancel and post-submit refresh), so each one
    /// counts toward ``isLoading`` for exactly as long as it runs.
    private func reload(presentationID: UUID?) async -> Bool {
        inFlightReloads += 1
        defer { inFlightReloads -= 1 }
        async let ordersResult = api.fetchOrders()
        async let executionsResult = api.fetchExecutions()

        var loadedOrders: [OrderStatus]?
        var loadedExecutions: [ExecutionRecord]?
        var encounteredError: String?
        do {
            loadedOrders = try await ordersResult
        } catch {
            encounteredError = error.localizedDescription
        }
        do {
            loadedExecutions = try await executionsResult
        } catch {
            encounteredError = encounteredError ?? error.localizedDescription
        }
        guard presentationID == nil || newOrderPresentation?.id == presentationID else { return false }
        if let loadedOrders { orders = loadedOrders }
        if let loadedExecutions { executions = loadedExecutions }
        if let encounteredError {
            logger.error("Failed to refresh orders: \(encounteredError, privacy: .public)")
        }
        errorMessage = encounteredError
        return true
    }

    /// Confirm ``review`` through the ``OrderSubmitter`` (write-ahead,
    /// send, settle). The submitter finishes and settles the attempt
    /// whatever happens here; this method only publishes the result, and
    /// only while the original sheet is still presented AND the session
    /// is still the one the order was reviewed in.
    ///
    /// Created ends the sheet after a reload. Unknown, already submitted
    /// and not sent (parked) end it too: the shell banner takes over.
    /// A refusal, a failed save or a closed gate keep the sheet open
    /// with an error.
    @discardableResult
    func confirmNewOrder(review: OrderReview, presentationID: UUID) async -> Bool {
        guard newOrderPresentation?.id == presentationID else { return false }
        submitError = nil
        let result = await submitter.send(review)
        guard newOrderPresentation?.id == presentationID,
              submitter.isCurrent(review.session.namespace) else { return false }
        let language = appState.locale.catalogLanguage
        switch result {
        case .created:
            guard await reload(presentationID: presentationID) else { return false }
            guard newOrderPresentation?.id == presentationID else { return false }
            endNewOrderPresentation(id: presentationID)
            return true
        case .alreadySubmitted, .unknown, .notSent:
            endNewOrderPresentation(id: presentationID)
            return true
        case .rejected(let statusCode, let message):
            logger.error("New order rejected with status \(statusCode, privacy: .public)")
            submitError = Self.rejectionMessage(message, language: language)
        case .saveFailed(let storageUnsupported):
            submitError = LocaleStrings.localized(
                storageUnsupported ? "trading.order.error.storageUnsupported" : "trading.order.error.saveFailed",
                in: language
            )
        case .blocked:
            submitError = LocaleStrings.localized("trading.order.error.blocked", in: language)
        }
        return false
    }

    /// The generic refusal copy, followed by the backend's own message
    /// when it sent one.
    static func rejectionMessage(_ message: String?, language: CatalogLanguage) -> String {
        let generic = LocaleStrings.localized("trading.order.error.submitFailed", in: language)
        guard let message, !message.isEmpty else { return generic }
        return "\(generic)\n\(message)"
    }

    func submitCancel(order: OrderStatus) async {
        guard let planId = order.planPublicId else {
            submitError = LocaleStrings.localized("orders.error.missingExecutionPlan", in: appState.locale.catalogLanguage)
            return
        }
        do {
            _ = try await api.cancelOrder(planPublicId: planId, reason: nil)
            await load()
        } catch {
            logger.error("Failed to cancel order: \(error.localizedDescription, privacy: .public)")
            submitError = LocaleStrings.localized("orders.error.cancelFailed", in: appState.locale.catalogLanguage)
        }
    }
    /// Backward-compatible test contract.
    /// Backend-canonical "open" lifecycle states. Values mirror
    /// `snapper.core.types.OrderStatusEnum` members that have not
    /// reached a terminal state (`filled`, `cancelled`, `rejected`).
    static let openStatuses: Set<String> = ["new", "submitted", "open", "partially_filled"]

    static func isOpen(status: String) -> Bool {
        return openStatuses.contains(status)
    }

    static func walletMatches(rowWalletId: String?, selected: String?) -> Bool {
        guard let selected else { return true }
        guard let rowWalletId else { return true }
        return rowWalletId == selected
    }

    static func filterOpen(
        orders: [OrderStatus],
        selectedWalletPublicId: String?
    ) -> [OrderStatus] {
        return orders.filter { order in
            isOpen(status: order.status)
                && walletMatches(rowWalletId: order.walletPublicId, selected: selectedWalletPublicId)
        }
    }

    static func filterRecent(
        orders: [OrderStatus],
        selectedWalletPublicId: String?,
        limit: Int = 50
    ) -> [OrderStatus] {
        let scoped = orders.filter { order in
            walletMatches(rowWalletId: order.walletPublicId, selected: selectedWalletPublicId)
        }
        let sorted = scoped.sorted { $0.createdAt > $1.createdAt }
        return Array(sorted.prefix(limit))
    }

    static func filterFills(
        executions: [ExecutionRecord],
        selectedWalletPublicId: String?
    ) -> [ExecutionRecord] {
        return executions.filter { execution in
            walletMatches(
                rowWalletId: execution.walletPublicId,
                selected: selectedWalletPublicId
            )
        }
    }

    /// Decision helper for the error banner. Suppressed mid-load so
    /// the user does not see a stale error flash above an active
    /// spinner; surfaces the moment the load settles with an
    /// unresolved error.
    static func shouldShowLoadError(
        errorMessage: String?,
        isLoading: Bool
    ) -> Bool {
        guard !isLoading else { return false }
        guard let errorMessage else { return false }
        return !errorMessage.isEmpty
    }

    /// Decision helper for the in-list "Loading…" placeholder. The
    /// banner suppresses itself while `isLoading` so a Retry tap on
    /// an empty failure leaves the user staring at a blank list
    /// without this placeholder. We only surface the placeholder
    /// when the active segment has nothing to render.
    static func shouldShowLoadingPlaceholder(
        isLoading: Bool,
        activeSegmentIsEmpty: Bool
    ) -> Bool {
        return isLoading && activeSegmentIsEmpty
    }

    /// Decision helper for the per-segment empty state. Shown once a
    /// load has settled with no rows in the active segment, so the user
    /// sees "No open orders" (or the Recent / Fills equivalent) instead
    /// of a blank list. Suppressed while loading, where the "Loading…"
    /// placeholder owns the space, and while the load-error banner is
    /// up, so an empty list after a failure is not reported as "no
    /// orders".
    static func shouldShowEmptyState(
        isLoading: Bool,
        errorMessage: String?,
        activeSegmentIsEmpty: Bool
    ) -> Bool {
        guard activeSegmentIsEmpty, !isLoading else { return false }
        return !shouldShowLoadError(errorMessage: errorMessage, isLoading: isLoading)
    }
}
