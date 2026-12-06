import Foundation
import Combine
import os

@MainActor
class WebSocketManager: ObservableObject {
    static let shared = WebSocketManager(
        authService: AuthService.shared,
        taskFactory: URLSessionWebSocketTaskFactory(session: .shared),
        sleeper: TaskSleeper()
    )

    @Published var connectionState: ConnectionState = .disconnected
    @Published var availableTopics: [String] = []
    @Published private(set) var state = WSState()
    @Published private(set) var reconnectAttempts = 0

    private let logger = AppLogger.make(category: "WebSocket")

    private let authService: AuthRefreshing
    private let taskFactory: WebSocketTaskFactory
    let sleeper: Sleeper
    private let webSocketURLProvider: @MainActor () -> String
    private let pingInterval: TimeInterval
    private let reconnectScheduler: @MainActor (TimeInterval, DispatchWorkItem) -> Void

    private var webSocketTask: WebSocketTaskProtocol?
    private var pingTimer: Timer?
    private var shouldReconnect = false
    private var intentionalDisconnect = false
    private let baseReconnectInterval: TimeInterval = 3
    /// Per-attempt ceiling for backoff (5 minutes). No hard cap on the
    /// attempt counter — the client keeps trying forever so that a phone
    /// returning online after an extended offline period recovers without
    /// user intervention.
    private let maxReconnectDelay: TimeInterval = 300
    /// Cancelled on disconnect + re-scheduled after every `auth_complete`
    /// so the proactive refresh fires before the server-issued ws_token
    /// actually expires.
    private var proactiveRefreshTask: Task<Void, Never>?
    /// Cancellable handle for the backoff-delayed reconnect attempt.
    /// Cleared whenever the manager reaches a terminal/paused state so
    /// `disconnect()` or `enterAuthFailedAndLogout()` actually stop the
    /// client rather than just flipping `shouldReconnect = false` and
    /// hoping the already-queued closure respects it.
    private var reconnectWorkItem: DispatchWorkItem?
    /// Consecutive token refreshes refused by ``SameOriginRedirectPolicy``.
    /// Each refusal drops the socket for a backoff reconnect; after
    /// ``maxConsecutiveRedirectRefusals`` the manager stops reconnecting
    /// and stays ``.disconnected`` while the user stays signed in. Reset
    /// by a completed handshake and by ``disconnect()``, which runs on
    /// backgrounding, backend changes and logout, so the next foreground
    /// ``connect()`` starts fresh.
    private var consecutiveRedirectRefusals = 0
    private let maxConsecutiveRedirectRefusals = 3
    /// A handshake token that arrived after its socket had already been
    /// replaced, kept for the replacement's handshake. Without it, a
    /// token fetch that keeps finishing just after the server's
    /// handshake deadline would make every reconnect time out again. It
    /// keeps the expiry the backend minted it with, is taken out before
    /// it is checked, so it is used at most once, and is sent only for
    /// the session it was minted for and only while it passes
    /// ``HandshakeTokenLifetime``. ``disconnect()`` and the auth-failure
    /// teardown drop it.
    private var carriedHandshakeToken: (token: String, expiresAt: Date, pin: SessionPin)?
    /// The handshake in flight. Only one runs at a time: a new
    /// `auth_required` cancels the previous one, and ``disconnect()``
    /// cancels it, so a handshake that outlived its connection can
    /// neither send nor carry a token. A socket that merely dropped
    /// keeps it running, so its late token can still be carried to the
    /// replacement.
    private var handshakeTask: Task<Void, Never>?
    /// The `reauth_required` renewal in flight; cancelled like
    /// ``proactiveRefreshTask`` whenever its socket goes away.
    private var reauthTask: Task<Void, Never>?

