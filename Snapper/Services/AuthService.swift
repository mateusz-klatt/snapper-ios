import Foundation
import Combine
import os

extension UserProfile {
    /// Unrecognized roles keep zero permissions even if the backend lists some.
    func hasPermission(_ permission: Permission) -> Bool {
        role.isKnown && effectivePermissions?.contains(permission) == true
    }
}

@MainActor
class AuthService: ObservableObject {
    static let shared = AuthService()

    private let logger = AppLogger.make(category: "Auth")

    @Published var isAuthenticated = false
    @Published var currentUser: UserProfile?
    @Published var error: LoginViewError?

    /// Data surfaces and streaming stay inactive for roles this build does not recognize.
    var canUseAuthenticatedFeatures: Bool {
        isAuthenticated && currentUser?.role.isKnown == true
    }

    private var wsToken: String?
    private let session: URLSession
    private let apiBaseURLProvider: @MainActor () -> String

    /// Single-flight slot shared by token refresh and wallet scoping.
    /// Concurrent callers await the same session rotation so refresh
    /// cookies cannot race each other.
    ///
    /// Without this coalescing, multiple parallel REST calls (e.g.
    /// ``HomeView.loadData``'s ``async let`` orders + positions) that
    /// each receive a 401 would each call ``fetchFreshWsToken()`` ->
    /// stampede of refresh requests + race-y double logout when the
    /// refresh itself returns 401.
    private var refreshTask: Task<RefreshAttempt, Never>?
    private var refreshTaskId: UInt64?
    private var nextRefreshTaskId: UInt64 = 0
    /// Invalidates refresh work that belongs to a session being torn
    /// down. Cancellation alone is insufficient because another caller
    /// may already be queued on the cancelled task and otherwise start a
    /// replacement refresh while ``logout()`` is awaiting the server.
    private var refreshGeneration: UInt64 = 0
    private var isLoggingOut = false
    private var logoutTask: Task<Void, Never>?
    /// Single-flight slot for ``restoreSession()`` so a repeated
    /// cold-start trigger cannot redeem the one-use refresh cookie twice.
    private var restoreTask: Task<Bool, Never>?
    /// Advanced at the start of every ``login(username:password:)`` and
    /// ``logout()``. A cold-start restore captures it before its request
    /// and commits neither cookies nor session state once it moved, so a
    /// late restore response cannot overwrite a newer login or revive a
    /// session the user has just signed out of.
    private var sessionEpoch: UInt64 = 0
    /// The ws_token a cold-start restore minted, handed once to the first
    /// WebSocket handshake of that same session, so the launch does not
    /// rotate the refresh cookie a second time right away.
    private var handshakeToken: (token: String, expiresAt: Date, pin: SessionPin)?
    /// True from a successful login until that session's first WebSocket
    /// handshake. While it is set, the ws_token of a wallet scope is
    /// kept in ``handshakeToken``, so a scope that completes before the
    /// socket asks for `auth_required` does not leave the handshake to
    /// rotate the refresh cookie a second time (#267).
    private var awaitsFirstHandshake = false

    private let appStateProvider: @Sendable @MainActor () -> AppState

    /// Sends one auth request and returns the accepted response.
    typealias AuthTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let authTransport: AuthTransport

    /// Initialize the auth service.
    ///
    /// ``appStateProvider`` is a lazy closure rather than a stored
    /// ``AppState`` value to avoid a static-init cycle: ``AppState.shared``
    /// captures a closure pointing at ``APIClient.shared`` (which in
    /// turn holds ``AuthService.shared``). Resolving any singleton's
    /// dependency eagerly during another singleton's init would
    /// re-enter the chain. The closure captures the symbol but does
    /// not evaluate it until ``login()`` calls it after both
    /// singletons are fully initialized.
    ///
    /// ``authTransport`` sends the login, refresh and logout requests;
    /// it defaults to ``URLSession/authData(for:)`` on ``session``.
    /// Tests replace it to hold a reply past a cancellation.
    init(
        session: URLSession = .shared,
        apiBaseURLProvider: @MainActor @escaping () -> String = { AppConfig.apiBaseURL },
        appStateProvider: @escaping @Sendable @MainActor () -> AppState = { AppState.shared },
        authTransport: AuthTransport? = nil
    ) {
        self.session = session
        self.authTransport = authTransport ?? { request in try await session.authData(for: request) }
        self.apiBaseURLProvider = apiBaseURLProvider
        self.appStateProvider = appStateProvider
    }

    private convenience init() {
        self.init(session: .shared)
    }

