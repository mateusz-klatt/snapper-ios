import Foundation
import Network

/// Minimal HTTP/1.1 server on the loopback interface. Each request is
/// answered with the raw status line and headers, plus the body, that
/// ``responseProvider`` returns for it, and the connection is closed.
///
/// ``URLProtocol`` stubs bypass URLSession's own cookie handling for
/// redirect responses, so tests that must prove a refused redirect
/// cannot touch the cookie store talk to a real socket instead.
final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackHTTPServer")
    private let lock = NSLock()
    private var storedRequestHeads: [String] = []
    private let responseProvider: @Sendable (UInt16, String) -> (head: String, body: Data)

    /// ``responseProvider`` receives the bound port and the raw request
    /// (request line, headers and whatever body arrived in the first
    /// read) and returns the raw status line and headers plus the body.
    /// ``Content-Length`` and ``Connection: close`` are added here.
    init(responseProvider: @escaping @Sendable (UInt16, String) -> (head: String, body: Data)) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.responseProvider = responseProvider
    }

    var requestCount: Int {
        lock.withLock { storedRequestHeads.count }
    }

    /// Raw text of every request received so far, in arrival order.
    var requests: [String] {
        lock.withLock { storedRequestHeads }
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
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, _, _ in
            guard let self else { return }
            let raw = String(decoding: content ?? Data(), as: UTF8.self)
            self.lock.withLock { self.storedRequestHeads.append(raw) }
            let port = self.listener.port?.rawValue ?? 0
            let (head, body) = self.responseProvider(port, raw)
            var response = Data((head + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { _ in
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
