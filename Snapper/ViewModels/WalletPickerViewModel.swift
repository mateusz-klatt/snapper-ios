import Foundation
import Observation
import os

/// ViewModel for `WalletPicker` — the top-bar wallet selector
/// surfaced in the Home / Positions / Orders tabs.
///
/// Extracted in v0.3.1 alongside `NewOrderSheetViewModel`. The View
/// is now a thin Menu binder that reads `availableWallets` /
/// `selectedWalletPublicId` from the VM (passthrough into the
/// shared `AppState`) and drives `loadWallets()` on appearance.
/// Architecture rules in `docs/architecture-mvvm.md`.
///
/// AppState is init-injected so tests can run against an
/// ephemeral `UserDefaults` instance instead of mutating
/// `AppState.shared`. The VM mutates `appState.availableWallets`
/// directly on a successful fetch and falls through to the first
/// wallet if the user has not yet picked one (first-launch UX).
@MainActor
@Observable
final class WalletPickerViewModel {

    var loadError: APIError?
    var isLoading = true

    private let api: APIClientProtocol
    private let appState: AppState
    private let submitter: OrderSubmitter

    private let logger = AppLogger.make(category: "WalletPickerViewModel")

    init(
        api: APIClientProtocol = APIClient.shared,
        appState: AppState = .shared,
        submitter: OrderSubmitter = .shared
    ) {
        self.api = api
        self.appState = appState
        self.submitter = submitter
    }
    var availableWallets: [WalletInfo] {
        return appState.availableWallets
    }

    var selectedWalletPublicId: String? {
        return appState.selectedWalletPublicId
    }
    var currentLabel: String {
        return Self.currentLabel(
            wallets: appState.availableWallets,
            selected: appState.selectedWalletPublicId,
            loadError: loadError,
            isLoading: isLoading,
            language: appState.locale.catalogLanguage
        )
    }

    var shouldShowLoadError: Bool {
        return Self.shouldShowLoadError(
            wallets: appState.availableWallets,
            loadError: loadError
        )
    }
    /// Fetch the user's accessible wallets via
    /// `APIClient.fetchWallets()`. Updates `appState.availableWallets`
    /// on success, falls through to the first wallet if no prior
    /// selection is cached, and stamps `loadError` on failure. The
    /// success path also clears any prior `loadError` so the menu
    /// recovers cleanly.
    ///
    /// A response requested before an eviction or a session change is
    /// never committed. The list is fetched again once after an eviction
    /// in the same session. If no current list can be obtained,
    /// `loadError` is set so an empty picker offers Retry instead of a
    /// dead-end "Wallets unavailable" label.
    func loadWallets() async {
        isLoading = true
        defer { isLoading = false }
        do {
            guard let wallets = try await appState.fetchCurrentWalletList(using: api) else {
                logger.info("Discarding a wallet list that was requested before an eviction or a session change")
                loadError = .invalidResponse
                return
            }
            appState.availableWallets = wallets
            loadError = nil
            let visible = appState.availableWallets
            if let selected = appState.selectedWalletPublicId,
               !visible.contains(where: { $0.publicId == selected }) {
                appState.selectedWalletPublicId = nil
            }
            if appState.selectedWalletPublicId == nil, let first = visible.first {
                appState.selectedWalletPublicId = first.publicId
            }
        } catch let error as APIError {
            logger.error(
                "Failed to fetch wallets: \(error.localizedDescription, privacy: .public)"
            )
            loadError = error
        } catch {
            logger.error(
                "Failed to fetch wallets: \(error.localizedDescription, privacy: .public)"
            )
            loadError = .invalidResponse
        }
    }