    func login(username: String, password: String) async {
        sessionEpoch &+= 1
        handshakeToken = nil
        awaitsFirstHandshake = false
        let epoch = sessionEpoch
        guard let url = URL(string: "\(apiBaseURLProvider())\(AppConfig.Endpoints.login)") else {
            error = .invalidURL
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(AppConfig.ContentType.json, forHTTPHeaderField: AppConfig.HTTPHeader.contentType)

        let provenance = EnvelopeMinter.shared.next(.control)
        let envelope = LoginRequest(
            type: "login_request",
            sequenceId: provenance.sequenceId,
            publicId: provenance.publicId,
            timestamp: provenance.timestamp,
            sessionId: provenance.sessionId,
            topic: nil,
            payload: LoginBody(
                username: username,
                password: password,
                rememberMe: nil,
                permissions: nil
            )
        )
        do {
            request.httpBody = try Self.envelopeEncoder.encode(envelope)
        } catch {
            self.error = .serializationFailed
            return
        }

        attachStoredCookies(to: &request)

        do {
            let (data, response) = try await authTransport(request)

            guard let httpResponse = response as? HTTPURLResponse else {
                self.error = .invalidResponse
                return
            }
            /// A logout or newer login that started while this request
            /// was in flight owns the session now: drop the response
            /// together with its cookies.
            guard sessionEpoch == epoch, !isLoggingOut else {
                logger.info("Discarding a login response that a logout or newer login superseded")
                return
            }
            storeCookies(from: httpResponse)

            if httpResponse.statusCode == 200 {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let loginResponse = try decoder.decode(LoginResponse.self, from: data)
                currentUser = loginResponse.payload.user
                appStateProvider().resetWalletsForSessionChange()
                self.error = nil
                /// Persist the locale BEFORE flipping ``isAuthenticated``.
                /// Flipping the @Published bool triggers the root view's
                /// post-login navigation synchronously on the next
                /// SwiftUI runloop tick; any ``await`` placed AFTER the
                /// flip would return into a world where MarketDataView
                /// has already mounted and started its first description
                /// fetch against a stale backend ``default_language``.
                /// Sequencing the persist first guarantees first-fetch
                /// correctness without a refetch round-trip.
                await appStateProvider().syncLocaleToBackend(skipAuthCheck: true, authService: self)
                /// Defend against a server that 401s the immediate
                /// ``/auth/me/update`` call placed inside this login
                /// flow. ``APIClient.request`` calls ``authService.logout()``
                /// on terminal 401s, which clears ``currentUser`` and
                /// invalidates the cookies. ``syncLocaleToBackend``
                /// swallows the throw so without this guard ``login()``
                /// would proceed to set ``isAuthenticated = true`` with
                /// ``currentUser == nil`` against an already-invalidated
                /// session, dropping the user into a half-logged-in
                /// state the UI cannot recover from.
                guard currentUser != nil else {
                    self.error = .invalidResponse
                    return
                }
                awaitsFirstHandshake = sessionEpoch == epoch
                isAuthenticated = true
                await DeviceRegistrationService.shared().onLogin(
                    canRegister: hasPermission(.manageSelfAccount)
                )
            } else {
                let errorResponse = try? JSONDecoder().decode(ErrorResponse.self, from: data)
                self.error = errorResponse.map { .serverDetail($0.detail) } ?? .loginFailed
            }
        } catch let decodingError as DecodingError {
            logger.error(
                "Login response decoding failed: \(String(describing: decodingError), privacy: .public)"
            )
            refreshGeneration &+= 1
            refreshTask?.cancel()
            refreshTask = nil
            refreshTaskId = nil
            wsToken = nil
            currentUser = nil
            isAuthenticated = false
            self.error = .invalidResponse
        } catch {
            self.error = .network(error.localizedDescription)
        }
    }

    /// Shared encoder for outbound provenance envelopes. The custom
    /// date strategy emits millisecond-precision ISO 8601 so REST
    /// and WebSocket frames carry timestamps in the same shape as
    /// the frontend's ``new Date().toISOString()`` (`stampProvenance`
    /// in `frontend/src/lib/apiClient.ts`).
    private static let envelopeEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(EnvelopeMinter.formatTimestamp(date))
        }
        return encoder
    }()

    func logout() async {
        if let logoutTask {
            await logoutTask.value
            return
        }

        isLoggingOut = true
        refreshGeneration &+= 1
        sessionEpoch &+= 1
        handshakeToken = nil
        awaitsFirstHandshake = false

        /// Cancel any in-flight refresh BEFORE tearing down local
        /// session state — without this, ``performRefresh()`` can
        /// resolve after logout completes and re-stamp ``wsToken``
        /// with a value bound to a session the user has just signed
        /// out of. The stale token would be picked up by the next
        /// WS reconnect (or REST 401 retry) and bind the next
        /// session to the prior identity for that token's lifetime.
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskId = nil

        /// Sign out locally before any `await`: the backend's cookies are
        /// taken out of the store right here, together with the epoch
        /// bump above that invalidates a pending restore. If the app is
        /// terminated while the server call below is still running, the
        /// next launch finds no refresh cookie and stays signed out. The
        /// captured cookies are sent once more, explicitly, so the
        /// server can still revoke the session.
        let baseURL = apiBaseURLProvider()
        let credentials = takeAuthCookies(baseURL: baseURL)
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await DeviceRegistrationService.shared().onLogout()
            await self.logoutFromServer(baseURL: baseURL, credentials: credentials)
            self.wsToken = nil
            self.currentUser = nil
            self.isAuthenticated = false
            self.appStateProvider().resetWalletsForSessionChange()
            self.isLoggingOut = false
            self.logoutTask = nil
        }
        logoutTask = task
        await task.value
    }

    private func logoutFromServer(baseURL: String, credentials: [HTTPCookie]) async {
        guard let url = URL(string: "\(baseURL)\(AppConfig.Endpoints.logout)") else {
            logger.warning("Logout aborted: invalid URL")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(AppConfig.ContentType.json, forHTTPHeaderField: AppConfig.HTTPHeader.contentType)
        /// Bound the logout/refresh endpoints at 10s so a dead network
        /// can't leave us wedged forever. `URLSession.shared` is
        /// immutable, so set this per-URLRequest — the test session is
        /// free to override via its own configuration.
        request.timeoutInterval = 10
        /// The store no longer holds these cookies; send the captured
        /// ones and keep any ``Set-Cookie`` in the reply out of it.
        request.httpShouldHandleCookies = false
        for (field, value) in HTTPCookie.requestHeaderFields(with: credentials) {
            request.setValue(value, forHTTPHeaderField: field)
        }

        do {
            _ = try await authTransport(request)
        } catch {
            /// Network-level logout failure is non-fatal: local session is
            /// still cleared in `logout()`, but server-side blacklist may
            /// not have run. Log loudly so an oncall reading the device
            /// log can correlate "stale session on next login" reports.
            logger.warning("Server-side logout failed (local state still cleared): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Remove the backend's cookies from the store and return the ones
    /// the logout request has to carry.
    ///
    /// Runs before the logout request, so the sign-out holds whatever
    /// that request returns (offline, timeout, 5xx) and even if the app
    /// is terminated while it is in flight. Without this the HttpOnly
    /// ``refresh_token`` would survive and the next launch's
    /// ``restoreSession()`` would sign the user straight back in.
    private func takeAuthCookies(baseURL: String) -> [HTTPCookie] {
        guard let host = URL(string: baseURL)?.host?.lowercased(),
              let storage = cookieStorage else {
            return []
        }
        let credentials = URL(string: "\(baseURL)\(AppConfig.Endpoints.logout)")
            .flatMap { storage.cookies(for: $0) } ?? []
        for cookie in storage.cookies ?? [] where Self.cookie(cookie, appliesTo: host) {
            storage.deleteCookie(cookie)
        }
        return credentials
    }

    /// Whether Foundation would send ``cookie`` to ``host``. A host-only
    /// cookie (domain without a leading dot) belongs to exactly that
    /// host, so signing out of `staging.example.test` keeps a host-only
    /// `example.test` session. A domain cookie (leading dot) also
    /// applies to every subdomain.
    static func cookie(_ cookie: HTTPCookie, appliesTo host: String) -> Bool {
        let domain = cookie.domain.lowercased()
        guard domain.hasPrefix(".") else {
            return domain == host
        }
        let bare = String(domain.dropFirst())
        return host == bare || host.hasSuffix(domain)
    }

    /// Invalidate a cold-start restore that is still in flight. Called
    /// when the user changes the backend on the login screen, so a
    /// late response from the previous backend is never applied.
    func invalidatePendingRestore() {
        sessionEpoch &+= 1
        handshakeToken = nil
        awaitsFirstHandshake = false
    }

    /// Restore the previous session on a cold start.
    ///
    /// The backend keeps the session in an HttpOnly ``refresh_token``
    /// cookie with a seven-day ``Max-Age``, which ``HTTPCookieStorage``
    /// persists across app launches. ``isAuthenticated`` and
    /// ``currentUser`` live only in memory, so without this call every
    /// relaunch routed to ``LoginView`` and never sent the cookie back.
    /// A successful ``/auth/refresh`` re-establishes the user, the
    /// active wallet scope and the WebSocket token. Any failure (no
    /// cookie, expired or revoked session, offline) leaves the app
    /// signed out so the login screen is shown; the persisted cookie is
    /// never deleted here, so an offline launch can still be restored
    /// later or by the next launch.
    ///
    /// The persisted wallet selection is sent as the refresh hint, so
    /// the restored scope matches what the wallet picker shows. A stale
    /// hint goes through the same wallet-not-found recovery as every
    /// other refresh: the selection is cleared and the request retried
    /// once without a hint.
    ///
    /// The request runs pinned (see ``performRefresh(payload:pin:)``):
    /// it and its wallet-hint retry go to the backend that was current
    /// when the restore started. When a login or logout starts, or the
    /// backend changes, while it is in flight, its ``Set-Cookie``
    /// headers are dropped and its result is discarded.
    ///
    /// Without a stored ``refresh_token`` for that backend no request is
    /// sent at all; ``logout()`` deletes it, so a sign-out stays in
    /// effect across relaunches even when the logout request failed.
    ///
    /// Device registration is started after the call returns, so the
    /// launch placeholder never waits on it.
    ///
    /// Returns whether the app is authenticated when the call ends.
    @discardableResult
    func restoreSession() async -> Bool {
        if let restoreTask {
            return await restoreTask.value
        }
        guard !isAuthenticated, currentUser == nil, !isLoggingOut else {
            return isAuthenticated
        }
        let epoch = sessionEpoch
        let baseURL = apiBaseURLProvider()
        guard hasStoredRefreshCookie(baseURL: baseURL) else {
            logger.info("Cold-start session restore: no stored session, showing login")
            return false
        }
        let hint = appStateProvider().selectedWalletPublicId.map {
            RefreshTokenPayload(activeWalletPublicId: $0, clearActiveWallet: nil)
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer { self.restoreTask = nil }
            let pin = RefreshPin(baseURL: baseURL) { [weak self] in
                self?.restoreStillOwnsSession(epoch, baseURL: baseURL) ?? false
            }
            guard let restored = await self.performRefresh(payload: hint, pin: pin).data else {
                self.logger.info("Cold-start session restore: no valid session, showing login")
                return self.isAuthenticated
            }
            guard self.restoreStillOwnsSession(epoch, baseURL: baseURL) else {
                return self.isAuthenticated
            }
            self.wsToken = restored.wsToken
            self.currentUser = restored.user
            self.error = nil
            self.isAuthenticated = true
            self.handshakeToken = (restored.wsToken, restored.wsTokenExp, self.sessionPin())
            self.logger.info("Cold-start session restore succeeded")
            let canRegister = self.hasPermission(.manageSelfAccount)
            Task { @MainActor in
                await DeviceRegistrationService.shared().onLogin(canRegister: canRegister)
            }
            return true
        }
        restoreTask = task
        return await task.value
    }

    /// True while no login, logout or backend change has happened since
    /// the restore captured ``epoch`` and ``baseURL``, and no session
    /// has been established meanwhile.
    private func restoreStillOwnsSession(_ epoch: UInt64, baseURL: String) -> Bool {
        sessionEpoch == epoch
            && apiBaseURLProvider() == baseURL
            && !isLoggingOut
            && !isAuthenticated
            && currentUser == nil
    }

    private func hasStoredRefreshCookie(baseURL: String) -> Bool {
        guard let url = URL(string: "\(baseURL)\(AppConfig.Endpoints.refresh)"),
              let cookies = cookieStorage?.cookies(for: url) else {
            return false
        }
        return cookies.contains { $0.name == Self.refreshCookieName }
    }

    private static let refreshCookieName = "refresh_token"

    func hasPermission(_ permission: Permission) -> Bool {
        guard let user = currentUser else { return false }
        return user.hasPermission(permission)
    }

    func canAccess(_ resource: String) -> Bool {
        guard let user = currentUser,
              user.role.isKnown,
              let requirement = resourceRequirements[resource] else {
            return false
        }

        let requirementSatisfied: Bool
        switch requirement {
        case .authenticated:
            requirementSatisfied = true
        case let .anyPermission(permissions):
            requirementSatisfied = permissions.contains { permission in
                user.hasPermission(permission)
            }
        }
        guard requirementSatisfied else { return false }

        /// ``ai-reviews`` narrows the generated any-of to the surfaces the
        /// screen can actually render, matching Android's ``Capabilities``
        /// and the 2026-12-05 parity decision: the read-only decision
        /// audit list (``read:ai_reviews``), or the delegate pending inbox
        /// with its decision controls (a delegate identity, ``read:signals``
        /// and ``submit:ai_review_decision``). A non-delegate holding only
        /// ``submit:ai_review_decision`` would open a screen whose only
        /// fetch 403s, so it no longer sees the entry.
        if resource == "ai-reviews" {
            return AiReviewsViewModel.showsEntry(
                canReadAudit: user.hasPermission(.readAiReviews),
                delegatePublicId: user.delegatePublicId,
                canReadSignals: user.hasPermission(.readSignals),
                canSubmitDecision: user.hasPermission(.submitAiReviewDecision)
            )
        }
        if resource == "backtests" {
            return user.activeWalletPublicId != nil
        }
        return true
    }

    func getWsToken() -> String? {
        return wsToken
    }

    /// Coalesces concurrent refresh callers into a single in-flight
    /// network request. Mirrors the bridge's `withLock(...)` slot
    /// pattern: the first caller mints a ``Task``, stores it in
    /// ``refreshTask`` and awaits it; subsequent callers see the
    /// in-flight slot and await the same task instead of launching
    /// their own. Once the inner task completes, ``defer`` clears
    /// the slot so the next refresh window starts fresh.
    func fetchFreshWsToken() async -> String? {
        let fresh = await refresh()
        return fresh?.wsToken
    }

    /// ``fetchFreshWsToken()`` with the failure kind kept, for the
    /// callers that decide whether a failed refresh ends the session.
    func refreshWsToken() async -> WsTokenRefresh {
        await refreshWsToken(pinnedTo: sessionPin())
    }

    /// ``refreshWsToken()`` for the session ``pin`` names. A pin that is
    /// no longer current reports ``WsTokenRefresh/superseded`` without
    /// a request, so a stale caller never refreshes the session that
    /// replaced its own.
    func refreshWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh {
        Self.wsTokenRefresh(from: await rotate(payload: nil, pin: pin))
    }

    private static func wsTokenRefresh(from attempt: RefreshAttempt) -> WsTokenRefresh {
        switch attempt {
        case .refreshed(let data):
            return .token(data.wsToken, expiresAt: data.wsTokenExp)
        case .redirectRefused:
            return .redirectRefused
        case .superseded:
            return .superseded
        case .rejected:
            return .rejected
        case .unavailable:
            return .unavailable
        }
    }

    /// The handshake token for the session ``pin`` names. A caller that
    /// no longer owns that session gets ``WsTokenRefresh/superseded``
    /// and leaves the stashed token alone, so a stale handshake can
    /// neither spend nor see the current session's token. Otherwise the
    /// stashed token (from a cold-start restore, or from a wallet scope
    /// that ran between login and this first handshake) is taken out
    /// before it is checked, so it is used at most once, and only while
    /// it belongs to ``pin`` and passes ``HandshakeTokenLifetime``.
    ///
    /// Without a usable stashed token the session is rotated. While the
    /// signed-in session has no wallet scope yet, as right after a
    /// login, that rotation carries the persisted wallet selection as
    /// its hint, like ``restoreSession()`` does. The wallet picker's
    /// automatic scope then finds the session already scoped, or joins
    /// the rotation in flight, instead of rotating it again (#267).
    func handshakeWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh {
        guard callerOwnsSession(pin) else { return .superseded }
        awaitsFirstHandshake = false
        if let stashed = handshakeToken {
            handshakeToken = nil
            if stashed.pin == pin, HandshakeTokenLifetime.isUsable(expiringAt: stashed.expiresAt) {
                return .token(stashed.token, expiresAt: stashed.expiresAt)
            }
        }
        return Self.wsTokenRefresh(from: await rotate(payload: pendingWalletScopeHint(), pin: pin))
    }

    /// The persisted wallet selection as a refresh hint, but only while
    /// the signed-in session has no wallet scope and only for a wallet
    /// the backend has not rejected in this session. A rejected wallet
    /// is never sent: ``rotate(payload:pin:)`` would refuse it without a
    /// request, and a handshake must not read that as a session
    /// rejection.
    private func pendingWalletScopeHint() -> RefreshTokenPayload? {
        guard let user = currentUser, user.activeWalletPublicId == nil else { return nil }
        let appState = appStateProvider()
        guard let selected = appState.selectedWalletPublicId,
              !appState.rejectedWalletIds.contains(selected) else {
            return nil
        }
        return RefreshTokenPayload(activeWalletPublicId: selected, clearActiveWallet: nil)
    }

    /// The session as it is now; see ``SessionPin``.
    func sessionPin() -> SessionPin {
        SessionPin(epoch: sessionEpoch, generation: refreshGeneration, baseURL: apiBaseURLProvider())
    }

    /// Whether ``pin`` still names the current session and no logout is
    /// running.
    func isSessionCurrent(_ pin: SessionPin) -> Bool {
        !isLoggingOut && sessionPin() == pin
    }

    /// Log out only while ``pin`` still names the current session. A
    /// caller that pinned a session which has since been replaced must
    /// not tear down its replacement, so this is then a no-op.
    func logoutIfCurrent(_ pin: SessionPin) async {
        guard !Task.isCancelled, isSessionCurrent(pin) else {
            logger.info("Skipping a logout requested by a cancelled caller or for a replaced session")
            return
        }
        await logout()
    }

    /// The pin and the request snapshot in one main-actor step; the URL
    /// always uses the pin's backend.
    func requestContext(for target: RequestTarget) -> RequestContext {
        let pin = sessionPin()
        return RequestContext(pin: pin, baseURL: pin.baseURL, target: target)
    }

    func replayContext(for target: RequestTarget, ifCurrent pin: SessionPin) -> RequestContext? {
        guard !Task.isCancelled, isSessionCurrent(pin) else { return nil }
        return RequestContext(pin: pin, baseURL: pin.baseURL, target: target)
    }

    func createContext(
        for target: RequestTarget,
        ifCurrent pin: SessionPin,
        identity: String,
        scope: PendingOrderRecord.Scope
    ) -> RequestContext? {
        guard let user = currentUser, user.publicId == identity, scope.isHeld(by: user) else { return nil }
        return replayContext(for: target, ifCurrent: pin)
    }

    func selectActiveWallet(_ publicId: String) async -> Bool {
        guard !isLoggingOut, currentUser != nil else { return false }
        guard !appStateProvider().rejectedWalletIds.contains(publicId) else { return false }
        if currentUser?.activeWalletPublicId == publicId {
            return true
        }
        let fresh = await refresh(
            payload: RefreshTokenPayload(
                activeWalletPublicId: publicId,
                clearActiveWallet: nil
            )
        )
        return fresh?.user.activeWalletPublicId == publicId
    }

    /// Keep the ws_token a wallet scope minted for the first WebSocket
    /// handshake after a login, while ``pin`` is still current. Wallet
    /// scoping never sends its ws_token anywhere, so the handshake is
    /// its only user and the single-use token is spent at most once.
    /// The first handshake clears ``awaitsFirstHandshake``, so a scope
    /// it joined, or any later scope, keeps nothing.
    ///
    /// The rotation task calls this in the main-actor step that also
    /// frees ``refreshTask``. A handshake therefore finds either the
    /// running rotation or its kept token, never neither (#300).
    private func keepForFirstHandshake(_ fresh: RefreshData, pin: SessionPin) {
        guard awaitsFirstHandshake, isSessionCurrent(pin) else { return }
        handshakeToken = (fresh.wsToken, fresh.wsTokenExp, pin)
    }

    private func refresh(payload: RefreshTokenPayload? = nil) async -> RefreshData? {
        await rotate(payload: payload, pin: sessionPin())
            .data
    }

    /// Whether the calling task still owns the session ``pin`` names:
    /// the pin is current, no logout is running and the caller was not
    /// cancelled. Checked at entry and after every wait, so a caller
    /// never acts on, or starts, refresh work for a replaced session.
    private func callerOwnsSession(_ pin: SessionPin) -> Bool {
        !Task.isCancelled && isSessionCurrent(pin)
    }

    /// Single-flight session rotation behind ``refresh(payload:)``.
    ///
    /// ``pin`` is the session the caller acts for. Work that lost that
    /// session to a logout, login or backend change reports
    /// ``RefreshAttempt/superseded``: the pin moved, a logout is
    /// running, or the caller or the request task was cancelled. That
    /// holds whether the request succeeded, failed in transport or got
    /// an HTTP error, for the caller that owns the request and for every
    /// caller that shared it, and it is checked again after each wait.
    /// A cancelled caller stops waiting for the shared request without
    /// cancelling it for the other callers. Such a result never logs
    /// out, because the session that replaced this one may already be
    /// signed in. ``RefreshAttempt/rejected`` stays for a backend
    /// refusal while the request still owned the session, for no
    /// signed-in user, and for a wallet hint the backend already
    /// rejected.
    private func rotate(payload: RefreshTokenPayload?, pin: SessionPin) async -> RefreshAttempt {
        guard callerOwnsSession(pin) else { return .superseded }
        guard currentUser != nil else { return .rejected }
        handshakeToken = nil

        /// Payload callers that need a different wallet scope wait for
        /// every already-running rotation before taking ownership of
        /// the slot. Re-evaluating the slot in a loop matters: several
        /// waiters can resume from the same task, and only the first may
        /// create the next request. The others must observe and await it
        /// instead of starting concurrent one-use refresh rotations. A
        /// superseded rotation ends the wait: its session is gone, so no
        /// new request may carry this caller's wallet hint.
        ///
        /// A rotation that rejected the requested wallet while this caller
        /// waited (a 404 "wallet not found", recovered by the hintless
        /// retry) ends the wait too, with that rotation's own result. The
        /// wallet is never sent again, and turning the shared result into
        /// ``RefreshAttempt/rejected`` would make a joined handshake log
        /// out a session the retry has just recovered, or log out on a
        /// transient retry failure. A recovered result does not carry the
        /// wallet, so ``selectActiveWallet(_:)`` still reports false.
        while let existing = refreshTask {
            let fresh = await existing.value
            guard callerOwnsSession(pin) else { return .superseded }
            if case .superseded = fresh { return .superseded }
            if refreshResult(fresh.data, satisfies: payload) {
                return fresh
            }
            if let requestedWalletId = payload?.activeWalletPublicId,
               appStateProvider().rejectedWalletIds.contains(requestedWalletId) {
                return fresh
            }
        }

        guard callerOwnsSession(pin) else { return .superseded }
        guard currentUser != nil else { return .rejected }

        /// A wallet the backend already rejected in this session is
        /// never sent as a hint again. Only wallet selection sends a
        /// hint, and it reads just the refreshed data, so the refusal is
        /// reported as ``RefreshAttempt/rejected`` without a request.
        if let requestedWalletId = payload?.activeWalletPublicId,
           appStateProvider().rejectedWalletIds.contains(requestedWalletId) {
            return .rejected
        }

        nextRefreshTaskId &+= 1
        let taskId = nextRefreshTaskId
        let task = Task<RefreshAttempt, Never> { @MainActor [weak self] in
            guard let self else { return .rejected }
            defer {
                /// A cancelled task may finish after a new session has
                /// started. Clear only the exact slot this task owns so
                /// stale work cannot erase a replacement refresh.
                if self.refreshTaskId == taskId {
                    self.refreshTask = nil
                    self.refreshTaskId = nil
                }
            }
            /// The request goes to the backend of ``pin``, never to one
            /// chosen after it, and only while ``pin`` is current.
            let refreshPin = RefreshPin(baseURL: pin.baseURL) { [weak self] in
                self?.callerOwnsSession(pin) ?? false
            }
            guard refreshPin.stillOwnsSession() else {
                return .superseded
            }
            guard self.currentUser != nil else {
                return .rejected
            }
            let attempt = await self.performRefresh(payload: payload, pin: refreshPin)
            /// Bail out before the slot write if a logout, login or
            /// backend change took over the session while the refresh
            /// was in flight — applying a freshly-minted token to a
            /// torn-down session would bind the next login to the prior
            /// session's backend-side state for that token's lifetime.
            /// The same pin decides every outcome, so a transport or
            /// HTTP error from the old request is ``superseded`` too and
            /// never logs out the session that replaced it.
            guard refreshPin.stillOwnsSession() else {
                return .superseded
            }
            if let freshToken = attempt.data {
                self.wsToken = freshToken.wsToken
                self.currentUser = freshToken.user
                await DeviceRegistrationService.shared().updatePermission(
                    canRegister: self.hasPermission(.manageSelfAccount)
                )
                guard refreshPin.stillOwnsSession() else {
                    return .superseded
                }
                if payload?.activeWalletPublicId != nil {
                    self.keepForFirstHandshake(freshToken, pin: pin)
                }
            }
            return attempt
        }
        refreshTask = task
        refreshTaskId = taskId
        let attempt = await task.value
        guard callerOwnsSession(pin) else { return .superseded }
        return attempt
    }

    /// Decide whether a completed rotation already fulfilled the
    /// caller's requested scope. Plain token callers coalesce with any
    /// result. Wallet callers continue serially only when the completed
    /// response represents a different wallet operation.
    private func refreshResult(
        _ fresh: RefreshData?,
        satisfies payload: RefreshTokenPayload?
    ) -> Bool {
        guard let payload else { return true }
        guard let fresh else { return false }
        if let activeWalletPublicId = payload.activeWalletPublicId {
            return fresh.user.activeWalletPublicId == activeWalletPublicId
        }
        if payload.clearActiveWallet == true {
            return fresh.user.activeWalletPublicId == nil
        }
        return true
    }

    /// Bare refresh request — callers go through ``refresh(payload:)``
    /// so concurrent session rotations coalesce. The slot owner writes
    /// refreshed session state only after its cancellation check.
    ///
    /// Every auth request handles cookies itself: it sends the stored
    /// cookies explicitly and stores the response's ``Set-Cookie``
    /// headers only after ``URLSession/authData(for:)`` accepted the
    /// response and the ``pin`` still owns the session. URLSession's
    /// automatic handling would write the cookies of a refused redirect,
    /// or of a response that a logout superseded, before any app code
    /// could check either. The request goes to the pinned backend.
    private func performRefresh(
        payload: RefreshTokenPayload?,
        pin: RefreshPin
    ) async -> RefreshAttempt {
        let baseURL = pin.baseURL
        guard var request = makeRefreshRequest(payload: payload, baseURL: baseURL) else {
            return .unavailable
        }
        attachStoredCookies(to: &request)

        do {
            let (data, response) = try await authTransport(request)

            guard let httpResponse = response as? HTTPURLResponse else {
                return .unavailable
            }
            guard pin.stillOwnsSession() else {
                logger.info("Discarding a refresh response that a login or logout superseded")
                return .superseded
            }
            storeCookies(from: httpResponse)

            if httpResponse.statusCode == 404,
               let rejectedWalletId = payload?.activeWalletPublicId,
               Self.isWalletNotVisible(data) {
                return await retryWithoutRejectedHint(rejectedWalletId, pin: pin)
            }

            guard httpResponse.statusCode == 200 else {
                return Self.isSessionRejection(httpResponse.statusCode) ? .rejected : .unavailable
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let refreshResponse = try decoder.decode(RefreshResponse.self, from: data)
            return .refreshed(refreshResponse.payload)
        } catch is RedirectRefused {
            logger.error("Refresh answered with a redirect or from another origin; the response was discarded")
            return .redirectRefused
        } catch {
            logger.error("Failed to fetch fresh ws_token: \(error)")
            return .unavailable
        }
    }

    private func makeRefreshRequest(payload: RefreshTokenPayload?, baseURL: String) -> URLRequest? {
        guard let url = URL(string: "\(baseURL)\(AppConfig.Endpoints.refresh)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(AppConfig.ContentType.json, forHTTPHeaderField: AppConfig.HTTPHeader.contentType)
        if let payload {
            let provenance = EnvelopeMinter.shared.next(.control)
            let envelope = RefreshTokenRequest(
                type: "refresh_token_request",
                sequenceId: provenance.sequenceId,
                publicId: provenance.publicId,
                timestamp: provenance.timestamp,
                sessionId: provenance.sessionId,
                topic: nil,
                payload: payload
            )
            do {
                request.httpBody = try Self.envelopeEncoder.encode(envelope)
            } catch {
                logger.error("Failed to encode refresh request: \(error)")
                return nil
            }
        }
        /// Cap refresh attempts at 10s — see logoutFromServer comment for
        /// rationale. Refresh payload is small, so 10s is generous for
        /// real networks; a legitimate hang means the network is dead.
        request.timeoutInterval = 10
        return request
    }
}

extension AuthService {
    /// Exact ``detail`` the backend's refresh wallet-hint validation
    /// returns with HTTP 404 when the hinted wallet is outside the
    /// caller's visibility. Any other 404 body is an ordinary refresh
    /// failure.
    private static let walletNotVisibleDetail = "wallet not found"

    private static func isWalletNotVisible(_ data: Data) -> Bool {
        guard let errorResponse = try? JSONDecoder().decode(ErrorResponse.self, from: data) else {
            return false
        }
        return errorResponse.detail == walletNotVisibleDetail
    }

    /// The backend rejected the wallet hint as not visible. That says
    /// nothing about the session itself, so the persisted selection is
    /// cleared and the refresh is retried exactly once without a hint.
    /// The retry carries no hint, so it can never take this path again.
    /// It reuses the caller's ``RefreshPin``, so a pinned restore retries
    /// against the same backend under the same session fence. A failed
    /// retry returns its typed ``RefreshAttempt`` (for example
    /// ``RefreshAttempt/rejected`` on a 401), and callers handle it
    /// exactly as they handle any failed refresh.
    private func retryWithoutRejectedHint(
        _ rejectedWalletId: String,
        pin: RefreshPin
    ) async -> RefreshAttempt {
        guard pin.stillOwnsSession() else { return .superseded }
        logger.warning("Refresh rejected an invisible wallet hint; clearing the selection and retrying without a hint")
        let appState = appStateProvider()
        if appState.selectedWalletPublicId == rejectedWalletId {
            appState.selectedWalletPublicId = nil
        }
        /// Record the rejection for the rest of the session so the wallet
        /// stays out of the cache and is never sent as a hint again.
        appState.evictWallet(rejectedWalletId)
        return await performRefresh(payload: nil, pin: pin)
    }

    /// Only an explicit client error means the backend refused the
    /// session. Timeouts, throttling and server errors are transient and
    /// must not end a signed-in session.
    private static func isSessionRejection(_ statusCode: Int) -> Bool {
        (400..<500).contains(statusCode) && statusCode != 408 && statusCode != 429
    }

    private var cookieStorage: HTTPCookieStorage? {
        session.configuration.httpCookieStorage
    }

    private func attachStoredCookies(to request: inout URLRequest) {
        request.httpShouldHandleCookies = false
        guard let url = request.url,
              let cookies = cookieStorage?.cookies(for: url),
              !cookies.isEmpty else {
            return
        }
        for (field, value) in HTTPCookie.requestHeaderFields(with: cookies) {
            request.setValue(value, forHTTPHeaderField: field)
        }
    }

    /// Store the ``Set-Cookie`` headers of an accepted auth response. A
    /// redirect that reaches this point was not followed, so its
    /// headers are not the backend's answer and are never stored.
    private func storeCookies(from response: HTTPURLResponse) {
        guard !(300..<400).contains(response.statusCode),
              let url = response.url,
              let fields = response.allHeaderFields as? [String: String] else {
            return
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !cookies.isEmpty else { return }
        cookieStorage?.setCookies(cookies, for: url, mainDocumentURL: nil)
    }
}

/// Pins a refresh to one backend and one session owner. The request
/// and its wallet-hint retry go to ``baseURL``; ``stillOwnsSession`` is
/// checked once each response has arrived, and `false` drops the
/// response together with its cookies.
struct RefreshPin {
    let baseURL: String
    let stillOwnsSession: @MainActor () -> Bool
}

/// Result of one ``/auth/refresh`` attempt. ``rejected`` means the
/// backend refused the session while the attempt still owned it, or
/// there is no signed-in user; ``unavailable`` is a transient failure
/// such as no network, a timeout or a server error.
enum RefreshAttempt: Sendable {
    case refreshed(RefreshData)
    case rejected
    case unavailable
    /// ``SameOriginRedirectPolicy`` refused the response. Transient for
    /// every caller; see ``WsTokenRefresh/redirectRefused``.
    case redirectRefused
    /// A login, logout or backend change took over the session while the
    /// refresh ran, so its result and cookies were dropped, whether it
    /// succeeded or failed. Not a rejection: callers must not log out
    /// because of it.
    case superseded

    var data: RefreshData? {
        if case .refreshed(let data) = self {
            return data
        }
        return nil
    }
}

struct ErrorResponse: Codable {
    let detail: String
}

extension AuthService: AuthRefreshing {}

extension AuthService: WalletScopeSelecting {
    var hasActiveWalletSession: Bool {
        return !isLoggingOut && currentUser != nil
    }
}
