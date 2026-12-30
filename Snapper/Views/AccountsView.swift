import SwiftUI

/// Read-only venue cash balances and open positions with fail-closed truth labels.
struct AccountsView: View {

    @Environment(AppState.self) private var appState
    @State private var viewModel: AccountsViewModel?

    var body: some View {
        NavigationStack {
            Group {
                if let viewModel {
                    if viewModel.isLoading && viewModel.filteredAccounts.isEmpty {
                        ProgressView(LocalizedStringKey("accounts.loading"))
                    } else if AccountsViewModel.shouldShowLoadError(
                        filteredCount: viewModel.filteredAccounts.count,
                        loadError: viewModel.loadError,
                        isLoading: viewModel.isLoading
                    ) {
                        ContentUnavailableView(
                            LocalizedStringKey("accounts.unavailable.title"),
                            systemImage: "exclamationmark.triangle",
                            description: Text(LocalizedStringKey("accounts.unavailable.message"))
                        )
                        .overlay(alignment: .bottom) {
                            Button(LocalizedStringKey("common.retry")) {
                                Task { await viewModel.load() }
                            }
                            .buttonStyle(.borderedProminent)
                            .padding()
                        }
                    } else if viewModel.filteredAccounts.isEmpty {
                        ContentUnavailableView(
                            LocalizedStringKey("accounts.empty.title"),
                            systemImage: "building.columns",
                            description: Text(LocalizedStringKey("accounts.empty.message"))
                        )
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            accountList(viewModel: viewModel, now: context.date)
                        }
                    }
                } else {
                    ProgressView(LocalizedStringKey("accounts.loading"))
                }
            }
            .navigationTitle(LocalizedStringKey("accounts.page.title"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    WalletPicker()
                }
            }
        }
        .task(id: appState.selectedWalletPublicId) {
            if viewModel == nil {
                viewModel = AccountsViewModel(appState: appState)
            }
            await viewModel?.load()

            guard let viewModel else { return }
            viewModel.startPollingLiveUpdates()
            await withTaskCancellationHandler {
                try? await Task.sleep(nanoseconds: .max)
            } onCancel: {
                Task { @MainActor in
                    viewModel.stopPollingLiveUpdates()
                }
            }
        }
    }

    private func accountList(viewModel: AccountsViewModel, now: Date) -> some View {
        let accounts = viewModel.filteredAccounts
        let anyNonAuthoritative = Self.shouldShowTruthBanner(
            accounts.map { viewModel.truth(for: $0, at: now) }
        )

        return List {
            Text(LocalizedStringKey("accounts.page.subtitle"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .listRowBackground(Color.clear)

            if anyNonAuthoritative {
                AccountTruthBanner()
                    .listRowBackground(Color.clear)
            }

            ForEach(accounts, id: \.publicId) { account in
                AccountCard(
                    account: account,
                    truth: viewModel.truth(for: account, at: now)
                )
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.bgBase)
        .refreshable { await viewModel.load() }
    }

    static func shouldShowTruthBanner(_ truths: [AccountTruth]) -> Bool {
        return truths.contains { !$0.isAuthoritative }
    }
}

/// Page-level warning shown whenever at least one row is not authoritative.
struct AccountTruthBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey("accounts.banner.title"))
                    .font(.subheadline.weight(.semibold))
                Text(LocalizedStringKey("accounts.banner.message"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}

/// Venue-account card with balance and open-position tables and a
/// collapsible provenance footer.
struct AccountCard: View {
    let account: PortfolioAccountState
    let truth: AccountTruth

    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            balances
            positions
            metadata
            AccountProvenanceFooter(account: account)
        }
        .padding(16)
        .background(Color.bgSurface, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.strokeSeparator, lineWidth: 1)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(verbatim: account.exchange)
                        .font(.headline)
                    Text(verbatim: Self.modeLabel(account.mode, appState: appState))
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                Text(verbatim: account.walletPublicId ?? noValue)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            AccountTruthBadge(status: truth.clientEffectiveStatus)
        }
    }

    private var balances: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionTitle("accounts.section.balances")
            if let entries = account.balances, !entries.isEmpty {
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            tableHeader("accounts.balance.currency")
                            tableHeader("accounts.balance.total")
                            tableHeader("accounts.balance.free")
                            tableHeader("accounts.balance.used")
                        }
                        ForEach(entries, id: \.currency) { entry in
                            GridRow {
                                Text(verbatim: entry.currency)
                                amount(exact: entry.totalDecimal, numeric: entry.total)
                                amount(exact: entry.freeDecimal, numeric: entry.free)
                                amount(exact: entry.usedDecimal, numeric: entry.used)
                            }
                            .font(.caption.monospaced())
                        }
                    }
                }
            } else {
                emptyRow("accounts.sectionEmpty.balances")
            }
            if let observedAt = account.balanceObservedAt {
                timestamp("accounts.meta.balancesObserved", date: observedAt)
            }
        }
    }

    private var positions: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionTitle("accounts.section.positions")
            if let entries = account.openPositions, !entries.isEmpty {
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            tableHeader("accounts.position.symbol")
                            tableHeader("accounts.position.side")
                            tableHeader("accounts.position.size")
                            tableHeader("accounts.position.entryPrice")
                            tableHeader("accounts.position.markPrice")
                            tableHeader("accounts.position.unrealizedPnl")
                            tableHeader("accounts.position.unrealizedFunding")
                        }
                        ForEach(entries, id: \.symbol) { entry in
                            GridRow {
                                Text(verbatim: entry.symbol)
                                Text(verbatim: Self.sideLabel(entry.side, appState: appState))
                                number(entry.size)
                                number(entry.entryPrice)
                                markPriceValue(entry)
                                pnl(entry.unrealizedPnl)
                                pnl(entry.unrealizedFunding)
                            }
                            .font(.caption.monospaced())
                        }
                    }
                }
            } else {
                emptyRow("accounts.sectionEmpty.positions")
            }
            if let observedAt = account.positionObservedAt {
                timestamp("accounts.meta.positionsObserved", date: observedAt)
            }
        }
    }

    @ViewBuilder
    private var metadata: some View {
        if let authoritativeUntil = account.authoritativeUntil {
            timestamp("accounts.meta.authoritativeUntil", date: authoritativeUntil)
        }
        if let error = account.error, !error.isEmpty {
            Text(verbatim: String(
                format: LocaleStrings.localized(
                    "accounts.meta.error",
                    in: appState.locale.catalogLanguage
                ),
                error
            ))
            .font(.caption)
            .foregroundStyle(Color.lossRed)
        }
    }

    private var noValue: String {
        return LocaleStrings.localized("accounts.noValue", in: appState.locale.catalogLanguage)
    }

    private func sectionTitle(_ key: String) -> some View {
        Text(LocalizedStringKey(key))
            .font(.caption.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
    }

    private func tableHeader(_ key: String) -> some View {
        Text(LocalizedStringKey(key))
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
    }

    private func number(_ value: Double) -> some View {
        Text(verbatim: Self.formatNumber(value, locale: appState.locale))
    }

    @ViewBuilder
    private func markPriceValue(_ entry: AccountPositionEntry) -> some View {
        let text = Self.markPriceText(entry, locale: appState.locale)
        if entry.markPrice != nil {
            HStack(spacing: 4) {
                Text(verbatim: text.price)
                if let badge = text.badge {
                    Text(verbatim: badge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Text(verbatim: text.price)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func markPriceText(_ entry: AccountPositionEntry, locale: AppLocale) -> (price: String, badge: String?) {
        guard let value = entry.markPrice else {
            let unavailable = LocaleStrings.localized(
                "positions.timeline.incompleteness.reasons.mark_unavailable",
                in: locale.catalogLanguage
            )
            return (unavailable, nil)
        }
        let price = formatNumber(value, locale: locale)
        guard entry.markSource == "futures_ticker" else { return (price, nil) }
        let source = LocaleStrings.localized("market.data.navTitle", in: locale.catalogLanguage)
        guard let asOf = entry.markAsOf else { return (price, source) }
        return (price, "\(source) · \(formatTimestamp(asOf, locale: locale))")
    }

    /// A balance amount: the venue's exact decimal when supplied, else
    /// the rounded number. A malformed exact value renders as no value.
    private func amount(exact: String?, numeric: Double?) -> some View {
        Text(verbatim: AccountProvenance.balanceAmount(
            exact: exact,
            numeric: numeric,
            locale: appState.locale
        ) ?? noValue)
    }

    @ViewBuilder
    private func pnl(_ value: Double?) -> some View {
        let text = Text(verbatim: Self.formatPnL(value, locale: appState.locale))
        if let value {
            text.foregroundStyle(Self.pnlColor(value, appState: appState))
        } else {
            text.foregroundStyle(.secondary)
        }
    }

    private func emptyRow(_ key: String) -> some View {
        Text(LocalizedStringKey(key))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func timestamp(_ key: String, date: Date) -> some View {
        Text(verbatim: String(
            format: LocaleStrings.localized(key, in: appState.locale.catalogLanguage),
            Self.formatTimestamp(date, locale: appState.locale)
        ))
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    static func formatNumber(_ value: Double, locale: AppLocale) -> String {
        return AccountProvenance.formatNumber(value, locale: locale)
    }

    static func formatPnL(_ value: Double?, locale: AppLocale) -> String {
        guard let value else {
            return LocaleStrings.localized("accounts.noValue", in: locale.catalogLanguage)
        }
        let formatted = formatNumber(value, locale: locale)
        return value > 0 ? "+\(formatted)" : formatted
    }

    static func formatTimestamp(_ value: Date, locale: AppLocale) -> String {
        return LocaleFormatters.timestamp(for: locale).string(from: value)
    }

    static func modeLabel(_ mode: String?, appState: AppState) -> String {
        guard let mode else {
            return LocaleStrings.localized("accounts.noValue", in: appState.locale.catalogLanguage)
        }
        switch mode {
        case "live", "paper":
            return LocaleStrings.localized(
                "accounts.mode.\(mode)",
                in: appState.locale.catalogLanguage
            )
        default:
            return mode
        }
    }

    static func sideLabel(_ side: String, appState: AppState) -> String {
        switch side {
        case "buy", "sell":
            return LocaleStrings.localized(
                "accounts.side.\(side)",
                in: appState.locale.catalogLanguage
            )
        default:
            return side
        }
    }

    static func pnlColor(_ value: Double, appState: AppState) -> Color {
        if value > 0 { return Color.financialRising(for: appState) }
        if value < 0 { return Color.financialFalling(for: appState) }
        return .secondary
    }
}

/// The resolved text of an ``AccountProvenanceFooter``: every label
/// and value it shows, in display order, in one catalog language. The
/// footer renders these strings verbatim, so asserting them asserts
/// the footer's text.
struct AccountProvenanceText: Equatable {
    /// One label and value pair; ``indented`` rows qualify the row
    /// above them (a component's source observation).
    struct Row: Equatable {
        let label: String
        let value: String
        let indented: Bool
    }

    let title: String
    let rows: [Row]
    let numericSourceTitle: String
    /// One row per balance: the currency and its numeric provenance.
    /// Empty when the payload has no balances.
    let numericSources: [Row]

    /// Resolves the footer text for ``account`` in ``language``. Known
    /// tokens go through the catalog, unknown tokens are shown verbatim
    /// and missing values as "no value".
    init(account: PortfolioAccountState, language: CatalogLanguage) {
        let localized = { (key: String) in LocaleStrings.localized(key, in: language) }
        let noValue = localized("accounts.noValue")
        let label = { (key: String?, raw: String) in key.map(localized) ?? raw }
        let observation = { (id: Int?) in AccountProvenance.sourceObservationLabel(id) ?? noValue }
        let row = { (key: String, value: String, indented: Bool) in
            Row(label: localized(key), value: value, indented: indented)
        }
        let reconciliation = account.reconciliation
        title = localized("accounts.provenance.title")
        rows = [
            row("accounts.provenance.valuation", label(AccountProvenance.valuationStatusKey(account.valuationStatus), account.valuationStatus), false),
            row("accounts.section.balances", label(AccountProvenance.componentStatusKey(account.balanceStatus), account.balanceStatus), false),
            row("accounts.provenance.sourceObservation", observation(account.balancePayloadSourceObservationId), true),
            row("accounts.section.positions", label(AccountProvenance.componentStatusKey(account.positionStatus), account.positionStatus), false),
            row("accounts.provenance.sourceObservation", observation(account.positionPayloadSourceObservationId), true),
            row("accounts.provenance.reconciliation", localized(AccountProvenance.reconciliationStatusKey(reconciliation.effectiveStatus)), false),
            row("accounts.provenance.evaluation", reconciliation.evaluationStatus.map { localized(AccountProvenance.evaluationStatusKey($0)) } ?? noValue, false),
        ]
        numericSourceTitle = localized("accounts.provenance.numericSource")
        numericSources = (account.balances ?? []).map { balance in
            Row(
                label: balance.currency,
                value: balance.numericProvenance.map { label(AccountProvenance.numericSourceKey($0), $0) } ?? noValue,
                indented: false
            )
        }
    }
}

/// Collapsible "Provenance" footer of an ``AccountCard``: valuation,
/// per-component observation status and source observation, the
/// server-effective reconciliation and latest evaluation status, and
/// each balance's numeric provenance. Collapsed by default so the card
/// keeps its table-first layout; every value is the server's, labelled
/// through the catalog or shown verbatim when the token is unknown.
struct AccountProvenanceFooter: View {
    let account: PortfolioAccountState

    @Environment(AppState.self) private var appState
    @State private var isExpanded: Bool

    /// Creates the footer, collapsed unless ``initiallyExpanded`` is set.
    init(account: PortfolioAccountState, initiallyExpanded: Bool = false) {
        self.account = account
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    /// The text this footer renders, in the app's catalog language.
    private var text: AccountProvenanceText {
        return AccountProvenanceText(account: account, language: appState.locale.catalogLanguage)
    }

    var body: some View {
        let text = text
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(Array(text.rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(verbatim: row.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.leading, row.indented ? 12 : 0)
                            Text(verbatim: row.value)
                                .font(row.indented ? .caption.monospaced() : .caption)
                        }
                    }
                }
                if !text.numericSources.isEmpty {
                    numericSources(text)
                }
            }
            .padding(.top, 6)
        } label: {
            Text(verbatim: text.title)
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
        }
    }

    private func numericSources(_ text: AccountProvenanceText) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: text.numericSourceTitle)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                ForEach(Array(text.numericSources.enumerated()), id: \.offset) { _, source in
                    GridRow {
                        Text(verbatim: source.label)
                            .font(.caption.monospaced())
                        Text(verbatim: source.value)
                            .font(.caption)
                    }
                }
            }
        }
    }
}

/// Client-effective venue truth badge.
struct AccountTruthBadge: View {
    let status: String

    private var presentation: AccountTruthStatusPresentation {
        AccountTruthStatusPresentation.forStatus(status)
    }

    var body: some View {
        Text(LocalizedStringKey(presentation.labelKey))
            .font(.caption.weight(.semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(foregroundColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(foregroundColor.opacity(0.4), lineWidth: 1)
            }
            .accessibilityLabel(LocalizedStringKey(presentation.tooltipKey))
    }

    private var foregroundColor: Color {
        switch presentation.tone {
        case .authoritative:
            return .profitGreen
        case .simulated:
            return .blue
        case .stale:
            return .orange
        case .corrupt:
            return .lossRed
        case .unsupported, .unknown:
            return .secondary
        }
    }
}

struct AccountsView_Previews: PreviewProvider {
    static var previews: some View {
        AccountsView()
            .environment(AppState.shared)
            .environmentObject(AuthService.shared)
    }
}
