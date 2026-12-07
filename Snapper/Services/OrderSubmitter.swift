import Foundation
import Observation
import os

/// The signed-in session as the order flow sees it: the pin to send
/// under, the pending-order namespace (backend and user) and the scope
/// an order is reviewed in.
struct OrderSession: Equatable, Sendable {
    let pin: SessionPin
    let namespace: PendingOrderNamespace
    let scope: PendingOrderRecord.Scope
}

/// One reviewed order, ready to confirm: the body, its wire bytes
/// (encoded ONCE, at Review, by ``OrderWire``) and the session it was
/// reviewed in. ``token`` identifies the review; the first Confirm
/// spends it.
struct OrderReview: Sendable {
    let token: Int
    let body: CreateOrderBody
    let wire: Data
    let session: OrderSession

    var idempotencyKey: String {
        body.idempotencyKey ?? ""
    }
}

/// The pinned encoder for a create's wire bytes: snake_case keys,
/// ISO 8601 dates and sorted keys, so one review always yields one
/// byte sequence. The bytes are persisted and sent as they are; they
/// are never encoded again.
enum OrderWire {
    static func encode(_ command: CreateOrderCommand) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(command)
    }
}

/// What the banner shows about a persisted order: instrument, side and
/// quantity, read back from the stored wire.
struct OrderSummary: Equatable, Sendable {
    let instrument: String
    let side: String
    let quantity: Double

    private struct Envelope: Decodable {
        struct Payload: Decodable {
            let instrument: String
            let side: String
            let quantity: Double
        }
        let payload: Payload
    }

    /// The summary of ``wire``, or `nil` when it does not decode.
    static func decode(_ wire: Data) -> OrderSummary? {
        guard let payload = try? JSONDecoder().decode(Envelope.self, from: wire).payload else { return nil }
        return OrderSummary(instrument: payload.instrument, side: payload.side, quantity: payload.quantity)
    }
}

/// How a Confirm or Retry ended, as the UI needs it.
enum OrderSendResult: Equatable, Sendable {
    /// The backend created the order.
    case created
    /// A first attempt the backend refused; nothing was created.
    case rejected(statusCode: Int, message: String?)
    /// A 409 for the key: an earlier attempt already created the order.
    case alreadySubmitted
    /// The order may or may not exist; the record is kept.
    case unknown
    /// Nothing was sent because the session changed; the record is
    /// kept (parked) under the namespace it was reviewed in.
    case notSent
    /// The write-ahead failed, so nothing was sent.
    /// ``storageUnsupported`` is true when a full sync failed
    /// (``PendingOrderStoreError/syncFailed(errno:)``).
    case saveFailed(storageUnsupported: Bool)
    /// Nothing was sent: the gate was closed, another instance held the
    /// namespace, or the session or scope moved on since the review.
    case blocked
}

/// The in-memory view of one namespace's slot.
enum PendingSlotState: Equatable, Sendable {
    /// Not read yet: the create gate is closed.
    case loading
    case empty
    case record(PendingOrderRecord)
    /// A file that failed verification: acknowledge-only.
    case unreadable
    /// The file could not be read now (for example before first
    /// unlock). Not ``unreadable``: the gate stays closed and the load
    /// is retried.
    case unavailable

    init(_ slot: PendingOrderSlot) {
        switch slot {
        case .empty: self = .empty
        case .record(let record): self = .record(record)
        case .unreadable: self = .unreadable
        }
    }

    /// The record this slot holds, if any.
    var record: PendingOrderRecord? {
        guard case .record(let record) = self else { return nil }
        return record
    }
}

/// A settled outcome that could not be stored (plan section 3.3, #56):
/// it keeps the gate closed until "Clear local record".
struct PendingRecovery: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case created
        case rejected
        case alreadySubmitted
        case unknown
    }

    let key: String
    let outcome: Outcome
    /// The record the outcome belongs to, kept after its slot was
    /// unlinked, so the banner still shows the order, its wallet and its
    /// age, and Check Orders can scope to that wallet.
    var record: PendingOrderRecord?
}

