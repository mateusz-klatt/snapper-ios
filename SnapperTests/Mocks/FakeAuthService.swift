import Foundation
@testable import Snapper

/// Actor-based `AuthRefreshing` stub for `WebSocketManager` + `APIClient`
/// tests. Actor isolation is natural here — both protocol methods are
/// `async`, and test reads (`fetchCalls`, `logoutCalls`) are awaitable.
actor FakeAuthService: AuthRefreshing {
    var fetchCalls: Int = 0
    var logoutCalls: Int = 0
    var nextToken: String?

    init(nextToken: String? = nil) {
        self.nextToken = nextToken
    }

    func setNextToken(_ token: String?) {
        self.nextToken = token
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
        return nextToken.map(WsTokenRefresh.token) ?? .failed
    }

    func logout() async {
        logoutCalls += 1
    }

    /// Pin handed out by ``sessionPin()``.
    var currentPin = SessionPin(epoch: 0, generation: 0, baseURL: "fake")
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

    func sessionPin() async -> SessionPin {
        currentPin
    }

    func refreshWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh {
        refreshPins.append(pin)
        return await refreshWsToken()
    }

    func isSessionCurrent(_ pin: SessionPin) async -> Bool {
        sessionIsCurrent && pin == currentPin
    }

    func logoutIfCurrent(_ pin: SessionPin) async {
        logoutPins.append(pin)
        guard await isSessionCurrent(pin) else { return }
        await logout()
    }

    /// Awaited inside ``refreshWsToken()`` before it answers, so a test
    /// can act while a refresh is pending.
    var refreshBarrier: (@Sendable () async -> Void)?

    func setRefreshBarrier(_ barrier: (@Sendable () async -> Void)?) {
        refreshBarrier = barrier
    }

    func requestContext(for target: RequestTarget) async -> RequestContext {
        RequestContext(pin: currentPin, baseURL: target.clientBaseURL(), target: target)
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
