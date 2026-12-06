import XCTest
@testable import Snapper

/// ``APIClient/createOrder(_:pin:)``: a durably persisted create goes out
/// only under the session it was reserved for, to the normalized backend
/// its slot is keyed on, with that session's cookies, byte-identical on
/// the first send AND on the 401 replay, and never through a redirect
/// (snapper-ios #258).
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

    private static let pin = SessionPin(epoch: 7, generation: 3, baseURL: PendingOrderFixture.backendURL)

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        try? FileManager.default.removeItem(at: root)
        session.invalidateAndCancel()
        super.tearDown()
    }

    func testFirstSendIsBoundToThePinnedSessionAndCarriesTheExactWire() async throws {
        let auth = await Self.auth()
        let client = makeClient(auth: auth)
        try setCookie(AppConfig.CookieName.csrfToken, "csrf-258")
        try setCookie("access_token", "alice-session")
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.bodies, [PendingOrderFixture.wire()], "The body must be the stored bytes, not a re-encoding.")
        XCTAssertEqual(recorder.methods, ["POST"])
        XCTAssertEqual(recorder.urls, ["https://backend.example/api\(AppConfig.Endpoints.orders)"])
        XCTAssertEqual(recorder.headers(AppConfig.HTTPHeader.contentType), [AppConfig.ContentType.json])
        XCTAssertEqual(recorder.headers(AppConfig.HTTPHeader.xCSRFToken), ["csrf-258"])
        let cookie = try XCTUnwrap(recorder.headers("Cookie").first)
        XCTAssertTrue(cookie.contains("access_token=alice-session"), "The Cookie header is captured with the pin.")
        XCTAssertEqual(recorder.handlesCookies, [false], "URLSession must not re-read the jar at send time.")
        guard case .created = CreateOrderClassifier.classifyCreate(attempt, isRetry: create.isRetry) else {
            return XCTFail("Expected created, got \(attempt).")
        }
    }

    func testDispatchUsesTheSameNormalizedURLAsTheSlot() async throws {
        let spelled = "HTTPS://Backend.Example:443/%61pi/"
        let auth = FakeAuthService()
        let pin = SessionPin(epoch: 1, generation: 1, baseURL: spelled)
        await auth.setCurrentPin(pin)
        await auth.setCurrentIdentity(PendingOrderFixture.identity)
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { spelled })
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let namespace = try XCTUnwrap(PendingOrderNamespace(baseURL: spelled, identity: PendingOrderFixture.identity))
        let reserved = try await PendingOrderStore(root: root).reserveIfEmpty(PendingOrderFixture.record(namespace: namespace))
        let create = try XCTUnwrap(reserved)

        _ = await client.createOrder(create, pin: pin)

        XCTAssertEqual(namespace, PendingOrderFixture.namespace)
        XCTAssertEqual(recorder.urls, ["\(namespace.backend)\(AppConfig.Endpoints.orders)"])
    }

    func testAStalePinSendsNothing() async throws {
        let auth = await Self.auth()
        await auth.setSessionIsCurrent(false)
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.count, 0, "An account switch after the reserve must not carry the order out.")
        guard case .failure(.notSent) = attempt, case .notSent = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("Expected notSent, got \(attempt).")
        }
        guard case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: true) else {
            return XCTFail("A retry that sent nothing leaves the earlier attempt unknown.")
        }
    }

    func testAPinForAnotherBackendSendsNothing() async throws {
        let auth = FakeAuthService()
        let otherPin = SessionPin(epoch: 7, generation: 3, baseURL: "https://backend.example/other")
        await auth.setCurrentPin(otherPin)
        await auth.setCurrentIdentity(PendingOrderFixture.identity)
        let client = APIClient(session: session, authService: auth, apiBaseURLProvider: { "https://backend.example/other" })
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: otherPin)

        XCTAssertEqual(recorder.count, 0, "A record must never go to a backend other than its namespace's.")
        guard case .failure(.notSent) = attempt else {
            return XCTFail("Expected notSent, got \(attempt).")
        }
    }

    /// A re-login as another user on the same backend yields a current
    /// pin; it must still not carry the first user's order.
    func testACurrentPinOfAnotherUserSendsNothing() async throws {
        let auth = await Self.auth()
        await auth.setCurrentIdentity("user-0002")
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.count, 0)
        guard case .failure(.notSent) = attempt else {
            return XCTFail("Expected notSent, got \(attempt).")
        }
        let identities = await auth.createContextIdentities
        XCTAssertEqual(identities, [PendingOrderFixture.identity])
    }

    func testAUserChangeBeforeTheReplaySendsNoReplay() async throws {
        let auth = await Self.auth(nextToken: "fresh")
        await auth.setRefreshBarrier { await auth.setCurrentIdentity("user-0002") }
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.count, 1, "The replay is checked against the user too.")
        guard case .failure(.superseded) = attempt, case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("Expected an unknown superseded replay, got \(attempt).")
        }
    }

    /// The session's scope changed after review (here the active
    /// wallet): the first send is never built.
    func testAChangedScopeSendsNothingOnTheFirstSend() async throws {
        let auth = await Self.auth()
        await auth.setHeldScope(Self.otherScope)
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(201, PendingOrderFixture.createdBody)
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.count, 0)
        guard case .failure(.notSent) = attempt else {
            return XCTFail("Expected notSent, got \(attempt).")
        }
    }

    /// A coalesced refresh that changed the scope (a wallet switch, a new
    /// desk or permissions) keeps the pin: the replay is still refused
    /// and the attempt is unknown, never re-sent under the new scope.
    func testAScopeChangeBeforeTheReplaySendsNoReplay() async throws {
        let auth = await Self.auth(nextToken: "fresh")
        await auth.setHeldScope(PendingOrderFixture.scope)
        await auth.setRefreshBarrier { await auth.setHeldScope(Self.otherScope) }
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
        }
        let create = try await reserve()
        XCTAssertEqual(create.scope.wallet, "wallet-1")

        let attempt = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.count, 1, "The replay is checked against the scope too.")
        guard case .failure(.superseded) = attempt, case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("Expected an unknown superseded replay, got \(attempt).")
        }
    }

    nonisolated private static let otherScope = PendingOrderRecord.Scope(
        username: "alice", delegate: nil, desk: "desk-1", wallet: "wallet-2",
        walletLabel: "Other", permissions: ["create:orders", "read:orders"]
    )

    /// One token, one attempt: a second use sends nothing, even after
    /// the first use was refused before sending. A new attempt needs a
    /// rearm.
    func testReusingATokenSendsNothing() async throws {
        let auth = await Self.auth()
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return Self.answer(503, Data())
        }
        let store = PendingOrderStore(root: root)
        let reserved = try await store.reserveIfEmpty(PendingOrderFixture.record())
        let create = try XCTUnwrap(reserved)

        let first = await client.createOrder(create, pin: Self.pin)
        let reused = await client.createOrder(create, pin: Self.pin)

        XCTAssertEqual(recorder.count, 1, "A spent token must not send again.")
        guard case .response(503, _) = first, case .failure(.notSent) = reused else {
            return XCTFail("Expected one 503 and one refused reuse, got \(first) and \(reused).")
        }

        await auth.setSessionIsCurrent(false)
        let rearmed = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        let refusedToken = try XCTUnwrap(rearmed)
        let refused = await client.createOrder(refusedToken, pin: Self.pin)
        await auth.setSessionIsCurrent(true)
        let afterRefusal = await client.createOrder(refusedToken, pin: Self.pin)

        XCTAssertEqual(recorder.count, 1)
        guard case .failure(.notSent) = refused, case .failure(.notSent) = afterRefusal else {
            return XCTFail("A token spent on a refused attempt stays spent.")
        }

        let next = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        let nextToken = try XCTUnwrap(next)
        _ = await client.createOrder(nextToken, pin: Self.pin)
        XCTAssertEqual(recorder.count, 2, "A rearmed token sends.")
        XCTAssertTrue(nextToken.isRetry)
    }

    func testTheReplayAfterA401SendsTheSameBytesUnderTheSameBinding() async throws {
        let auth = await Self.auth(nextToken: "fresh")
        let client = makeClient(auth: auth)
        try setCookie("access_token", "alice-session")
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return recorder.count == 1
                ? MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
                : Self.answer(201, PendingOrderFixture.createdBody)
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        let wire = PendingOrderFixture.wire()
        XCTAssertEqual(recorder.bodies, [wire, wire], "First send and replay must be byte-identical.")
        XCTAssertEqual(recorder.urls.count, 2)
        XCTAssertEqual(Set(recorder.urls).count, 1, "The replay goes to the same normalized URL.")
        XCTAssertEqual(recorder.handlesCookies, [false, false])
        let refreshPins = await auth.refreshPins
        XCTAssertEqual(refreshPins, [Self.pin])
        let identities = await auth.createContextIdentities
        XCTAssertEqual(identities, [PendingOrderFixture.identity, PendingOrderFixture.identity], "Both sends check the user.")
        guard case .created = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("Expected created, got \(attempt).")
        }
    }

    func testAReplay401LogsOutKeepsTheRecordAndOnlyTheSameIdentityGetsItBack() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()
        let reserved = try await store.reserveIfEmpty(record)
        let create = try XCTUnwrap(reserved)
        let auth = await Self.auth(nextToken: "fresh")
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Token still bad")
        }

        let attempt = await client.createOrder(create, pin: Self.pin)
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
        let auth = await Self.auth(nextToken: "fresh")
        await auth.setRefreshBarrier { await auth.setSessionIsCurrent(false) }
        let client = makeClient(auth: auth)
        let recorder = recorder
        MockURLProtocol.requestHandler = { request in
            recorder.record(request)
            return MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
        }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        guard case .failure(.superseded) = attempt, case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("A superseded replay must be unknown, got \(attempt).")
        }
        XCTAssertEqual(recorder.count, 1, "No replay may go out for a superseded session.")
        let logoutCalls = await auth.logoutCalls
        XCTAssertEqual(logoutCalls, 0)
    }

    func testRefreshOutcomesThatEndTheCallAreUnknown() async throws {
        let cases: [(WsTokenRefresh, CreateTransportFailure)] = [
            (.superseded, .superseded),
            (.redirectRefused, .redirectRefused),
            (.rejected, .sessionExpired),
            (.unavailable, .network(code: URLError.networkConnectionLost.rawValue)),
        ]
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
        for (refresh, expected) in cases {
            let rearmed = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
            let create = try XCTUnwrap(rearmed, "Each attempt needs its own token.")
            let auth = await Self.auth()
            await auth.setNextOutcome(refresh)
            let client = makeClient(auth: auth)
            MockURLProtocol.requestHandler = { _ in
                MockURLProtocol.errorResponse(statusCode: 401, message: "Token expired")
            }

            let attempt = await client.createOrder(create, pin: Self.pin)

            guard case .failure(let failure) = attempt else {
                XCTFail("Expected a failure for \(refresh), got \(attempt).")
                continue
            }
            XCTAssertEqual(failure, expected)
            guard case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: create.isRetry) else {
                XCTFail("\(refresh) must classify as unknown.")
                continue
            }
        }
    }

    func testANetworkFailureIsUnknown() async throws {
        let client = makeClient(auth: await Self.auth())
        MockURLProtocol.requestHandler = { _ in throw URLError(.networkConnectionLost) }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

        guard case .failure(.network(let code)) = attempt else {
            return XCTFail("Expected a network failure, got \(attempt).")
        }
        XCTAssertEqual(code, URLError.networkConnectionLost.rawValue)
        guard case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("A network failure must be unknown.")
        }
    }

    func testAKeyReuse409ReachesTheClassifierWithItsBody() async throws {
        let client = makeClient(auth: await Self.auth())
        MockURLProtocol.requestHandler = { _ in Self.answer(409, PendingOrderFixture.reusedKeyBody) }
        let create = try await reserve()

        let attempt = await client.createOrder(create, pin: Self.pin)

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
        XCTAssertNotEqual(body, PendingOrderFixture.wire(), "The command path re-encodes; only the persisted path is byte-exact.")
        XCTAssertEqual(recorder.handlesCookies, [true], "The command path keeps URLSession's cookie handling.")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual((json["payload"] as? [String: Any])?["idempotency_key"] as? String, "key-1")
    }

    /// A real socket, because a ``URLProtocol`` stub bypasses
    /// URLSession's redirect machinery: a same-origin 307 to another path
    /// (another backend on the same host) must not be followed, and the
    /// refusal is unknown.
    func testASameOriginRedirectIsNotFollowedAndIsUnknown() async throws {
        let server = try LoopbackHTTPServer { port, _ in
            ("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(port)/team-b\(AppConfig.Endpoints.orders)\r\n", Data())
        }
        let port = try await server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(port)/team-a"
        let pin = SessionPin(epoch: 1, generation: 1, baseURL: base)
        let auth = FakeAuthService()
        await auth.setCurrentPin(pin)
        await auth.setCurrentIdentity(PendingOrderFixture.identity)
        let realSession = URLSession(configuration: .ephemeral)
        defer { realSession.invalidateAndCancel() }
        let client = APIClient(session: realSession, authService: auth, apiBaseURLProvider: { base })
        let namespace = try XCTUnwrap(PendingOrderNamespace(baseURL: base, identity: PendingOrderFixture.identity))
        let reserved = try await PendingOrderStore(root: root).reserveIfEmpty(PendingOrderFixture.record(namespace: namespace))
        let create = try XCTUnwrap(reserved)

        let attempt = await client.createOrder(create, pin: pin)

        XCTAssertEqual(server.requestCount, 1, "The redirect must not carry the body to /team-b.")
        XCTAssertTrue(server.requests.first?.hasPrefix("POST /team-a") == true)
        guard case .failure(.redirectRefused) = attempt, case .unknown = CreateOrderClassifier.classifyCreate(attempt, isRetry: false) else {
            return XCTFail("A refused redirect must be unknown, got \(attempt).")
        }
    }

    private static func auth(nextToken: String? = nil) async -> FakeAuthService {
        let auth = FakeAuthService(nextToken: nextToken)
        await auth.setCurrentPin(pin)
        await auth.setCurrentIdentity(PendingOrderFixture.identity)
        return auth
    }

    private func makeClient(auth: FakeAuthService) -> APIClient {
        APIClient(session: session, authService: auth, apiBaseURLProvider: { PendingOrderFixture.backendURL })
    }

    private func reserve() async throws -> DurableCreate {
        let reserved = try await PendingOrderStore(root: root).reserveIfEmpty(PendingOrderFixture.record())
        return try XCTUnwrap(reserved)
    }

    private func setCookie(_ name: String, _ value: String) throws {
        session.configuration.httpCookieStorage?.setCookie(try XCTUnwrap(HTTPCookie(properties: [
            .name: name,
            .value: value,
            .domain: "backend.example",
            .path: "/",
        ])))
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

    var urls: [String] {
        lock.withLock { requests.compactMap { $0.url?.absoluteString } }
    }

    var handlesCookies: [Bool] {
        lock.withLock { requests.map(\.httpShouldHandleCookies) }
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
