import SwiftUI

/// Orders + executions list, segmented by lifecycle state.
///
/// Refactored to MVVM in v0.3.1 — data, async I/O, and submit
/// flows live in `OrdersViewModel`. The View owns segment and
/// cancel confirmation state; the VM owns new-order presentation identity.
///
/// Picker tabs:
/// - Open: orders whose `status` is one of the live-lifecycle
///   members of the backend `OrderStatusEnum` (`new`, `submitted`,
///   `open`, `partially_filled`).
/// - Recent: every order the wallet selection grants visibility to,
///   newest-first, capped at 50 rows for paging discipline. Above them
///   stand the orders of the last 24 hours that were not placed.
/// - Fills: `ExecutionData` rows from `GET /api/executions`.
///
/// Wallet filter: orders + executions both expose
/// `walletPublicId`, so the list is scoped to
/// `AppState.selectedWalletPublicId` whenever a wallet is picked.
/// Rows whose `walletPublicId` is `nil` (legacy / system rows
/// without an owner) pass through so the UI never silently drops
/// data. The toolbar carries the shared ``WalletPicker``, so the
/// user can switch the wallet from Orders as on Positions; the picker
/// only ever scopes the backend to a wallet in the visible list.
struct OrdersView: View {

    @Environment(AppState.self) private var appState
    @EnvironmentObject private var authService: AuthService
    @EnvironmentObject private var webSocketManager: WebSocketManager
    @State private var viewModel: OrdersViewModel?
    private let submitter = OrderSubmitter.shared

    @State private var segment: OrdersSegment = .open
    @State private var pendingCancelOrder: OrderStatus?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(LocalizedStringKey("orders.segment.label"), selection: $segment) {
                    ForEach(OrdersSegment.allCases) { seg in
                        Text(LocalizedStringKey(seg.titleKey)).tag(seg)
                    }
                }
                .pickerStyle(.segmented)
                .padding()

                if let label = viewModel?.statusCheckWalletLabel {
                    OrdersWalletScopeNotice(label: label, language: appState.locale.catalogLanguage) {
                        viewModel?.showSelectedWallet()
                    }
                }

