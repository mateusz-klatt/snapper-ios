import CryptoKit
import Foundation

/// The scope one pending-create slot belongs to: the normalized backend
/// base URL and the signed-in user's public ID.
///
/// A record is stored under, bound to and checked against its namespace
/// three ways: the slot's file name is a hash of ``key``, the stored
/// ``PendingOrderStore`` binding covers ``key``, and the decoded record's
/// own ``PendingOrderRecord/backend`` and ``PendingOrderRecord/identity``
/// must equal this namespace. A record written for another user or
/// another backend therefore fails every check and is never loaded,
/// shown or replayed.
struct PendingOrderNamespace: Hashable, Sendable {
    /// The normalized backend base URL; see ``normalizedBackend(_:)``.
    let backend: String
    /// The signed-in user's public ID.
    let identity: String

    /// Namespace for the backend at ``baseURL`` and the user
    /// ``identity``, or `nil` when ``baseURL`` has no origin or
    /// ``identity`` is empty.
    init?(baseURL: String, identity: String) {
        guard !identity.isEmpty, let backend = Self.normalizedBackend(baseURL) else {
            return nil
        }
        self.backend = backend
        self.identity = identity
    }

    /// The full base URL in one canonical spelling: scheme and host
    /// lowercased (an IPv6 host in its canonical, bracketed form), the
    /// scheme's default port dropped, the path kept with any trailing
    /// slash stripped, and any query or fragment dropped. Two backends
    /// on one origin with different paths therefore get different slots,
    /// while ``https://HOST:443/api/`` and ``https://host/api`` share one.
    /// Returns `nil` when ``baseURL`` has no origin.
    static func normalizedBackend(_ baseURL: String) -> String? {
        guard let url = URL(string: baseURL),
              let origin = SameOriginRedirectPolicy.Origin(url) else {
            return nil
        }
        var path = url.path(percentEncoded: true)
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return origin.serialized + path
    }

    /// ``backend|identity``, the string the file name and the binding
    /// are derived from.
    var key: String {
        "\(backend)|\(identity)"
    }

    /// The slot's file name: ``pending-create-v1-<sha256(key)>.bin``.
    var fileName: String {
        "pending-create-v1-\(PendingOrderDigest.sha256Hex(Data(key.utf8))).bin"
    }
}

/// One create intent that was persisted before its POST was sent.
///
/// Field-for-field with the Android ``PendingOrderRecord``. ``wire`` is
/// the exact request body: every send and every replay of this intent
/// uses these bytes, never a re-encoding, and ``wireSha256`` pins them.
struct PendingOrderRecord: Codable, Equatable, Sendable {
    /// Where the intent stands.
    enum Phase: String, Codable, Sendable {
        /// Persisted and possibly on the wire. A ``sending`` record
        /// found on launch is restored as unknown, never as "not sent".
        case sending
        /// The create was dispatched and its result is not known.
        case unknown
    }

    let backend: String
    let identity: String
    let username: String
    let delegate: String?
    let desk: String?
    let wallet: String
    let walletLabel: String?
    /// The user's permissions at review, sorted.
    let permissions: [String]
    let idempotencyKey: String
    let wire: Data
    /// Lowercase hex SHA-256 of ``wire``.
    let wireSha256: String
    var phase: Phase
    let createdAt: Date
    var attempts: Int
    var alreadySubmitted: Bool

    /// The record for a fresh intent in ``namespace``. ``wireSha256`` is
    /// computed from ``wire`` here so the two can never disagree at
    /// creation; ``permissions`` are sorted.
    init(
        namespace: PendingOrderNamespace,
        scope: Scope,
        idempotencyKey: String,
        wire: Data,
        createdAt: Date
    ) {
        self.backend = namespace.backend
        self.identity = namespace.identity
        self.username = scope.username
        self.delegate = scope.delegate
        self.desk = scope.desk
        self.wallet = scope.wallet
        self.walletLabel = scope.walletLabel
        self.permissions = scope.permissions.sorted()
        self.idempotencyKey = idempotencyKey
        self.wire = wire
        self.wireSha256 = PendingOrderDigest.sha256Hex(wire)
        self.phase = .sending
        self.createdAt = createdAt
        self.attempts = 0
        self.alreadySubmitted = false
    }

    /// The reviewed scope a record captures besides its namespace.
    /// Retry is allowed only while the live scope still equals it.
    struct Scope: Equatable, Sendable {
        let username: String
        let delegate: String?
        let desk: String?
        let wallet: String
        let walletLabel: String?
        let permissions: [String]
    }

    /// The namespace this record claims to belong to.
    var namespaceKey: String {
        "\(backend)|\(identity)"
    }

    /// ``wire`` when it still hashes to ``wireSha256``, else `nil`.
    var verifiedWire: Data? {
        PendingOrderDigest.sha256Hex(wire) == wireSha256 ? wire : nil
    }
}

/// SHA-256 helpers for the pending-order store. Hashing only: the store
/// has no cipher layer (plan section 6.2).
enum PendingOrderDigest {
    /// Lowercase hex SHA-256 of ``data``.
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