    /// Load the wallet list, then scope the backend session to the
    /// resulting selection. The picker runs this one flow both on
    /// appearance and from Retry, so a fallback selection picked after
    /// a failed first load also changes the backend scope.
    ///
    /// Scoping goes through ``AppState/scopeAutomatically(to:using:)``,
    /// so pickers that target the same wallet share one request. When
    /// scoping fails, the selection is rolled back to the last committed
    /// selection if that wallet is still visible, and cleared otherwise.
    /// The rollback is skipped when the session was torn down or changed
    /// (login or logout), when the selection changed while the refresh
    /// was in flight, or when another scope succeeded after this attempt
    /// started. In each case the failure says nothing about the current
    /// selection. For example, a 401 logout empties the wallet list, and
    /// a rollback would then delete a valid saved preference.
    func loadAndScope(using scoper: WalletScopeSelecting) async {
        await loadWallets()
        guard let publicId = appState.selectedWalletPublicId,
              appState.availableWallets.contains(where: { $0.publicId == publicId }) else {
            return
        }
        let sessionBeforeScope = appState.walletSessionVersion
        let commitsBeforeScope = appState.walletScopeCommitVersion
        if await appState.scopeAutomatically(to: publicId, using: scoper) {
            return
        }
        guard scoper.hasActiveWalletSession,
              appState.walletSessionVersion == sessionBeforeScope,
              appState.walletScopeCommitVersion == commitsBeforeScope,
              appState.selectedWalletPublicId == publicId else {
            return
        }
        let committed = appState.committedWalletPublicId
        let committedIsVisible = committed.map { id in
            appState.availableWallets.contains(where: { $0.publicId == id })
        } ?? false
        appState.selectedWalletPublicId = committedIsVisible ? committed : nil
    }

    /// Manual pick from the picker menu. The backend scope is asked
    /// first, and the selection is applied (and recorded as committed)
    /// only after the backend confirms it. A wallet that is not in the
    /// visible list (for example one evicted after the menu rendered)
    /// is never sent as a hint. A refused or failed scope leaves both
    /// the selection and the committed scope unchanged.
    @discardableResult
    func pickWallet(_ publicId: String, using scoper: WalletScopeSelecting) async -> Bool {
        guard appState.availableWallets.contains(where: { $0.publicId == publicId }) else {
            return false
        }
        guard await scoper.selectActiveWallet(publicId) else { return false }
        selectWallet(publicId)
        return true
    }

    /// Apply a selection the backend scope confirmed (manual pick), or
    /// clear the shared selection, so other tabs re-scope on the next
    /// render. A manual pick also ends a Check Orders wallet scope, so
    /// the Orders list follows the wallet the user just chose.
    func selectWallet(_ publicId: String?) {
        submitter.clearStatusCheckWallet()
        if let publicId {
            appState.recordCommittedWalletScope(publicId)
        }
        appState.selectedWalletPublicId = publicId
    }
    /// Backward-compatible test contract.
    /// When the wallet list could not be loaded and the user has no
    /// prior selection cached, the label collapses to a short
    /// "Wallets unavailable" prompt so the toolbar capsule signals
    /// the failure mode instead of staying stuck on
    /// "Loading wallets…".
    static func currentLabel(
        wallets: [WalletInfo],
        selected: String?,
        loadError: APIError? = nil,
        isLoading: Bool = true,
        language: CatalogLanguage = .en
    ) -> String {
        guard
            let id = selected,
            let wallet = wallets.first(where: { $0.publicId == id })
        else {
            if wallets.isEmpty {
                let key = isLoading && loadError == nil
                    ? "wallet.picker.loading"
                    : "wallet.picker.unavailable"
                return LocaleStrings.localized(key, in: language)
            }
            return LocaleStrings.localized("wallet.picker.selectWallet", in: language)
        }
        return walletDisplayName(wallet, language: language)
    }

    /// Decision helper for the error-state branch — returns `true`
    /// when the menu should render the "couldn't load" prompt
    /// instead of an empty (no-options) wallet list. Once any
    /// wallets exist (cached or loaded mid-session) we keep the
    /// picker functional and let the next refresh clear the error.
    static func shouldShowLoadError(
        wallets: [WalletInfo],
        loadError: APIError?
    ) -> Bool {
        guard loadError != nil else { return false }
        return wallets.isEmpty
    }

    /// Display name for a wallet in the picker chip and menu rows:
    /// ``<label> · <Mode>``, for example "paper · Paper" or
    /// "firm · Live". The mode is the localized wallet mode label, so
    /// a paper session cannot be mistaken for a live one; the backend
    /// keys wallets on ``(label, is_paper)`` and the UI mirrors that.
    /// Android renders the same format.
    static func walletDisplayName(
        _ wallet: WalletInfo,
        language: CatalogLanguage = .en
    ) -> String {
        return "\(wallet.label) · \(walletModeLabel(isPaper: wallet.isPaper, language: language))"
    }

    /// Localized wallet mode label ("Paper" or "Live").
    static func walletModeLabel(isPaper: Bool, language: CatalogLanguage = .en) -> String {
        let key = isPaper ? "wallet.mode.paper" : "wallet.mode.live"
        return LocaleStrings.localized(key, in: language)
    }
}