/// What the shell banner shows for the current namespace.
struct UnresolvedOrder: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The order may or may not exist.
        case unknown
        /// A 409 said the key was used: the order exists.
        case alreadySubmitted
        /// A Send, Retry or Dismiss is running.
        case busy
        /// The outcome is known but the local record could not be
        /// cleared: only "Clear local record" is offered.
        case stuck(created: Bool)
        /// The slot failed verification.
        case unreadable
        /// The slot cannot be read right now.
        case unavailable
    }

    /// Something that went wrong with the last banner action.
    enum Issue: Equatable, Sendable {
        case saveFailed
        case storageUnsupported
        case clearFailed
    }

    let kind: Kind
    let createdAt: Date?
    /// The wallet the order was placed in; Check Orders scopes the
    /// Orders list to it.
    let wallet: String?
    let walletLabel: String?
    let summary: OrderSummary?
    /// Retry is offered: a verified record in the exact scope it was
    /// reviewed in, not already submitted, and nothing in flight.
    let canRetry: Bool
    /// A record that may be retried in its own scope but not this one.
    let isParked: Bool
    let issue: Issue?
}

/// The process-wide order state machine (snapper-ios #258, #270; plan
/// sections 3.3 to 3.7): write-ahead Send, Retry, Dismiss, recovery and
/// the create gate for new orders and position reduce/close, over
/// ``PendingOrderStore``.
///
/// - **Send** (Confirm): claim the namespace, ``reserveIfEmpty`` (a
///   durable write; a failure sends nothing), send the token under the
///   current pin, classify, then settle with the namespace and key the
///   token captured. The work runs in an unstructured task owned by this
///   object, so a sheet that disappears mid-flight never cancels it.
/// - **Settle** always runs (I12): created or a first-attempt refusal
///   deletes the record; unknown or a 409 rewrites it; a first attempt
///   that sent nothing leaves it parked. A settle that cannot be stored
///   is remembered in ``recoveries`` and keeps the gate closed.
/// - **Retry** needs ``PendingOrderStore/rearm(_:key:)`` (a durable
///   rewrite) before anything is sent again.
/// - **Re-confirming after a first-attempt refusal** reuses the key
///   (it is kept while the payload is unchanged). That is safe: the
///   backend stores ``idempotency_key`` only together with a committed
///   ExecutionPlan insert (the create in ``order_routes.py``), so a
///   refused attempt leaves no row and cannot cause a false 409.
/// - **Dismiss** reports success, and reopens the gate, only once the
///   slot is durably empty: the unlink AND a successful sync of
///   ``orders/``. Otherwise the outcome stays remembered and the gate
///   stays closed.
/// - **Gate**: a create may start only when the current namespace's slot
///   has been read and is empty, nothing is in flight and no recovery is
///   pending.
///
/// Everything is keyed by namespace, so a late result for another user
/// or backend updates that namespace only and never reaches the current
/// session's UI.
@MainActor
@Observable
final class OrderSubmitter {
    static let shared = OrderSubmitter(
        store: .shared,
        api: APIClient.shared,
        session: { OrderSubmitter.liveSession() }
    )

    private(set) var slots: [PendingOrderNamespace: PendingSlotState] = [:]
    private(set) var inFlight: Set<PendingOrderNamespace> = []
    private(set) var recoveries: [PendingOrderNamespace: PendingRecovery] = [:]
    private(set) var issues: [PendingOrderNamespace: UnresolvedOrder.Issue] = [:]
    /// Bumped when the Orders list should reload (Check Orders, or a
    /// Retry that created the order).
    private(set) var statusCheckRequests = 0
    /// The wallet Check Orders asked the Orders list to show, with the
    /// namespace it was asked in. Ended by a stored created or refused
    /// settle, a durable Dismiss and a manual wallet pick, and ignored
    /// whenever nothing is unresolved.
    private var statusCheck: (namespace: PendingOrderNamespace, wallet: String)?

    @ObservationIgnored private var revisions: [PendingOrderNamespace: Int] = [:]
    @ObservationIgnored private let store: PendingOrderStore
    @ObservationIgnored private let api: APIClientProtocol
    @ObservationIgnored private let session: @MainActor () -> OrderSession?
    @ObservationIgnored private let read: @MainActor (PendingOrderNamespace) async throws -> PendingOrderSlot
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let logger = AppLogger.make(category: "OrderSubmitter")

    init(
        store: PendingOrderStore,
        api: APIClientProtocol,
        session: @escaping @MainActor () -> OrderSession?,
        now: @escaping @Sendable () -> Date = Date.init,
        read: (@MainActor (PendingOrderNamespace) async throws -> PendingOrderSlot)? = nil
    ) {
        self.store = store
        self.api = api
        self.session = session
        self.now = now
        self.read = read ?? { try await store.load($0) }
    }

