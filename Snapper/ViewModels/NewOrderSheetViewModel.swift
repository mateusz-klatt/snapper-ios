import Foundation
import Observation
import os

/// ViewModel for `NewOrderSheet` — the first MVVM pilot landed in
/// v0.3.1. Architecture rules in `docs/architecture-mvvm.md`.
///
/// Owns every piece of state the pre-MVVM body kept inside `@State`:
/// form fields (exchange / instrument / side / order type / quantity
/// / price / stop price / leverage / reduce-only), the available
/// instruments cache, async / submit flags, the order attempt's
/// idempotency key, and the load-error string. The View now reads
/// the VM through `@Bindable`-style `$viewModel.field` bindings on
/// each form control, and the VM is the single test surface for
/// every load / submit / race / idempotency branch.
///
/// Notable behaviours:
///
/// 1. **Race-safe instrument load.** When the user changes
///    `selectedExchange` mid-`await`, the post-await guard drops
///    the stale fetch's payload AND the `defer` block guards the
///    `isLoadingInstruments = false` write behind the same exchange
///    check, so a slow kraken response never overwrites a fresh
///    binance fetch on either the data side or the loading-flag
///    side. Mirrors `testLoadInstrumentsRaceGuardDropsStaleSuccessResults`
///    + `testLoadInstrumentsRaceGuardDropsStaleFailures`.
///
/// 2. **`loadError` clears on recovery.** v0.3.0 had a sticky
///    banner: a successful retry after a load failure left
///    `loadError` populated. Q9a in the v0.3.1 architect consensus
///    flagged this; the VM now clears the slot whenever a fresh
///    fetch completes successfully.
///
/// 3. **Stable idempotency key for unchanged orders.** The initial
///    key is retained across retries of the same effective payload,
///    including numeric formatting changes. A changed payload or
///    new sheet presentation gets a new key, so corrected orders
///    cannot conflict with an earlier attempt's backend fingerprint.
///
/// 4. **Review, then Confirm (snapper-ios #258).** Review freezes the
///    body, mints the envelope and encodes the wire bytes ONCE, and
///    captures the session it was reviewed in. Review is refused while
///    the create gate is closed (an unresolved order exists). Confirm
///    is armed ``confirmArmDelay`` after the review first appears,
///    carries the review's token, and the first Confirm spends it, so
///    a frantic double-tap cannot send twice.
@MainActor
@Observable
final class NewOrderSheetViewModel {

    struct OrderFormSnapshot {
        var instrument: InstrumentDetailData?
        var selectedExchange: String
        var side: String
        var orderType: String
        var quantityText: String
        var priceText: String
        var stopPriceText: String
        var leverageText: String
        var reduceOnly: Bool
    }

    struct SubmitGateState {
        var isLoadingInstruments: Bool
        var isSubmitting: Bool
        var walletIsPaper: Bool = false
    }

    struct WalletContext {
        var publicId: String
        var isPaper: Bool
    }
    var selectedExchange: String
    var availableInstruments: [InstrumentDetailData] = []
    var selectedInstrument: InstrumentDetailData?
    var side: String = "buy"
    var orderType: String = "limit"
    var quantityText: String = ""
    var priceText: String = ""
    var stopPriceText: String = ""
    var leverageText: String = ""
    var reduceOnly: Bool = false
    var isLoadingInstruments: Bool = false
    var isSubmitting: Bool = false
    var loadError: String?
    let exchanges: [String]
    let walletPublicId: String
    let walletIsPaper: Bool

    /// Stable across retries of the same effective payload. Tests
    /// inject the initial key; material payload changes rotate it.
    private(set) var idempotencyKey: String
    private var lastPayloadFingerprint: Data?
    private let api: APIClientProtocol
    private let sessionProvider: @MainActor () -> OrderSession?
    private let createGate: @MainActor () -> Bool

    /// The order under review, or `nil` while the form is edited.
    private(set) var review: OrderReview?
    /// Whether Confirm may be tapped: set ``confirmArmDelay`` after the
    /// review first appears, cleared when its token is spent.
    private(set) var confirmArmed = false
    private var lastReviewToken = 0
    private var spentReviewToken: Int?

