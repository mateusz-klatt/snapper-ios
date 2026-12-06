import XCTest
@testable import Snapper

/// ``CreateOrderClassifier/classifyCreate(_:isRetry:)`` table: every attempt
/// shape on a first attempt and on a retry (snapper-ios #258, plan
/// section 3.5). Only 2xx and a key-reuse 409 resolve a retry; a first
/// attempt is definitively rejected only by a 4xx that cannot hide an
/// earlier send.
final class CreateOrderClassifierTests: XCTestCase {

    private enum Kind: Equatable {
        case created
        case alreadySubmitted
        case rejected
        case notSent
        case unknown
    }

    private struct Row {
        let name: String
        let attempt: CreateAttempt
        let first: Kind
        let retry: Kind
    }

    private static func response(_ status: Int, _ body: String = "") -> CreateAttempt {
        .response(statusCode: status, body: Data(body.utf8))
    }

    private static let rows: [Row] = [
        Row(name: "201 plan", attempt: .response(statusCode: 201, body: PendingOrderFixture.createdBody), first: .created, retry: .created),
        Row(name: "200 plan", attempt: .response(statusCode: 200, body: PendingOrderFixture.createdBody), first: .created, retry: .created),
        Row(name: "2xx undecodable", attempt: response(201, "{}"), first: .unknown, retry: .unknown),
        Row(name: "409 bare", attempt: response(409), first: .alreadySubmitted, retry: .alreadySubmitted),
        Row(name: "409 string detail", attempt: response(409, #"{"detail":"Conflict"}"#), first: .alreadySubmitted, retry: .alreadySubmitted),
        Row(name: "409 reused", attempt: .response(statusCode: 409, body: PendingOrderFixture.reusedKeyBody), first: .alreadySubmitted, retry: .alreadySubmitted),
        Row(name: "409 object without code", attempt: response(409, #"{"detail":{"message":"x"}}"#), first: .alreadySubmitted, retry: .alreadySubmitted),
        Row(name: "409 other code", attempt: response(409, #"{"detail":{"error_code":"plan_conflict","message":"x"}}"#), first: .rejected, retry: .unknown),
        Row(name: "400", attempt: response(400, #"{"detail":"Bad"}"#), first: .rejected, retry: .unknown),
        Row(name: "403", attempt: response(403, #"{"detail":"CSRF"}"#), first: .rejected, retry: .unknown),
        Row(name: "404", attempt: response(404), first: .rejected, retry: .unknown),
        Row(name: "422 caps", attempt: response(422, #"{"detail":{"error_code":"caps_exceeded","message":"Over cap"}}"#), first: .rejected, retry: .unknown),
        Row(name: "429", attempt: response(429), first: .rejected, retry: .unknown),
        Row(name: "401", attempt: response(401), first: .unknown, retry: .unknown),
        Row(name: "408", attempt: response(408), first: .unknown, retry: .unknown),
        Row(name: "425", attempt: response(425), first: .unknown, retry: .unknown),
        Row(name: "500", attempt: response(500), first: .unknown, retry: .unknown),
        Row(name: "503", attempt: response(503), first: .unknown, retry: .unknown),
        Row(name: "304", attempt: response(304), first: .unknown, retry: .unknown),
        Row(name: "final 401", attempt: .failure(.sessionExpired), first: .unknown, retry: .unknown),
        Row(name: "URLError", attempt: .failure(.network(code: URLError.networkConnectionLost.rawValue)), first: .unknown, retry: .unknown),
        Row(name: "decode / invalid response", attempt: .failure(.invalidResponse), first: .unknown, retry: .unknown),
        Row(name: "CancellationError", attempt: .failure(.superseded), first: .unknown, retry: .unknown),
        Row(name: "RedirectRefused", attempt: .failure(.redirectRefused), first: .unknown, retry: .unknown),
        Row(name: "other error", attempt: .failure(.other), first: .unknown, retry: .unknown),
        Row(name: "never sent", attempt: .failure(.notSent), first: .notSent, retry: .unknown),
        Row(name: "409 other code, malformed message", attempt: response(409, #"{"detail":{"error_code":"plan_conflict","message":42}}"#), first: .rejected, retry: .unknown),
        Row(name: "409 non-string code", attempt: response(409, #"{"detail":{"error_code":42,"message":"x"}}"#), first: .unknown, retry: .unknown),
        Row(name: "409 object code", attempt: response(409, #"{"detail":{"error_code":{"x":1}}}"#), first: .unknown, retry: .unknown),
        Row(name: "409 null code", attempt: response(409, #"{"detail":{"error_code":null,"message":"x"}}"#), first: .unknown, retry: .unknown),
        Row(name: "409 empty-string code", attempt: response(409, #"{"detail":{"error_code":"","message":"x"}}"#), first: .unknown, retry: .unknown),
        Row(name: "409 array code", attempt: response(409, #"{"detail":{"error_code":["x"]}}"#), first: .unknown, retry: .unknown),
        Row(name: "409 undecodable body", attempt: response(409, "not json"), first: .alreadySubmitted, retry: .alreadySubmitted),
        Row(name: "409 reused, malformed message", attempt: response(409, #"{"detail":{"error_code":"idempotency_key_reused","message":[1]}}"#), first: .alreadySubmitted, retry: .alreadySubmitted),
    ]

    func testClassificationTable() {
        for row in Self.rows {
            XCTAssertEqual(Self.kind(CreateOrderClassifier.classifyCreate(row.attempt, isRetry: false)), row.first, "first attempt: \(row.name)")
            XCTAssertEqual(Self.kind(CreateOrderClassifier.classifyCreate(row.attempt, isRetry: true)), row.retry, "retry: \(row.name)")
        }
    }

    func testCreatedCarriesThePlan() {
        let outcome = CreateOrderClassifier.classifyCreate(.response(statusCode: 201, body: PendingOrderFixture.createdBody), isRetry: false)

        guard case .created(let plan) = outcome else {
            return XCTFail("Expected created, got \(outcome).")
        }
        XCTAssertEqual(plan.payload.publicId, "plan-258")
    }

    func testRejectionCarriesStatusAndDetail() {
        let outcome = CreateOrderClassifier.classifyCreate(
            Self.response(422, #"{"detail":{"error_code":"caps_exceeded","message":"Over cap"}}"#),
            isRetry: false
        )

        guard case .rejected(let status, let detail) = outcome else {
            return XCTFail("Expected rejected, got \(outcome).")
        }
        XCTAssertEqual(status, 422)
        XCTAssertEqual(detail, OrderErrorDetail(code: .value("caps_exceeded"), message: "Over cap"))
    }

    func testOrderErrorDetailDecodesBothShapes() {
        XCTAssertEqual(
            OrderErrorDetail.decode(PendingOrderFixture.reusedKeyBody),
            OrderErrorDetail(code: .value("idempotency_key_reused"), message: "Idempotency key already used")
        )
        XCTAssertEqual(OrderErrorDetail.decode(Data(#"{"detail":"Plain"}"#.utf8)), OrderErrorDetail(code: .absent, message: "Plain"))
        XCTAssertNil(OrderErrorDetail.decode(Data(#"{"detail":42}"#.utf8)))
        XCTAssertEqual(
            OrderErrorDetail.decode(Data(#"{"detail":{"error_code":"plan_conflict","message":42}}"#.utf8)),
            OrderErrorDetail(code: .value("plan_conflict"), message: nil),
            "A malformed message must not hide the code."
        )
        XCTAssertEqual(
            OrderErrorDetail.decode(Data(#"{"detail":{"error_code":42}}"#.utf8)),
            OrderErrorDetail(code: .unreadable, message: nil)
        )
        XCTAssertEqual(
            OrderErrorDetail.decode(Data(#"{"detail":{"error_code":null,"message":"m"}}"#.utf8)),
            OrderErrorDetail(code: .unreadable, message: "m")
        )
        XCTAssertNil(OrderErrorDetail.decode(Data("not json".utf8)))
        XCTAssertNil(OrderErrorDetail.decode(Data()))
    }

    func testErrorCodeKeepsAbsentValidAndUnreadableDistinct() {
        let cases: [(String, OrderErrorDetail.Code)] = [
            (#"{"detail":{"message":"m"}}"#, .absent),
            (#"{"detail":"Conflict"}"#, .absent),
            (#"{"detail":{"error_code":"idempotency_key_reused"}}"#, .value("idempotency_key_reused")),
            (#"{"detail":{"error_code":"plan_conflict"}}"#, .value("plan_conflict")),
            (#"{"detail":{"error_code":null}}"#, .unreadable),
            (#"{"detail":{"error_code":""}}"#, .unreadable),
            (#"{"detail":{"error_code":7}}"#, .unreadable),
            (#"{"detail":{"error_code":{}}}"#, .unreadable),
        ]
        for (body, expected) in cases {
            XCTAssertEqual(OrderErrorDetail.decode(Data(body.utf8))?.code, expected, body)
        }
        XCTAssertEqual(OrderErrorDetail(code: .value("x"), message: nil).errorCode, "x")
        XCTAssertNil(OrderErrorDetail(code: .unreadable, message: nil).errorCode)
        XCTAssertNil(OrderErrorDetail(code: .absent, message: nil).errorCode)
    }

    func testTransportFailureMapping() {
        XCTAssertEqual(CreateTransportFailure(APIError.invalidURL), .notSent)
        XCTAssertEqual(CreateTransportFailure(CreateNotSent()), .notSent)
        XCTAssertEqual(CreateTransportFailure(APIError.httpError(401)), .sessionExpired)
        XCTAssertEqual(CreateTransportFailure(APIError.httpError(500)), .other)
        XCTAssertEqual(CreateTransportFailure(CancellationError()), .superseded)
        XCTAssertEqual(CreateTransportFailure(RedirectRefused()), .redirectRefused)
        XCTAssertEqual(CreateTransportFailure(URLError(.timedOut)), .network(code: URLError.timedOut.rawValue))
        XCTAssertEqual(CreateTransportFailure(APIError.invalidResponse), .invalidResponse)
        XCTAssertEqual(CreateTransportFailure(APIError.serverError("x")), .other)
    }

    private static func kind(_ outcome: CreateOutcome) -> Kind {
        switch outcome {
        case .created: return .created
        case .alreadySubmitted: return .alreadySubmitted
        case .rejected: return .rejected
        case .notSent: return .notSent
        case .unknown: return .unknown
        }
    }
}
