import Foundation
import Observation
import os

/// Per-user UX state shared across tabs.
///
/// Lives outside `WSState` because it does not track live WebSocket
/// frames — only the wallet the user picked from `WalletPicker`. The
/// selection persists across app launches via `UserDefaults` so the
/// Home tab opens on the same wallet the user last selected.
///
/// `availableWallets` is a cache populated by `WalletPicker` after
/// `APIClient.fetchWallets()` succeeds. Treat it as a read-through
/// snapshot, not a source of truth — the picker re-fetches on view
/// appear.
///
/// `UserDefaults` is injected for test isolation; production code
/// uses `AppState.shared` which falls through to `.standard`.
@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    private static let walletKey = "selected_wallet_public_id"
    private static let localeKey = "snapper-locale"
    private static let financialColorPreferenceKey = financialColorPreferenceStorageKey
    private let userDefaults: UserDefaults
    private let preferredLanguagesProvider: () -> [String]
    private let apiClientProvider: @Sendable @MainActor () -> APIClientProtocol
    private let logger = AppLogger.make(category: "AppState")
    /// Single-flight handle for the locale-persist task spawned by
    /// ``locale.didSet``. Reassigning ``locale`` cancels any
    /// in-flight task and replaces it with a fresh one so a stale
    /// network request cannot complete after a newer locale change
    /// and overwrite ``User.default_language`` with the previous
    /// value. Login-path syncs go through ``syncLocaleToBackend``
    /// directly (not through this slot) because the login caller
    /// needs to ``await`` the result before flipping auth state.
    private var pendingLocaleSyncTask: Task<Void, Never>?

    var selectedWalletPublicId: String? {
        didSet {
            if let id = selectedWalletPublicId {
                userDefaults.set(id, forKey: Self.walletKey)
            } else {
                userDefaults.removeObject(forKey: Self.walletKey)
            }
        }
    }

    /// The shared wallet cache. Every write, whatever its source, drops
    /// the wallets in ``rejectedWalletIds``, so a stale or HTTP-cached
    /// list response can never put a rejected wallet back.
    var availableWallets: [WalletInfo] = [] {
        didSet {
            guard availableWallets.contains(where: { rejectedWalletIds.contains($0.publicId) }) else { return }
            availableWallets.removeAll { rejectedWalletIds.contains($0.publicId) }
        }
    }

    /// Wallets the backend rejected as not visible (refresh HTTP 404
    /// "wallet not found") in the current session. They are kept out of
    /// the wallet cache and are never sent as an active wallet hint
    /// again. Only a session change (login or logout) clears the set.
    @ObservationIgnored
    private(set) var rejectedWalletIds: Set<String> = []

    /// The last selection that a successful backend scope confirmed (or
    /// the persisted selection before any scope in this process). A
    /// failed automatic scope may only roll back to this value.
    @ObservationIgnored
    private(set) var committedWalletPublicId: String?

    /// Incremented by every successful scope commit. A failed automatic
    /// scope rolls back only if no scope succeeded after it started.
    @ObservationIgnored
    private(set) var walletScopeCommitVersion: UInt64 = 0

    /// In-flight automatic scope operations, keyed by target wallet.
    /// Each flight carries the attempt number it was started with, so a
    /// finished flight frees only its own slot.
    @ObservationIgnored
    private var automaticScopes: [String: (attempt: UInt64, task: Task<Bool, Never>)] = [:]

    /// Number of automatic scope flights started so far.
    @ObservationIgnored
    private var automaticScopeAttempts: UInt64 = 0

    /// Version of the shared wallet list. A wallet eviction or a session
    /// change increments it. A wallet load records the version before
    /// it fetches and drops its response when the version has changed.
    /// Without this check, a list fetched before a revocation could
    /// arrive after the eviction and put the evicted wallet back.
    /// Successful loads leave the version unchanged, so overlapping
    /// pickers do not discard each other's results.
    @ObservationIgnored
    private(set) var walletListVersion: UInt64 = 0

    /// Version of the signed-in session as the wallet code sees it. Only
    /// a session change (login or logout) increments it; an eviction
    /// does not. Code that must tell an unrelated eviction apart from a
    /// teardown compares this value instead of ``walletListVersion``.
    @ObservationIgnored
    private(set) var walletSessionVersion: UInt64 = 0

    /// Remove a wallet the backend reported as not visible, record it
    /// as rejected for the rest of the session, and clear the selection
    /// if it points at that wallet. This invalidates every wallet load
    /// that is still in flight.
    func evictWallet(_ publicId: String) {
        walletListVersion &+= 1
        rejectedWalletIds.insert(publicId)
        if selectedWalletPublicId == publicId {
            selectedWalletPublicId = nil
        }
        if committedWalletPublicId == publicId {
            committedWalletPublicId = nil
        }
        availableWallets.removeAll { $0.publicId == publicId }
    }

    /// Record a selection that the backend scope confirmed.
    func recordCommittedWalletScope(_ publicId: String) {
        committedWalletPublicId = publicId
        walletScopeCommitVersion &+= 1
    }

    /// Single-flight automatic scope to `publicId`. A second caller for
    /// the same target awaits the request that is already in flight and
    /// does not send its own. Rejected wallets are refused without a
    /// request.
    ///
    /// The outcome is applied once, inside the shared flight, in the same
    /// main-actor step in which the request returns: the slot is freed,
    /// a success is recorded as the committed selection, and a failure
    /// runs ``rollBackFailedAutomaticScope(_:scoper:sessionAtStart:commitsAtStart:)``.
    /// Callers that awaited the flight only read its result. A waiter
    /// that resumes late, after a newer flight for the same wallet has
    /// started, therefore cannot roll back the selection that the newer
    /// flight is scoping, and a retry that starts after the failure
    /// never joins the finished flight.
    func scopeAutomatically(to publicId: String, using scoper: WalletScopeSelecting) async -> Bool {
        guard !rejectedWalletIds.contains(publicId) else { return false }
        if let inFlight = automaticScopes[publicId] {
            return await inFlight.task.value
        }
        automaticScopeAttempts &+= 1
        let attempt = automaticScopeAttempts
        let sessionAtStart = walletSessionVersion
        let commitsAtStart = walletScopeCommitVersion
        let task = Task { @MainActor in
            let succeeded = await scoper.selectActiveWallet(publicId)
            if automaticScopes[publicId]?.attempt == attempt {
                automaticScopes[publicId] = nil
            }
            if succeeded {
                recordCommittedWalletScope(publicId)
            } else {
                rollBackFailedAutomaticScope(
                    publicId,
                    scoper: scoper,
                    sessionAtStart: sessionAtStart,
                    commitsAtStart: commitsAtStart
                )
            }
            return succeeded
        }
        automaticScopes[publicId] = (attempt, task)
        return await task.value
    }

    /// Roll a failed automatic scope back to the last committed
    /// selection if that wallet is still visible, and clear the
    /// selection otherwise.
    ///
    /// The rollback is skipped when the session was torn down or changed
    /// (login or logout), when the selection moved away from `publicId`
    /// while the request was in flight, or when another scope succeeded
    /// after this flight started. In each case the failure says nothing
    /// about the current selection. For example, a 401 logout empties
    /// the wallet list, and a rollback would then delete a valid saved
    /// preference.
    private func rollBackFailedAutomaticScope(
        _ publicId: String,
        scoper: WalletScopeSelecting,
        sessionAtStart: UInt64,
        commitsAtStart: UInt64
    ) {
        guard scoper.hasActiveWalletSession,
              walletSessionVersion == sessionAtStart,
              walletScopeCommitVersion == commitsAtStart,
              selectedWalletPublicId == publicId else {
            return
        }
        let committedIsVisible = committedWalletPublicId.map { id in
            availableWallets.contains(where: { $0.publicId == id })
        } ?? false
        selectedWalletPublicId = committedIsVisible ? committedWalletPublicId : nil
    }

    /// Seed the wallet cache for a screen that needs the wallet catalog
    /// (the device-preference editor) when nothing has populated it yet.
    ///
    /// The response is dropped when an eviction or a session change
    /// happened while it was in flight, and also when the cache was
    /// populated in the meantime (for example by the wallet picker). A
    /// late seed must not replace a fresher list: a list without the
    /// selected wallet would leave the P&L request key unchanged, so the
    /// P&L screen would keep hiding a result it already has. Fetch
    /// errors are logged and otherwise ignored.
    func seedWalletCatalogIfEmpty(using api: APIClientProtocol) async {
        guard availableWallets.isEmpty else { return }
        let versionAtStart = walletListVersion
        do {
            let wallets = try await api.fetchWallets()
            guard walletListVersion == versionAtStart, availableWallets.isEmpty else { return }
            availableWallets = wallets
        } catch {
            logger.info("Wallet catalog refresh skipped: \(error.localizedDescription)")
        }
    }

    /// Clear the cached wallet list when the session changes (login or
    /// logout) and invalidate every wallet load that is still in
    /// flight. The persisted selection is kept, because a later login
    /// revalidates it against the new visible list.
    func resetWalletsForSessionChange() {
        walletListVersion &+= 1
        walletSessionVersion &+= 1
        rejectedWalletIds = []
        availableWallets = []
    }

    /// Fetch the wallet list and return it only if no eviction or session
    /// change happened while the request was in flight. After an eviction
    /// in the same session the list is fetched once more, because the
    /// discarded response may have been the only source of the wallets
    /// that are still visible. Returns `nil` when the session changed or
    /// the second response is stale as well, so the caller can surface a
    /// retryable state instead of committing an old list. Rejected
    /// wallets are filtered out of the returned list.
    func fetchCurrentWalletList(using api: APIClientProtocol) async throws -> [WalletInfo]? {
        let sessionAtStart = walletSessionVersion
        for _ in 0..<2 {
            let versionAtStart = walletListVersion
            let wallets = try await api.fetchWallets()
            if walletListVersion == versionAtStart {
                return wallets.filter { !rejectedWalletIds.contains($0.publicId) }
            }
            if walletSessionVersion != sessionAtStart {
                return nil
            }
        }
        return nil
    }

    var apiClient: APIClientProtocol { apiClientProvider() }

    /// Monotonic invalidation tick, bumped whenever the AI-review inbox
    /// records an accepted decision.
    ///
    /// Surfaces holding a CACHED pending count — ``HomeView``'s
    /// entry-card badge — observe it to learn their snapshot went stale
    /// while the user was inside the inbox. It carries no data and is
    /// never persisted: it is an invalidation signal, not a channel, so
    /// the badge refetches its own authoritative count rather than
    /// trusting a number pushed from another screen.
    var aiReviewDecisionTick: Int = 0

    /// Operators the caller may act AS, populated by
    /// ``EditDevicePrefView`` on appearance via
    /// ``APIClient.fetchOperators``. Treated as a read-through
    /// cache — the editor refetches every time the sheet opens so
    /// stale catalogs do not narrow the scope picker.
    var availableOperators: [OperatorInfo] = []

    /// User-selected country code that drives the SwiftUI
    /// environment locale (``Text`` / ``LocalizedStringKey``
    /// resolution + date formatting) and the catalog-language
    /// fallback. Persisted to UserDefaults under ``"snapper-locale"``
    /// (matches web v3 localStorage key). Mutating this triggers
    /// the SwiftUI environment chain at the app root to re-resolve
    /// every ``Text(LocalizedStringKey(...))`` in the view tree.
    ///
    /// The ``didSet`` mirror to backend ``User.default_language``
    /// is latest-wins: every assignment cancels any prior in-flight
    /// task before scheduling its own. Without this, two rapid
    /// locale flips can race and the older request could complete
    /// after the newer one — leaving backend ``default_language``
    /// stale relative to the on-screen locale. Same-value
    /// assignments are dropped early so a no-op write does not
    /// cancel a legitimate in-flight task.
    ///
    /// Login drives a separate code path that calls
    /// ``syncLocaleToBackend(skipAuthCheck:authService:)`` directly
    /// before the auth-state flip so the first post-login fetch
    /// sees the persisted preference.
    var locale: AppLocale {
        didSet {
            guard oldValue != locale else { return }
            userDefaults.set(locale.rawValue, forKey: Self.localeKey)
            pendingLocaleSyncTask?.cancel()
            pendingLocaleSyncTask = Task { @MainActor [weak self] in
                await self?.syncLocaleToBackend(skipAuthCheck: false)
            }
        }
    }

    /// Per-user financial-direction color convention preference.
    ///
    /// Defaults to ``.auto`` (locale-derived) on first run. The
    /// resolver in [[FinancialColorPreference.swift]] maps the
    /// stored preference + the current ``locale`` to a concrete
    /// ``EffectiveFinancialColorConvention``; mutating either field
    /// triggers SwiftUI re-render of every view that uses the
    /// ``Color.financialRising(for:)`` / ``financialFalling(for:)``
    /// helpers.
    ///
    /// Persisted under the same UserDefaults key the web localStorage
    /// uses (cross-platform parity — see Phase E precedent for
    /// `snapper-financial-color-preference`).
    var financialColorPreference: FinancialColorPreference {
        didSet {
            userDefaults.set(financialColorPreference.rawValue, forKey: Self.financialColorPreferenceKey)
        }
    }

    /// Initialize app state. ``preferredLanguagesProvider`` is
    /// injected (rather than reading ``Locale.preferredLanguages``
    /// directly) so XCTest can pass deterministic literal arrays
    /// without process-wide ``setenv("AppleLanguages", ...)``
    /// mutations.
    ///
    /// ``apiClientProvider`` is a lazy closure (not a stored
    /// ``APIClientProtocol`` value) so the production default
    /// ``{ APIClient.shared }`` does not evaluate ``APIClient.shared``
    /// at ``AppState.shared`` init time. ``APIClient.shared`` is
    /// itself a ``@MainActor`` static that holds a reference to
    /// ``AuthService.shared``; resolving it eagerly during
    /// ``AppState.shared``'s init triggers a static-init cycle in
    /// production. The closure captures the symbol but defers
    /// evaluation until ``apiClient`` is accessed, when both singletons
    /// are fully initialized.
    init(
        userDefaults: UserDefaults = .standard,
        preferredLanguagesProvider: @escaping () -> [String] = { Locale.preferredLanguages },
        apiClientProvider: @escaping @Sendable @MainActor () -> APIClientProtocol = { APIClient.shared }
    ) {
        self.userDefaults = userDefaults
        self.preferredLanguagesProvider = preferredLanguagesProvider
        self.apiClientProvider = apiClientProvider
        self.selectedWalletPublicId = userDefaults.string(forKey: Self.walletKey)
        self.committedWalletPublicId = userDefaults.string(forKey: Self.walletKey)
        self.locale = LocaleResolver.resolveInitialLocale(
            userDefaults: userDefaults,
            preferredLanguages: preferredLanguagesProvider(),
            localeKey: Self.localeKey
        )
        if let raw = userDefaults.string(forKey: Self.financialColorPreferenceKey),
           let parsed = FinancialColorPreference(rawValue: raw) {
            self.financialColorPreference = parsed
        } else {
            self.financialColorPreference = .auto
        }
    }

    /// Persist ``locale.catalogLanguage.rawValue`` to backend
    /// ``User.default_language`` so the description endpoint resolves
    /// strings in the user's preferred catalog language.
    ///
    /// Two entry points:
    /// - ``locale.didSet`` calls this with ``skipAuthCheck: false`` —
    ///   the helper no-ops when logged out (the next login will
    ///   persist whatever the current locale is at that moment).
    /// - ``AuthService.login`` success branch calls this with
    ///   ``skipAuthCheck: true`` BEFORE flipping ``isAuthenticated``,
    ///   so the first post-login fetch sees the persisted value
    ///   without a refetch round-trip.
    ///
    /// On success, posts ``.appStateLocaleDidPersist`` with
    /// ``object: self`` and ``userInfo["language"]`` carrying the
    /// language code that was actually persisted, so subscribers
    /// (e.g. ``MarketDataViewModel``) can filter by source instance
    /// and refresh state with the language they know was accepted.
    /// On failure, swallows the error after logging — the local
    /// ``UserDefaults`` persist already happened and the banner
    /// refreshes on the next locale change or relaunch.
    ///
    /// Cancellation: the helper captures ``locale.catalogLanguage.rawValue``
    /// at entry, awaits the backend call, then checks ``Task.isCancelled``
    /// before posting the notification. If a newer ``locale.didSet``
    /// fires while this call is in flight, the prior task is
    /// cancelled and its post-completion notification is suppressed
    /// so subscribers only see a notification corresponding to the
    /// freshest accepted language.
    func syncLocaleToBackend(
        skipAuthCheck: Bool,
        authService: AuthService = .shared
    ) async {
        if !skipAuthCheck && !authService.isAuthenticated {
            return
        }
        guard authService.hasPermission(.manageSelfAccount) else { return }
        let intendedLanguage = locale.catalogLanguage.rawValue
        do {
            try await apiClient.updateDefaultLanguage(intendedLanguage)
            if Task.isCancelled {
                return
            }
            NotificationCenter.default.post(
                name: .appStateLocaleDidPersist,
                object: self,
                userInfo: ["language": intendedLanguage]
            )
        } catch {
            logger.error("syncLocaleToBackend failed: \(String(describing: error), privacy: .public)")
        }
    }
}

extension Notification.Name {
    /// Posted by ``AppState.syncLocaleToBackend(...)`` after the
    /// backend successfully accepts the new ``default_language``.
    /// View models subscribe to refetch description-bearing
    /// endpoints so the rendered prose matches the just-persisted
    /// language without waiting for the user to re-navigate.
    static let appStateLocaleDidPersist = Notification.Name("appStateLocaleDidPersist")
}
