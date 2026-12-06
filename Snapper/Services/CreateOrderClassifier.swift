import Foundation

/// What one ``APIClient/createOrder(wire:)`` call produced, before any
/// interpretation: the final HTTP status and body, or the reason no
/// final response was read.
enum CreateAttempt: Sendable {
    case response(statusCode: Int, body: Data)
    case failure(CreateTransportFailure)
}

/// Why a create call ended without a final response.
enum CreateTransportFailure: Sendable, Equatable {
    /// The request was never built (no valid URL), so nothing was sent.
    case notSent
    /// The 401 recovery ended the session: the replay got a 401 too, or
    /// the refresh failed. ``logoutIfCurrent`` has already run.
    case sessionExpired
    /// The session was superseded during the 401 recovery, or the
    /// replay's answer arrived for a session that is no longer current
    /// and was dropped (``CancellationError``).
    case superseded
    /// ``SameOriginRedirectPolicy`` refused the response.
    case redirectRefused
    /// URLSession failed with this ``URLError`` code.
    case network(code: Int)
    /// The response was not HTTP.
    case invalidResponse
    /// Any other error.
    case other

    init(_ error: Error) {
        switch error {
        case APIError.invalidURL:
            self = .notSent
        case APIError.httpError(401):
            self = .sessionExpired
        case is CancellationError:
            self = .superseded
        case is RedirectRefused:
            self = .redirectRefused
        case let urlError as URLError:
            self = .network(code: urlError.errorCode)
        case APIError.invalidResponse:
            self = .invalidResponse
        default:
            self = .other
        }
    }
}

/// The FastAPI ``detail`` of an order-route error. The idempotency
/// conflict sends an object,
/// ``{"detail": {"error_code": "idempotency_key_reused", "message": ...}}``,
/// that ``ErrorResponse`` cannot decode; other routes send a string,
/// which lands in ``message`` with no ``errorCode``.
struct OrderErrorDetail: Decodable, Equatable, Sendable {
    static let idempotencyKeyReused = "idempotency_key_reused"

    let errorCode: String?
    let message: String?

    init(errorCode: String?, message: String?) {
        self.errorCode = errorCode
        self.message = message
    }

    private enum CodingKeys: String, CodingKey {
        case errorCode = "error_code"
        case message
    }

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self.init(errorCode: nil, message: text)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            errorCode: try container.decodeIfPresent(String.self, forKey: .errorCode),
            message: try container.decodeIfPresent(String.self, forKey: .message)
        )
    }

    private struct Envelope: Decodable {
        let detail: OrderErrorDetail
    }

    /// The ``detail`` of ``body``, or `nil` when it has none in either
    /// shape.
    static func decode(_ body: Data) -> OrderErrorDetail? {
        try? JSONDecoder().decode(Envelope.self, from: body).detail
    }
}

/// How a create attempt left the order.
enum CreateOutcome: Sendable {
    /// The backend created the plan.
    case created(ExecutionPlanResponse)
    /// A 409 for the idempotency key: an earlier attempt with this key
    /// already created the order. Never shown as "Success".
    case alreadySubmitted
    /// Definitely not created by this key: a first-attempt refusal, or
    /// (with a nil status) a request that was never sent.
    case rejected(statusCode: Int?, detail: OrderErrorDetail?)
    /// The order may or may not exist. The record is kept.
    case unknown
}

/// Pure classification of create attempts (snapper-ios #258, plan
/// section 3.5).
enum CreateOrderClassifier {
    /// Classify ``attempt``. ``isRetry`` is true when an earlier attempt
    /// with the same key may have reached the backend.
    ///
    /// - 2xx with a decodable plan: created. A 2xx whose body does not
    ///   decode: unknown.
    /// - 409 whose ``error_code`` is absent or ``idempotency_key_reused``,
    ///   on any attempt: already submitted. A first-attempt 409 counts
    ///   too: the client may have sent the key before without knowing.
    /// - On a retry, anything else is unknown. ``caps_enforcer.guard``
    ///   runs before the insert, so a caps refusal or another 4xx on a
    ///   retry says nothing about the earlier attempt.
    /// - On a first attempt: 408, 425 and 5xx are unknown (before
    ///   snapper #526 a duplicate key surfaced as a 500); every other
    ///   4xx, including 403 and a caps refusal, is a definitive
    ///   rejection. Any other status (1xx, 3xx) is unknown.
    /// - A transport failure is unknown (a final 401 after the replay,
    ///   a superseded or dropped replay, a refused redirect, a
    ///   ``URLError``, a non-HTTP response), except a request that was
    ///   never built, which is rejected on a first attempt.
    ///
    /// Why a first-attempt 403 or caps refusal may be final: the request
    /// carries its body exactly once. ``URLSessionPostResendProbeTests``
    /// shows that URLSession does NOT transparently resend a POST whose
    /// connection dies after the server read it, on a fresh or a reused
    /// keep-alive connection (one POST received in every case, iOS
    /// 26.5), and the only automatic replay is the 401 replay, which the
    /// backend answers before any handler runs. Should that probe ever
    /// see two POSTs, these first-attempt refusals must become unknown
    /// (plan section 6.1).
    static func classifyCreate(_ attempt: CreateAttempt, isRetry: Bool) -> CreateOutcome {
        switch attempt {
        case .response(let statusCode, let body):
            return classifyResponse(statusCode: statusCode, body: body, isRetry: isRetry)
        case .failure(.notSent):
            return isRetry ? .unknown : .rejected(statusCode: nil, detail: nil)
        case .failure:
            return .unknown
        }
    }

    private static func classifyResponse(statusCode: Int, body: Data, isRetry: Bool) -> CreateOutcome {
        if (200...299).contains(statusCode) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let plan = try? decoder.decode(ExecutionPlanResponse.self, from: body) else {
                return .unknown
            }
            return .created(plan)
        }
        let detail = OrderErrorDetail.decode(body)
        if statusCode == 409, detail?.errorCode == nil || detail?.errorCode == OrderErrorDetail.idempotencyKeyReused {
            return .alreadySubmitted
        }
        guard !isRetry, (400...499).contains(statusCode), ![401, 408, 425].contains(statusCode) else {
            return .unknown
        }
        return .rejected(statusCode: statusCode, detail: detail)
    }
}
