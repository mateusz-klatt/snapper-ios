import Foundation

/// Auth dependency consumed by `APIClient` and `WebSocketManager`.
///
/// Production uses `AuthService.shared` (conformance added via extension).
/// Tests inject `FakeAuthService` (actor) to drive reauth + logout paths
/// deterministically without hitting a network.
protocol AuthRefreshing: AnyObject, Sendable {
    func refreshWsToken() async -> WsTokenRefresh
    /// The token for a WebSocket handshake. The first handshake after a
    /// cold-start restore reuses the token that restore minted, once,
    /// while it is still the current session's and not about to expire;
    /// otherwise this is ``refreshWsToken()``.
    func handshakeWsToken() async -> WsTokenRefresh
    func logout() async
    /// The session as it is now. ``APIClient`` captures it before it
    /// sends a request, so the request's 401 recovery acts only for that
    /// session.
    func sessionPin() async -> SessionPin
    /// ``refreshWsToken()`` for the session ``pin`` names; a stale pin
    /// reports ``WsTokenRefresh/superseded`` without a request.
    func refreshWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh
    /// Whether ``pin`` still names the current session.
    func isSessionCurrent(_ pin: SessionPin) async -> Bool
    /// ``logout()``, but only while ``pin`` still names the current
    /// session and the calling task is not cancelled; otherwise a no-op.
    func logoutIfCurrent(_ pin: SessionPin) async
    /// The current session's pin together with the request's URL on
    /// the pin's backend and its CSRF token, taken in one step so the
    /// request can never pair one session's route with another
    /// session's pin.
    func requestContext(for target: RequestTarget) async -> RequestContext
    /// ``requestContext(for:)`` for the replay after a 401 recovery:
    /// `nil` unless ``pin`` still names the current session and the
    /// calling task is not cancelled, checked in the same step that
    /// builds the replay's URL and CSRF token.
    func replayContext(for target: RequestTarget, ifCurrent pin: SessionPin) async -> RequestContext?
}

/// What ``APIClient`` is about to send, before any session state is
/// read.
struct RequestTarget: Sendable {
    let endpoint: String
    let method: String
    /// The cookie jar the request itself uses; the CSRF token is read
    /// from it.
    let cookieStorage: HTTPCookieStorage?
    /// The client's own base URL. Only conformers that do not pin a
    /// backend use it; ``AuthService`` always uses the pin's backend.
    let clientBaseURL: @Sendable () -> String
}

/// A REST request's session snapshot; see
/// ``AuthRefreshing/requestContext(for:)``. Cookies are not part of
/// it: URLSession attaches and stores them for REST requests.
struct RequestContext: Sendable {
    let pin: SessionPin
    let url: URL?
    let csrfToken: String?

    init(pin: SessionPin, baseURL: String, target: RequestTarget) {
        self.pin = pin
        let url = URL(string: "\(baseURL)\(target.endpoint)")
        self.url = url
        csrfToken = url.flatMap {
            APIClient.csrfToken(for: $0, method: target.method, cookieStorage: target.cookieStorage)
        }
    }
}

/// Identifies one signed-in session: the session epoch (advanced by
/// every login, logout and backend change), the refresh generation
/// (advanced by every teardown) and the backend base URL. Refresh work
/// and 401 recovery capture it when they start and compare it at every
/// boundary, so work that outlived its session cannot refresh, replay
/// against or log out the session that replaced it.
struct SessionPin: Sendable, Equatable {
    let epoch: UInt64
    let generation: UInt64
    let baseURL: String
}

/// Outcome of a ws_token refresh as ``APIClient`` and
/// ``WebSocketManager`` see it.
enum WsTokenRefresh: Sendable, Equatable {
    case token(String)
    /// The backend refused the session (a 4xx other than 408 or 429), or
    /// no user is signed in. Callers end the session.
    case rejected
    /// The refresh failed in transport, timed out, was throttled or got
    /// a server error. That says nothing about the session, so callers
    /// fail the current operation and never log out.
    case unavailable
    /// ``SameOriginRedirectPolicy`` refused the backend's answer (an
    /// auth redirect of any kind, or a response from another origin).
    /// That says
    /// nothing about the session, so callers treat it as a transient
    /// failure: they fail the current operation and never log out.
    case redirectRefused
    /// A login, logout or backend change took over the session while the
    /// refresh ran; its result was dropped. Callers fail the current
    /// operation without logging out, because logging out now would
    /// tear down the session that superseded it.
    case superseded
}

/// Backend wallet scoping as ``WalletPickerViewModel`` sees it.
///
/// ``hasActiveWalletSession`` turns false as soon as a logout begins,
/// so the picker can tell that a failed scope came from a session
/// teardown and not from the selected wallet itself.
@MainActor
protocol WalletScopeSelecting: AnyObject {
    var hasActiveWalletSession: Bool { get }
    func selectActiveWallet(_ publicId: String) async -> Bool
}

/// Abstraction over `URLSessionWebSocketTask`.
///
/// Must expose exactly the surface `WebSocketManager` invokes; keep this
/// protocol minimal to avoid fake-test drift. `cancel` and `resume` are
/// synchronous nonisolated requirements on `URLSessionWebSocketTask`, so
/// this protocol mirrors that — any fake must be `@unchecked Sendable`
/// with internal synchronization.
///
/// `Sendable` is required because the manager hands tasks to detached
/// `Task` closures for async `receive()` loops.
protocol WebSocketTaskProtocol: AnyObject, Sendable {
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func resume()
}

extension URLSessionWebSocketTask: WebSocketTaskProtocol {}

/// Factory for creating `WebSocketTaskProtocol` instances.
///
/// Production uses `URLSessionWebSocketTaskFactory` wrapping a concrete
/// `URLSession`. Tests inject `FakeWebSocketTaskFactory` that hands out
/// pumpable `FakeWebSocketTask` instances.
protocol WebSocketTaskFactory: Sendable {
    func makeTask(request: URLRequest) -> WebSocketTaskProtocol
}

struct URLSessionWebSocketTaskFactory: WebSocketTaskFactory {
    let session: URLSession

    func makeTask(request: URLRequest) -> WebSocketTaskProtocol {
        return session.webSocketTask(with: request)
    }
}

/// Abstraction over `Task.sleep` used by proactive token refresh (Commit 2).
///
/// Production uses `TaskSleeper` (wraps `Task.sleep`). Tests inject
/// `FakeSleeper` (actor) that records requested intervals and resolves
/// immediately so refresh scheduling can be asserted without wall-clock
/// dependency.
protocol Sleeper: Sendable {
    func sleep(seconds: TimeInterval) async throws
}

struct TaskSleeper: Sleeper {
    func sleep(seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