    /// How long Confirm stays inert after the review appears, so a tap
    /// meant for Review cannot land on Confirm.
    static let confirmArmDelay: Duration = .milliseconds(600)

    private let logger = AppLogger.make(category: "NewOrderSheetViewModel")

    init(
        exchanges: [String],
        walletPublicId: String,
        walletIsPaper: Bool,
        defaultExchange: String? = nil,
        api: APIClientProtocol = APIClient.shared,
        idempotencyKey: String = UUID().uuidString,
        sessionProvider: @escaping @MainActor () -> OrderSession? = { OrderSubmitter.shared.currentSession() },
        createGate: @escaping @MainActor () -> Bool = { OrderSubmitter.shared.canStartCreate }
    ) {
        self.exchanges = exchanges
        self.walletPublicId = walletPublicId
        self.walletIsPaper = walletIsPaper
        self.selectedExchange = defaultExchange ?? exchanges.first ?? ""
        self.api = api
        self.idempotencyKey = idempotencyKey
        self.sessionProvider = sessionProvider
        self.createGate = createGate
    }
    var needsPrice: Bool {
        return Self.needsPrice(orderType: orderType)
    }

    var needsStopPrice: Bool {
        return Self.needsStopPrice(orderType: orderType)
    }

    var canSubmit: Bool {
        return Self.canSubmit(
            form: orderFormSnapshot,
            gate: submitGateState
        )
    }

