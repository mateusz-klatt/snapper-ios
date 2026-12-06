import Foundation
import Network

/// HTTP/1.1 server on the loopback interface that keeps connections
/// alive and can drop a request without answering it.
///
/// ``LoopbackHTTPServer`` answers every request and closes, so it can
/// never show what URLSession does when a request on a REUSED keep-alive
/// connection dies. This server reads each request completely (headers
/// plus a ``Content-Length`` body), records it with the index of the
/// connection it arrived on, and then asks ``action`` what to do: answer
/// and keep the connection open for the next request, or close the
/// connection without sending a byte.
final class KeepAliveLoopbackHTTPServer: @unchecked Sendable {
    /// One fully received request.
    struct ReceivedRequest: Sendable {
        let connection: Int
        let method: String
        let path: String
        let body: Data
    }

    /// What the server does with a received request.
    enum Action: Sendable {
        /// Answer with ``status`` and ``body`` and keep the connection.
        case respond(status: Int, body: Data)
        /// Close the connection without answering: ``cancel`` (FIN).
        case closeGracefully
        /// Abort the connection without answering: ``forceCancel`` (RST).
        case reset
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "KeepAliveLoopbackHTTPServer")
    private let lock = NSLock()
    private var stored: [ReceivedRequest] = []
    private var connectionCount = 0
    private let action: @Sendable (ReceivedRequest) -> Action

    init(action: @escaping @Sendable (ReceivedRequest) -> Action) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.action = action
    }

    /// Every request received so far, in arrival order.
    var requests: [ReceivedRequest] {
        lock.withLock { stored }
    }

    /// Number of TCP connections accepted so far.
    var connections: Int {
        lock.withLock { connectionCount }
    }

    /// Start listening and return the bound port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = KeepAliveResumeOnce()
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
        let index = lock.withLock {
            connectionCount += 1
            return connectionCount - 1
        }
        connection.start(queue: queue)
        read(on: connection, index: index, buffered: Data())
    }

    /// Read until one complete request is buffered, handle it, and keep
    /// reading on the same connection when it stays open.
    private func read(on connection: NWConnection, index: Int, buffered: Data) {
        if let (request, rest) = Self.parse(buffered, connection: index) {
            handle(request, on: connection, index: index, rest: rest)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            var data = buffered
            if let content {
                data.append(content)
            }
            if Self.parse(data, connection: index) == nil, isComplete || error != nil {
                connection.cancel()
                return
            }
            self.read(on: connection, index: index, buffered: data)
        }
    }

    private func handle(_ request: ReceivedRequest, on connection: NWConnection, index: Int, rest: Data) {
        lock.withLock { stored.append(request) }
        switch action(request) {
        case .respond(let status, let body):
            var response = Data(
                "HTTP/1.1 \(status) Status\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\nKeep-Alive: timeout=30\r\n\r\n".utf8
            )
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { [weak self] _ in
                self?.read(on: connection, index: index, buffered: rest)
            })
        case .closeGracefully:
            connection.cancel()
        case .reset:
            connection.forceCancel()
        }
    }

    /// Split one complete request off the front of ``data``, or return
    /// `nil` while the headers or the ``Content-Length`` body are still
    /// incomplete.
    private static func parse(_ data: Data, connection: Int) -> (ReceivedRequest, Data)? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        let length = lines.dropFirst().compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" else {
                return nil
            }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first ?? 0
        let bodyStart = headerEnd.upperBound
        guard data.distance(from: bodyStart, to: data.endIndex) >= length else { return nil }
        let bodyEnd = data.index(bodyStart, offsetBy: length)
        let request = ReceivedRequest(
            connection: connection,
            method: requestLine.first.map(String.init) ?? "",
            path: requestLine.dropFirst().first.map(String.init) ?? "",
            body: Data(data[bodyStart..<bodyEnd])
        )
        return (request, Data(data[bodyEnd..<data.endIndex]))
    }
}

/// Lets exactly one caller resume a continuation.
private final class KeepAliveResumeOnce: @unchecked Sendable {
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