    /// Confirmed subscriptions — survive reconnects so the dispatcher can
    /// replay them on the next `auth_complete`.
    private var subscribedTopics: Set<String> = []
    /// Queued subscriptions made while not `.connected`; cleared after the
    /// first replay (then their topics live in `subscribedTopics`).
    private var pendingSubscriptions: Set<String> = []
    /// Requested topics the server denied in its latest subscribe
    /// acknowledgement for them. A denial holds across reconnects,
    /// while the replay keeps asking for the topic, until a later
    /// acknowledgement accepts it, the topic is unsubscribed, or
    /// ``disconnect()`` stops the client. Never changes what the
    /// replay sends.
    ///
    /// Every real change publishes ``objectWillChange`` before the
    /// write. A denial or an accepting acknowledgement can arrive on a
    /// socket that stays up, with no connection change and no market
    /// frame; views that hold the manager as an environment object,
    /// such as ``MarketDataView``, must still re-evaluate the inputs
    /// behind the Market dot.
    private var deniedTopics: Set<String> = [] {
        willSet {
            if newValue != deniedTopics {
                objectWillChange.send()
            }
        }
    }

    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case authenticating
        case connected
        case error(String)
        /// Terminal state reached when the backend rejects the session
        /// or the server rejects the handshake — the manager logs out
        /// the pinned session (`logoutIfCurrent`) so the UI routes back
        /// to `LoginView`. Distinct from `.error` so views can render a
        /// logout-specific message.
        case authFailed(String)
    }

    init(
        authService: AuthRefreshing,
        taskFactory: WebSocketTaskFactory,
        sleeper: Sleeper,
        webSocketURLProvider: @MainActor @escaping () -> String = { AppConfig.wsBaseURL },
        pingInterval: TimeInterval = 30,
        reconnectScheduler: @MainActor @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, workItem in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    ) {
        self.authService = authService
        self.taskFactory = taskFactory
        self.sleeper = sleeper
        self.webSocketURLProvider = webSocketURLProvider
        self.pingInterval = pingInterval
        self.reconnectScheduler = reconnectScheduler
    }

    func connect() {
        if case .connected = connectionState { return }
        if case .connecting = connectionState { return }
        if case .authenticating = connectionState { return }
        /// `.authFailed` is terminal — the user must explicitly re-authenticate
        /// via `LoginView` (which resets AuthService.isAuthenticated and drives
        /// `SnapperApp`'s auth-change observer). Silently reconnecting from
        /// here would defeat the kill-switch the logout path just armed.
        if case .authFailed = connectionState { return }

        guard let url = URL(string: webSocketURLProvider()) else {
            connectionState = .error(LocaleStrings.localized("errors.websocket.invalidURL", in: AppState.shared.locale.catalogLanguage))
            return
        }

        connectionState = .connecting
        shouldReconnect = true
        intentionalDisconnect = false

        let request = URLRequest(url: url)
        webSocketTask = taskFactory.makeTask(request: request)
        webSocketTask?.resume()

        listenForMessages()
    }

    /// Tear down the connection and reset all subscription tracking.
    ///
    /// Clears `subscribedTopics` + `pendingSubscriptions` so a
    /// subsequent re-connect (e.g. logout-then-login under a different
    /// permission scope) does not replay stale topics that the new session's
    /// ``availableTopics`` no longer permits. The replay-side filter
    /// in ``replayPendingSubscriptions`` is defense-in-depth for the
    /// reauth path where ``disconnect()`` is not invoked.
    func disconnect() {
        shouldReconnect = false
        consecutiveRedirectRefusals = 0
        carriedHandshakeToken = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        reauthTask?.cancel()
        reauthTask = nil
        intentionalDisconnect = true
        reconnectAttempts = 0
        pingTimer?.invalidate()
        pingTimer = nil
        proactiveRefreshTask?.cancel()
        proactiveRefreshTask = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        subscribedTopics.removeAll()
        pendingSubscriptions.removeAll()
        deniedTopics.removeAll()
        connectionState = .disconnected
    }

    func sendJSON(_ dict: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8),
              let task = webSocketTask else {
            return
        }
        Task { [weak self] in
            do {
                try await task.send(.string(text))
            } catch {
                self?.logger.error("WebSocket send error: \(error)")
            }
        }
    }

    /// Stamp top-level provenance fields onto a WS frame and send it.
    /// Mirrors the frontend's ``stampProvenance`` in
    /// `frontend/src/lib/websocket/client.ts`: provenance lives at
    /// the top level alongside ``type`` and type-specific fields,
    /// NOT wrapped in a ``payload`` envelope. Confirmed against
    /// ``snapper.interface.websocket.schemas`` (e.g. ``WSAuthenticateRequest``
    /// inherits ``StrictDataSchema`` so ``ws_token`` is a sibling of
    /// the provenance fields).
    func sendEnvelope(_ message: [String: Any], counter: EnvelopeMinter.Counter) {
        let provenance = EnvelopeMinter.shared.next(counter)
        var frame = message
        frame["public_id"] = provenance.publicId
        frame["session_id"] = provenance.sessionId
        frame["sequence_id"] = provenance.sequenceId
        frame["timestamp"] = provenance.timestampString
        sendJSON(frame)
    }

    func subscribe(topics: [String]) {
        if case .connected = connectionState {
            sendEnvelope(["type": "subscribe", "topics": topics], counter: .control)
            topics.forEach { subscribedTopics.insert($0) }
        } else {
            topics.forEach { pendingSubscriptions.insert($0) }
        }
    }

    func unsubscribe(topics: [String]) {
        topics.forEach {
            pendingSubscriptions.remove($0)
            subscribedTopics.remove($0)
            deniedTopics.remove($0)
        }
        if case .connected = connectionState {
            sendEnvelope(["type": "unsubscribe", "topics": topics], counter: .control)
        }
    }

    /// Re-send subscriptions after (re)auth, dropping topics the
    /// current session's server-shipped ``availableTopics`` no longer
    /// permits.
    ///
    /// State mutations (``subscribedTopics`` reassignment + pending
    /// clear) run BEFORE the empty-set guard so a full permission
    /// downgrade (every prior subscription denied) still resets
    /// in-memory tracking — without this, a stale ``orders.events.``
    /// subscription would persist into a session without ``READ_ORDERS``
    /// and re-fire on the next reauth.
    ///
    /// Filter semantics: roots-or-prefix. v0.6.0 root-only topics
    /// (``system.heartbeats.``, ``orders.events.``) match exactly
    /// against ``availableTopics``; v0.7.0 concrete market topics
    /// like ``market.kraken.EUR-USD.candles.1m`` match by prefix
    /// against the registry root ``market.`` shipped for the session.
    ///
    /// Both halves of the OR are evaluated: an exact match wins
    /// when present so root-only topics keep their existing
    /// semantics; otherwise the prefix sweep accepts a topic
    /// whose first segments are an entry in ``availableTopics``.
    /// A topic whose root is NOT in the allow-list is still
    /// dropped — the server's permission authorization remains the
    /// single source of truth.
    private func replayPendingSubscriptions() {
        let merged = subscribedTopics.union(pendingSubscriptions)
        let filtered = merged.filter { isPermitted($0) }
        subscribedTopics = filtered
        deniedTopics.formIntersection(filtered)
        pendingSubscriptions.removeAll()
        guard !filtered.isEmpty else { return }
        sendEnvelope(["type": "subscribe", "topics": Array(filtered)], counter: .control)
    }

    /// Whether the session's server-shipped ``availableTopics`` permit
    /// ``topic``: an exact match, or a registry root that prefixes it.
    /// The same roots-or-prefix rule the replay filter applies.
    func isPermitted(_ topic: String) -> Bool {
        availableTopics.contains(topic) || availableTopics.contains(where: { topic.hasPrefix($0) })
    }

    /// Whether every topic in ``topics`` is in the confirmed
    /// subscription set and not denied by the server's latest
    /// subscribe acknowledgement. Queued subscriptions made while not
    /// ``.connected`` do not count until the next replay confirms them.
    func isSubscribed(to topics: [String]) -> Bool {
        topics.allSatisfy { subscribedTopics.contains($0) && !deniedTopics.contains($0) }
    }

    /// Whether the server denied every topic in ``topics``, which must
    /// not be empty. Holds through reconnect retries until a later
    /// acknowledgement accepts at least one of them, or they are
    /// unsubscribed, or ``disconnect()`` runs. Mirrors Android's
    /// all-topics denial in ``LiveConnection``.
    func isDenied(_ topics: [String]) -> Bool {
        !topics.isEmpty && topics.allSatisfy { deniedTopics.contains($0) }
    }

    /// Whether a backoff reconnect is scheduled after a dropped
    /// socket. False after ``disconnect()``, an auth failure, or once
    /// repeated redirect refusals stop the reconnect loop.
    var isReconnectScheduled: Bool {
        shouldReconnect && reconnectWorkItem != nil
    }

    /// iOS-side preferred default topics. Intersected with the
    /// server-shipped ``availableTopics`` for the authenticated session on every
    /// auth_complete / reauth_ok hook so subscribed traffic flows
    /// without iOS hardcoding named-role logic.
    private static let preferredDefaultTopics: [String] = [
        WSTopicRoot.heartbeats,
        WSTopicRoot.orderEvents,
        WSTopicRoot.signals,
        WSTopicRoot.aiReviews,
        WSTopicRoot.processSummary,
        WSTopicRoot.processConfigured,
        WSTopicRoot.processRuns,
        WSTopicRoot.strategyList,
    ]

    /// Subscribe to the iOS preferred-defaults intersected with the
    /// authenticated session's server-shipped ``availableTopics``.
    ///
    /// A session without ``READ_ORDERS`` lands ``availableTopics`` without
    /// ``orders.events.``; a session granted that read capability lands both.
    /// The intersection produces the correct permission envelope
    /// without iOS hardcoding named-role logic. Idempotent: backend
    /// ``handle_subscribe`` deduplicates server-side, and iOS
    /// ``subscribe(topics:)`` tracks ``subscribedTopics``.
    private func subscribeToServerAllowedDefaults() {
        let allowed = Set(availableTopics)
        let toSubscribe = Self.preferredDefaultTopics.filter { allowed.contains($0) }
        guard !toSubscribe.isEmpty else { return }
        subscribe(topics: toSubscribe)
    }

    private func listenForMessages() {
        guard let task = webSocketTask else { return }
        Task { @MainActor [weak self] in
            do {
                let message = try await task.receive()
                guard let self = self else { return }
                /// Continue the read loop only while the in-flight task still
                /// matches the one we kicked off — guards against double-loops
                /// if the socket was swapped while `receive()` was suspended.
                guard let current = self.webSocketTask, current === task else {
                    return
                }
                self.handleRawMessage(message)
                /// handleRawMessage may have mutated webSocketTask (e.g.
                /// auth_failed cancels the task). Re-check before recursing
                /// so we never loop on a stale reference.
                if let now = self.webSocketTask, now === task {
                    self.listenForMessages()
                }
            } catch {
                guard let self = self else { return }
                /// Stale errors from a task we've already replaced or nilled
                /// must not touch shared state — otherwise an old receive()
                /// resuming after `disconnect()`, `enterAuthFailedAndLogout`,
                /// or a full reconnect swap would wipe the new socket via
                /// `handleDisconnection()`. The only case where this catch
                /// path has work to do is when the current task is STILL
                /// the one we suspended on.
                guard let current = self.webSocketTask, current === task else {
                    return
                }
                if !self.intentionalDisconnect {
                    self.logger.error("WebSocket receive error: \(error)")
                }
                self.handleDisconnection()
            }
        }
    }

    /// Dispatch a raw inbound frame. Internal for `@testable` access so the
    /// dispatcher tests can pump decoded frames without a live socket.
    func handleRawMessage(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let text):
            data = Data(text.utf8)
        case .data(let d):
            data = d
        @unknown default:
            return
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "auth_required":
            connectionState = .authenticating
            startHandshake()

        case "auth_ok":
            break

        case "auth_complete":
            handleAuthComplete(data: data, rawJSON: json)

        case "auth_failed":
            handleServerAuthFailure(reason: json["reason"] as? String)

        case "reauth_required":
            startReauthentication()

        case "reauth_ok":
            subscribeToServerAllowedDefaults()

        case "auth_expired":
            logger.warning("WebSocket auth expired")
            handleDisconnection()

        case "pong":
            break

        case "subscription_success":
            applySubscriptionResult(data: data)

        default:
            dispatchTypedFrame(type: type, data: data)
        }
    }

    /// Server-side `auth_failed`. A handshake that missed the server's
    /// deadline says nothing about the session, so it reconnects with
    /// backoff. Any other reason is terminal and routes through the same
    /// logout flow as a client-side rejection so the UI falls back to
    /// LoginView. The session is pinned and the manager torn down in
    /// this synchronous step, before the logout's task hop, so a refresh
    /// that resolves meanwhile no longer owns the socket and cannot log
    /// out a second time, and a re-login during the hop is never logged
    /// out. A frame for a connection that already ended is ignored.
    private func handleServerAuthFailure(reason: String?) {
        guard isLiveSession else { return }
        logger.error("WebSocket auth rejected by server: \(reason ?? "unknown")")
        if reason == "timeout" {
            dropSocket()
            return
        }
        let pin = authService.sessionPin()
        let language = AppState.shared.locale.catalogLanguage
        let detail = reason ?? LocaleStrings.localized("errors.websocket.unknownReason", in: language)
        enterAuthFailed(reason: String(format: LocaleStrings.localized("errors.websocket.authRejected", in: language), detail))
        let authService = self.authService
        Task { await authService.logoutIfCurrent(pin) }
    }

    /// Two-pass decode: parse the full `WSAuthCompleteResponse` shape to
    /// surface `availableTopics`, `userRole`, and `wsTokenExp` (the last
    /// drives proactive refresh).
    private func handleAuthComplete(data: Data, rawJSON: [String: Any]) {
        reconnectAttempts = 0
        consecutiveRedirectRefusals = 0
        connectionState = .connected

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let parsed = try? decoder.decode(WSAuthCompleteResponse.self, from: data) {
            availableTopics = parsed.availableTopics
            state.wsTokenExp = parsed.wsTokenExp
        } else if let topics = rawJSON["available_topics"] as? [String] {
            /// Fallback: keep the pre-envelope behaviour so partial frames
            /// from older backends still expose topic lists to the UI.
            availableTopics = topics
        }

        replayPendingSubscriptions()
        subscribeToServerAllowedDefaults()
        startPingTimer()
        scheduleProactiveTokenRefresh()
    }

    /// Apply the server's subscribe acknowledgement.
    ///
    /// The backend sends ``subscription_success`` for every subscribe
    /// request, with ``status`` ``subscribed``, ``partial``,
    /// ``denied`` or ``no_topics``: ``topics`` holds the accepted
    /// topics and ``denied_topics`` the ones the session may not read.
    /// Accepted topics drop any earlier denial. Denied topics are
    /// recorded only while still in the confirmed subscription set,
    /// so an acknowledgement that arrives after an unsubscribe cannot
    /// resurrect a denial. Unsubscribe acknowledgements change
    /// nothing, and ``subscribedTopics`` stays as it is so the replay
    /// keeps asking for denied topics on the next reconnect.
    ///
    /// Acknowledgements carry no request id. One still in flight for a
    /// subscription that was just replaced, for example by a timeframe
    /// change that resubscribes the same tick topic, is applied to the
    /// topics it shares with the new subscription; the newer
    /// acknowledgement then overrides it.
    private func applySubscriptionResult(data: Data) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(SnapperJSON.decodeFractionalOrPlainISO8601)
        guard let result = try? decoder.decode(WSSubscriptionSuccessResponse.self, from: data) else {
            logger.warning("WS subscription_success frame decode failed (\(data.count) bytes)")
            return
        }
        guard result.action == WSSubscriptionSuccessResponseAction.subscribe.rawValue else { return }
        let accepted = Set(result.topics)
        deniedTopics.subtract(accepted)
        let denied = Set(result.deniedTopics ?? []).subtracting(accepted).intersection(subscribedTopics)
        deniedTopics.formUnion(denied)
    }

    /// Schedule proactive reauth at 80% of the ws_token TTL.
    ///
    /// Uses the injected `Sleeper` so tests can assert the scheduled
    /// interval without wall-clock dependency. If the token is already
    /// past the 80% mark on arrival (short TTL, clock skew), refresh
    /// immediately so the server doesn't time us out mid-session.
    private func scheduleProactiveTokenRefresh() {
        proactiveRefreshTask?.cancel()
        guard let exp = state.wsTokenExp else { return }
        let socket = webSocketTask
        let pin = authService.sessionPin()
        let ttl = exp.timeIntervalSinceNow
        let fireAt = ttl * 0.8
        if fireAt <= 0 {
            logger.warning("ws_token already >= 80% expired on arrival; refreshing immediately")
            /// Track the immediate-refresh path too so a disconnect
            /// arriving before the refresh fires cancels it cleanly.
            proactiveRefreshTask = Task { [weak self] in
                guard let self = self, !Task.isCancelled else { return }
                await self.performReauthentication(socket: socket, pin: pin)
            }
            return
        }
        let sleeper = self.sleeper
        proactiveRefreshTask = Task { [weak self] in
            do {
                try await sleeper.sleep(seconds: fireAt)
                try Task.checkCancellation()
                guard let self = self else { return }
                await self.performReauthentication(socket: socket, pin: pin)
            } catch {
                /// Task cancelled — normal on disconnect.
            }
        }
    }

    /// Decode typed payloads into `WSState` `@Published` properties.
    ///
    /// The decoder accepts ISO 8601 timestamps with OR without
    /// fractional seconds — the backend's serializer ships
    /// fractional precision for some frame types (e.g. `candle`,
    /// `tick`) so a strict `.iso8601` strategy would silently
    /// drop those frames. Matches the REST decoder used by
    /// ``APIClient.requestWithFractionalSecondsDates``.
    private func dispatchTypedFrame(type: String, data: Data) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(SnapperJSON.decodeFractionalOrPlainISO8601)
        switch type {
        case "trade":
            if let decoded = try? decoder.decode(TradeData.self, from: data) {
                state.lastTrade = decoded
            } else {
                logger.warning("WS trade frame decode failed (\(data.count) bytes)")
            }
        case "order_event":
            if let decoded = try? decoder.decode(OrderEventData.self, from: data) {
                state.lastOrderEvent = decoded
            } else {
                logger.warning("WS order_event frame decode failed (\(data.count) bytes)")
            }
        case "order_cancel":
            if let decoded = try? decoder.decode(OrderCancelData.self, from: data) {
                state.lastOrderCancel = decoded
            } else {
                logger.warning("WS order_cancel frame decode failed (\(data.count) bytes)")
            }
        case "execution":
            if let decoded = try? decoder.decode(ExecutionData.self, from: data) {
                state.lastExecution = decoded
            } else {
                logger.warning("WS execution frame decode failed (\(data.count) bytes)")
            }
        case "heartbeat":
            if let decoded = try? decoder.decode(HeartbeatData.self, from: data) {
                state.lastHeartbeat = decoded
                state.lastHeartbeatAt = Date()
                state.componentHeartbeats[decoded.component] = decoded
            } else {
                logger.warning("WS heartbeat frame decode failed (\(data.count) bytes)")
            }
        case "user_deactivated":
            if let decoded = try? decoder.decode(UserDeactivatedData.self, from: data) {
                state.lastUserDeactivated = decoded
            } else {
                logger.warning("WS user_deactivated frame decode failed (\(data.count) bytes)")
            }
        case "candle":
            if let decoded = try? decoder.decode(CandleData.self, from: data) {
                state.lastCandle = decoded
            } else {
                logger.warning("WS candle frame decode failed (\(data.count) bytes)")
            }
        case "tick":
            if let decoded = try? decoder.decode(TickData.self, from: data) {
                state.lastTick = decoded
            } else {
                logger.warning("WS tick frame decode failed (\(data.count) bytes)")
            }
        case "signal":
            /// No dedicated WS signal frame struct is generated, but the
            /// wire shape matches the REST ``SignalData`` contract. Decode
            /// against it to validate before pulsing — a malformed payload
            /// must NOT pulse. The Signals screen refetches over REST on the
            /// pulse; the decoded value itself is discarded.
            if (try? decoder.decode(SignalData.self, from: data)) != nil {
                state.lastSignalAt = Date()
            } else {
                logger.warning("WS signal frame decode failed (\(data.count) bytes)")
            }
        case "process_summary_event":
            if let decoded = try? decoder.decode(ProcessSummaryEventData.self, from: data) {
                state.lastProcessSummary = decoded
            } else {
                logger.warning("WS process_summary_event frame decode failed (\(data.count) bytes)")
            }
        case "process_configured_event":
            if let decoded = try? decoder.decode(ProcessConfiguredEventData.self, from: data) {
                state.lastProcessConfigured = decoded
            } else {
                logger.warning("WS process_configured_event frame decode failed (\(data.count) bytes)")
            }
        case "process_run_event":
            if let decoded = try? decoder.decode(ProcessRunEventData.self, from: data) {
                state.lastProcessRun = decoded
            } else {
                logger.warning("WS process_run_event frame decode failed (\(data.count) bytes)")
            }
        case "strategy_list_event":
            if let decoded = try? decoder.decode(StrategyListEventData.self, from: data) {
                state.lastStrategyList = decoded
            } else {
                logger.warning("WS strategy_list_event frame decode failed (\(data.count) bytes)")
            }
        case "ai_review.request":
            /// Decode typed to validate the frame, then pulse. Only the
            /// arrival triggers a REST refetch of the AI-reviews audit
            /// list — the payload is never rendered client-side.
            if (try? decoder.decode(AiReviewRequestFrameData.self, from: data)) != nil {
                state.lastAiReviewActivityAt = Date()
            } else {
                logger.warning("WS ai_review.request frame decode failed (\(data.count) bytes)")
            }
        case "ai_review.decision_ack":
            if (try? decoder.decode(AiReviewDecisionAckFrameData.self, from: data)) != nil {
                state.lastAiReviewActivityAt = Date()
            } else {
                logger.warning("WS ai_review.decision_ack frame decode failed (\(data.count) bytes)")
            }
        case "ai_review.caps_violation":
            if (try? decoder.decode(AiReviewCapsViolationFrameData.self, from: data)) != nil {
                state.lastAiReviewActivityAt = Date()
            } else {
                logger.warning("WS ai_review.caps_violation frame decode failed (\(data.count) bytes)")
            }
        default:
            logger.debug("WS frame type=\(type, privacy: .public) carries no Combine binding yet")
        }
    }

    /// True when the manager is still in a live session. Used by the
    /// refresh-failure paths to distinguish a genuine auth failure from
    /// a cancelled refresh (e.g. disconnect or background fired while
    /// `fetchFreshWsToken()` was in flight). Without this check, a
    /// racing disconnect would be converted into an `.authFailed` +
    /// forced logout, which is wrong — disconnect is not auth failure.
    private var isLiveSession: Bool {
        switch connectionState {
        case .connecting, .authenticating, .connected:
            return true
        case .disconnected, .error, .authFailed:
            return false
        }
    }

    /// Whether a refresh started for ``socket`` may still act. A
    /// refresh whose task was cancelled (a disconnect cancels the
    /// proactive reauth), or whose socket has since been replaced by a
    /// reconnect, is ignored entirely: no frame, no drop, no logout, so
    /// stale work can never close or sign out the replacement socket.
    private func ownsSocket(_ socket: WebSocketTaskProtocol?) -> Bool {
        guard !Task.isCancelled, isLiveSession, let socket, let current = webSocketTask else {
            return false
        }
        return socket === current
    }

    /// Start the handshake for the current socket. The socket and the
    /// session pin are captured here, synchronously, before the task
    /// hop, so everything the handshake does is pinned to the session
    /// that received `auth_required`.
    private func startHandshake() {
        let socket = webSocketTask
        let pin = authService.sessionPin()
        handshakeTask?.cancel()
        handshakeTask = Task { await self.performAuthentication(socket: socket, pin: pin) }
    }

    /// Start a `reauth_required` renewal, pinned like ``startHandshake()``.
    private func startReauthentication() {
        let socket = webSocketTask
        let pin = authService.sessionPin()
        reauthTask?.cancel()
        reauthTask = Task { await self.performReauthentication(socket: socket, pin: pin) }
    }

    private func performAuthentication(socket: WebSocketTaskProtocol?, pin: SessionPin) async {
        let refresh: WsTokenRefresh
        if let carried = await takeCarriedHandshakeToken(for: pin) {
            refresh = carried
        } else {
            refresh = await authService.handshakeWsToken(pinnedTo: pin)
        }
        guard ownsSocket(socket) else {
            if case .token(let token, let expiresAt) = refresh {
                carryLateHandshakeToken(token, expiresAt: expiresAt, pin: pin)
            }
            return
        }
        guard stillOwnsSession(pin) else { return }
        switch refresh {
        case .token(let token, _):
            sendEnvelope(["type": "authenticate", "ws_token": token], counter: .control)
        case .redirectRefused:
            logger.error("ws_token refresh for WebSocket auth was refused (redirect or foreign origin) — reconnecting later")
            dropSocketForTransientRefreshFailure()
        case .superseded:
            logger.info("ws_token refresh for WebSocket auth was superseded by a session change — reconnecting later")
            dropSocket()
        case .unavailable:
            logger.error("ws_token refresh for WebSocket auth failed transiently — reconnecting later")
            dropSocket()
        case .rejected:
            logger.error("The backend rejected the session while fetching a ws_token for WebSocket auth — forcing logout")
            await enterAuthFailedAndLogout(reason: LocaleStrings.localized("errors.websocket.tokenRefresh", in: AppState.shared.locale.catalogLanguage), pin: pin)
        }
    }

    /// Keep a token whose socket was replaced while the fetch ran, for
    /// the replacement's handshake. A cancelled handshake (a disconnect,
    /// or a newer handshake that took over) or a manager that stopped
    /// reconnecting keeps nothing, so a token the newer handshake may
    /// already have sent is never kept for another one.
    private func carryLateHandshakeToken(_ token: String, expiresAt: Date, pin: SessionPin) {
        guard !Task.isCancelled, shouldReconnect else { return }
        carriedHandshakeToken = (token, expiresAt, pin)
    }

    /// The carried token, at most once: it is taken out before it is
    /// checked, and handed out only to a handshake of the session it was
    /// minted for, while that session is still current and the token
    /// passes ``HandshakeTokenLifetime``.
    private func takeCarriedHandshakeToken(for pin: SessionPin) async -> WsTokenRefresh? {
        guard let carried = carriedHandshakeToken else { return nil }
        carriedHandshakeToken = nil
        guard carried.pin == pin,
              HandshakeTokenLifetime.isUsable(expiringAt: carried.expiresAt),
              await authService.isSessionCurrent(pin) else {
            return nil
        }
        return .token(carried.token, expiresAt: carried.expiresAt)
    }

    /// Whether the session a renewal was pinned to is still the current
    /// one. When a re-login or backend change replaced it during the
    /// fetch, the socket is dropped for a backoff reconnect under the
    /// new session; nothing of the old outcome is acted on, so a
    /// rejection meant for the old session never logs out the new one.
    private func stillOwnsSession(_ pin: SessionPin) -> Bool {
        guard authService.sessionPin() == pin else {
            logger.info("The session changed while a ws_token was fetched — reconnecting under the new session")
            dropSocket()
            return false
        }
        return true
    }

    private func performReauthentication(socket: WebSocketTaskProtocol?, pin: SessionPin) async {
        let refresh = await authService.refreshWsToken(pinnedTo: pin)
        guard ownsSocket(socket), stillOwnsSession(pin) else { return }
        switch refresh {
        case .token(let token, _):
            sendEnvelope(["type": "reauth", "ws_token": token], counter: .control)
        case .redirectRefused:
            logger.error("ws_token refresh for reauth was refused (redirect or foreign origin) — reconnecting later")
            dropSocketForTransientRefreshFailure()
        case .superseded:
            logger.info("ws_token refresh for reauth was superseded by a session change — reconnecting later")
            dropSocket()
        case .unavailable:
            logger.error("ws_token refresh for reauth failed transiently — reconnecting later")
            dropSocket()
        case .rejected:
            logger.error("The backend rejected the session while fetching a ws_token for reauth — forcing logout")
            await enterAuthFailedAndLogout(reason: LocaleStrings.localized("errors.websocket.tokenRefresh", in: AppState.shared.locale.catalogLanguage), pin: pin)
        }
    }

    /// A refresh refused by ``SameOriginRedirectPolicy`` says nothing
    /// about the session, so it is handled like a dropped socket: the
    /// socket is closed and the usual backoff reconnect takes over. The
    /// user stays signed in. A backend that keeps redirecting would
    /// otherwise loop forever, so reconnecting stops after
    /// ``maxConsecutiveRedirectRefusals`` refusals in a row.
    private func dropSocketForTransientRefreshFailure() {
        consecutiveRedirectRefusals += 1
        if consecutiveRedirectRefusals >= maxConsecutiveRedirectRefusals {
            logger.error("ws_token refresh refused \(self.consecutiveRedirectRefusals) times in a row — not reconnecting")
            shouldReconnect = false
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
        }
        dropSocket()
    }

    /// Close the socket and hand over to ``handleDisconnection()``,
    /// which reconnects with backoff while ``shouldReconnect`` holds.
    private func dropSocket() {
        let task = webSocketTask
        webSocketTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        handleDisconnection()
    }

    /// Terminal auth-failure path for a renewal the backend rejected:
    /// tear the manager down, then log out the session ``pin`` names so
    /// the app flips to `LoginView` via `SnapperApp`'s auth binding.
    ///
    /// The logout is pinned, so it is a no-op once a re-login or backend
    /// change has replaced that session, and a second failure path for
    /// the same session finds it already being signed out. It runs in
    /// its own task because the teardown cancels the proactive renewal
    /// that may be the caller, and a cancelled caller's pinned logout
    /// would be skipped.
    private func enterAuthFailedAndLogout(reason: String, pin: SessionPin) async {
        enterAuthFailed(reason: reason)
        let authService = self.authService
        await Task { await authService.logoutIfCurrent(pin) }.value
    }

    /// Enter `.authFailed` and stop the client in one synchronous step:
    /// no reconnect, no renewal, no socket and no carried token.
    private func enterAuthFailed(reason: String) {
        connectionState = .authFailed(reason)
        shouldReconnect = false
        carriedHandshakeToken = nil
        proactiveRefreshTask?.cancel()
        proactiveRefreshTask = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        pingTimer?.invalidate()
        pingTimer = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: pingInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendPing()
            }
        }
    }

    private func sendPing() {
        guard case .connected = connectionState else { return }
        sendEnvelope(["type": "ping"], counter: .telemetry)
    }

    private func handleDisconnection() {
        pingTimer?.invalidate()
        pingTimer = nil
        proactiveRefreshTask?.cancel()
        proactiveRefreshTask = nil
        reauthTask?.cancel()
        reauthTask = nil
        webSocketTask = nil
        connectionState = .disconnected

        guard shouldReconnect else { return }

        reconnectAttempts += 1
        let delay = nextReconnectDelay()
        /// Cancel any previously-armed reconnect so we never double-fire.
        reconnectWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                /// Re-check the intent right before reconnecting — a
                /// disconnect/background/logout that arrived while we
                /// were queued must win over the stale reconnect.
                guard self.shouldReconnect else { return }
                self.connect()
            }
        }
        reconnectWorkItem = workItem
        reconnectScheduler(delay, workItem)
    }

    /// Exponential backoff capped at `maxReconnectDelay` (300s) with up to
    /// 30% jitter added. Exposed `internal` so unit tests can assert the
    /// return range without having to mock `DispatchQueue.asyncAfter`.
    func nextReconnectDelay() -> TimeInterval {
        let exponent = Double(max(reconnectAttempts - 1, 0))
        let base = baseReconnectInterval * pow(2.0, exponent)
        let capped = min(base, maxReconnectDelay)
        let jitter = Double.random(in: 0..<(capped * 0.3))
        return capped + jitter
    }

    /// Swift gives test bundles using `@testable import` visibility into
    /// `internal` symbols. These helpers expose just enough state to test
    /// the infinite-retry invariant + backoff range without bouncing off
    /// `DispatchQueue.asyncAfter` or `URLSession.webSocketTask`.
    func setReconnectAttemptsForTesting(_ n: Int) {
        reconnectAttempts = n
    }

    func forceHandleDisconnectionForTesting() {
        shouldReconnect = true
        handleDisconnection()
    }

    func firePingForTesting() {
        sendPing()
    }
}