    /// Whether Review may be tapped: a valid form, no review shown and
    /// the create gate open.
    var canReview: Bool {
        review == nil && canSubmit && createGate()
    }
    /// Fetch capability-aware instrument rows for the currently
    /// selected exchange. Race-safe via a post-await `guard` on
    /// `selectedExchange` so a stale response from a previous
    /// exchange cannot overwrite the current state.
    func loadInstruments() async {
        guard !selectedExchange.isEmpty else { return }
        /// Synchronously clear stale rows BEFORE the await so the
        /// user cannot tap Submit during the fetch and ship the
        /// previous exchange's instrument under a new exchange's
        /// name.
        let exchangeBeingLoaded = selectedExchange
        if selectedInstrument?.exchange != exchangeBeingLoaded {
            selectedInstrument = nil
        }
        availableInstruments = []
        isLoadingInstruments = true
        /// Race-guard the loading-flag write too: a stale task
        /// returning after the user picked a fresh exchange must NOT
        /// flip `isLoadingInstruments` back to `false` and re-enable
        /// Submit while the new task is still in flight. Tying the
        /// defer to the same exchange-token check that gates the
        /// payload writes keeps the loading UI consistent with the
        /// current task.
        defer {
            if exchangeBeingLoaded == selectedExchange {
                isLoadingInstruments = false
            }
        }
        do {
            let fetched = try await api.fetchInstruments(exchange: exchangeBeingLoaded)
            /// Race-guard: if the user changed exchange while we were
            /// waiting, the .task(id: selectedExchange) modifier on the
            /// View has already started a fresh task — defensively bail
            /// so the stale payload does not clobber the new task's
            /// populated state.
            guard exchangeBeingLoaded == selectedExchange else { return }
            availableInstruments = fetched
            /// Clear sticky load-error on recovery (Q9a regression
            /// guard from the v0.3.1 architect consensus). The
            /// pre-MVVM body never reset this slot, so a successful
            /// retry left the error banner showing.
            loadError = nil
            if let current = selectedInstrument,
               !fetched.contains(where: { $0.instrumentPublicId == current.instrumentPublicId }) {
                selectedInstrument = nil
            }
        } catch {
            /// Preserve the device-log diagnostic the pre-MVVM body
            /// emitted so an oncall reading sysdiag can still
            /// correlate "instruments missing" reports with the
            /// underlying error + venue.
            logger.error(
                "Failed to load instruments for \(exchangeBeingLoaded, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            /// Race-guard the error path too: a failure on the
            /// previous exchange must not surface an error banner
            /// for the exchange the user has since switched to.
            guard exchangeBeingLoaded == selectedExchange else { return }
            loadError = LocaleStrings.localized("trading.order.error.instrumentsLoadFailed", in: AppState.shared.locale.catalogLanguage)
            availableInstruments = []
        }
    }

    /// Build the outbound `CreateOrderBody` from the current form
    /// state. Returns `nil` when the selected instrument or numeric
    /// fields cannot produce a backend-valid payload, or a submit
    /// is in flight. Only effective payload changes rotate the key.
    func buildBody() -> CreateOrderBody? {
        guard !isSubmitting else { return nil }
        let form = orderFormSnapshot
        let wallet = walletContext
        guard let fingerprint = Self.payloadFingerprint(form: form, wallet: wallet) else { return nil }
        if let previous = lastPayloadFingerprint, previous != fingerprint {
            idempotencyKey = UUID().uuidString
        }
        lastPayloadFingerprint = fingerprint
        return Self.buildBody(
            form: form,
            wallet: wallet,
            idempotencyKey: idempotencyKey
        )
    }

    /// Review the current form: freeze the body, mint the envelope and
    /// encode the wire ONCE, and capture the session. Refused while the
    /// create gate is closed, without a session, or when the session's
    /// wallet is not this sheet's wallet (the wire always carries the
    /// wallet the record is scoped to).
    @discardableResult
    func beginReview() -> Bool {
        guard review == nil, !isSubmitting, createGate(),
              let session = sessionProvider(),
              session.scope.wallet == walletPublicId,
              let body = buildBody(),
              let wire = try? OrderWire.encode(Self.makeCommand(body: body)) else {
            return false
        }
        lastReviewToken += 1
        confirmArmed = false
        review = OrderReview(token: lastReviewToken, body: body, wire: wire, session: session)
        return true
    }

    /// Back to the form. The key is kept while the payload is unchanged.
    func editOrder() {
        guard !isSubmitting else { return }
        review = nil
        confirmArmed = false
    }

    /// Arm Confirm for the review with ``token``, once it has been on
    /// screen for ``confirmArmDelay``.
    func armConfirm(token: Int) {
        guard review?.token == token, spentReviewToken != token else { return }
        confirmArmed = true
    }

    /// Confirm the review with ``token`` through ``onConfirm``. The first
    /// Confirm spends the token; a refused or failed confirm returns to
    /// the form, so the next attempt is a fresh review.
    @discardableResult
    func confirm(token: Int, via onConfirm: (OrderReview) async -> Bool) async -> Bool {
        guard !isSubmitting, confirmArmed, let review, review.token == token, spentReviewToken != token else {
            return false
        }
        spentReviewToken = token
        confirmArmed = false
        isSubmitting = true
        defer { isSubmitting = false }
        let confirmed = await onConfirm(review)
        if !confirmed {
            self.review = nil
        }
        return confirmed
    }
    /// Existing test contract; tests reference `NewOrderSheetViewModel.X`
    /// after the v0.3.1 migration.

    static let orderTypes: [String] = ["limit", "market", "stop", "stop_limit"]

    static func displayName(forOrderType orderType: String, in language: CatalogLanguage = .en) -> String {
        switch orderType {
        case "limit": return LocaleStrings.localized("trading.orderType.limit", in: language)
        case "market": return LocaleStrings.localized("trading.orderType.market", in: language)
        case "stop": return LocaleStrings.localized("trading.orderType.stop", in: language)
        case "stop_limit": return LocaleStrings.localized("trading.orderType.stop_limit", in: language)
        default: return orderType
        }
    }

    static func needsPrice(orderType: String) -> Bool {
        return orderType == "limit" || orderType == "stop_limit"
    }

    static func needsStopPrice(orderType: String) -> Bool {
        return orderType == "stop" || orderType == "stop_limit"
    }

    static func parsePositive(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalized), value.isFinite, value > 0 else { return nil }
        return value
    }

