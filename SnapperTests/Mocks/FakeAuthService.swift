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

    func fetchFreshWsToken() async -> String? {
        fetchCalls += 1
        return nextToken
    }

    /// When set, ``fetchWsToken(forHandshake:)`` returns this outcome
    /// instead of deriving one from ``nextToken``.
    var scriptedFetch: WsTokenFetch?
    var handshakeFlags: [Bool] = []

    func setScriptedFetch(_ fetch: WsTokenFetch?) {
        scriptedFetch = fetch
    }

    /// When armed, ``fetchWsToken(forHandshake:)`` parks until the test
    /// releases it, which simulates a slow token fetch.
    nonisolated let heldFetches = HeldFetchGate()

    func fetchWsToken(forHandshake: Bool) async -> WsTokenFetch {
        handshakeFlags.append(forHandshake)
        if heldFetches.isArmed {
            let gate = heldFetches
            return await withCheckedContinuation { gate.park($0) }
        }
        if let scriptedFetch {
            fetchCalls += 1
            return scriptedFetch
        }
        if let token = await fetchFreshWsToken() {
            return .token(token)
        }
        return .rejected
    }

    func logout() async {
        logoutCalls += 1
    }
}

/// Lock-protected parking spot for token fetches the test holds open.
final class HeldFetchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var parked: [CheckedContinuation<WsTokenFetch, Never>] = []

    var isArmed: Bool {
        lock.withLock { armed }
    }

    var pendingCount: Int {
        lock.withLock { parked.count }
    }

    func arm() {
        lock.withLock { armed = true }
    }

    func park(_ continuation: CheckedContinuation<WsTokenFetch, Never>) {
        lock.withLock { parked.append(continuation) }
    }

    func release(with fetch: WsTokenFetch) {
        let pending = lock.withLock { () -> [CheckedContinuation<WsTokenFetch, Never>] in
            armed = false
            defer { parked.removeAll() }
            return parked
        }
        pending.forEach { $0.resume(returning: fetch) }
    }
}
