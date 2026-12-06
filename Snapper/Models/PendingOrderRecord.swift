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
    /// ``identity``, or `nil` when ``baseURL`` is not an absolute
    /// ``http``/``https`` URL with a host (see ``normalizedBackend(_:)``)
    /// or ``identity`` is empty. Callers build the namespace before
    /// reserving, so an undispatchable backend never gets a slot.
    init?(baseURL: String, identity: String) {
        guard !identity.isEmpty, let backend = Self.normalizedBackend(baseURL) else {
            return nil
        }
        self.backend = backend
        self.identity = identity
    }

    /// The full base URL in one canonical spelling (RFC 3986 section
    /// 6.2.2), or `nil` when ``baseURL`` is not an absolute ``http`` or
    /// ``https`` URL with a host.
    ///
    /// Scheme and host are lowercased (an IPv6 host in its canonical,
    /// bracketed form) and the scheme's default port is dropped. In the
    /// path, percent-encoded unreserved characters are decoded FIRST and
    /// every other percent-encoding is upper-cased, THEN dot segments
    /// are removed, so ``/a/%2e%2e/b``, ``/a/%2E%2E/b`` and ``/a/../b``
    /// all become ``/b``. The trailing slash is stripped and any query,
    /// fragment or user info is dropped.
    ///
    /// Two backends on one origin with different paths get different
    /// slots, while ``https://HOST:443/api/`` and ``https://host/%61pi``
    /// share one with ``https://host/api``. The persisted create route
    /// sends to exactly this string plus the endpoint (see
    /// ``RequestTarget/bindsSession``), so the slot and the request can
    /// never name two different spellings of the backend.
    static func normalizedBackend(_ baseURL: String) -> String? {
        guard let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let origin = SameOriginRedirectPolicy.Origin(url) else {
            return nil
        }
        var path = removingDotSegments(normalizedPercentEncoding(url.path(percentEncoded: true)))
        while path.hasSuffix("/") {
            path.removeLast()
        }
        let normalized = origin.serialized + path
        guard URL(string: normalized)?.host() != nil else {
            return nil
        }
        return normalized
    }

    /// ``path`` without ``.`` and ``..`` segments (RFC 3986 section
    /// 5.2.4). A ``..`` above the root is dropped. Runs after percent
    /// decoding, so encoded dots are removed too.
    static func removingDotSegments(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        var output: [Substring] = []
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            switch segment {
            case ".":
                if isLast { output.append("") }
            case "..":
                if !output.isEmpty { output.removeLast() }
                if isLast { output.append("") }
            default:
                output.append(segment)
            }
        }
        return "/" + output.joined(separator: "/")
    }

    /// ``path`` with every ``%XX`` of an unreserved character (ALPHA,
    /// DIGIT, ``-``, ``.``, ``_``, ``~``) decoded and every other
    /// ``%XX`` upper-cased. A ``%`` not followed by two hex digits is
    /// kept as is.
    static func normalizedPercentEncoding(_ path: String) -> String {
        let bytes = Array(path.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "%"),
                  index + 2 < bytes.count,
                  let high = hexValue(bytes[index + 1]),
                  let low = hexValue(bytes[index + 2]) else {
                output.append(bytes[index])
                index += 1
                continue
            }
            let decoded = high << 4 | low
            if isUnreserved(decoded) {
                output.append(decoded)
            } else {
                output.append(contentsOf: Array(String(format: "%%%02X", decoded).utf8))
            }
            index += 3
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
            return true
        default:
            return false
        }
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

        /// Whether ``user`` holds exactly this scope right now: the same
        /// username, delegate, desk and sorted permissions, and this
        /// (non-empty) wallet as the backend session's active wallet.
        /// Checked in the same main-actor step that builds a persisted
        /// create's request, for the first send AND the 401 replay, so a
        /// refresh or a wallet switch that changed any of these between
        /// review and send can never carry the order.
        func isHeld(by user: UserProfile) -> Bool {
            !wallet.isEmpty
                && user.activeWalletPublicId == wallet
                && user.username == username
                && user.delegatePublicId == delegate
                && user.primaryOperatorPublicId == desk
                && (user.effectivePermissions ?? []).map(\.rawValue).sorted() == permissions.sorted()
        }
    }

    /// The scope the record was reviewed in.
    var scope: Scope {
        Scope(
            username: username,
            delegate: delegate,
            desk: desk,
            wallet: wallet,
            walletLabel: walletLabel,
            permissions: permissions
        )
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
