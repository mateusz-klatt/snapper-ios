import XCTest
@testable import Snapper

/// ``APIClient/createOrder(wire:)``: the persisted create body goes out
/// byte-identical on the first send AND on the 401 replay, under the
/// same session pin and CSRF handling as every other call, and every way
/// the call can end leaves the persisted record as the classifier
/// decides (snapper-ios #258).
@MainActor
final class APIClientOrderWireTests: XCTestCase {

    /// XCTest makes one instance per test, so each test gets its own
    /// session, cookie jar, store directory and recorder.
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }()
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("APIClientOrderWireTests-\(UUID().uuidString)", isDirectory: true)
    private let recorder = WireRequestRecorder()

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        try? FileManager.default.removeItem(at: root)
        session.invalidateAndCancel()
        super.tearDown()
    }

    func testFirstSendCarriesTheExactWireWithJSONAndCSRFHeaders() async throws {
        let auth = FakeAuthService()
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { PendingOrderFixture.backendURL })
        let url = try XCTUnwrap(URL(string: "\(PendingOrderFixture.backendURL)\(AppConfig.Endpoints.orders)"))
        session.configuration.httpCookieStorage?.setCookie(try XCTUnwrap(HTTPCookie(properties: [
            .name: AppConfig.CookieName.csrfToken,
            .value: "csrf-258",
            .domain: try XCTUnwrap(url.host()),
            .path: "/"
        ])))
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let wire = PendingOrderFixture.wire()

        let attempt = await client.createOrder(wire: wire)

        XCTAssertEqual(recorder.bodies, [wire], "The body must be the stored bytes, not a re-encoding.")
        XCTAssertEqual(recorder.methods, ["POST"])
        XCTAssertEqual(recorder.paths, [url.path()])
        XCTAssertEqual(recorder.headers(AppConfig.HTTPHeader.contentType), [AppConfig.ContentType.json])
        XCTAssertEqual(recorder.headers(AppConfig.HTTPHeader.xCSRFToken), ["csrf-258"])
        guard case .created = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("Expected created, got \(attempt).")
        }
    }

    func testTheReplayAfterA401SendsTheSameBytes() async throws {
        let auth = FakeAuthService(nextToken: "fresh")
        let client = APIClient(session: session, authService: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return recorder.count == 1
                ? MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
                : Self.answer(201, PendingOrderFixture.createdBody)
        }
        let wire = PendingOrderFixture.wire()

        let attempt = await client.createOrder(wire: wire)

        XCTAssertEqual(recorder.bodies, [wire, wire], "First send and replay must be byte-identical.")
        let refreshPins = await auth.refreshPins
        XCTAssertEqual(refreshPins.count, 1)
        guard case .created = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("Expected created, got \(attempt).")
        }
    }

    func testAReplay401LogsOutKeepsTheRecordAndOnlyTheSameIdentityGetsItBack() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        let auth = FakeAuthService(nextToken: "fresh")
        let client = APIClient(session: session, authService: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Token still bad")
        }

        let attempt = await client.createOrder(wire: try XCTUnwrap(record.verifiedWire))
        let outcome = CreateOrderClassifier.classifyCreate(attempt, isRetry: false)

        guard case .failure(.sessionExpired) = attempt, case .unknown = outcome else {
            return XCTFail("A final 401 must be unknown, got \(attempt).")
        }
        XCTAssertEqual(recorder.bodies, [record.wire, record.wire])
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 1)

        let relogin = try await store.load(PendingOrderFixture.namespace)
        let otherUser = try await store.load(XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002")))
        let otherBackend = try await store.load(XCTUnwrap(PendingOrderNamespace(baseURL: "https://other.example/api", identity: PendingOrderFixture.identity)))
        XCTAssertEqual(relogin, .record(record), "Logout must not touch the store; the same identity gets the record back.")
        XCTAssertEqual(otherUser, .empty)
        XCTAssertEqual(otherBackend, .empty)
    }

    func testAPinSupersededBeforeTheReplayIsUnknownAndSendsNothingMore() async throws {
        let auth = FakeAuthService(nextToken: "fresh")
        await auth.setRefreshBarrier { await auth.setSessionIsCurrent(false) }
        let client = APIClient(session: session, authService: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
        }

        let attempt = await client.createOrder(wire: PendingOrderFixture.wire())

        guard case .failure(.superseded) = attempt, case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("A superseded replay must be unknown, got \(attempt).")
        }
        XCTAssertEqual(recorder.count, 1, "No replay may go out for a superseded session.")
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
    }

    func testRefreshOutcomesThatEndTheCallAreUnknown() async {
        let cases: [(WsTokenRefresh, CreateTransportFailure)] = [
            (.superseded, .superseded),
            (.redirectRefused, .redirectRefused),
            (.failed, .sessionExpired),
        ]
        for (refresh, expected) in cases {
            let auth = FakeAuthService()
            await auth.setNextOutcome(refresh)
            let client = APIClient(session: session, authService: auth)
            MockURLProtocol.requestHandler = { _ in
                MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
            }

            let attempt = await client.createOrder(wire: PendingOrderFixture.wire())

            guard case .failure(let failure) = attempt else {
                XCTFail("Expected a failure for \(refresh), got \(attempt).")
                continue
            }
            XCTAssertEqual(failure, expected)
            guard case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
                XCTFail("\(refresh) must classify as unknown.")
                continue
            }
        }
    }

    func testANetworkFailureIsUnknown() async {
        let client = APIClient(session: session, authService: FakeAuthService())
        MockURLProtocol.requestHandler = { _ in throw URLError(.networkConnectionLost) }

        let attempt = await client.createOrder(wire: PendingOrderFixture.wire())

        guard case .failure(.network(let code)) = attempt else {
            return XCTFail("Expected a network failure, got \(attempt).")
        }
        XCTAssertEqual(code, URLError.networkConnectionLost.rawValue)
        guard case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("A network failure must be unknown.")
        }
    }

    func testAKeyReuse409ReachesTheClassifierWithItsBody() async {
        let client = APIClient(session: session, authService: FakeAuthService())
        MockURLProtocol.requestHandler = { _ in Self.answer(409, PendingOrderFixture.reusedKeyBody) }

        let attempt = await client.createOrder(wire: PendingOrderFixture.wire())

        guard case .response(409, let body) = attempt else {
            return XCTFail("Expected the 409 response, got \(attempt).")
        }
        XCTAssertEqual(body, PendingOrderFixture.reusedKeyBody)
        guard case .alreadySubmitted = CreateOrderClassifier.classifyCreate(attempt, isRetry: true) else {
            return XCTFail("A key-reuse 409 must be already submitted.")
        }
    }

    func testTheCommandOverloadStillEncodes() async throws {
        let client = APIClient(session: session, authService: FakeAuthService())
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let command = try decoder.decode(CreateOrderCommand.self, from: PendingOrderFixture.wire())

        _ = try await client.createOrder(command: command)

        let body = try XCTUnwrap(recorder.bodies.first)
        XCTAssertNotEqual(body, PendingOrderFixture.wire(), "The command path re-encodes; only the wire path is byte-exact.")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual((json["payload"] as? [String: Any])?["idempotency_key"] as? String, "key-1")
    }

    nonisolated private static func answer(_ status: Int, _ body: Data) -> (HTTPURLResponse, Data?) {
        let response = HTTPURLResponse(
            url: URL(string: MockURLProtocol.stubURL)!,
            statusCode: status,
            httpVersion: nil,
            headerFields: [AppConfig.HTTPHeader.contentType: AppConfig.ContentType.json]
        )!
        return (response, body)
    }
}

/// Thread-safe record of the requests ``MockURLProtocol`` saw, with
/// their bodies read from ``httpBodyStream``.
final class WireRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var storedBodies: [Data] = []

    func record(_ request: URLRequest) {
        let body = Self.body(of: request)
        lock.withLock {
            requests.append(request)
            storedBodies.append(body)
        }
    }

    var count: Int {
        lock.withLock { requests.count }
    }

    var bodies: [Data] {
        lock.withLock { storedBodies }
    }

    var methods: [String] {
        lock.withLock { requests.compactMap(\.httpMethod) }
    }

    var paths: [String] {
        lock.withLock { requests.compactMap { $0.url?.path() } }
    }

    func headers(_ name: String) -> [String] {
        lock.withLock { requests.compactMap { $0.value(forHTTPHeaderField: name) } }
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
