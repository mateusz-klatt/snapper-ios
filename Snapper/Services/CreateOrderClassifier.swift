import Foundation

/// What one ``APIClient/createOrder(wire:)`` call produced, before any
/// interpretation: the final HTTP status and body, or the reason no
/// final response was read.
enum CreateAttempt: Sendable {
    case response(statusCode: Int, body: Data)
    case failure(CreateTransportFailure)
}

/// Thrown when a persisted create's expected session is no longer
/// current as its first send is built: nothing was sent.
struct CreateNotSent: Error {}

/// Why a create call ended without a final response.
enum CreateTransportFailure: Sendable, Equatable {
    /// Nothing was sent: the expected session is no longer current, its
    /// backend is not the record's, or no valid URL could be built.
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
        case APIError.invalidURL, is CreateNotSent:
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
///
/// ``error_code`` and ``message`` are decoded independently, so a
/// malformed ``message`` can never hide a valid code. ``error_code`` is
/// kept as one of three ``Code`` cases: absent, a readable value, or
/// unreadable (see ``CreateOrderClassifier/classifyCreate(_:isRetry:)``
/// for how each one classifies on a 409).
struct OrderErrorDetail: Decodable, Equatable, Sendable {
    static let idempotencyKeyReused = "idempotency_key_reused"

    /// What the ``error_code`` member held, kept as three distinct cases.
    enum Code: Equatable, Sendable {
        /// No ``error_code`` member at all, or a string-valued
        /// ``detail``: a bare conflict.
        case absent
        /// A non-empty string code.
        case value(String)
        /// A member that was sent but cannot be read: JSON ``null``, an
        /// empty string, a number, an object or an array.
        case unreadable
    }

    let code: Code
    let message: String?

    init(code: Code, message: String?) {
        self.code = code
        self.message = message
    }

    /// The code when it is a readable string, else `nil`.
    var errorCode: String? {
        guard case .value(let value) = code else { return nil }
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case errorCode = "error_code"
        case message
    }

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self.init(code: .absent, message: text)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            code: Self.code(in: container),
            message: try? container.decodeIfPresent(String.self, forKey: .message)
        )
    }

    private static func code(in container: KeyedDecodingContainer<CodingKeys>) -> Code {
        guard container.contains(.errorCode) else { return .absent }
        guard let text = try? container.decode(String.self, forKey: .errorCode), !text.isEmpty else {
            return .unreadable
        }
        return .value(text)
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
    /// Definitely not created: a first-attempt refusal.
    case rejected(statusCode: Int, detail: OrderErrorDetail?)
    /// A first attempt that sent nothing: the expected session or
    /// backend was gone, or no URL could be built. The record stays as
    /// it was, unsent, for the caller to park; it is not deleted,
    /// because the user who reviewed it may not be the one signed in.
    case notSent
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
    /// - 409, by its ``error_code`` (``OrderErrorDetail/Code``):
    ///   - absent (no member, a string ``detail``, or no decodable
    ///     detail at all): already submitted, on any attempt. This is the
    ///     plan's "``error_code`` nil" and Android's bare 409. A
    ///     first-attempt 409 counts too: the client may have sent the key
    ///     before without knowing.
    ///   - ``idempotency_key_reused``: already submitted, on any attempt.
    ///   - unreadable, which includes an explicit JSON ``null`` and an
    ///     empty string as well as a number, object or array: unknown on
    ///     any attempt. A member that was sent but says nothing readable
    ///     is not the plan's absent code, and reading it as "already
    ///     submitted" would offer no Retry for an order that may not
    ///     exist, while unknown keeps the key and lets a retry ask again.
    ///   - any other value: rejected on a first attempt, unknown on a
    ///     retry.
    /// - On a retry, anything else is unknown. ``caps_enforcer.guard``
    ///   runs before the insert, so a caps refusal or another 4xx on a
    ///   retry says nothing about the earlier attempt.
    /// - On a first attempt: 408, 425 and 5xx are unknown (before
    ///   snapper #526 a duplicate key surfaced as a 500); every other
    ///   4xx, including 403 and a caps refusal, is a definitive
    ///   rejection. Any other status (1xx, 3xx) is unknown.
    /// - A transport failure is unknown (a final 401 after the replay,
    ///   a superseded or dropped replay, any redirect, which the create
    ///   route refuses outright, a ``URLError``, a non-HTTP response).
    ///   A first attempt that sent nothing is ``notSent``; on a retry it
    ///   is unknown, because an earlier attempt may have reached the
    ///   backend.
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
            return isRetry ? .unknown : .notSent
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
        if statusCode == 409 {
            switch detail?.code ?? .absent {
            case .absent, .value(OrderErrorDetail.idempotencyKeyReused):
                return .alreadySubmitted
            case .unreadable:
                return .unknown
            case .value:
                break
            }
        }
        guard !isRetry, (400...499).contains(statusCode), ![401, 408, 425].contains(statusCode) else {
            return .unknown
        }
        return .rejected(statusCode: statusCode, detail: detail)
    }
}
