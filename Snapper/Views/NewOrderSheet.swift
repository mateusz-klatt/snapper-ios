import SwiftUI

/// Modal sheet for entering a fresh trading order. Mirrors the web
/// frontend's ``NewOrderModal`` at
/// `frontend/src/features/orders/NewOrderModal.tsx`.
///
/// Refactored to MVVM in v0.3.1 — the View is now a thin form-binder
/// over `NewOrderSheetViewModel` (see
/// `Snapper/ViewModels/NewOrderSheetViewModel.swift`). Async fetches,
/// race-guards, idempotency, validation, and body building all live
/// in the VM. The View only owns layout, the `@State`-owned VM
/// instance, and the `dismiss` plumbing.
///
/// Backend route: ``POST /api/orders`` carrying
/// ``CreateOrderCommand``. The submit flow:
/// 1. User picks exchange (loaded from the parent OrdersView's
///    derivedExchanges list).
/// 2. User picks instrument (filtered to ``can_trade == true`` rows
///    so TradFi mirrors are disabled at row level).
/// 3. User picks side / order type / quantity / optional price /
///    optional stop price / leverage / reduce-only toggle.
/// 4. Review freezes the order and shows it read-only, with Confirm at
///    the bottom of the form, away from the toolbar's Review button.
///    Confirm arms ``NewOrderSheetViewModel/confirmArmDelay`` after the
///    review appears and fires the parent-injected `onConfirm` closure,
///    which persists the order before it is sent
///    (``OrderSubmitter``). On success, or when the outcome is unknown
///    (the shell banner takes over), the sheet dismisses; on a refusal
///    it returns to the form. The sheet cannot be swiped away while an
///    order is being sent.
struct NewOrderSheet: View {
    @Environment(AppState.self) private var appState
    @State private var viewModel: NewOrderSheetViewModel
    let onCancel: () -> Void
    let onConfirm: (OrderReview) async -> Bool
    let errorMessage: () -> String?

    init(
        exchanges: [String],
        walletPublicId: String,
        walletIsPaper: Bool,
        defaultExchange: String? = nil,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (OrderReview) async -> Bool,
        errorMessage: @escaping () -> String? = { nil }
    ) {
        self.init(
            viewModel: NewOrderSheetViewModel(
                exchanges: exchanges,
                walletPublicId: walletPublicId,
                walletIsPaper: walletIsPaper,
                defaultExchange: defaultExchange
            ),
            onCancel: onCancel,
            onConfirm: onConfirm,
            errorMessage: errorMessage
        )
    }

    init(
        viewModel: NewOrderSheetViewModel,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (OrderReview) async -> Bool,
        errorMessage: @escaping () -> String? = { nil }
    ) {
        _viewModel = State(initialValue: viewModel)
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self.errorMessage = errorMessage
    }