    static func parsePositiveInt(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed), value > 0, value <= Int(Int32.max)
        else { return nil }
        return value
    }

    static func canSubmit(
        form: OrderFormSnapshot,
        gate: SubmitGateState
    ) -> Bool {
        guard !gate.isSubmitting,
              !gate.isLoadingInstruments,
              let instrument = form.instrument,
              instrument.canTrade,
              instrument.exchange == form.selectedExchange,
              parsePositive(form.quantityText) != nil,
              isValidLeverage(form: form, walletIsPaper: gate.walletIsPaper)
        else { return false }
        if needsPrice(orderType: form.orderType), parsePositive(form.priceText) == nil {
            return false
        }
        if needsStopPrice(orderType: form.orderType), parsePositive(form.stopPriceText) == nil {
            return false
        }
        return true
    }

    /// Pure builder for `CreateOrderBody`. Returns `nil` when the
    /// form cannot produce a backend-valid payload. `wallet.isPaper`
    /// derives the `mode` literal so a paper wallet never
    /// accidentally routes as a live order.
    static func buildBody(
        form: OrderFormSnapshot,
        wallet: WalletContext,
        idempotencyKey: String
    ) -> CreateOrderBody? {
        guard let instrument = form.instrument,
              instrument.canTrade,
              instrument.exchange == form.selectedExchange,
              isValidLeverage(form: form, walletIsPaper: wallet.isPaper)
        else { return nil }
        guard let quantity = parsePositive(form.quantityText) else { return nil }
        let price: Double? = needsPrice(orderType: form.orderType) ? parsePositive(form.priceText) : nil
        if needsPrice(orderType: form.orderType), price == nil { return nil }
        let stopPrice: Double? = needsStopPrice(orderType: form.orderType) ? parsePositive(form.stopPriceText) : nil
        if needsStopPrice(orderType: form.orderType), stopPrice == nil { return nil }
        let leverage: Int? = parsePositiveInt(form.leverageText)
        return CreateOrderBody(
            instrument: instrument.symbol,
            instrumentPublicId: instrument.instrumentPublicId,
            exchange: instrument.exchange,
            mode: wallet.isPaper ? "paper" : "live",
            side: form.side,
            orderType: form.orderType,
            quantity: quantity,
            price: price,
            stopPrice: stopPrice,
            timeInForce: "GTC",
            postOnly: false,
            leverage: leverage,
            reduceOnly: form.reduceOnly,
            walletPublicId: wallet.publicId,
            operatorPublicId: nil,
            idempotencyKey: idempotencyKey,
            aiReviewPublicId: nil
        )
    }

    /// Wrap a `CreateOrderBody` in a provenance-stamped
    /// `CreateOrderCommand` envelope.
    @MainActor
    static func makeCommand(
        body: CreateOrderBody,
        provenance: EnvelopeMinter.Provenance? = nil
    ) -> CreateOrderCommand {
        let envelope = provenance ?? EnvelopeMinter.shared.next(.control)
        return CreateOrderCommand(
            type: "create_order_command",
            sequenceId: envelope.sequenceId,
            publicId: envelope.publicId,
            timestamp: envelope.timestamp,
            sessionId: envelope.sessionId,
            topic: nil,
            payload: body
        )
    }
}

private extension NewOrderSheetViewModel {

    /// Encode the actual outbound payload deterministically with a
    /// fixed key placeholder. Parsed numbers and omitted optional
    /// prices therefore match across equivalent form spellings.
    static func payloadFingerprint(form: OrderFormSnapshot, wallet: WalletContext) -> Data? {
        guard let body = buildBody(form: form, wallet: wallet, idempotencyKey: "") else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(body)
    }

    /// Per-order leverage belongs to live Kraken spot orders. A
    /// nonblank unsupported or invalid value must block submission
    /// instead of silently changing the requested order semantics.
    static func isValidLeverage(form: OrderFormSnapshot, walletIsPaper: Bool) -> Bool {
        if form.leverageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return !walletIsPaper
            && form.selectedExchange == "kraken"
            && parsePositiveInt(form.leverageText) != nil
    }

    var orderFormSnapshot: OrderFormSnapshot {
        return OrderFormSnapshot(
            instrument: selectedInstrument,
            selectedExchange: selectedExchange,
            side: side,
            orderType: orderType,
            quantityText: quantityText,
            priceText: priceText,
            stopPriceText: stopPriceText,
            leverageText: leverageText,
            reduceOnly: reduceOnly
        )
    }

    var submitGateState: SubmitGateState {
        return SubmitGateState(
            isLoadingInstruments: isLoadingInstruments,
            isSubmitting: isSubmitting,
            walletIsPaper: walletIsPaper
        )
    }

    var walletContext: WalletContext {
        return WalletContext(
            publicId: walletPublicId,
            isPaper: walletIsPaper
        )
    }
}
