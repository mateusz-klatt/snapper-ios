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
///   request is not followed. The task then completes with the redirect
///   response itself, which every caller treats as a failed call.
///   Same-origin redirects proceed.
/// - The final response URL must have the requested origin. A mismatch
///   throws ``URLError/badServerResponse`` before the caller reads the
///   status, body or cookies, so nothing from that response is applied.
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
            self.host = host
            self.port = url.port ?? Self.defaultPort(for: scheme)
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

extension URLSession {
    /// ``data(for:)`` under ``SameOriginRedirectPolicy``: cross-origin
    /// redirects are not followed, and a response whose final URL has a
    /// different origin than ``request`` throws
    /// ``URLError/badServerResponse``.
    func sameOriginData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await data(for: request, delegate: SameOriginRedirectPolicy.shared)
        guard let requestedURL = request.url,
              let responseURL = response.url,
              SameOriginRedirectPolicy.isSameOrigin(requestedURL, responseURL) else {
            throw URLError(.badServerResponse)
        }
        return (data, response)
    }
}
