import SwiftUI

/// Wrapper that pairs a `PositionSnapshot` with a fresh presentation
/// identity for SwiftUI `sheet(item:)` driving without retroactively
/// conforming the generated `PositionData` type, and ensuring each
/// presentation receives a fresh sheet view model and idempotency key.
private struct IdentifiedPosition: Identifiable {
    let id = UUID()
    let position: PositionSnapshot
}

/// Positions list with reduce / close actions (iOS-Position-Mutations).
///
/// Refactored to MVVM in v0.3.1 — data, async I/O, and the four
/// submit flows live in `PositionsViewModel`. The View binds
/// sheet/alert presentation flags via `@State`.
struct PositionsView: View {

    @Environment(AppState.self) private var appState
    @EnvironmentObject private var authService: AuthService
    @EnvironmentObject private var webSocketManager: WebSocketManager
    @State private var viewModel: PositionsViewModel?
    private let submitter: OrderSubmitter

    @State private var segment: PositionsSegment = .current
    @State private var actionSheetPosition: PositionSnapshot?
    @State private var reduceModalPosition: IdentifiedPosition?
    @State private var bracketModalPosition: IdentifiedPosition?
    @State private var trailingStopModalPosition: IdentifiedPosition?
    @State private var pendingClosePosition: PositionSnapshot?