    /// The live session from ``AuthService`` and ``AppState``, or `nil`
    /// while signed out or when the backend URL cannot name a namespace.
    ///
    /// The wallet counts only when it is verified: the selected wallet is
    /// the session's active wallet on the backend
    /// (``UserProfile/activeWalletPublicId``) AND one of the wallets the
    /// app has loaded for this session. Otherwise the scope's wallet is
    /// empty, so nothing can be reviewed and any record stays parked (no
    /// Retry), for example right after a sign-in while the selection still
    /// comes from an earlier session.
    static func liveSession(auth: AuthService = .shared, appState: AppState = .shared) -> OrderSession? {
        guard auth.isAuthenticated, let user = auth.currentUser else { return nil }
        let pin = auth.sessionPin()
        guard let namespace = PendingOrderNamespace(baseURL: pin.baseURL, identity: user.publicId) else { return nil }
        let wallet = verifiedWallet(
            selected: appState.selectedWalletPublicId,
            active: user.activeWalletPublicId,
            available: appState.availableWallets
        )
        let scope = PendingOrderRecord.Scope(
            username: user.username,
            delegate: user.delegatePublicId,
            desk: user.primaryOperatorPublicId,
            wallet: wallet?.publicId ?? "",
            walletLabel: wallet?.label,
            permissions: (user.effectivePermissions ?? []).map(\.rawValue).sorted()
        )
        return OrderSession(pin: pin, namespace: namespace, scope: scope)
    }

    /// The selected wallet when it is also the backend session's active
    /// wallet and a loaded wallet, else `nil`.
    static func verifiedWallet(selected: String?, active: String?, available: [WalletInfo]) -> WalletInfo? {
        guard let selected, selected == active else { return nil }
        return available.first { $0.publicId == selected }
    }

    /// The current session, read now.
    func currentSession() -> OrderSession? {
        session()
    }

    /// Whether ``namespace`` is still the signed-in session's. Callers
    /// check it after any await before they publish a result to the UI.
    func isCurrent(_ namespace: PendingOrderNamespace) -> Bool {
        currentSession()?.namespace == namespace
    }

    /// Whether a new order may start in the current session.
    var canStartCreate: Bool {
        guard let namespace = currentSession()?.namespace else { return false }
        return isOpen(namespace)
    }

    /// Whether a Send, Retry or Dismiss runs in the current namespace.
    var isBusy: Bool {
        guard let namespace = currentSession()?.namespace else { return false }
        return inFlight.contains(namespace)
    }

    /// Read the current namespace's slot: on session establishment
    /// (login, restore, account or backend change), when protected data
    /// becomes available, and from the banner's Check again. Only the
    /// current namespace is ever read.
    func activate() async {
        guard let namespace = currentSession()?.namespace else { return }
        if slots[namespace] == nil {
            publish(namespace, .loading)
        }
        await load(namespace)
    }

    /// Ask the Orders list to reload, scoped to ``wallet`` (the
    /// unresolved order's wallet) when given, so an order placed in a
    /// wallet other than the selected one is never hidden by the list's
    /// wallet filter.
    func requestStatusCheck(wallet: String? = nil) {
        if let wallet, !wallet.isEmpty, let namespace = currentSession()?.namespace {
            statusCheck = (namespace, wallet)
        }
        statusCheckRequests += 1
    }

    /// The wallet the Orders list must show instead of the selected one,
    /// or `nil`. Only for the session it was asked in, and only while an
    /// order is still unresolved there: once nothing is, the list shows
    /// the selected wallet again, so a later order is never hidden.
    var statusCheckWallet: String? {
        guard let statusCheck,
              statusCheck.namespace == currentSession()?.namespace,
              unresolved != nil else { return nil }
        return statusCheck.wallet
    }

    /// Go back to the selected wallet in the Orders list.
    func clearStatusCheckWallet() {
        statusCheck = nil
    }

