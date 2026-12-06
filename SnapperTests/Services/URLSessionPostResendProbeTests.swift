import XCTest
@testable import Snapper

/// Probe: does URLSession transparently resend a POST whose connection
/// died before any response byte arrived?
///
/// The order create path maps a first-attempt 403 or caps refusal to a
/// definitive rejection only if the client cannot have sent the same
/// body twice behind the app's back (snapper-ios #258, plan section
/// 6.1). These tests run a real loopback socket, count the POSTs the
/// server received, and pin the observed behaviour so an OS change that
/// starts (or stops) resending is caught.
///
/// Scenario A: a fresh connection; the server reads the whole POST and
/// closes without answering. Scenario B: a GET answered with keep-alive,
/// then a POST on the SAME connection that the server reads and drops.
/// Each scenario runs with a graceful close (FIN) and an abort (RST).
final class URLSessionPostResendProbeTests: XCTestCase {

    private static let body = Data(#"{"payload":{"idempotency_key":"probe-258"}}"#.utf8)

    func testFreshConnectionDroppedAfterPostWithFin() async throws {
        let outcome = try await runFreshConnectionScenario(drop: .closeGracefully)
        assertSentOnce(outcome)
    }

    func testFreshConnectionDroppedAfterPostWithReset() async throws {
        let outcome = try await runFreshConnectionScenario(drop: .reset)
        assertSentOnce(outcome)
    }

    func testReusedConnectionDroppedAfterPostWithFin() async throws {
        let outcome = try await runReusedConnectionScenario(drop: .closeGracefully)
        assertSentOnce(outcome)
    }

    func testReusedConnectionDroppedAfterPostWithReset() async throws {
        let outcome = try await runReusedConnectionScenario(drop: .reset)
        assertSentOnce(outcome)
    }

    /// Observed on iOS 26.5 (simulator, 2026-12-06) in all four runs: the
    /// server received exactly ONE POST on ONE connection, and the
    /// caller got ``URLError(.networkConnectionLost)``. URLSession did
    /// not resend the POST, so a first-attempt 403 or caps refusal is a
    /// definitive answer to the only copy sent (see ``classifyCreate``).
    /// If this starts failing with two POSTs, that rule must change.
    private func assertSentOnce(_ outcome: Outcome, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(outcome.posts, 1, "URLSession resent a POST behind the app's back.", file: file, line: line)
        XCTAssertEqual(outcome.connections, 1, "A second connection means a transparent retry.", file: file, line: line)
        XCTAssertEqual(
            outcome.errorCode,
            URLError.networkConnectionLost.rawValue,
            "A dropped POST must fail with networkConnectionLost (-1005).",
            file: file,
            line: line
        )
    }

    private struct Outcome {
        let posts: Int
        let connections: Int
        /// The ``URLError`` code the call failed with; `nil` when it
        /// succeeded or failed with another error type.
        let errorCode: Int?
    }

    private func runFreshConnectionScenario(
        drop: KeepAliveLoopbackHTTPServer.Action
    ) async throws -> Outcome {
        let server = try KeepAliveLoopbackHTTPServer { request in
            request.method == "POST" ? drop : .respond(status: 200, body: Data("{}".utf8))
        }
        let port = try await server.start()
        defer { server.stop() }
        let session = Self.makeSession()
        defer { session.invalidateAndCancel() }

        let errorCode = await Self.post(session: session, port: port)

        return Self.outcome(server: server, errorCode: errorCode)
    }

    private func runReusedConnectionScenario(
        drop: KeepAliveLoopbackHTTPServer.Action
    ) async throws -> Outcome {
        let server = try KeepAliveLoopbackHTTPServer { request in
            request.method == "POST" ? drop : .respond(status: 200, body: Data("{}".utf8))
        }
        let port = try await server.start()
        defer { server.stop() }
        let session = Self.makeSession()
        defer { session.invalidateAndCancel() }

        var get = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/health")))
        get.httpMethod = "GET"
        let (_, response) = try await session.sameOriginData(for: get)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let errorCode = await Self.post(session: session, port: port)

        let outcome = Self.outcome(server: server, errorCode: errorCode)
        XCTAssertEqual(
            server.requests.first { $0.method == "POST" }?.connection,
            server.requests.first { $0.method == "GET" }?.connection,
            "The first POST must ride the GET's keep-alive connection, or the probe proves nothing."
        )
        return outcome
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: configuration)
    }

    /// Send the probe POST and report the ``URLError`` code it failed
    /// with.
    private static func post(session: URLSession, port: UInt16) async -> Int? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/orders")!)
        request.httpMethod = "POST"
        request.setValue(AppConfig.ContentType.json, forHTTPHeaderField: AppConfig.HTTPHeader.contentType)
        request.httpBody = body
        do {
            _ = try await session.sameOriginData(for: request)
            return nil
        } catch let error as URLError {
            return error.errorCode
        } catch {
            return nil
        }
    }

    private static func outcome(server: KeepAliveLoopbackHTTPServer, errorCode: Int?) -> Outcome {
        Outcome(
            posts: server.requests.filter { $0.method == "POST" }.count,
            connections: server.connections,
            errorCode: errorCode
        )
    }
}
