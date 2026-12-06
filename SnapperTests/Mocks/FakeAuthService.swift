import Foundation
@testable import Snapper

/// Actor-based `AuthRefreshing` stub for `WebSocketManager` + `APIClient`
/// tests. Actor isolation is natural here — the protocol's token and
/// logout methods are `async`, and test reads (`fetchCalls`,
/// `logoutCalls`) are awaitable. The session pin lives in a locked box
/// instead, because ``sessionPin()`` is synchronous on the main actor:
/// a test can replace it with ``replaceSessionPin(_:)`` in the same
/// synchronous step that delivers a frame, before any task hop, to model
/// a re-login that lands while the manager's work is queued.
actor FakeAuthService: AuthRefreshing {
    var fetchCalls: Int = 0
    var logoutCalls: Int = 0
    var nextToken: String?
    /// Lifetime of the tokens ``refreshWsToken()`` hands out, counted
    /// from the moment each one is handed out.
    var nextTokenLifetime: TimeInterval = 900

    init(nextToken: String? = nil) {
        self.nextToken = nextToken
    }

    func setNextToken(_ token: String?) {
        self.nextToken = token
    }

    func setNextTokenLifetime(_ lifetime: TimeInterval) {
        nextTokenLifetime = lifetime
    }

    /// When set, ``refreshWsToken()`` reports this outcome instead of
    /// deriving one from ``nextToken``.
    var nextOutcome: WsTokenRefresh?

    func setNextOutcome(_ outcome: WsTokenRefresh?) {
        self.nextOutcome = outcome
    }

    func refreshWsToken() async -> WsTokenRefresh {
        fetchCalls += 1
        if let refreshBarrier {
            await refreshBarrier()
        }
        if let nextOutcome {
            return nextOutcome
        }
        guard let nextToken else { return .rejected }
        return .token(nextToken, expiresAt: Date().addingTimeInterval(nextTokenLifetime))
    }

    /// Unpinned logout, counted in ``logoutCalls``. Only
    /// ``logoutIfCurrent(_:)`` reaches it through the protocol.
    func logout() async {
        logoutCalls += 1
    }

    /// Calls to ``handshakeWsToken(pinnedTo:)``.
    var handshakeCalls: Int = 0
    /// Pins passed to ``handshakeWsToken(pinnedTo:)``.
    var handshakePins: [SessionPin] = []
    /// When set, ``handshakeWsToken(pinnedTo:)`` hands this out once
    /// without a refresh, like a token minted by a cold-start restore.
    var stashedHandshakeToken: String?

    func setStashedHandshakeToken(_ token: String?) {
        stashedHandshakeToken = token
    }

    func handshakeWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh {
        handshakeCalls += 1
        handshakePins.append(pin)
        if let stashed = stashedHandshakeToken {
            stashedHandshakeToken = nil
            return .token(stashed, expiresAt: Date().addingTimeInterval(nextTokenLifetime))
        }
        return await refreshWsToken(pinnedTo: pin)
    }

    private let pinBox = PinBox()

    func setCurrentPin(_ pin: SessionPin) {
        pinBox.pin = pin
    }

    /// Replace the current pin synchronously, as a re-login would.
    nonisolated func replaceSessionPin(_ pin: SessionPin) {
        pinBox.pin = pin
    }

    /// Pin handed out by ``sessionPin()``.
    nonisolated var currentPin: SessionPin {
        pinBox.pin
    }

    /// When `false`, ``isSessionCurrent(_:)`` and ``logoutIfCurrent(_:)``
    /// treat every pin as replaced.
    var sessionIsCurrent = true
    /// Pins passed to ``refreshWsToken(pinnedTo:)``.
    var refreshPins: [SessionPin] = []
    /// Pins passed to ``logoutIfCurrent(_:)``.
    var logoutPins: [SessionPin] = []

    func setCurrentPin(_ pin: SessionPin) {
        currentPin = pin
    }

    func setSessionIsCurrent(_ current: Bool) {
        sessionIsCurrent = current
    }

    nonisolated func sessionPin() -> SessionPin {
        pinBox.pin
    }

    func refreshWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh {
        refreshPins.append(pin)
        return await refreshWsToken()
    }

    func isSessionCurrent(_ pin: SessionPin) async -> Bool {
        sessionIsCurrent && pin == pinBox.pin
    }

    /// Mirrors ``AuthService/logoutIfCurrent(_:)``: a cancelled caller or
    /// a replaced session logs nothing out.
    func logoutIfCurrent(_ pin: SessionPin) async {
        logoutPins.append(pin)
        guard !Task.isCancelled, await isSessionCurrent(pin) else { return }
        await logout()
    }

    /// Awaited inside ``refreshWsToken()`` before it answers, so a test
    /// can act while a refresh is pending.
    var refreshBarrier: (@Sendable () async -> Void)?

    func setRefreshBarrier(_ barrier: (@Sendable () async -> Void)?) {
        refreshBarrier = barrier
    }

    func requestContext(for target: RequestTarget) async -> RequestContext {
        RequestContext(pin: pinBox.pin, baseURL: target.clientBaseURL(), target: target)
    }

    /// The signed-in user's public ID ``createContext`` checks against.
    var currentIdentity: String?

    func setCurrentIdentity(_ identity: String?) {
        currentIdentity = identity
    }

    /// Identities passed to ``createContext(for:ifCurrent:identity:scope:)``.
    var createContextIdentities: [String] = []

    /// The scope the signed-in user holds; `nil` accepts any scope.
    var heldScope: PendingOrderRecord.Scope?

    func setHeldScope(_ scope: PendingOrderRecord.Scope?) {
        heldScope = scope
    }

    private static func same(_ lhs: PendingOrderRecord.Scope, _ rhs: PendingOrderRecord.Scope) -> Bool {
        lhs.username == rhs.username && lhs.delegate == rhs.delegate && lhs.desk == rhs.desk
            && lhs.wallet == rhs.wallet && lhs.permissions.sorted() == rhs.permissions.sorted()
    }

    func createContext(
        for target: RequestTarget,
        ifCurrent pin: SessionPin,
        identity: String,
        scope: PendingOrderRecord.Scope
    ) async -> RequestContext? {
        createContextIdentities.append(identity)
        guard currentIdentity == identity, heldScope.map({ Self.same($0, scope) }) ?? true else { return nil }
        return await replayContext(for: target, ifCurrent: pin)
    }

    func replayContext(for target: RequestTarget, ifCurrent pin: SessionPin) async -> RequestContext? {
        guard await isSessionCurrent(pin) else { return nil }
        return RequestContext(pin: pin, baseURL: target.clientBaseURL(), target: target)
    }
}

/// The fake's current pin behind a lock, readable without an actor hop.
private final class PinBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = SessionPin(epoch: 0, generation: 0, baseURL: "fake")

    var pin: SessionPin {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

extension WsTokenRefresh {
    /// The token of a ``WsTokenRefresh/token(_:expiresAt:)`` outcome, so
    /// tests can compare tokens without matching their minted expiry.
    var tokenValue: String? {
        if case .token(let token, _) = self { return token }
        return nil
    }

    /// The expiry of a ``WsTokenRefresh/token(_:expiresAt:)`` outcome.
    var tokenExpiry: Date? {
        if case .token(_, let expiresAt) = self { return expiresAt }
        return nil
    }
}