                List {
                    if let viewModel {
                        if OrdersViewModel.shouldShowLoadingPlaceholder(
                            isLoading: viewModel.isLoading,
                            activeSegmentIsEmpty: viewModel.isSegmentEmpty(segment)
                        ) {
                            Section {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text(LocalizedStringKey("common.loading"))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else if OrdersViewModel.shouldShowLoadError(
                            errorMessage: viewModel.errorMessage,
                            isLoading: viewModel.isLoading
                        ), let errorMessage = viewModel.errorMessage {
                            Section {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(LocalizedStringKey("common.error.loadFailed.title"))
                                            .font(.subheadline.weight(.semibold))
                                        Text(errorMessage)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(LocalizedStringKey("common.retry")) {
                                        Task { await viewModel.load() }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                        switch segment {
                        case .open:
                            ForEach(viewModel.filteredOpen, id: \.publicId) { order in
                                if authService.hasPermission(.cancelOrders) {
                                    OrderRow(order: order)
                                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                            Button(role: .destructive) {
                                                pendingCancelOrder = order
                                            } label: {
                                                Label(LocalizedStringKey("orders.row.swipeCancel"), systemImage: "xmark.circle")
                                            }
                                            .accessibilityLabel(LocalizedStringKey("orders.accessibility.label.cancelButton"))
                                            .disabled(order.planPublicId == nil)
                                        }
                                        .accessibilityIdentifier("orders.open.row.\(order.publicId)")
                                } else {
                                    OrderRow(order: order)
                                        .accessibilityIdentifier("orders.open.row.\(order.publicId)")
                                }
                            }
                        case .recent:
                            UnplacedOrdersSection(
                                orders: viewModel.filteredUnplaced,
                                locale: appState.locale
                            )
                            ForEach(viewModel.filteredRecent, id: \.publicId) { order in
                                OrderRow(order: order)
                            }
                        case .fills:
                            ForEach(viewModel.filteredFills, id: \.publicId) { execution in
                                ExecutionRow(execution: execution)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(Color.bgBase)
                .overlay { OrdersEmptyStateOverlay(viewModel: viewModel, segment: segment) }
                .refreshable { await viewModel?.load() }
            }
            .navigationTitle(LocalizedStringKey("orders.navTitle"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    WalletPicker()
                }
                if authService.hasPermission(.createOrders) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            viewModel?.beginNewOrderPresentation()
                        } label: {
                            Label(LocalizedStringKey("orders.newOrder.button"), systemImage: "plus.circle")
                        }
                        .disabled(viewModel?.canBeginNewOrder != true)
                    }
                }
            }
        }
        .task(id: appState.selectedWalletPublicId) {
            if viewModel == nil {
                viewModel = OrdersViewModel(api: appState.apiClient, appState: appState)
            }
            await viewModel?.load()

            guard let viewModel else { return }
            viewModel.startObservingLiveUpdates(from: webSocketManager.state)
            await withTaskCancellationHandler {
                try? await Task.sleep(nanoseconds: .max)
            } onCancel: {
                Task { @MainActor in
                    viewModel.stopObservingLiveUpdates()
                }
            }
        }
        .onChange(of: submitter.statusCheckRequests) { _, _ in
            Task { await viewModel?.load() }
        }
        .onChange(of: submitter.statusCheckWallet) { _, _ in
            Task { await viewModel?.load() }
        }
        .sheet(item: Self.newOrderPresentationBinding(for: viewModel)) { presentation in
            if let viewModel {
                NewOrderSheet(
                    exchanges: presentation.exchanges,
                    walletPublicId: presentation.walletPublicId,
                    walletIsPaper: presentation.walletIsPaper,
                    onCancel: {
                        viewModel.endNewOrderPresentation(id: presentation.id)
                    },
                    onConfirm: { review in
                        await viewModel.confirmNewOrder(review: review, presentationID: presentation.id)
                    },
                    errorMessage: { viewModel.newOrderError }
                )
                .id(presentation.id)
                .onDisappear {
                    viewModel.endNewOrderPresentation(id: presentation.id)
                }
            }
        }
        .alert(
            LocalizedStringKey("orders.cancel.confirmTitle"),
            isPresented: Binding(
                get: { pendingCancelOrder != nil },
                set: { if !$0 { pendingCancelOrder = nil } }
            ),
            presenting: pendingCancelOrder
        ) { order in
            Button(LocalizedStringKey("orders.cancel.confirmButton"), role: .destructive) {
                Task { await viewModel?.submitCancel(order: order) }
            }
            Button(LocalizedStringKey("orders.cancel.keepOpen"), role: .cancel) {
                pendingCancelOrder = nil
            }
        } message: { order in
            Text(Self.cancelConfirmationMessage(for: order, locale: appState.locale))
        }
        .alert(
            LocalizedStringKey("common.error.submissionFailed"),
            isPresented: Binding(
                get: { viewModel?.submitError != nil },
                set: { if !$0 { viewModel?.submitError = nil } }
            ),
            presenting: viewModel?.submitError
        ) { _ in
            Button(LocalizedStringKey("common.ok"), role: .cancel) {
                viewModel?.submitError = nil
            }
        } message: { error in
            Text(error)
        }
    }

    static func cancelConfirmationMessage(for order: OrderStatus, locale: AppLocale) -> String {
        let language = locale.catalogLanguage
        return String(
            format: LocaleStrings.localized("orders.cancel.confirmMessage", in: language),
            order.instrument,
            order.side.uppercased(),
            order.size.formattedDecimal(in: locale, fractionDigits: 4),
            order.price.map { $0.formattedDecimal(in: locale, fractionDigits: 4) }
                ?? LocaleStrings.localized("orders.cancel.marketPrice", in: language)
        )
    }

    /// Keep the sheet adapter View-owned while retaining the exact dismissal lifetime.
    @MainActor
    static func newOrderPresentationBinding(
        for model: OrdersViewModel?
    ) -> Binding<OrdersViewModel.NewOrderPresentation?> {
        let presentationID = model?.newOrderPresentation?.id
        return Binding(
            get: { model?.newOrderPresentation },
            set: { presentation in
                guard presentation == nil, let presentationID else { return }
                model?.endNewOrderPresentation(id: presentationID)
            }
        )
    }
}

enum OrdersSegment: String, CaseIterable, Identifiable {
    case open
    case recent
    case fills

    var id: String { rawValue }

    var title: String {
        switch self {
        case .open: return "Open"
        case .recent: return "Recent"
        case .fills: return "Fills"
        }
    }

    /// Catalog key for the segment title — drives the Picker's
    /// localized rendering via ``LocalizedStringKey``. Keep parallel
    /// to ``title`` until the raw-string ``title`` callers are
    /// migrated.
    var titleKey: String {
        switch self {
        case .open: return "orders.segment.open"
        case .recent: return "orders.segment.recent"
        case .fills: return "orders.segment.fills"
        }
    }

    /// Catalog key for the empty-state title shown when the segment
    /// has no rows, mirroring the Positions "No open positions" state.
    var emptyTitleKey: String {
        return "orders.empty.\(rawValue).title"
    }

    /// Catalog key for the empty-state description line.
    var emptyMessageKey: String {
        return "orders.empty.\(rawValue).message"
    }

    /// SF Symbol for the empty-state illustration.
    var emptySystemImage: String {
        switch self {
        case .open: return "list.bullet.rectangle"
        case .recent: return "clock.arrow.circlepath"
        case .fills: return "checkmark.circle"
        }
    }
}

/// Per-segment empty state drawn over the Orders list ("No open
/// orders", "No recent orders", "No fills"). Styled like the Positions
/// "No open positions" state. Renders nothing until the view model
/// exists and ``OrdersViewModel/shouldShowEmptyState(isLoading:errorMessage:activeSegmentIsEmpty:)``
/// allows it, so it never covers a fetch in flight or the error banner.
struct OrdersEmptyStateOverlay: View {
    let viewModel: OrdersViewModel?
    let segment: OrdersSegment

    var isVisible: Bool {
        guard let viewModel else { return false }
        return OrdersViewModel.shouldShowEmptyState(
            isLoading: viewModel.isLoading,
            errorMessage: viewModel.errorMessage,
            activeSegmentIsEmpty: viewModel.isSegmentEmpty(segment)
        )
    }

    var body: some View {
        if isVisible {
            ContentUnavailableView(
                LocalizedStringKey(segment.emptyTitleKey),
                systemImage: segment.emptySystemImage,
                description: Text(LocalizedStringKey(segment.emptyMessageKey))
            )
            .accessibilityIdentifier("orders.empty.\(segment.rawValue)")
        }
    }
}

private struct OrderRow: View {
    let order: OrderStatus

    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(order.instrument)
                    .font(.headline)
                Spacer()
                Text(order.status)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(statusBackgroundColor)
                    .cornerRadius(4)
            }
            HStack {
                Text("\(order.side) \(order.orderType)")
                Spacer()
                Text(String(
                    format: LocaleStrings.localized("orders.row.size", in: appState.locale.catalogLanguage),
                    order.size.formattedDecimal(in: appState.locale, fractionDigits: 4)
                ))
            }
            .font(.caption)
            .foregroundColor(.secondary)
            if let price = order.price {
                Text(String(
                    format: LocaleStrings.localized("orders.row.price", in: appState.locale.catalogLanguage),
                    price.formattedDecimal(in: appState.locale, fractionDigits: 4)
                ))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusBackgroundColor: Color {
        switch order.status {
        case "filled":
            return .brandGreen.opacity(0.2)
        case "cancelled", "rejected":
            return .lossRed.opacity(0.2)
        case "partially_filled":
            return .orange.opacity(0.2)
        default:
            return .brandRed.opacity(0.2)
        }
    }
}

/// Orders of the last 24 hours that Snapper didn't send or the venue
/// refused, each with the reason the backend stored, which is in English.
/// Renders nothing when there are none.
struct UnplacedOrdersSection: View {
    let orders: [UnplacedOrder]
    let locale: AppLocale

    var body: some View {
        if !orders.isEmpty {
            Section {
                ForEach(orders, id: \.commandPublicId) { order in
                    UnplacedOrderRow(order: order, locale: locale)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("orders.unplaced.row.\(order.commandPublicId)")
                }
            } header: {
                Text(verbatim: LocaleStrings.localized("orders.unplaced.title", in: locale.catalogLanguage))
            }
        }
    }
}

struct UnplacedOrderRow: View {
    let order: UnplacedOrder
    let locale: AppLocale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: order.instrument)
                    .font(.headline)
                Spacer()
                Text(verbatim: order.status)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.lossRed.opacity(0.2))
                    .cornerRadius(4)
            }
            HStack {
                Text(verbatim: "\(order.side) \(order.orderType)")
                Spacer()
                Text(verbatim: Self.sizeText(for: order, locale: locale))
            }
            .font(.caption)
            .foregroundColor(.secondary)
            if let priceText = Self.priceText(for: order, locale: locale) {
                Text(verbatim: priceText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Text(verbatim: Self.createdText(for: order, locale: locale))
                .font(.caption2)
                .foregroundColor(.secondary)
            if let reason = order.reason, !reason.isEmpty {
                Text(verbatim: reason)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    /// Up to eight decimals, because a small order such as 0.00006 BTC
    /// would read as 0.0001 with four.
    static func sizeText(for order: UnplacedOrder, locale: AppLocale) -> String {
        return String(
            format: LocaleStrings.localized("orders.row.size", in: locale.catalogLanguage),
            order.quantity.formatted(
                .number.precision(.fractionLength(0...8)).locale(locale.westernDigitsLocale)
            )
        )
    }

    static func priceText(for order: UnplacedOrder, locale: AppLocale) -> String? {
        return order.price.map { price in
            String(
                format: LocaleStrings.localized("orders.row.price", in: locale.catalogLanguage),
                price.formattedDecimal(in: locale, fractionDigits: 4)
            )
        }
    }

    static func createdText(
        for order: UnplacedOrder,
        locale: AppLocale,
        timeZone: TimeZone = .current
    ) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.locale = locale.westernDigitsLocale
        style.timeZone = timeZone
        return order.createdAt.formatted(style)
    }
}

private struct ExecutionRow: View {
    let execution: ExecutionRecord

    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(execution.instrument)
                    .font(.headline)
                Spacer()
                Text(execution.side)
                    .font(.caption)
                    .foregroundColor(execution.side == "buy" ? Color.financialRising(for: appState) : Color.financialFalling(for: appState))
            }
            HStack {
                Text(String(
                    format: LocaleStrings.localized("orders.execution.filledAtPrice", in: appState.locale.catalogLanguage),
                    execution.lastSize.formattedDecimal(in: appState.locale, fractionDigits: 4),
                    execution.lastPrice.formattedDecimal(in: appState.locale, fractionDigits: 4)
                ))
                Spacer()
                Text(String(
                    format: LocaleStrings.localized("orders.execution.feeWithAsset", in: appState.locale.catalogLanguage),
                    execution.fee.formattedDecimal(in: appState.locale, fractionDigits: 4),
                    execution.feeAsset
                ))
            }
            .font(.caption)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct OrdersView_Previews: PreviewProvider {
    static var previews: some View {
        OrdersView()
            .environment(AppState.shared)
            .environmentObject(AuthService.shared)
    }
}

/// Shown above the Orders list while Check Orders has scoped it to the
/// unresolved order's wallet rather than the selected one, so the filter
/// is never invisible, with a button back to the selected wallet.
struct OrdersWalletScopeNotice: View {
    let label: String
    let language: CatalogLanguage
    let onShowSelected: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wallet.bifold")
                .foregroundStyle(.orange)
            Text(verbatim: Self.message(label: label, language: language))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onShowSelected) {
                Text(verbatim: LocaleStrings.localized("orders.walletFilter.showSelected", in: language))
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("orders.walletFilter.showSelected")
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .accessibilityIdentifier("orders.walletFilter.notice")
    }

    static func message(label: String, language: CatalogLanguage) -> String {
        LocaleStrings.render("orders.walletFilter.pendingOrder", in: language, args: [label])
    }
}
