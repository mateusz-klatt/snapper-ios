import Foundation

/// Keeps every REST call on the backend origin it was sent to.
///
/// URLSession follows HTTP redirects by default, including a 307 or 308
/// to a different origin. For ``/auth/login``, ``/auth/refresh`` (also
/// the cold-start restore and its wallet-hint retry) and ``/auth/logout``
/// that would let another backend answer with a valid session, and the
/// app would apply that user and its cookies.
///
/// Scope: the policy covers every REST call, not only the auth routes.
/// ``AuthService`` and ``APIClient`` both send through
/// ``URLSession/sameOriginData(for:)``. The backend never redirects an
/// API call to another origin, so refusing such redirects cannot break
/// a working request, and one rule for every call also keeps CSRF
/// headers and request bodies from being forwarded to another host.
///
/// Two checks, both on scheme, host and port:
///
/// - A redirect whose target leaves the origin of the task's original
///   request is not followed. Same-origin redirects proceed.
/// - The final response URL must have the requested origin.
///
/// Both outcomes throw ``CrossOriginResponse`` from
/// ``URLSession/sameOriginData(for:)`` before the caller reads the
/// status, body or headers, so nothing from that response is applied.
/// The refusal says nothing about the session itself: callers treat it
/// as a transient failure and never sign the user out because of it.
/// Auth requests also handle cookies themselves (see ``AuthService``),
/// so a refused redirect's ``Set-Cookie`` cannot reach the cookie store.
final class SameOriginRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = SameOriginRedirectPolicy()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let originalURL = task.originalRequest?.url,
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

    private struct Origin: Equatable {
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

/// A response that ``SameOriginRedirectPolicy`` refused: a redirect to
/// another origin, or a final URL on another origin. It is a transport
/// failure of that one call, not a statement about the session.
struct CrossOriginResponse: LocalizedError {
    var errorDescription: String? {
        URLError(.badServerResponse).localizedDescription
    }
}

extension URLSession {
    /// ``data(for:)`` under ``SameOriginRedirectPolicy``. Throws
    /// ``CrossOriginResponse`` when a redirect to another origin was
    /// refused or when the final URL has another origin than
    /// ``request``.
    func sameOriginData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await data(for: request, delegate: SameOriginRedirectPolicy.shared)
        guard let requestedURL = request.url,
              let responseURL = response.url,
              SameOriginRedirectPolicy.isSameOrigin(requestedURL, responseURL),
              !Self.isRefusedRedirect(response) else {
            throw CrossOriginResponse()
        }
        return (data, response)
    }

    /// A redirect that reaches the caller was not followed. One whose
    /// ``Location`` points at another origin was refused by the policy.
    private static func isRefusedRedirect(_ response: URLResponse) -> Bool {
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
