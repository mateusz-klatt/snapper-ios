import Foundation
import Network

/// Minimal HTTP/1.1 server on the loopback interface that answers
/// every request with one fixed raw response and closes the connection.
///
/// ``URLProtocol`` stubs bypass URLSession's own cookie handling for
/// redirect responses, so tests that must prove a refused redirect
/// cannot touch the cookie store talk to a real socket instead.
final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackHTTPServer")
    private let lock = NSLock()
    private var storedRequestCount = 0
    private let responseProvider: @Sendable (UInt16) -> String

    /// ``responseProvider`` receives the bound port and returns the raw
    /// status line and headers; the body is always empty.
    init(responseProvider: @escaping @Sendable (UInt16) -> String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.responseProvider = responseProvider
    }

    var requestCount: Int {
        lock.withLock { storedRequestCount }
    }

    /// Start listening and return the bound port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = ResumeOnce()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if resumed.claim() {
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    if resumed.claim() {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.serve(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] _, _, _, _ in
            guard let self else { return }
            self.lock.withLock { self.storedRequestCount += 1 }
            let port = self.listener.port?.rawValue ?? 0
            let head = self.responseProvider(port)
            let response = head + "Content-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

/// Lets exactly one caller resume a continuation.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            guard !done else { return false }
            done = true
            return true
        }
    }
}
