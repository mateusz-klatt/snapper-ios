import Foundation

final class APIClient: Sendable, APIClientProtocol {
    @MainActor static let shared = APIClient(session: .shared, authService: AuthService.shared)

    private let session: URLSession
    private let authService: AuthRefreshing
    private let apiBaseURLProvider: @Sendable () -> String

    init(
        session: URLSession,
        authService: AuthRefreshing,
        apiBaseURLProvider: @Sendable @escaping () -> String = { AppConfig.apiBaseURL }
    ) {
        self.session = session
        self.authService = authService
        self.apiBaseURLProvider = apiBaseURLProvider
    }

    /// Percent-encode a value for safe inclusion as a URL path segment.
    ///
    /// Used at every path interpolation site (publicIds, opaque ids,
    /// venue names) so reserved characters do not silently produce
    /// malformed URLs. Falls back to the raw segment only on the
    /// (theoretical) case where the encoder fails.
    private static func encodePathSegment(_ value: String) -> String {
        return value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? value
    }

    private struct QueryParameter {
        let name: String
        let value: String
    }

    /// Build the trailing query suffix from name/value pairs.
    ///
    /// Encodes query names and values against the RFC 3986 unreserved
    /// set so reserved characters in values (e.g. ``+``, ``=``, ``/``
    /// in opaque server-emitted cursors) are always percent-escaped.
    /// Returns the empty string when no items are supplied so callers
    /// can concatenate unconditionally.
    private static func querySuffix(_ items: [QueryParameter]) -> String {
        guard !items.isEmpty else {
            return ""
        }
        let query = items.map { item in
            let name = item.name.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? item.name
            let encodedValue = item.value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? item.value
            return "\(name)=\(encodedValue)"
        }.joined(separator: "&")
        return "?\(query)"
    }

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Attach the ``X-CSRF-Token`` header for state-changing requests.
    ///
    /// The backend's cookie-auth path requires double-submit CSRF
    /// (``csrf_token`` cookie value mirrored into ``X-CSRF-Token``
    /// header) on every non-safe HTTP method — see
    /// ``snapper.auth.dependencies.validate_csrf_token``. Login,
    /// refresh, and logout are explicitly exempt server-side and do
    /// not flow through this client.
    ///
    /// Cookie lookup is scoped to the request URL via
    /// ``HTTPCookieStorage.cookies(for:)`` so a stale cookie from a
    /// different host (e.g. mid backend-switch) does not leak into a
    /// new-host request. Absent or unmatched cookie → header is left
    /// off and the backend returns its native 403, which surfaces the
    /// missing-CSRF condition rather than masking it with a synthetic
    /// header.
    static func attachCSRFHeader(
        to request: inout URLRequest,
        method: String,
        cookieStorage: HTTPCookieStorage? = .shared
    ) {
        guard let url = request.url,
              let token = csrfToken(for: url, method: method, cookieStorage: cookieStorage) else {
            return
        }
        request.setValue(token, forHTTPHeaderField: AppConfig.HTTPHeader.xCSRFToken)
    }

    /// The CSRF token a request with ``method`` to ``url`` must carry,
    /// read from ``cookieStorage``, the jar the request itself uses; or
    /// `nil` for a safe method or when no token cookie is stored.
    static func csrfToken(for url: URL, method: String, cookieStorage: HTTPCookieStorage?) -> String? {
        guard !Self.isSafeMethod(method) else { return nil }
        let cookies = cookieStorage?.cookies(for: url) ?? []
        guard let csrf = cookies.first(where: { $0.name == AppConfig.CookieName.csrfToken }),
              !csrf.value.isEmpty else {
            return nil
        }
        return csrf.value
    }

    private static func isSafeMethod(_ method: String) -> Bool {
        let upper = method.uppercased()
        return upper == "GET" || upper == "HEAD"
    }