    /// Test seam: a hosting test injects a ViewModel and submitter wired
    /// to an isolated store and mock API. Production passes nothing.
    init(
        viewModel: PositionsViewModel? = nil,
        submitter: OrderSubmitter = .shared
    ) {
        self._viewModel = State(initialValue: viewModel)
        self.submitter = submitter
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(LocalizedStringKey("positions.view.label"), selection: $segment) {
                    ForEach(PositionsSegment.allCases) { seg in
                        Text(LocalizedStringKey(seg.titleKey)).tag(seg)
                    }
                }
                .pickerStyle(.segmented)
                .padding()

                switch segment {
                case .current:
                    Group {
                        if let viewModel {
                    if viewModel.isLoading && viewModel.filteredPositions.isEmpty {
                        ProgressView(LocalizedStringKey("positions.loading"))
                    } else if PositionsViewModel.shouldShowLoadError(
                        filteredCount: viewModel.filteredPositions.count,
                        loadError: viewModel.loadError,
                        isLoading: viewModel.isLoading
                    ), let loadError = viewModel.loadError {
                        ContentUnavailableView(
                            LocalizedStringKey("positions.error.loadFailed.title"),
                            systemImage: "exclamationmark.triangle",
                            description: Text(loadError.localizedDescription)
                        )
                        .overlay(alignment: .bottom) {
                            Button(LocalizedStringKey("common.retry")) {
                                Task { await viewModel.load() }
                            }
                            .buttonStyle(.borderedProminent)
                            .padding()
                        }
                    } else if viewModel.filteredPositions.isEmpty {
                        ContentUnavailableView(
                            LocalizedStringKey("positions.empty.title"),
                            systemImage: "chart.line.flattrend.xyaxis",
                            description: Text(LocalizedStringKey("positions.empty.message"))
                        )
                    } else {
                        List(viewModel.filteredPositions, id: \.publicId) { position in
                            if authService.hasPermission(.managePositions) {
                                Button {
                                    actionSheetPosition = position
                                } label: {
                                    PositionCard(position: position)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("positions.row.\(position.publicId)")
                            } else {
                                PositionCard(position: position)
                                    .accessibilityIdentifier("positions.row.\(position.publicId)")
                            }
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                        .background(Color.bgBase)
                        .refreshable { await viewModel.load() }
                    }
                }
                    }
                case .pnlTimeline:
                    PnlTimelineView(staleOpenPositions: viewModel?.stalePositionsForSelectedWallet ?? []) {
                        await viewModel?.load()
                    }
                }
            }
            .navigationTitle(LocalizedStringKey("positions.navTitle"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    WalletPicker()
                }
            }
        }
        .task(id: appState.selectedWalletPublicId) {
            if viewModel == nil {
                viewModel = PositionsViewModel(api: appState.apiClient, appState: appState)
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
        .confirmationDialog(
            Self.actionSheetTitle(for: actionSheetPosition, in: appState.locale.catalogLanguage),
            isPresented: Binding(
                get: { actionSheetPosition != nil },
                set: { if !$0 { actionSheetPosition = nil } }
            ),
            presenting: actionSheetPosition
        ) { position in
            if authService.hasPermission(.managePositions) {
                if PositionsViewModel.canSubmitReduce(position: position) {
                    Button(LocalizedStringKey("positions.row.actions.close"), role: .destructive) {
                        guard viewModel?.canBeginReduce(for: position) == true else { return }
                        viewModel?.submitError = nil
                        pendingClosePosition = position
                    }
                    .disabled(viewModel?.canBeginReduce(for: position) != true)
                    .accessibilityLabel(LocalizedStringKey("positions.accessibility.label.closeButton"))
                    Button(LocalizedStringKey("positions.row.actions.reduce")) {
                        guard viewModel?.canBeginReduce(for: position) == true else { return }
                        viewModel?.submitError = nil
                        reduceModalPosition = IdentifiedPosition(position: position)
                    }
                    .disabled(viewModel?.canBeginReduce(for: position) != true)
                    .accessibilityLabel(LocalizedStringKey("positions.accessibility.label.reduceButton"))
                }
                if PositionsViewModel.canAttachPlan(position: position) {
                    Button(LocalizedStringKey("trading.bracket.attach")) {
                        bracketModalPosition = IdentifiedPosition(position: position)
                    }
                    Button(LocalizedStringKey("trading.trailingStop.attach")) {
                        trailingStopModalPosition = IdentifiedPosition(position: position)
                    }
                }
            }
            Button(LocalizedStringKey("positions.reduce.cancel"), role: .cancel) {
                actionSheetPosition = nil
            }
        } message: { position in
            Text(
                "\(PositionCard.direction(for: position.quantity, in: appState.locale.catalogLanguage)) \(position.quantity.formattedDecimal(in: appState.locale, fractionDigits: 4)) @ \(position.averagePrice?.formattedDecimal(in: appState.locale, fractionDigits: 4) ?? "—")"
            )
        }
        .alert(
            Self.closeConfirmationTitle(for: pendingClosePosition, in: appState.locale.catalogLanguage),
            isPresented: Binding(
                get: { pendingClosePosition != nil },
                set: { if !$0 { pendingClosePosition = nil } }
            ),
            presenting: pendingClosePosition
        ) { position in
            Button(LocalizedStringKey("positions.row.actions.close"), role: .destructive) {
                Task { await viewModel?.submitClose(position: position) }
            }
            Button(LocalizedStringKey("positions.reduce.cancel"), role: .cancel) {
                pendingClosePosition = nil
            }
        } message: { position in
            Text(Self.closeSubmitMessage(for: position, locale: appState.locale))
        }
        .sheet(item: $reduceModalPosition) { wrapper in
            ReducePositionView(
                position: wrapper.position,
                submitError: Binding(
                    get: { viewModel?.submitError },
                    set: { viewModel?.submitError = $0 }
                ),
                canStartReduce: {
                    viewModel?.canBeginReduce(for: wrapper.position) == true
                },
                onSubmitWithKey: { quantity, idempotencyKey in
                    await viewModel?.submitMarketReduce(
                        position: wrapper.position,
                        quantity: quantity,
                        idempotencyKey: idempotencyKey
                    ) ?? false
                }
            )
            .id(wrapper.id)
            .onDisappear {
                viewModel?.submitError = nil
            }
        }
        .sheet(item: $bracketModalPosition) { wrapper in
            AttachBracketSheet(
                position: wrapper.position,
                onSubmit: { slPrice, tpPrice, idempotencyKey in
                    await viewModel?.submitBracket(
                        position: wrapper.position,
                        slPrice: slPrice,
                        tpPrice: tpPrice,
                        idempotencyKey: idempotencyKey
                    ) ?? false
                }
            )
        }
        .sheet(item: $trailingStopModalPosition) { wrapper in
            AttachTrailingStopSheet(
                position: wrapper.position,
                onSubmit: { trailingPct, minLockPct, idempotencyKey in
                    await viewModel?.submitTrailingStop(
                        position: wrapper.position,
                        trailingPct: trailingPct,
                        minLockPct: minLockPct,
                        idempotencyKey: idempotencyKey
                    ) ?? false
                }
            )
        }
        .alert(
            LocalizedStringKey("common.error.submissionFailed"),
            isPresented: Binding(
                get: { reduceModalPosition == nil && viewModel?.submitError != nil },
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

    static func actionSheetTitle(for position: PositionSnapshot?, in language: CatalogLanguage) -> String {
        guard let position else { return "" }
        return String(
            format: LocaleStrings.localized("positions.row.actions.instrumentExchange", in: language),
            position.instrument,
            position.exchange
        )
    }

    static func closeConfirmationTitle(for position: PositionSnapshot?, in language: CatalogLanguage) -> String {
        return String(
            format: LocaleStrings.localized("positions.close.confirmTitle", in: language),
            position?.instrument
                ?? LocaleStrings.localized("positions.close.positionFallback", in: language)
        )
    }

    static func closeSubmitMessage(for position: PositionSnapshot, locale: AppLocale) -> String {
        return String(
            format: LocaleStrings.localized("positions.close.submitMessage", in: locale.catalogLanguage),
            abs(position.quantity).formattedDecimal(in: locale, fractionDigits: 4),
            position.instrument
        )
    }
}

/// In-screen sub-surface toggle for ``PositionsView``: the live
/// positions list vs. the read-only P&L timeline. Mirrors the web
/// `'current' | 'timeline'` segmented view.
enum PositionsSegment: String, CaseIterable, Identifiable {
    case current
    case pnlTimeline

    var id: String { rawValue }

    /// Catalog key for the segment's control label.
    var titleKey: String {
        switch self {
        case .current: return "positions.view.current"
        case .pnlTimeline: return "positions.view.timeline"
        }
    }
}

struct ReducePositionView: View {
    let position: PositionSnapshot
    @Binding private var submitError: String?
    private let onSubmitWithKey: (Double, String) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState
    @State private var viewModel: ReducePositionSheetViewModel

    init(
        position: PositionSnapshot,
        onSubmit: @escaping (Double) async -> Bool
    ) {
        self.init(
            position: position,
            submitError: .constant(nil),
            canStartReduce: { true },
            onSubmitWithKey: { quantity, _ in await onSubmit(quantity) }
        )
    }

    init(
        position: PositionSnapshot,
        submitError: Binding<String?> = .constant(nil),
        canStartReduce: @escaping @MainActor () -> Bool = { OrderSubmitter.shared.canStartCreate },
        onSubmitWithKey: @escaping (Double, String) async -> Bool
    ) {
        self.position = position
        self._submitError = submitError
        self.onSubmitWithKey = onSubmitWithKey
        self._viewModel = State(
            initialValue: ReducePositionSheetViewModel(
                position: position,
                createGate: canStartReduce
            )
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(LocalizedStringKey("common.position.label")) {
                    HStack {
                        Text(position.instrument)
                            .font(.headline)
                        Spacer()
                        Text("\(PositionCard.direction(for: position.quantity, in: appState.locale.catalogLanguage)) \(position.quantity.formattedDecimal(in: appState.locale, fractionDigits: 4))")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(LocalizedStringKey("common.averagePrice.label"))
                        Spacer()
                        Text(verbatim: position.averagePrice?.formattedDecimal(in: appState.locale, fractionDigits: 4) ?? "—")
                            .foregroundStyle(.secondary)
                    }
                    if position.hasStaleMark {
                        StalePositionMark(position: position)
                    }
                }
                Section {
                    HStack {
                        Text(LocalizedStringKey("positions.reduce.sizeLabel"))
                        Spacer()
                        Text(viewModel.quantity.formattedDecimal(in: appState.locale, fractionDigits: 4))
                            .font(.body.monospaced())
                    }
                    Slider(value: $viewModel.quantity, in: 0...viewModel.maxQuantity)
                        .disabled(viewModel.isSubmitting)
                    HStack {
                        ForEach([0.25, 0.5, 0.75, 1.0], id: \.self) { ratio in
                            Button(ratio.formattedPercent(in: appState.locale, fractionDigits: 0)) {
                                viewModel.applyRatio(ratio)
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                            .disabled(viewModel.isSubmitting)
                        }
                    }
                } header: {
                    Text(LocalizedStringKey("trading.order.quantityLabel"))
                } footer: {
                    Text(LocalizedStringKey("positions.reduce.footer"))
                }
            }
            .navigationTitle(LocalizedStringKey("positions.reduce.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringKey("positions.reduce.cancel")) { dismiss() }
                        .disabled(viewModel.isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(LocalizedStringKey("positions.reduce.confirm")) {
                        Task {
                            if await viewModel.submit(via: onSubmitWithKey) {
                                dismiss()
                            }
                        }
                    }
                    .disabled(!viewModel.canSubmit)
                }
            }
            .overlay {
                if viewModel.isSubmitting {
                    ProgressView().controlSize(.large)
                }
            }
            .interactiveDismissDisabled(viewModel.isSubmitting)
            .alert(
                LocalizedStringKey("common.error.submissionFailed"),
                isPresented: Binding(
                    get: { submitError != nil },
                    set: { if !$0 { submitError = nil } }
                ),
                presenting: submitError
            ) { _ in
                Button(LocalizedStringKey("common.ok"), role: .cancel) {
                    submitError = nil
                }
            } message: { error in
                Text(error)
            }
        }
    }
}

struct PositionCard: View {
    let position: PositionSnapshot

    @Environment(AppState.self) private var appState

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(position.instrument)
                    .font(.headline)
                Text(directionLabel)
                    .font(.caption)
                    .foregroundStyle(directionColor)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: position.unrealizedPnl?.formattedCurrency(in: appState.locale, code: "USD", fractionDigits: 2) ?? "—")
                    .font(.body.monospaced())
                    .foregroundStyle(Self.unrealizedPnlColor(for: position, appState: appState))
                Text(String(
                    format: LocaleStrings.localized("positions.row.avgPrice", in: appState.locale.catalogLanguage),
                    position.averagePrice?.formattedDecimal(in: appState.locale, fractionDigits: 4) ?? "—"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if position.hasStaleMark {
                    StalePositionMark(position: position)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    static func direction(for quantity: Double, in language: CatalogLanguage = .en) -> String {
        if quantity > 0 { return LocaleStrings.localized("positions.direction.long", in: language) }
        if quantity < 0 { return LocaleStrings.localized("positions.direction.short", in: language) }
        return LocaleStrings.localized("positions.direction.flat", in: language)
    }

    static func unrealizedPnlColor(for position: PositionSnapshot, appState: AppState) -> Color {
        guard !position.hasStaleMark, let pnl = position.unrealizedPnl else { return .secondary }
        return pnl >= 0 ? .financialRising(for: appState) : .financialFalling(for: appState)
    }

    private var directionLabel: String {
        return "\(Self.direction(for: position.quantity, in: appState.locale.catalogLanguage)) · \(position.quantity.formattedDecimal(in: appState.locale, fractionDigits: 4))"
    }

    private var directionColor: Color {
        if position.quantity > 0 { return Color.financialRising(for: appState) }
        if position.quantity < 0 { return Color.financialFalling(for: appState) }
        return .secondary
    }
}

struct PositionsView_Previews: PreviewProvider {
    static var previews: some View {
        PositionsView()
            .environment(AppState.shared)
            .environmentObject(AuthService.shared)
    }
}
