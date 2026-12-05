import Foundation

/// Auth dependency consumed by `APIClient` and `WebSocketManager`.
///
/// Production uses `AuthService.shared` (conformance added via extension).
/// Tests inject `FakeAuthService` (actor) to drive reauth + logout paths
/// deterministically without hitting a network.
protocol AuthRefreshing: AnyObject, Sendable {
    func refreshWsToken() async -> WsTokenRefresh
    func logout() async
}

/// Outcome of a ws_token refresh as ``APIClient`` and
/// ``WebSocketManager`` see it.
enum WsTokenRefresh: Sendable, Equatable {
    case token(String)
    /// The refresh failed. Callers end the session, as they always have.
    case failed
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
