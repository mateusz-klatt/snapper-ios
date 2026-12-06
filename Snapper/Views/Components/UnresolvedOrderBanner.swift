import SwiftUI

/// The shell banner for an order whose outcome is unknown, already
/// submitted, or whose local record is stuck (snapper-ios #258, plan
/// section 3.6). ``MainTabView`` shows it above every tab, whatever the
/// Orders permissions, so it stays reachable after ``read:orders`` is
/// lost.
///
/// Actions: Check Orders (only when the Orders tab is available),
/// Retry (only in the exact scope the order was reviewed in), and
/// Dismiss, which first warns that the order may have been placed.
/// "Clear local record" replaces Dismiss once the outcome is known but
/// the record could not be cleared. A busy banner has no actions.
struct UnresolvedOrderBanner: View {
    let order: UnresolvedOrder
    let language: CatalogLanguage
    let locale: AppLocale
    let canCheckOrders: Bool
    let now: Date
    let onCheckOrders: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    let onCheckAgain: () -> Void

    @State private var confirmingDismiss = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if order.kind == .busy {
                    ProgressView()
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                Text(verbatim: LocaleStrings.localized(Self.titleKey(for: order.kind), in: language))
                    .font(.subheadline.weight(.semibold))
            }
            ForEach(Self.lines(for: order, language: language, locale: locale, now: now), id: \.self) { line in
                Text(verbatim: line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("unresolvedOrder.banner")
        .alert(
            LocalizedStringKey("orders.pending.dismiss.title"),
            isPresented: $confirmingDismiss
        ) {
            Button(LocalizedStringKey("backend.url.cancel"), role: .cancel) {
                confirmingDismiss = false
            }
            Button(LocalizedStringKey("orders.pending.action.dismiss"), role: .destructive) {
                onDismiss()
            }
        } message: {
            Text(LocalizedStringKey("orders.pending.dismiss.message"))
        }
    }

    @ViewBuilder
    private var actions: some View {
        let available = Self.actions(for: order, canCheckOrders: canCheckOrders)
        if !available.isEmpty {
            HStack(spacing: 8) {
                ForEach(available, id: \.self) { action in
                    Button {
                        perform(action)
                    } label: {
                        Text(verbatim: LocaleStrings.localized(action.titleKey, in: language))
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("unresolvedOrder.\(action.rawValue)")
                }
            }
        }
    }

    private func perform(_ action: Action) {
        switch action {
        case .checkOrders: onCheckOrders()
        case .retry: onRetry()
        case .dismiss: confirmingDismiss = true
        case .clearRecord: onDismiss()
        case .checkAgain: onCheckAgain()
        }
    }

    /// A banner button.
    enum Action: String, Hashable {
        case checkOrders
        case retry
        case dismiss
        case clearRecord
        case checkAgain

        var titleKey: String {
            switch self {
            case .checkOrders: return "orders.pending.action.checkOrders"
            case .retry: return "common.retry"
            case .dismiss: return "orders.pending.action.dismiss"
            case .clearRecord: return "orders.pending.action.clearRecord"
            case .checkAgain: return "orders.pending.action.checkAgain"
            }
        }
    }

    /// The buttons ``order`` offers. Busy offers none.
    static func actions(for order: UnresolvedOrder, canCheckOrders: Bool) -> [Action] {
        var actions: [Action] = []
        switch order.kind {
        case .busy:
            return []
        case .unavailable:
            return [.checkAgain]
        case .stuck:
            if canCheckOrders { actions.append(.checkOrders) }
            actions.append(.clearRecord)
        case .unknown, .alreadySubmitted, .unreadable:
            if canCheckOrders { actions.append(.checkOrders) }
            if order.canRetry { actions.append(.retry) }
            actions.append(.dismiss)
        }
        return actions
    }

    static func titleKey(for kind: UnresolvedOrder.Kind) -> String {
        switch kind {
        case .unknown, .unreadable, .unavailable: return "orders.pending.unknown.title"
        case .alreadySubmitted: return "orders.pending.alreadySubmitted.title"
        case .busy: return "orders.pending.busy.title"
        case .stuck: return "orders.pending.stuck.title"
        }
    }

    /// The banner's text lines: the order (side, quantity, instrument and
    /// wallet), how long it has been unresolved, what happened, whether
    /// Retry is parked, and the last action's error.
    static func lines(for order: UnresolvedOrder, language: CatalogLanguage, locale: AppLocale, now: Date) -> [String] {
        var lines: [String] = []
        if let summary = order.summary {
            let side = LocaleStrings.localized("trading.side.\(summary.side)", in: language)
            let quantity = NewOrderSheet.number(summary.quantity)
            let parts = ["\(side) \(quantity) \(summary.instrument)", order.walletLabel].compactMap { $0 }
            lines.append(parts.joined(separator: " · "))
        }
        if let createdAt = order.createdAt, order.kind != .busy {
            let relative = LocaleFormatters.relativeDateTime(for: locale).localizedString(for: createdAt, relativeTo: now)
            lines.append(LocaleStrings.render("orders.pending.age", in: language, args: [relative]))
        }
        if let messageKey = messageKey(for: order.kind) {
            lines.append(LocaleStrings.localized(messageKey, in: language))
        }
        if order.isParked {
            lines.append(LocaleStrings.localized("orders.pending.parked.message", in: language))
        }
        if let issue = order.issue {
            lines.append(LocaleStrings.localized(issueKey(issue), in: language))
        }
        return lines
    }

    private static func messageKey(for kind: UnresolvedOrder.Kind) -> String? {
        switch kind {
        case .unknown: return "orders.pending.unknown.message"
        case .alreadySubmitted: return "orders.pending.alreadySubmitted.message"
        case .busy: return nil
        case .stuck(let created): return created ? "orders.pending.stuck.created" : "orders.pending.stuck.rejected"
        case .unreadable: return "orders.pending.unreadable.message"
        case .unavailable: return "orders.pending.unavailable.message"
        }
    }

    private static func issueKey(_ issue: UnresolvedOrder.Issue) -> String {
        switch issue {
        case .saveFailed: return "trading.order.error.saveFailed"
        case .storageUnsupported: return "trading.order.error.storageUnsupported"
        case .clearFailed: return "orders.pending.error.clearFailed"
        }
    }
}