    /// Confirm ``review``: write ahead, send, settle. Returns
    /// ``OrderSendResult/blocked`` without sending when the gate is
    /// closed or the session's namespace or scope differ from the
    /// review's. The work runs to completion even if the caller goes
    /// away.
    func send(_ review: OrderReview) async -> OrderSendResult {
        guard let live = currentSession(),
              live.namespace == review.session.namespace,
              Self.sameAuthority(live.scope, review.session.scope),
              review.body.walletPublicId == review.session.scope.wallet,
              isOpen(live.namespace) else {
            return .blocked
        }
        let record = PendingOrderRecord(
            namespace: review.session.namespace,
            scope: review.session.scope,
            idempotencyKey: review.idempotencyKey,
            wire: review.wire,
            createdAt: now()
        )
        return await runClaimed(PendingOrderNamespace(record: record)) { submitter in
            await submitter.performFirstSend(record)
        } ?? .blocked
    }

    private func performFirstSend(_ record: PendingOrderRecord) async -> OrderSendResult {
        let namespace = PendingOrderNamespace(record: record)
        let token: DurableCreate?
        do {
            token = try await store.reserveIfEmpty(record)
        } catch {
            logger.error("Pending order reserve failed: \(String(describing: error), privacy: .public)")
            await load(namespace)
            return .saveFailed(storageUnsupported: Self.isSyncFailure(error))
        }
        guard let token else {
            await load(namespace)
            return .blocked
        }
        publish(namespace, .record(record))
        return await dispatch(token, record: record)
    }

    /// Retry the current namespace's unknown record with the same key and
    /// bytes, after a durable ``PendingOrderStore/rearm(_:key:)``.
    func retry() async -> OrderSendResult {
        guard let live = currentSession(),
              case .record(let record) = slots[live.namespace],
              canRetry(record, in: live) else {
            return .blocked
        }
        let namespace = live.namespace
        issues[namespace] = nil
        return await runClaimed(namespace) { submitter in
            await submitter.performRetry(record, namespace: namespace)
        } ?? .blocked
    }

    private func performRetry(_ record: PendingOrderRecord, namespace: PendingOrderNamespace) async -> OrderSendResult {
        let token: DurableCreate?
        do {
            token = try await store.rearm(namespace, key: record.idempotencyKey)
        } catch {
            logger.error("Pending order rearm failed: \(String(describing: error), privacy: .public)")
            issues[namespace] = Self.isSyncFailure(error) ? .storageUnsupported : .saveFailed
            await load(namespace)
            return .saveFailed(storageUnsupported: Self.isSyncFailure(error))
        }
        guard let token else {
            await load(namespace)
            return .blocked
        }
        let result = await dispatch(token, record: record)
        if result == .created {
            requestStatusCheck()
        }
        return result
    }

    /// Send ``token`` under the pin of the session as it is NOW, after
    /// the durable write, and only while that session is still the
    /// record's namespace and scope. Otherwise nothing is sent: a first
    /// attempt is parked (``CreateOutcome/notSent``) and a retry stays
    /// unknown. ``APIClient`` checks the pin and user once more in the
    /// step that builds the request.
    private func dispatch(_ token: DurableCreate, record: PendingOrderRecord) async -> OrderSendResult {
        let attempt: CreateAttempt
        if let live = currentSession(),
           live.namespace == token.namespace,
           Self.sameAuthority(live.scope, record.scope) {
            attempt = await api.createOrder(token, pin: live.pin)
        } else {
            attempt = .failure(.notSent)
        }
        let outcome = CreateOrderClassifier.classifyCreate(attempt, isRetry: token.isRetry)
        await settle(outcome, record: record, namespace: token.namespace, key: token.idempotencyKey)
        return Self.result(for: outcome)
    }

    /// Persist ``outcome`` for the record holding ``key`` in
    /// ``namespace``: the namespace and key the token captured, never
    /// the current session's. A settle that is refused or throws is
    /// remembered so the gate stays closed.
    private func settle(
        _ outcome: CreateOutcome,
        record: PendingOrderRecord,
        namespace: PendingOrderNamespace,
        key: String
    ) async {
        let remembered: PendingRecovery.Outcome
        let stored: Bool
        switch outcome {
        case .created:
            remembered = .created
            stored = (try? await store.delete(namespace, key: key)) == true
        case .rejected:
            remembered = .rejected
            stored = (try? await store.delete(namespace, key: key)) == true
        case .alreadySubmitted:
            var settled = record
            settled.phase = .unknown
            settled.alreadySubmitted = true
            remembered = .alreadySubmitted
            stored = (try? await store.replace(settled)) == true
        case .unknown:
            var settled = record
            settled.phase = .unknown
            remembered = .unknown
            stored = (try? await store.replace(settled)) == true
        case .notSent:
            remembered = .unknown
            stored = true
        }
        if !stored {
            logger.error("Pending order settle could not be stored")
            recoveries[namespace] = PendingRecovery(key: key, outcome: remembered, record: record)
        } else {
            if recoveries[namespace]?.key == key {
                recoveries[namespace] = nil
            }
            if remembered == .created || remembered == .rejected, statusCheck?.namespace == namespace {
                statusCheck = nil
            }
        }
        await load(namespace)
    }

