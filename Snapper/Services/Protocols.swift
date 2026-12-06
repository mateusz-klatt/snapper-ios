import Foundation

/// Auth dependency consumed by `APIClient` and `WebSocketManager`.
///
/// Production uses `AuthService.shared` (conformance added via extension).
/// Tests inject `FakeAuthService` (actor) to drive reauth + logout paths
/// deterministically without hitting a network.
///
/// Every ws_token and logout entry point is pinned to a ``SessionPin``,
/// so work that outlived its session can never refresh, authenticate
/// or log out the session that replaced it.
protocol AuthRefreshing: AnyObject, Sendable {
    /// The token for a WebSocket handshake of the session ``pin``
    /// names. The first handshake after a cold-start restore reuses the
    /// token that restore minted, and the first handshake after a login
    /// reuses the token of a wallet scope that completed before it, once,
    /// while ``pin`` is still current and the token passes
    /// ``HandshakeTokenLifetime``; otherwise the session is rotated, with
    /// the persisted wallet as hint while the session is still unscoped. A stale pin reports
    /// ``WsTokenRefresh/superseded`` without consuming the restored
    /// token or sending a request.
    func handshakeWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh
    /// The session as it is now. Synchronous on the main actor, so
    /// ``WebSocketManager`` captures it in the same step that captures
    /// the socket, before any task hop or `await`. ``APIClient`` gets
    /// it through ``requestContext(for:)`` before it sends a request.
    @MainActor func sessionPin() -> SessionPin
    /// A ws_token refresh for the session ``pin`` names; a stale pin
    /// reports ``WsTokenRefresh/superseded`` without a request.
    func refreshWsToken(pinnedTo pin: SessionPin) async -> WsTokenRefresh
    /// Whether ``pin`` still names the current session.
    func isSessionCurrent(_ pin: SessionPin) async -> Bool
    /// Log out, but only while ``pin`` still names the current session
    /// and the calling task is not cancelled; otherwise a no-op. This is
    /// the only logout the protocol offers, so no caller can sign out a
    /// session it did not pin.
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
    /// ``replayContext(for:ifCurrent:)`` for a persisted create, used for
    /// its first send AND its replay: `nil` unless ``pin`` is current,
    /// the signed-in user's public ID is ``identity`` (the record's
    /// namespace user), that user still holds ``scope``
    /// (``PendingOrderRecord/Scope/isHeld(by:)``: active wallet, desk,
    /// delegate, permissions), and the calling task is not cancelled, all
    /// checked in the same step that builds the URL, the CSRF token and
    /// the captured Cookie header. A current pin is not enough: after a
    /// re-login on the same backend it can belong to another user, and a
    /// refresh or a wallet switch keeps the pin but can change the scope.
    func createContext(
        for target: RequestTarget,
        ifCurrent pin: SessionPin,
        identity: String,
        scope: PendingOrderRecord.Scope
    ) async -> RequestContext?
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
    /// When `true` the context is bound tighter, for the persisted
    /// create route: the URL is built on
    /// ``PendingOrderNamespace/normalizedBackend(_:)`` of the base URL,
    /// the same string the pending-order slot is keyed on, and the
    /// request's ``Cookie`` header is captured in the same step as the
    /// pin, so the request carries that session's credentials even if
    /// the jar changes before it is sent.
    var bindsSession = false
}

/// A REST request's session snapshot; see
/// ``AuthRefreshing/requestContext(for:)``. Cookies are not part of
/// it unless the target ``RequestTarget/bindsSession``: otherwise
/// URLSession attaches and stores them for REST requests.
struct RequestContext: Sendable {
    let pin: SessionPin
    let url: URL?
    let csrfToken: String?
    /// The ``Cookie`` header captured with the pin, for a target that
    /// ``RequestTarget/bindsSession``; `nil` otherwise or when the jar
    /// holds no cookie for ``url``.
    let cookieHeader: String?

    init(pin: SessionPin, baseURL: String, target: RequestTarget) {
        self.pin = pin
        let base = target.bindsSession ? PendingOrderNamespace.normalizedBackend(baseURL) : baseURL
        let url = base.flatMap { URL(string: "\($0)\(target.endpoint)") }
        self.url = url
        csrfToken = url.flatMap {
            APIClient.csrfToken(for: $0, method: target.method, cookieStorage: target.cookieStorage)
        }
        guard target.bindsSession, let url, let cookies = target.cookieStorage?.cookies(for: url), !cookies.isEmpty else {
            cookieHeader = nil
            return
        }
        cookieHeader = HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]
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
    /// A ws_token and the expiry the backend minted it with, so a token
    /// kept for later use can be checked against its own lifetime.
    case token(String, expiresAt: Date)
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

/// When a ws_token minted earlier may still open a WebSocket
/// handshake. The restored-session token in ``AuthService`` and the late
/// token ``WebSocketManager`` carries to a replacement socket both pass
/// this one check, so neither can send a token that expires before the
/// server has accepted it.
enum HandshakeTokenLifetime {
    /// A token with this much lifetime or less left is never reused; a
    /// fresh one is fetched instead.
    static let minimumRemaining: TimeInterval = 30

    static func isUsable(expiringAt expiresAt: Date, now: Date = Date()) -> Bool {
        expiresAt.timeIntervalSince(now) > minimumRemaining
    }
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