    var body: some View {
        NavigationStack {
            Form {
                if let loadError = viewModel.loadError {
                    Section {
                        Text(loadError).font(.caption).foregroundStyle(.secondary)
                    }
                }

                if let message = errorMessage() {
                    Section {
                        Text(verbatim: message)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("newOrder.error")
                    }
                }

                formSections
                    .disabled(viewModel.review != nil)

                if let review = viewModel.review {
                    reviewSection(review)
                }
            }
            .navigationTitle(LocalizedStringKey(viewModel.review == nil ? "trading.order.title" : "trading.order.reviewTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringKey("trading.order.cancel"), action: onCancel)
                        .disabled(viewModel.isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if viewModel.review == nil {
                        Button(LocalizedStringKey("trading.order.review")) {
                            viewModel.beginReview()
                        }
                        .accessibilityIdentifier("newOrder.review")
                        .disabled(!viewModel.canReview)
                    } else {
                        Button(LocalizedStringKey("trading.order.edit")) {
                            viewModel.editOrder()
                        }
                        .accessibilityIdentifier("newOrder.edit")
                        .disabled(viewModel.isSubmitting)
                    }
                }
            }
            .overlay {
                if viewModel.isSubmitting {
                    ProgressView().controlSize(.large)
                }
            }
            .interactiveDismissDisabled(viewModel.isSubmitting)
            .task(id: viewModel.selectedExchange) {
                await viewModel.loadInstruments()
            }
        }
    }

    /// The read-only summary and the Confirm button. Confirm arms only
    /// after the review has been on screen for the arm delay.
    private func reviewSection(_ review: OrderReview) -> some View {
        Section(LocalizedStringKey("trading.order.reviewTitle")) {
            ForEach(Self.reviewRows(review.body, walletLabel: review.session.scope.walletLabel, language: appState.locale.catalogLanguage), id: \.labelKey) { row in
                LabeledContent {
                    Text(verbatim: row.value)
                } label: {
                    Text(LocalizedStringKey(row.labelKey))
                }
            }
            Text(LocalizedStringKey("trading.order.confirmHint"))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button {
                Task {
                    _ = await viewModel.confirm(token: review.token, via: onConfirm)
                }
            } label: {
                Text(LocalizedStringKey("trading.order.confirm"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("newOrder.confirm")
            .accessibilityLabel(LocalizedStringKey("trading.order.accessibility.label.submitButton"))
            .disabled(!viewModel.confirmArmed || viewModel.isSubmitting)
            .task(id: review.token) {
                try? await Task.sleep(for: NewOrderSheetViewModel.confirmArmDelay)
                guard !Task.isCancelled else { return }
                viewModel.armConfirm(token: review.token)
            }
        }
    }

    /// One labelled line of the review.
    struct ReviewRow: Equatable {
        let labelKey: String
        let value: String
    }

    /// The review's rows: instrument, side, type, quantity, the prices the
    /// type uses, leverage and reduce-only when set, and the wallet.
    static func reviewRows(_ body: CreateOrderBody, walletLabel: String?, language: CatalogLanguage) -> [ReviewRow] {
        var rows = [
            ReviewRow(labelKey: "trading.order.instrumentLabel", value: "\(body.instrument) · \(body.exchange)"),
            ReviewRow(labelKey: "trading.order.sideLabel", value: LocaleStrings.localized("trading.side.\(body.side)", in: language)),
            ReviewRow(labelKey: "trading.order.orderTypeLabel", value: NewOrderSheetViewModel.displayName(forOrderType: body.orderType, in: language)),
            ReviewRow(labelKey: "trading.order.quantityLabel", value: Self.number(body.quantity)),
        ]
        if let price = body.price {
            rows.append(ReviewRow(labelKey: "trading.order.priceLabel", value: Self.number(price)))
        }
        if let stopPrice = body.stopPrice {
            rows.append(ReviewRow(labelKey: "trading.order.stopPriceLabel", value: Self.number(stopPrice)))
        }
        if let leverage = body.leverage {
            rows.append(ReviewRow(labelKey: "trading.order.leverageLabel", value: "\(leverage)×"))
        }
        if body.reduceOnly == true {
            rows.append(ReviewRow(labelKey: "trading.order.reduceOnlyLabel", value: LocaleStrings.localized("common.yes", in: language)))
        }
        rows.append(ReviewRow(labelKey: "wallet.picker.label", value: walletLabel ?? body.walletPublicId ?? ""))
        return rows
    }

    /// A plain decimal rendering that never rounds an order quantity or
    /// price away.
    static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...10)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
    }

    @ViewBuilder
    private var formSections: some View {
        Section(LocalizedStringKey("trading.order.venueSection")) {
            Picker(LocalizedStringKey("trading.order.exchangeLabel"), selection: $viewModel.selectedExchange) {
                ForEach(viewModel.exchanges, id: \.self) { exchange in
                    Text(exchange).tag(exchange)
                }
            }
            Picker(LocalizedStringKey("trading.order.instrumentLabel"), selection: Binding(
                get: { viewModel.selectedInstrument?.instrumentPublicId ?? "" },
                set: { newId in
                    viewModel.selectedInstrument = viewModel.availableInstruments.first {
                        $0.instrumentPublicId == newId
                    }
                }
            )) {
                Text(LocalizedStringKey(viewModel.isLoadingInstruments ? "common.loading" : "trading.order.selectInstrument"))
                    .tag("")
                ForEach(viewModel.availableInstruments.filter { $0.canTrade }, id: \.instrumentPublicId) { row in
                    Text(row.symbol).tag(row.instrumentPublicId)
                }
            }
        }

        Section(LocalizedStringKey("trading.order.orderSection")) {
            Picker(LocalizedStringKey("trading.order.sideLabel"), selection: $viewModel.side) {
                Text(LocalizedStringKey("trading.side.buy")).tag("buy")
                Text(LocalizedStringKey("trading.side.sell")).tag("sell")
            }
            .pickerStyle(.segmented)

            Picker(LocalizedStringKey("trading.order.orderTypeLabel"), selection: $viewModel.orderType) {
                ForEach(NewOrderSheetViewModel.orderTypes, id: \.self) { type in
                    Text(NewOrderSheetViewModel.displayName(forOrderType: type, in: appState.locale.catalogLanguage)).tag(type)
                }
            }

            HStack {
                Text(LocalizedStringKey("trading.order.quantityLabel"))
                Spacer()
                TextField("0.0", text: $viewModel.quantityText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 100)
            }

            if viewModel.needsPrice {
                HStack {
                    Text(LocalizedStringKey("trading.order.priceLabel"))
                    Spacer()
                    TextField("0.0", text: $viewModel.priceText)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 100)
                }
            }

            if viewModel.needsStopPrice {
                HStack {
                    Text(LocalizedStringKey("trading.order.stopPriceLabel"))
                    Spacer()
                    TextField("0.0", text: $viewModel.stopPriceText)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 100)
                }
            }
        }

        Section(LocalizedStringKey("trading.order.riskSection")) {
            HStack {
                Text(LocalizedStringKey("trading.order.leverageLabel"))
                Spacer()
                TextField(LocalizedStringKey("common.optional.placeholder"), text: $viewModel.leverageText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 80)
            }
            Toggle(LocalizedStringKey("trading.order.reduceOnlyLabel"), isOn: $viewModel.reduceOnly)
        }
    }
}

struct NewOrderSheet_Previews: PreviewProvider {
    static var previews: some View {
        NewOrderSheet(
            exchanges: ["kraken"],
            walletPublicId: "preview",
            walletIsPaper: true,
            onCancel: {},
            onConfirm: { _ in true }
        )
        .environment(AppState.shared)
    }
}