    /// Dismiss (Acknowledge) the current namespace's unresolved order, or
    /// "Clear local record" after a settle that could not be stored. Only
    /// the record the banner showed is deleted; returns whether the
    /// namespace is clear afterwards.
    @discardableResult
    func acknowledge() async -> Bool {
        guard let namespace = currentSession()?.namespace,
              !inFlight.contains(namespace),
              let slot = slots[namespace] else {
            return false
        }
        let recovery = recoveries[namespace]
        issues[namespace] = nil
        return await runClaimed(namespace) { submitter in
            await submitter.performAcknowledge(namespace, slot: slot, recovery: recovery)
        } ?? false
    }

    private func performAcknowledge(
        _ namespace: PendingOrderNamespace,
        slot: PendingSlotState,
        recovery: PendingRecovery?
    ) async -> Bool {
        var durable = false
        do {
            switch slot {
            case .unreadable:
                _ = try await store.delete(namespace, key: nil)
            case .record(let record):
                _ = try await store.delete(namespace, key: record.idempotencyKey)
            default:
                break
            }
            durable = try await store.confirmEmpty(namespace)
        } catch {
            logger.error("Pending order dismiss failed: \(String(describing: error), privacy: .public)")
        }
        await load(namespace)
        guard durable else {
            if slots[namespace] == .empty, recoveries[namespace] == nil {
                recoveries[namespace] = Self.unconfirmedClear(slot: slot, recovery: recovery)
            }
            issues[namespace] = .clearFailed
            return false
        }
        if recoveries[namespace] == recovery {
            recoveries[namespace] = nil
        }
        if recoveries[namespace] != nil {
            issues[namespace] = .clearFailed
            return false
        }
        if statusCheck?.namespace == namespace {
            statusCheck = nil
        }
        return true
    }

    /// What to keep remembering when a dismissed slot reads empty but its
    /// emptiness is not durable yet: the gate stays closed and the banner
    /// offers Dismiss again, which retries the directory sync.
    private static func unconfirmedClear(slot: PendingSlotState, recovery: PendingRecovery?) -> PendingRecovery {
        if var recovery {
            recovery.record = recovery.record ?? slot.record
            return recovery
        }
        guard case .record(let record) = slot else {
            return PendingRecovery(key: "", outcome: .unknown)
        }
        return PendingRecovery(
            key: record.idempotencyKey,
            outcome: record.alreadySubmitted ? .alreadySubmitted : .unknown,
            record: record
        )
    }

    /// What the banner shows for the current namespace, or `nil` when
    /// there is nothing unresolved (or the slot has not been read yet).
    var unresolved: UnresolvedOrder? {
        guard let live = currentSession() else { return nil }
        let namespace = live.namespace
        let issue = issues[namespace]
        let recovery = recoveries[namespace]
        if inFlight.contains(namespace) {
            return Self.banner(.busy, record: slots[namespace]?.record, issue: nil)
        }
        switch slots[namespace] {
        case nil, .loading:
            return nil
        case .unavailable:
            return Self.banner(.unavailable, record: nil, issue: issue)
        case .unreadable:
            return Self.banner(.unreadable, record: nil, issue: issue)
        case .empty:
            guard let recovery else { return nil }
            return Self.banner(Self.kind(for: recovery.outcome), record: recovery.record, issue: issue)
        case .record(let record):
            let known = recovery.flatMap { $0.key == record.idempotencyKey ? $0.outcome : nil }
            let kind: UnresolvedOrder.Kind = if record.alreadySubmitted {
                .alreadySubmitted
            } else if recovery != nil && known == nil {
                .unknown
            } else {
                Self.kind(for: known ?? .unknown)
            }
            let retryable = kind == .unknown && (recovery == nil || known == .unknown) && record.verifiedWire != nil
            let inScope = Self.sameAuthority(live.scope, record.scope)
            return UnresolvedOrder(
                kind: kind,
                createdAt: record.createdAt,
                wallet: record.wallet,
                walletLabel: record.walletLabel,
                summary: OrderSummary.decode(record.wire),
                canRetry: retryable && inScope,
                isParked: retryable && !inScope,
                issue: issue
            )
        }
    }

