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
    /// (request line, headers and whatever body arrived with them) and returns the raw status line and headers plus the body.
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
        readRequest(on: connection, buffered: Data())
    }

    /// Keep reading until the end of the request headers (a blank line)
    /// or the end of the stream, then answer.
    private func readRequest(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            var data = buffered
            if let content {
                data.append(content)
            }
            let headersEnded = data.range(of: Data("\r\n\r\n".utf8)) != nil
            guard headersEnded || isComplete || error != nil else {
                self.readRequest(on: connection, buffered: data)
                return
            }
            self.respond(on: connection, to: String(decoding: data, as: UTF8.self))
        }
    }

    private func respond(on connection: NWConnection, to raw: String) {
        lock.withLock { storedRequestHeads.append(raw) }
        let port = listener.port?.rawValue ?? 0
        let (head, body) = responseProvider(port, raw)
        var response = Data((head + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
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