    /// Shared transport for every REST call: URL build, JSON headers,
    /// CSRF attachment, body encoding, and the exactly-once
    /// 401-refresh-replay. Returns the raw bytes plus the status code so
    /// each caller applies its OWN response semantics — the generic
    /// ``request`` decodes strict ISO-8601,
    /// ``requestWithFractionalSecondsDates`` accepts fractional seconds,
    /// and the AI-review routes additionally understand a structured
    /// (object-valued) FastAPI ``detail``.
    ///
    /// Keeping the transport in one place means the 401 replay — the
    /// only automatic retry in the client, and exactly-once-safe because
    /// 401s are produced by the auth dependency BEFORE any handler body
    /// runs — has a single implementation.
    ///
    /// ``bound`` marks the persisted create route: the first send is
    /// built only while ``BoundCreate/pin`` is current (else
    /// ``CreateNotSent`` and nothing is sent), the URL is the normalized
    /// backend the slot is keyed on, the ``Cookie`` header is the one
    /// captured with the pin, the body is the stored wire with no
    /// encoder, and no redirect is followed. The replay forwards the same
    /// ``bound``, so it goes out byte-identical under the same binding.
    private func transport(
        endpoint: String,
        method: String,
        body: Encodable?,
        bound: BoundCreate? = nil,
        replayOf pin: SessionPin? = nil
    ) async throws -> (data: Data, statusCode: Int) {
        let context = try await requestContext(endpoint: endpoint, method: method, bound: bound, replayOf: pin)
        guard let url = context.url else {
            throw APIError.invalidURL
        }
        let request = try Self.makeRequest(url: url, method: method, context: context, body: body, bound: bound)
        let (data, response) = bound == nil
            ? try await session.sameOriginData(for: request)
            : try await session.noRedirectData(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        /// A replay's answer counts only if its session is still the
        /// one it was sent for; otherwise it is dropped like any other
        /// superseded work.
        if pin != nil, !(await authService.isSessionCurrent(context.pin)) {
            throw CancellationError()
        }

        /// 401 retry path: refresh ws_token exactly once, then replay.
        /// Second 401 → force logout so the UI routes to LoginView via
        /// SnapperApp's isAuthenticated observer. A refresh refused by
        /// ``SameOriginRedirectPolicy``, superseded by a session change, or
        /// failed transiently (offline, timeout, throttling, server error)
        /// fails the call and keeps the session. Only a refresh the backend
        /// rejected logs out.
        ///
        /// Recovery acts only for the session pinned before the request
        /// was built: the refresh is pinned to it, the replay carries it
        /// and runs only while it is still current, and a logout is a
        /// no-op once it has been replaced or the caller was cancelled,
        /// so a stale 401 never touches the session that took over.
        if httpResponse.statusCode == 401 {
            if pin != nil {
                try Task.checkCancellation()
                await authService.logoutIfCurrent(context.pin)
                throw APIError.httpError(401)
            }
            switch await authService.refreshWsToken(pinnedTo: context.pin) {
            case .token:
                return try await self.transport(
                    endpoint: endpoint,
                    method: method,
                    body: body,
                    bound: bound,
                    replayOf: context.pin
                )
            case .redirectRefused:
                throw RedirectRefused()
            case .superseded:
                throw CancellationError()
            case .unavailable:
                throw URLError(.networkConnectionLost)
            case .rejected:
                try Task.checkCancellation()
                await authService.logoutIfCurrent(context.pin)
                throw APIError.httpError(401)
            }
        }

        return (data, httpResponse.statusCode)
    }

    /// The persisted create's binding; see ``transport``.
    private struct BoundCreate: Sendable {
        let pin: SessionPin
        let identity: String
        let scope: PendingOrderRecord.Scope
        let wire: Data
    }

    /// The session is pinned before anything is built: one auth call
    /// returns the pin together with the URL and CSRF token (and, for a
    /// bound create, the Cookie header), so no session change can slip
    /// in between them. A replay carries the original request's pin and
    /// is built only while that pin is still current. A bound create's
    /// first send AND its replay are built only while its expected pin
    /// is current AND the signed-in user is the record's namespace user
    /// AND still holds the record's scope (active wallet, desk, delegate,
    /// permissions), in one ``createContext`` step. A refusal sends
    /// nothing: not sent on the first send, superseded (unknown) on the
    /// replay. Other calls leave
    /// cookies to URLSession's automatic handling, from the same jar the
    /// CSRF token is read from.
    private func requestContext(
        endpoint: String,
        method: String,
        bound: BoundCreate?,
        replayOf pin: SessionPin?
    ) async throws -> RequestContext {
        var target = RequestTarget(
            endpoint: endpoint,
            method: method,
            cookieStorage: session.configuration.httpCookieStorage,
            clientBaseURL: apiBaseURLProvider
        )
        target.bindsSession = bound != nil
        if let bound {
            let context = await authService.createContext(
                for: target,
                ifCurrent: pin ?? bound.pin,
                identity: bound.identity,
                scope: bound.scope
            )
            guard let context else {
                if pin != nil {
                    throw CancellationError()
                }
                throw CreateNotSent()
            }
            return context
        }
        if let pin {
            guard let replay = await authService.replayContext(for: target, ifCurrent: pin) else {
                throw CancellationError()
            }
            return replay
        }
        return await authService.requestContext(for: target)
    }

    private static func makeRequest(
        url: URL,
        method: String,
        context: RequestContext,
        body: Encodable?,
        bound: BoundCreate?
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(AppConfig.ContentType.json, forHTTPHeaderField: AppConfig.HTTPHeader.contentType)
        if let csrfToken = context.csrfToken {
            request.setValue(csrfToken, forHTTPHeaderField: AppConfig.HTTPHeader.xCSRFToken)
        }
        if let bound {
            request.httpShouldHandleCookies = false
            if let cookieHeader = context.cookieHeader {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            request.httpBody = bound.wire
        } else if let body = body {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            /// ISO-8601 mirrors the response decoders used by the
            /// callers; Codable Date fields (e.g.
            /// DeviceAlertPrefBody.mute_until) would otherwise serialize
            /// as numeric Unix timestamps and decode to a wrong instant
            /// on the backend.
            encoder.dateEncodingStrategy = .iso8601
            request.httpBody = try encoder.encode(body)
        }
        return request
    }

    /// Map a non-2xx response to the typed error the ViewModels surface.
    /// A string-valued FastAPI ``detail`` becomes ``serverError`` so the
    /// backend copy reaches the user verbatim; anything else degrades to
    /// the bare status code.
    private static func failure(data: Data, statusCode: Int) -> APIError {
        if let errorResponse = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
            return APIError.serverError(errorResponse.detail)
        }
        return APIError.httpError(statusCode)
    }

    private func request<T: Decodable>(
        endpoint: String,
        method: String = "GET",
        body: Encodable? = nil
    ) async throws -> T {
        let (data, statusCode) = try await transport(endpoint: endpoint, method: method, body: body)

        guard (200...299).contains(statusCode) else {
            throw Self.failure(data: data, statusCode: statusCode)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return try decoder.decode(T.self, from: data)
    }

    /// Variant of ``request(endpoint:)`` whose ``JSONDecoder``
    /// accepts ISO 8601 timestamps with OR without fractional
    /// seconds. The default ``request`` uses ``.iso8601`` which is
    /// strict against the bare RFC 3339 grammar; candle envelopes
    /// and ``CandleData`` rows can ship fractional precision
    /// because they originate from the same dispatch path that
    /// serializes WS frames.
    ///
    /// Two ``ISO8601DateFormatter`` instances are tried in order:
    /// first with ``.withFractionalSeconds``, then without. A
    /// malformed string throws ``DecodingError`` so the test in
    /// ``APIClientMarketTests`` can pin the negative path.
    private func requestWithFractionalSecondsDates<T: Decodable>(
        endpoint: String,
        method: String = "GET",
        body: Encodable? = nil
    ) async throws -> T {
        let (data, statusCode) = try await transport(endpoint: endpoint, method: method, body: body)

        guard (200...299).contains(statusCode) else {
            throw Self.failure(data: data, statusCode: statusCode)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(SnapperJSON.decodeFractionalOrPlainISO8601)
        return try decoder.decode(T.self, from: data)
    }

    /// Envelope for the AI-review routes' error bodies. FastAPI wraps a
    /// handler's ``HTTPException(detail=...)`` in ``{"detail": ...}``;
    /// those routes pass an OBJECT (``success`` / ``error_code`` /
    /// ``message`` / ``details``) rather than the string every other
    /// Snapper route uses, so ``ErrorResponse`` cannot decode it and the
    /// error code would otherwise be lost behind a bare status code.
    private struct DetailEnvelope<Body: Decodable>: Decodable {
        let detail: Body
    }

    func fetchOrders() async throws -> [OrderStatus] {
        let envelope: OrderListResponse = try await request(endpoint: AppConfig.Endpoints.orders)
        return envelope.payload
    }

    /// Orders of the last 24 hours that Snapper didn't send or the venue
    /// refused. They have no row in ``fetchOrders()``. The server returns only
    /// the newest ones, so the wallet has to be part of the request: another
    /// wallet's orders could otherwise push out the ones the user looks for.
    func fetchUnplacedOrders(walletPublicId: String?) async throws -> [UnplacedOrder] {
        var queryItems: [QueryParameter] = []
        if let walletPublicId {
            queryItems.append(QueryParameter(name: "wallet_public_id", value: walletPublicId))
        }
        let envelope: UnplacedOrderListResponse = try await request(
            endpoint: "\(AppConfig.Endpoints.orders)/not-placed\(Self.querySuffix(queryItems))"
        )
        return envelope.payload
    }

    func fetchPositions() async throws -> [PositionSnapshot] {
        let envelope: PositionListResponse = try await request(endpoint: AppConfig.Endpoints.positions)
        return envelope.payload
    }

    func fetchAccounts() async throws -> [PortfolioAccountState] {
        let path = "\(AppConfig.Endpoints.accounts)\(Self.querySuffix([QueryParameter(name: "include_optional_position_marks", value: "true")]))"
        let envelope: PortfolioAccountStateListResponse = try await requestWithFractionalSecondsDates(endpoint: path)
        return envelope.payload
    }

    func fetchSignals() async throws -> [TradingSignal] {
        let envelope: SignalListResponse = try await request(endpoint: AppConfig.Endpoints.signals)
        return envelope.payload
    }

    func fetchBacktests() async throws -> [BacktestRunData] {
        let envelope: BacktestRunListResponse = try await request(endpoint: AppConfig.Endpoints.backtests)
        return envelope.payload
    }

    func fetchProcessSummary() async throws -> ProcessSummaryData {
        let envelope: ProcessSummaryResponse = try await request(endpoint: AppConfig.Endpoints.processSummary)
        return envelope.payload
    }

    /// Fetch configured-process rows via ``GET /api/processes/configured``
    /// (gated by ``read:processes`` server-side).
    ///
    /// Powers ``ProcessesView``'s control routing: the summary feed drives
    /// the row list and its metrics, while these rows carry the
    /// discriminators (``kind`` / ``managedRemotely`` / ``role`` /
    /// ``coordinator``) needed to decide whether a row gets local
    /// start/stop, a desired-state PATCH, or no controls at all. Joined by
    /// ``name`` in the ViewModel; a summary row with no configured match
    /// gets no controls.
    func fetchConfiguredProcesses() async throws -> [ConfiguredProcess] {
        let envelope: ConfiguredProcessesResponse = try await request(
            endpoint: AppConfig.Endpoints.processConfigured
        )
        return envelope.payload
    }

    func fetchAiReviews() async throws -> [AdminAiReviewItem] {
        let envelope: AdminAiReviewListResponse = try await request(endpoint: AppConfig.Endpoints.aiReviews)
        return envelope.items
    }

    /// Fetch the caller's pending CONSULT reviews via
    /// ``GET /api/ai-reviews/pending`` (gated by ``read:signals``).
    ///
    /// The snapshot is keyed SERVER-SIDE on the caller's AI-delegate
    /// identity, so no wallet parameter is sent: intersecting it with the
    /// app's local wallet picker could only hide rows the delegate is
    /// actually responsible for. A caller whose principal carries no
    /// ``delegate_public_id`` gets 422 ``not_a_delegate``; that is
    /// unreachable behind the ViewModel's delegate gate, and is surfaced
    /// as a normal typed error (with the backend message) rather than
    /// treated as a crash-worthy invariant.
    func fetchPendingAiReviews() async throws -> PendingReviewListResponse {
        let (data, statusCode) = try await transport(
            endpoint: AppConfig.Endpoints.aiReviewsPending,
            method: "GET",
            body: nil
        )

        guard (200...299).contains(statusCode) else {
            throw Self.aiReviewFailure(data: data, statusCode: statusCode)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PendingReviewListResponse.self, from: data)
    }

    /// Record an AI-delegate verdict via
    /// ``POST /api/ai-reviews/{review_public_id}/decision``.
    ///
    /// Wraps the caller's decision in a provenance-stamped
    /// ``AiReviewDecisionCommand`` envelope (minted from
    /// ``EnvelopeMinter``) exactly like the ``createOrder`` money path;
    /// CSRF is attached automatically because the method is not safe.
    ///
    /// Both the 200 body and the route's structured error bodies decode
    /// to the SAME ``AiReviewDecisionResponse`` shape, so this method
    /// RETURNS the envelope for every outcome the backend classified
    /// (``decision_already_recorded``, ``review_already_resolved_by_peer``,
    /// ``review_id_expired``, ``review_not_found``, ``not_authorized``,
    /// and the defensive race default) and throws only when the response
    /// is not a classified outcome at all — transport failures, an
    /// undecodable body, or a terminal 401. The ViewModel owns the
    /// error-code → user-facing behavior mapping.
    ///
    /// The shared ``transport`` 401-refresh-replay is exactly-once-safe
    /// here: 401 responses precede handler execution server-side (the
    /// auth dependency rejects before the route body runs), and the
    /// replay re-sends the SAME minted envelope, so no second decision
    /// can be recorded. No other automatic retry exists — a stale or
    /// racing outcome is reported to the user, never re-attempted. This
    /// is identical to the established ``createOrder`` money path.
    func submitAiReviewDecision(
        reviewPublicId: String,
        decision: AiReviewDecisionIntent,
        rationale: String?
    ) async throws -> AiReviewDecisionResponse {
        let provenance = await MainActor.run {
            EnvelopeMinter.shared.next(.control)
        }
        let command = AiReviewDecisionCommand(
            type: "ai_review_decision_command",
            sequenceId: provenance.sequenceId,
            publicId: provenance.publicId,
            timestamp: provenance.timestamp,
            sessionId: provenance.sessionId,
            topic: nil,
            payload: AiReviewDecisionRequest(decision: decision.wireValue, rationale: rationale)
        )
        let (data, statusCode) = try await transport(
            endpoint: "\(AppConfig.Endpoints.aiReviews)/\(Self.encodePathSegment(reviewPublicId))/decision",
            method: "POST",
            body: command
        )

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if (200...299).contains(statusCode) {
            return try decoder.decode(AiReviewDecisionResponse.self, from: data)
        }
        if let envelope = try? decoder.decode(DetailEnvelope<AiReviewDecisionResponse>.self, from: data) {
            return envelope.detail
        }
        throw Self.aiReviewFailure(data: data, statusCode: statusCode)
    }

    /// Non-2xx mapping for the AI-review routes. Prefers the structured
    /// ``detail`` object's ``message`` (the only place the backend puts
    /// the human-readable reason for ``not_a_delegate`` and friends),
    /// then falls back to the shared string-``detail`` / status-code
    /// handling every other route uses.
    private static func aiReviewFailure(data: Data, statusCode: Int) -> APIError {
        if let envelope = try? JSONDecoder().decode(DetailEnvelope<AiReviewErrorDetail>.self, from: data) {
            return APIError.serverError(envelope.detail.message)
        }
        return Self.failure(data: data, statusCode: statusCode)
    }

    func fetchStrategies() async throws -> [StrategyProcess] {
        let envelope: StrategyListResponse = try await request(endpoint: AppConfig.Endpoints.strategies)
        return envelope.payload
    }

    /// Fetch the authenticated user's current server-derived profile.
    ///
    /// The response is authoritative for desk memberships and the primary
    /// desk. Both fields are session-derived, so callers should refresh this
    /// snapshot after login rather than infer membership from the role.
    func fetchCurrentUser() async throws -> UserProfile {
        let envelope: UserResponse = try await request(endpoint: AppConfig.Endpoints.me)
        return envelope.payload
    }

    func fetchUsers() async throws -> [UserProfile] {
        let envelope: UserListResponse = try await request(endpoint: AppConfig.Endpoints.users)
        return envelope.payload
    }

    /// Attach an existing viewer to a desk by username.
    ///
    /// The endpoint intentionally has no request body. The shared transport
    /// still supplies cookie authentication, CSRF for this POST, and the
    /// exactly-once 401 refresh replay. A successful response only confirms
    /// the mutation; the viewer receives the new membership on next login.
    func attachViewerToDesk(operatorPublicId: String, username: String) async throws {
        let endpoint = "/auth/desks/\(Self.encodePathSegment(operatorPublicId))/members/\(Self.encodePathSegment(username))"
        let (data, statusCode) = try await transport(endpoint: endpoint, method: "POST", body: nil)
        guard (200...299).contains(statusCode) else {
            throw Self.failure(data: data, statusCode: statusCode)
        }
    }

    func fetchDelegates() async throws -> [DelegateRead] {
        let envelope: DelegateListResponse = try await request(endpoint: AppConfig.Endpoints.delegates)
        return envelope.payload
    }

    func fetchExecutions() async throws -> [ExecutionRecord] {
        let envelope: ExecutionListResponse = try await request(endpoint: AppConfig.Endpoints.executions)
        return envelope.payload
    }

    /// Fetch wallets visible to the current user (backend
    /// ``GET /api/wallets``).
    ///
    /// Powers ``WalletPicker``. Returns the full list; the picker
    /// caches it on ``AppState.availableWallets`` and surfaces every
    /// row in the menu — backend already filters to the wallets the
    /// user has access to via SCD2 grants.
    func fetchWallets() async throws -> [WalletInfo] {
        let envelope: WalletListResponse = try await request(endpoint: AppConfig.Endpoints.wallets)
        return envelope.payload
    }

    /// Fetch operators the caller may act AS (multi-tenant).
    ///
    /// Powers ``EditDevicePrefView``'s scope picker — operator scope
    /// AND wallet scope (the latter requires an accompanying
    /// operator per the backend ``ck_device_alert_valid_scope``
    /// CHECK constraint). Backend filters by
    /// ``principal.operator_public_ids`` for non-admin roles; admins
    /// get every active operator.
    func fetchOperators() async throws -> [OperatorInfo] {
        let envelope: OperatorListResponse = try await request(
            endpoint: AppConfig.Endpoints.operators
        )
        return envelope.payload
    }

    /// Fetch the decomposed Net-P&L-since-activation series for one
    /// wallet via ``GET /api/portfolio/pnl/series``.
    ///
    /// The backend REQUIRES an explicit ``wallet_public_id`` (there is
    /// no session active-wallet fallback) plus ``from``/``to`` window
    /// bounds and a ``mode`` that must match the wallet's
    /// ``is_paper`` flag. ``from``/``to`` are serialized as ISO-8601
    /// with fractional seconds (matching the ``fetchCandles``
    /// precedent).
    ///
    /// Routes through ``requestWithFractionalSecondsDates`` because the
    /// server-resolved ``as_of`` horizon (and the envelope timestamps)
    /// carry sub-second precision, which the strict ``.iso8601``
    /// decoder in ``request(...)`` rejects.
    func fetchPnlSeries(
        walletPublicId: String,
        mode: String,
        granularity: String,
        from: Date,
        to: Date,
        valuationCcy: String
    ) async throws -> PnlSeriesData {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let items = [
            QueryParameter(name: "wallet_public_id", value: walletPublicId),
            QueryParameter(name: "mode", value: mode),
            QueryParameter(name: "granularity", value: granularity),
            QueryParameter(name: "from", value: formatter.string(from: from)),
            QueryParameter(name: "to", value: formatter.string(from: to)),
            QueryParameter(name: "valuation_ccy", value: valuationCcy),
        ]
        let path = "\(AppConfig.Endpoints.pnlSeries)\(Self.querySuffix(items))"
        let envelope: PnlSeriesResponse = try await requestWithFractionalSecondsDates(endpoint: path)
        return envelope.payload
    }

    /// Send a durably persisted create to ``POST /api/orders`` and
    /// report what came back without interpreting it; see
    /// ``CreateOrderClassifier/classifyCreate(_:isRetry:)``.
    ///
    /// ``create`` comes only from ``PendingOrderStore``, after a durable
    /// write, and is spent here: one token is one logical attempt (its
    /// internal 401 replay included), and a spent token sends nothing
    /// (``CreateTransportFailure/notSent``); another attempt needs
    /// ``PendingOrderStore/rearm(_:key:)``. Every order path — new
    /// orders and position reduce/close — goes through this single
    /// entry point.
    ///
    /// ``pin`` is the session the record was reserved under. Nothing is
    /// sent unless its backend normalizes to the record's namespace and,
    /// in one step for the first send and again for the replay, it is
    /// still the current session AND the signed-in user is the record's
    /// namespace user. So neither an account switch nor a re-login as
    /// someone else after the reserve can carry the order out under
    /// another user's credentials. The request goes to the normalized
    /// backend the slot is keyed on, with the Cookie header captured in
    /// that same step, the stored bytes as its body and no redirect
    /// followed.
    func createOrder(_ create: DurableCreate, pin: SessionPin) async -> CreateAttempt {
        guard create.consume(),
              PendingOrderNamespace.normalizedBackend(pin.baseURL) == create.namespace.backend else {
            return .failure(.notSent)
        }
        do {
            let (data, statusCode) = try await transport(
                endpoint: AppConfig.Endpoints.orders,
                method: "POST",
                body: nil,
                bound: BoundCreate(pin: pin, identity: create.namespace.identity, scope: create.scope, wire: create.wire)
            )
            return .response(statusCode: statusCode, body: data)
        } catch {
            return .failure(CreateTransportFailure(error))
        }
    }

    /// Cancel a live execution plan via
    /// ``POST /api/orders/{plan_public_id}/cancel``. Backend
    /// transitions the plan to ``cancel_requested`` and emits a
    /// venue-facing cancel command for the active child order.
    func cancelOrder(planPublicId: String, reason: String? = nil) async throws -> ExecutionPlanResponse {
        let provenance = await MainActor.run {
            EnvelopeMinter.shared.next(.control)
        }
        let command = CancelOrderCommand(
            type: "cancel_order_command",
            sequenceId: provenance.sequenceId,
            publicId: provenance.publicId,
            timestamp: provenance.timestamp,
            sessionId: provenance.sessionId,
            topic: nil,
            payload: CancelOrderBody(reason: reason)
        )
        return try await request(
            endpoint: "\(AppConfig.Endpoints.orders)/\(Self.encodePathSegment(planPublicId))/cancel",
            method: "POST",
            body: command
        )
    }

    /// Attach a stop-loss / take-profit bracket to a live position
    /// cycle via ``POST /api/execution-plans`` (the bracket creation
    /// route lives on the execution-plans router per
    /// ``snapper.server.execution_plan_routes``).
    func createBracket(command: BracketCreateCommand) async throws -> ExecutionPlanResponse {
        return try await request(
            endpoint: AppConfig.Endpoints.executionPlans,
            method: "POST",
            body: command
        )
    }

    /// Attach a trailing-stop plan to a live position cycle via
    /// ``POST /api/trailing-stops``. Backend validates the cycle is
    /// open, the venue supports ``reduce_only``, and ``trailing_pct``
    /// falls within configured bounds before spawning the plan.
    func createTrailingStop(command: TrailingStopCreateCommand) async throws -> ExecutionPlanResponse {
        return try await request(
            endpoint: AppConfig.Endpoints.trailingStops,
            method: "POST",
            body: command
        )
    }

    /// Start a configured process via
    /// ``POST /api/processes/{name}/start``.
    ///
    /// Wraps the caller's ``ProcessStartBody`` in a provenance-stamped
    /// ``ProcessStartRequest`` envelope (minted from
    /// ``EnvelopeMinter``) so the backend's ``StrictDataSchema`` gap
    /// detector accepts the frame; the handler itself re-mints response
    /// provenance and only reads ``payload``. ``already_running`` is a
    /// benign HTTP 200 status on ``ProcessStartData`` — NOT an error — so
    /// the ViewModel must never auto-retry a start.
    ///
    /// The shared ``request`` 401-refresh-replay is exactly-once-safe here:
    /// 401 responses precede handler execution server-side (the auth
    /// dependency rejects before the route body runs), so the single
    /// refresh-replay preserves exactly-once semantics; no other automatic
    /// retry exists. This is identical to the established ``createOrder``
    /// money path.
    func startProcess(name: String, body: ProcessStartBody) async throws -> ProcessStartData {
        let provenance = await MainActor.run {
            EnvelopeMinter.shared.next(.control)
        }
        let command = ProcessStartRequest(
            type: "process_start_request",
            sequenceId: provenance.sequenceId,
            publicId: provenance.publicId,
            timestamp: provenance.timestamp,
            sessionId: provenance.sessionId,
            topic: nil,
            payload: body
        )
        let envelope: ProcessStartResponse = try await request(
            endpoint: "\(AppConfig.Endpoints.processes)/\(Self.encodePathSegment(name))/start",
            method: "POST",
            body: command
        )
        return envelope.payload
    }

    /// Stop a running process via ``POST /api/processes/{name}/stop``.
    ///
    /// The route takes no body. ``not_running`` is a benign HTTP 200
    /// status on ``ProcessStopData`` — NOT an error — so the ViewModel
    /// must never auto-retry a stop.
    ///
    /// The shared ``request`` 401-refresh-replay is exactly-once-safe here:
    /// 401 responses precede handler execution server-side, so the single
    /// refresh-replay preserves exactly-once semantics; no other automatic
    /// retry exists. This is identical to the established ``createOrder``
    /// money path.
    func stopProcess(name: String) async throws -> ProcessStopData {
        let envelope: ProcessStopResponse = try await request(
            endpoint: "\(AppConfig.Endpoints.processes)/\(Self.encodePathSegment(name))/stop",
            method: "POST"
        )
        return envelope.payload
    }

    /// Persist a process's desired state via
    /// ``PATCH /api/processes/{name}/desired-state``.
    ///
    /// Writes INTENT only (``enable`` / ``disable`` / ``restart``); the
    /// owning coordinator's reconcile loop converges the actual running
    /// state, so a success means "intent persisted", not "process is now
    /// running/stopped". ``restart`` REQUIRES a client-minted
    /// ``restart_nonce`` (``^[A-Za-z0-9_-]{8,64}$``) so a retried request
    /// cannot double-bounce the process. Safe for a process owned by a
    /// different container (never starts/stops anything locally).
    ///
    /// The shared ``request`` 401-refresh-replay is exactly-once-safe here:
    /// 401 responses precede handler execution server-side, so the single
    /// refresh-replay preserves exactly-once semantics; no other automatic
    /// retry exists. This is identical to the established ``createOrder``
    /// money path.
    func setProcessDesiredState(
        name: String,
        body: ProcessDesiredStateBody
    ) async throws -> ProcessDesiredStateData {
        let provenance = await MainActor.run {
            EnvelopeMinter.shared.next(.control)
        }
        let command = ProcessDesiredStateRequest(
            type: "process_desired_state_request",
            sequenceId: provenance.sequenceId,
            publicId: provenance.publicId,
            timestamp: provenance.timestamp,
            sessionId: provenance.sessionId,
            topic: nil,
            payload: body
        )
        let envelope: ProcessDesiredStateResponse = try await request(
            endpoint: "\(AppConfig.Endpoints.processes)/\(Self.encodePathSegment(name))/desired-state",
            method: "PATCH",
            body: command
        )
        return envelope.payload
    }

    /// Fetch capability-aware instrument rows for a venue via
    /// ``GET /api/exchanges/{exchange}/instruments/detail``. Each
    /// row carries ``can_trade``, ``can_market_data``, and
    /// ``instrument_kind`` so order-entry can disable rows the
    /// venue treats as market-data-only (TradFi mirrors).
    func fetchInstruments(exchange: String) async throws -> [InstrumentDetailData] {
        let envelope: InstrumentDetailListResponse = try await request(
            endpoint: "\(AppConfig.Endpoints.exchanges)/\(Self.encodePathSegment(exchange))/instruments/detail"
        )
        return envelope.payload
    }

    /// Fetch the list of exchange names registered server-side via
    /// ``GET /api/exchanges``. The envelope's ``payload`` is a
    /// ``[String]`` of names (kraken, paper, kraken_futures,
    /// walutomat, polygon) — these are the same values the
    /// ``/exchanges/{exchange}/instruments/detail`` path segment
    /// accepts.
    func fetchExchanges() async throws -> [String] {
        let envelope: ExchangeListResponse = try await request(endpoint: AppConfig.Endpoints.exchanges)
        return envelope.payload
    }

    /// Fetch the cached-candles envelope for a given venue/symbol/
    /// timeframe via ``GET /api/candles/cache``. Returns the same
    /// OHLCV shape as ``fetchCandles`` but the envelope also carries
    /// cache-warming metadata (``sample_count`` / ``is_warm`` /
    /// ``source``) the metrics surfaces use to render a warming
    /// banner. Mirrors the web ``getCachedCandles`` client + backend
    /// route contract; the ``timeframe`` rawValue (``"1m"`` /
    /// ``"1h"`` / …) flows through verbatim as the query parameter.
    func fetchCachedCandles(
        exchange: String,
        symbol: String,
        timeframe: MarketTimeframe,
        limit: Int
    ) async throws -> CachedCandlesResponse {
        let items = [
            QueryParameter(name: "instrument", value: symbol),
            QueryParameter(name: "exchange", value: exchange),
            QueryParameter(name: "timeframe", value: timeframe.rawValue),
            QueryParameter(name: "limit", value: String(limit)),
        ]
        let path = "/candles/cache\(Self.querySuffix(items))"
        return try await request(endpoint: path)
    }

    /// Fetch the configured-pair cointegration stats list via
    /// ``GET /api/market/cache/stats/configured``. Used by the pair
    /// stats row to render cointegration chips for every pair the
    /// operator has configured.
    func fetchAllConfiguredPairStats() async throws -> ListedCachedStatsResponse {
        return try await request(endpoint: AppConfig.Endpoints.configuredPairStats)
    }

    /// Fetch the cache-warming health snapshot via
    /// ``GET /api/market/cache/health``. Not consumed by the
    /// initial Phase 3 UI surface but added so the
    /// ``APIClientProtocol`` mirrors every backend cache endpoint
    /// for future operator-facing health dashboards.
    func fetchCacheHealth() async throws -> CacheHealthResponse {
        return try await request(endpoint: AppConfig.Endpoints.marketCacheHealth)
    }

    /// Fetch the related-instruments catalog for a given venue-scoped
    /// ticker via ``GET /api/instruments/{exchange}/{native_symbol}/related``.
    ///
    /// The response carries the resolved underlying (name, sector,
    /// asset class, per-locale description) plus grouped derivative
    /// and proxy instruments. The backend resolves the description
    /// from ``User.default_language`` set via
    /// ``updateDefaultLanguage(_:)``.
    func fetchRelatedInstruments(
        exchange: String,
        symbol: String
    ) async throws -> RelatedInstrumentsResponse {
        return try await request(
            endpoint: "/instruments/\(Self.encodePathSegment(exchange))/\(Self.encodePathSegment(symbol))/related"
        )
    }

    /// Persist the caller's preferred catalog language to
    /// ``User.default_language`` via ``POST /api/auth/me/update``.
    ///
    /// Flows through ``request(...)`` so the helper's
    /// ``attachCSRFHeader(to:method:)`` runs and the 401-refresh
    /// retry path remains in effect. ``request(...)`` is preferred
    /// over the bespoke ``URLSession.dataTask`` path used by
    /// ``AuthService.login/refresh/logout`` (those routes are
    /// server-side CSRF-exempt; ``/auth/me/update`` is guarded by
    /// ``validate_csrf_token``).
    ///
    /// ``language`` is the catalog-language code (``"en"``,
    /// ``"pl"``, …) — callers source it from
    /// ``AppLocale.catalogLanguage.rawValue``.
    ///
    /// The backend returns the updated ``UserResponse``; this call
    /// discards it because ``AppState`` is the source of truth for
    /// the locale on the client.
    func updateDefaultLanguage(_ language: String) async throws {
        let provenance = await MainActor.run {
            EnvelopeMinter.shared.next(.control)
        }
        let envelope = UpdateAuthMeRequest(
            type: "update_auth_me_request",
            sequenceId: provenance.sequenceId,
            publicId: provenance.publicId,
            timestamp: provenance.timestamp,
            sessionId: provenance.sessionId,
            topic: nil,
            payload: UpdateAuthMeBody(defaultLanguage: language)
        )
        let _: UserResponse = try await request(
            endpoint: AppConfig.Endpoints.updateMe,
            method: "POST",
            body: envelope
        )
    }

    /// Fetch historical candle data via ``GET /api/candles``.
    ///
    /// Routes through ``requestWithFractionalSecondsDates`` rather
    /// than the default ``request`` because the candle envelope and
    /// individual ``CandleData`` rows ship ISO-8601 timestamps with
    /// fractional seconds (e.g. `"2026-05-11T10:00:00.123456Z"`).
    /// The default decoder's ``.iso8601`` strategy is strict against
    /// the bare RFC 3339 grammar and rejects fractional seconds.
    ///
    /// ``asOf`` is optional and absent in the v0.7.0 UI; reserved
    /// for a future time-travel affordance. When supplied it is
    /// formatted as ISO 8601 with fractional seconds, matching the
    /// backend's parsing expectations.
    func fetchCandles(
        exchange: String,
        instrument: String,
        timeframe: MarketTimeframe,
        limit: Int = 100,
        asOf: Date? = nil
    ) async throws -> [MarketCandle] {
        var components = URLComponents()
        var items = [
            URLQueryItem(name: "instrument", value: instrument),
            URLQueryItem(name: "exchange", value: exchange),
            URLQueryItem(name: "timeframe", value: timeframe.rawValue),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if let asOf {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            items.append(URLQueryItem(name: "as_of", value: formatter.string(from: asOf)))
        }
        components.queryItems = items
        let path = "/candles?\(components.percentEncodedQuery ?? "")"
        let envelope: CandleListResponseLocal = try await requestWithFractionalSecondsDates(
            endpoint: path
        )
        return envelope.payload.compactMap(MarketCandle.from(wsCandleData:))
    }

    func fetchSystemStatus() async throws -> SystemStatus {
        let envelope: SystemStatusResponse = try await request(endpoint: AppConfig.Endpoints.status)
        return envelope.payload
    }

    func fetchHealth() async throws -> HealthCheckResponse {
        return try await request(endpoint: AppConfig.Endpoints.health)
    }

    /// Register an APNs device token with the backend.
    ///
    /// Sends ``POST /api/devices`` with a full ``RegisterDeviceCommand``
    /// envelope (the handler strips everything but the ``payload`` and
    /// mints its own provenance; the iOS-side envelope fields are
    /// placeholder values). The 401 retry path in ``request`` handles
    /// an expired ws_token transparently.
    ///
    /// Args:
    ///   command: Envelope-wrapped ``RegisterDeviceBody`` minted by
    ///     ``DeviceRegistrationService``.
    ///
    /// Returns:
    ///   ``NotificationDeviceResponse`` whose ``payload`` carries the
    ///   server-assigned ``public_id`` that identifies this device
    ///   row on subsequent `DELETE` / `PATCH` calls.
    func registerDevice(command: RegisterDeviceCommand) async throws -> NotificationDeviceResponse {
        return try await request(
            endpoint: AppConfig.Endpoints.devices,
            method: "POST",
            body: command
        )
    }

    /// Fetch the authenticated user's recent alert history.
    ///
    /// Powers the Alerts tab. ``limit`` caps page size; the
    /// backend enforces its own upper bound. ``before`` is the opaque
    /// cursor from the previous page's ``next_cursor`` — pass ``nil``
    /// for the first page.
    ///
    /// Hits the ``/alerts/history`` sub-route (the bare ``/alerts``
    /// prefix is reserved for ``GET /alerts/{public_id}`` single-row
    /// lookups consumed by ``fetchAlert(publicId:)``). The mismatch
    /// silently 404'd the entire Alerts tab on TestFlight v0.4.0
    /// build 17 until this path was corrected.
    func fetchAlertHistory(limit: Int? = nil, before: String? = nil) async throws -> AlertHistoryResponse {
        var queryItems: [QueryParameter] = []
        if let limit {
            queryItems.append(QueryParameter(name: "limit", value: "\(limit)"))
        }
        if let before, !before.isEmpty {
            queryItems.append(QueryParameter(name: "before", value: before))
        }
        return try await request(
            endpoint: "\(AppConfig.Endpoints.alerts)/history\(Self.querySuffix(queryItems))"
        )
    }

    /// Fetch a single alert by ``public_id`` (used for deep-linking).
    ///
    /// Args:
    ///   publicId: UUID7 of the alert event to load.
    ///
    /// Returns:
    ///   ``AlertEventResponse`` wrapping the one matching row.
    func fetchAlert(publicId: String) async throws -> AlertEventResponse {
        return try await request(endpoint: "\(AppConfig.Endpoints.alerts)/\(Self.encodePathSegment(publicId))")
    }

    /// Fetch active per-(alert_type, scope) prefs for the addressed
    /// device.
    ///
    /// Caller-scoped server-side: the backend filters by
    /// ``principal.user_public_id`` and 404s when the device is not
    /// owned. ``DeviceRegistrationService.currentDevicePublicId`` is
    /// the right input — never pass a foreign or stale id.
    ///
    /// Returns:
    ///   ``DeviceAlertPrefListResponse`` with zero-or-more prefs.
    func fetchDevicePrefs(devicePublicId: String) async throws -> DeviceAlertPrefListResponse {
        return try await request(
            endpoint: "\(AppConfig.Endpoints.devices)/\(Self.encodePathSegment(devicePublicId))/prefs"
        )
    }

    /// Upsert one per-(device, alert_type, scope) preference.
    ///
    /// Sends ``PATCH /api/devices/{public_id}/prefs`` with a full
    /// ``UpdateDevicePrefCommand`` envelope. The handler strips and
    /// re-mints provenance, so the iOS-side envelope fields are
    /// placeholder values (mirrors ``registerDevice``).
    func updateDevicePref(
        devicePublicId: String,
        command: UpdateDevicePrefCommand
    ) async throws -> DeviceAlertPrefResponse {
        return try await request(
            endpoint: "\(AppConfig.Endpoints.devices)/\(Self.encodePathSegment(devicePublicId))/prefs",
            method: "PATCH",
            body: command
        )
    }

    /// Revoke (SCD2 close) one per-(device, alert_type, scope) preference.
    ///
    /// Sends ``POST /api/devices/{device_public_id}/prefs/{pref_public_id}/revoke``
    /// with a ``RevokeDevicePrefCommand`` envelope. Backend convention is
    /// POST + envelope (not DELETE) so every write carries client-side
    /// provenance for the gap detector — same as ``cancelOrder`` /
    /// ``revokeScopeGrant``.
    ///
    /// The response payload echoes the closed pref projection so the UI
    /// can drop the row from its local list without an extra GET.
    /// Idempotent at the backend: a second revoke of an already-closed
    /// pref returns 404, which surfaces here as ``APIError.httpError(404)``.
    func revokeDevicePref(
        devicePublicId: String,
        prefPublicId: String,
        command: RevokeDevicePrefCommand
    ) async throws -> RevokeDevicePrefResponse {
        return try await request(
            endpoint: "\(AppConfig.Endpoints.devices)/\(Self.encodePathSegment(devicePublicId))/prefs/\(Self.encodePathSegment(prefPublicId))/revoke",
            method: "POST",
            body: command
        )
    }

    /// Fetch the caller's user-level alert default fallbacks.
    ///
    /// Empty list is the legitimate "no overrides" state — the
    /// alert-routing layer falls through to the in-app defaults.
    func fetchAlertDefaults() async throws -> UserAlertDefaultListResponse {
        return try await request(endpoint: AppConfig.Endpoints.alertDefaults)
    }

    /// Upsert one ``(user, alert_type)`` fallback default.
    ///
    /// Sends ``PATCH /api/alert_defaults``. ``user_public_id`` is
    /// sourced server-side from the principal; the
    /// ``UserAlertDefaultBody`` deliberately omits the field.
    func updateAlertDefault(
        command: UpdateUserAlertDefaultCommand
    ) async throws -> UserAlertDefaultResponse {
        return try await request(
            endpoint: AppConfig.Endpoints.alertDefaults,
            method: "PATCH",
            body: command
        )
    }
}

/// Local decode wrapper for ``GET /api/candles``.
///
/// NOT auto-generated: the FastAPI route at
/// ``src/snapper/server/app.py:990`` declares
/// ``response_model=None``, so the OpenAPI generator emits nothing
/// for this endpoint. The wire shape mirrors
/// ``snapper.api.schemas.data_responses.CandleListResponse``
/// (extends ``PayloadListResponse``); ``payload`` carries the row
/// list — NOT ``items``.
///
/// Rows are typed as ``CandleData`` (the generated WS frame type at
/// ``Models/Generated/WSMessages.swift``) because backend `/candles`
/// returns the same Pydantic model that drives the
/// ``market.*.candles.*`` WS topics. One row type, one conversion
/// helper (``MarketCandle.from(wsCandleData:)``).
struct CandleListResponseLocal: Decodable, Sendable {
    let type: String?
    let sequenceId: Int
    let publicId: String
    let timestamp: Date
    let sessionId: String
    let topic: String?
    let payload: [CandleData]
    let count: Int

    enum CodingKeys: String, CodingKey {
        case type
        case sequenceId = "sequence_id"
        case publicId = "public_id"
        case timestamp
        case sessionId = "session_id"
        case topic
        case payload
        case count
    }
}

/// Minimal projection of the AI-review routes' object-valued FastAPI
/// ``detail``. Only ``message`` is read here — the decision route's full
/// envelope decodes into the generated ``AiReviewDecisionResponse``
/// instead, and ``error_code`` is interpreted there.
struct AiReviewErrorDetail: Decodable, Sendable {
    let message: String
}

enum APIError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpError(Int)
    case serverError(String)

    var errorDescription: String? {
        let language = LocaleResolver.resolveInitialLocale(
            userDefaults: .standard,
            preferredLanguages: Locale.preferredLanguages,
            localeKey: "snapper-locale"
        ).catalogLanguage
        switch self {
        case .invalidURL:
            return LocaleStrings.localized("errors.api.invalidURL", in: language)
        case .invalidResponse:
            return LocaleStrings.localized("errors.api.invalidResponse", in: language)
        case .httpError(let code):
            return String(format: LocaleStrings.localized("errors.api.http", in: language), Int64(code))
        case .serverError(let message):
            return message
        }
    }
}