    private static func kind(for outcome: PendingRecovery.Outcome) -> UnresolvedOrder.Kind {
        switch outcome {
        case .created: return .stuck(created: true)
        case .rejected: return .stuck(created: false)
        case .alreadySubmitted: return .alreadySubmitted
        case .unknown: return .unknown
        }
    }

    private static func banner(
        _ kind: UnresolvedOrder.Kind,
        record: PendingOrderRecord?,
        issue: UnresolvedOrder.Issue?
    ) -> UnresolvedOrder {
        UnresolvedOrder(
            kind: kind,
            createdAt: record?.createdAt,
            wallet: record?.wallet,
            walletLabel: record?.walletLabel,
            summary: record.flatMap { OrderSummary.decode($0.wire) },
            canRetry: false,
            isParked: false,
            issue: issue
        )
    }

    private func canRetry(_ record: PendingOrderRecord, in live: OrderSession) -> Bool {
        guard !inFlight.contains(live.namespace) else { return false }
        return unresolved?.canRetry == true && Self.sameAuthority(live.scope, record.scope)
    }

    private func isOpen(_ namespace: PendingOrderNamespace) -> Bool {
        slots[namespace] == .empty && !inFlight.contains(namespace) && recoveries[namespace] == nil
    }

    /// Same user, desk, delegate, wallet and permissions. The wallet's
    /// label is display-only and may change without parking the record.
    static func sameAuthority(_ lhs: PendingOrderRecord.Scope, _ rhs: PendingOrderRecord.Scope) -> Bool {
        lhs.username == rhs.username
            && lhs.delegate == rhs.delegate
            && lhs.desk == rhs.desk
            && lhs.wallet == rhs.wallet
            && lhs.permissions.sorted() == rhs.permissions.sorted()
    }

    private static func isSyncFailure(_ error: Error) -> Bool {
        if case PendingOrderStoreError.syncFailed = error {
            return true
        }
        return false
    }

    private static func result(for outcome: CreateOutcome) -> OrderSendResult {
        switch outcome {
        case .created: return .created
        case .rejected(let statusCode, let detail): return .rejected(statusCode: statusCode, message: detail?.message)
        case .alreadySubmitted: return .alreadySubmitted
        case .unknown: return .unknown
        case .notSent: return .notSent
        }
    }

    private func publish(_ namespace: PendingOrderNamespace, _ state: PendingSlotState) {
        revisions[namespace, default: 0] += 1
        slots[namespace] = state
    }

    /// Read ``namespace`` from disk and publish it, unless a newer load
    /// started or something was published for it while the read ran.
    /// Each load takes its own revision when it starts, so of two
    /// overlapping loads only the one started last can publish; an older
    /// read (for example one that failed before the device was unlocked,
    /// or one that ran ahead of a settle) can never overwrite it.
    private func load(_ namespace: PendingOrderNamespace) async {
        revisions[namespace, default: 0] += 1
        let revision = revisions[namespace, default: 0]
        let state: PendingSlotState
        do {
            state = PendingSlotState(try await read(namespace))
        } catch {
            state = .unavailable
        }
        guard revisions[namespace, default: 0] == revision else { return }
        publish(namespace, state)
    }

    /// Mark ``namespace`` in flight synchronously on the main actor, then
    /// run ``work`` in an unstructured task owned by this object while
    /// holding the store's cross-instance claim. Returns `nil` when
    /// another caller on this instance or another instance holds the
    /// namespace. Because the work task is unstructured, caller
    /// cancellation (a dismissed sheet, a torn-down view) never
    /// interrupts a write-ahead, a send or its settle.
    private func runClaimed<T: Sendable>(
        _ namespace: PendingOrderNamespace,
        _ work: @escaping @MainActor (OrderSubmitter) async -> T
    ) async -> T? {
        guard !inFlight.contains(namespace) else { return nil }
        inFlight.insert(namespace)
        let task = Task { @MainActor in
            guard await self.store.claim(namespace) else {
                self.inFlight.remove(namespace)
                return Optional<T>.none
            }
            let result = await work(self)
            await self.store.release(namespace)
            self.inFlight.remove(namespace)
            return Optional.some(result)
        }
        return await task.value
    }
}
