import Foundation

/// Keeps every REST call on the backend origin it was sent to.
///
/// URLSession follows HTTP redirects by default, including a 307 or 308
/// to a different origin. For ``/auth/login``, ``/auth/refresh`` (also
/// the cold-start restore and its wallet-hint retry) and ``/auth/logout``
/// that would let another backend answer with a valid session, and the
/// app would apply that user and its cookies.
///
/// Scope: every REST call goes through this policy, in one of two
/// modes.
///
/// - Auth requests (login, refresh, the cold-start restore and its
///   retry, logout) use ``URLSession/authData(for:)``, which refuses
///   every redirect, same-origin included. The backend never redirects
///   them. Because they send their cookies by hand, a followed redirect
///   would forward a ``Cookie`` header that was scoped to the original
///   path.
/// - Every other ``APIClient`` call uses
///   ``URLSession/sameOriginData(for:)``, which follows same-origin
///   redirects with URLSession's automatic cookie handling, and refuses
///   any redirect that leaves the origin.
///
/// In both modes the final response URL must have the requested origin
/// (scheme, host and port). A refused redirect or a foreign final URL
/// throws ``RedirectRefused`` before the caller reads the status, body
/// or headers, so nothing from that response is applied. The refusal
/// says nothing about the session itself: callers treat it as a
/// transient failure and never sign the user out because of it.
final class SameOriginRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = SameOriginRedirectPolicy(allowsSameOriginRedirects: true)
    static let noRedirects = SameOriginRedirectPolicy(allowsSameOriginRedirects: false)

    private let allowsSameOriginRedirects: Bool

    private init(allowsSameOriginRedirects: Bool) {
        self.allowsSameOriginRedirects = allowsSameOriginRedirects
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard allowsSameOriginRedirects,
              let originalURL = task.originalRequest?.url,
              let targetURL = request.url,
              Self.isSameOrigin(originalURL, targetURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    /// True when both URLs share scheme, host and effective port. The
    /// default port of ``http`` and ``https`` counts as that port, so
    /// ``https://host`` and ``https://host:443`` are one origin. A URL
    /// without a scheme or host has no origin and matches nothing.
    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = Origin(lhs), let right = Origin(rhs) else { return false }
        return left == right
    }

    /// A URL's origin: scheme, canonical host and effective port.
    struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int?

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(),
                  let host = url.host()?.lowercased(),
                  !host.isEmpty else {
                return nil
            }
            self.scheme = scheme
            self.host = Self.canonicalHost(host)
            self.port = url.port ?? Self.defaultPort(for: scheme)
        }

        /// The origin as one string, ``scheme://host[:port]``. The port
        /// is left out when it is the scheme's default, and an IPv6 host
        /// is bracketed, so every spelling of one origin serializes the
        /// same way.
        var serialized: String {
            let bracketedHost = host.contains(":") ? "[\(host)]" : host
            guard let port, port != Self.defaultPort(for: scheme) else {
                return "\(scheme)://\(bracketedHost)"
            }
            return "\(scheme)://\(bracketedHost):\(port)"
        }

        /// IPv6 literals have many spellings (``[::1]`` and
        /// ``[0:0:0:0:0:0:0:1]``); they are compared in their canonical
        /// ``inet_ntop`` form, without brackets. Any other host is used
        /// as given.
        static func canonicalHost(_ host: String) -> String {
            let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            guard literal.contains(":") else { return host }
            var address = in6_addr()
            guard inet_pton(AF_INET6, literal, &address) == 1 else { return host }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return host }
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        private static func defaultPort(for scheme: String) -> Int? {
            switch scheme {
            case "http": return 80
            case "https": return 443
            default: return nil
            }
        }
    }
}

/// A response that ``SameOriginRedirectPolicy`` refused: a redirect it
/// did not follow, or a final URL on another origin. It is a transport
/// failure of that one call, not a statement about the session.
struct RedirectRefused: LocalizedError {
    var errorDescription: String? {
        URLError(.badServerResponse).localizedDescription
    }
}

extension URLSession {
    /// ``data(for:)`` for non-auth calls: same-origin redirects are
    /// followed, others refused. Throws ``RedirectRefused`` when a
    /// redirect to another origin was refused or when the final URL has
    /// another origin than ``request``.
    func sameOriginData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await data(for: request, delegate: SameOriginRedirectPolicy.shared)
        guard Self.isFromRequestedOrigin(response, request: request),
              !Self.isRefusedCrossOriginRedirect(response) else {
            throw RedirectRefused()
        }
        return (data, response)
    }

    /// ``data(for:)`` for auth calls: no redirect is followed. Throws
    /// ``RedirectRefused`` for any 3xx and for a final URL on another
    /// origin than ``request``.
    func authData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await noRedirectData(for: request)
    }

    /// ``data(for:)`` that follows no redirect at all, same-origin
    /// included. Used by auth calls and by the persisted create route,
    /// where a same-origin 307/308 to another path could carry the body
    /// to another backend with its own idempotency domain. Throws
    /// ``RedirectRefused`` for any 3xx and for a final URL on another
    /// origin than ``request``.
    func noRedirectData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await data(for: request, delegate: SameOriginRedirectPolicy.noRedirects)
        let isRedirect = (response as? HTTPURLResponse).map { (300..<400).contains($0.statusCode) } ?? false
        guard Self.isFromRequestedOrigin(response, request: request), !isRedirect else {
            throw RedirectRefused()
        }
        return (data, response)
    }

    private static func isFromRequestedOrigin(_ response: URLResponse, request: URLRequest) -> Bool {
        guard let requestedURL = request.url, let responseURL = response.url else { return false }
        return SameOriginRedirectPolicy.isSameOrigin(requestedURL, responseURL)
    }

    /// A redirect that reaches the caller was not followed. One whose
    /// ``Location`` points at another origin was refused by the policy.
    private static func isRefusedCrossOriginRedirect(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse,
              (300..<400).contains(http.statusCode),
              let responseURL = http.url,
              let location = http.value(forHTTPHeaderField: "Location"),
              let target = URL(string: location, relativeTo: responseURL)?.absoluteURL else {
            return false
        }
        return !SameOriginRedirectPolicy.isSameOrigin(responseURL, target)
    }
}
