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
        if let nextOutcome {
            return nextOutcome
        }
        return nextToken.map(WsTokenRefresh.token) ?? .failed
    }

    func logout() async {
        logoutCalls += 1
    }
}
