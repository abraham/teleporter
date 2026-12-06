import Foundation

public enum HTTPTransportError: Error, Equatable, Sendable {
    case insecureURL(String)
}

/// Shared URL validation and hardened ephemeral `URLSession` factories enforcing TLS 1.2+
/// and blocking HTTPS-to-HTTP downgrade redirects.
public enum TeleporterURLSession {
    /// Permits `https://` URLs with a non-empty host. Plaintext `http://` loopback URLs are
    /// rejected in production and allowed only when `allowInsecureLoopback` is explicitly set (tests).
    public static func isAllowedURL(_ url: URL, allowInsecureLoopback: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if allowInsecureLoopback,
           scheme == "http",
           host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" {
            return true
        }
        return false
    }

    public static let apiSession: URLSession = makeEphemeralSession(
        requestTimeout: 30,
        resourceTimeout: 300
    )

    public static let downloadSession: URLSession = makeEphemeralSession(
        requestTimeout: 60,
        resourceTimeout: 1800
    )

    public static func makeEphemeralSession(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        allowInsecureLoopback: Bool = false
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = allowInsecureLoopback
            ? HTTPSRedirectGuardDelegate.loopbackAllowed
            : HTTPSRedirectGuardDelegate.strict
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

private final class HTTPSRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let strict = HTTPSRedirectGuardDelegate(allowInsecureLoopback: false)
    static let loopbackAllowed = HTTPSRedirectGuardDelegate(allowInsecureLoopback: true)

    private let allowInsecureLoopback: Bool

    init(allowInsecureLoopback: Bool) {
        self.allowInsecureLoopback = allowInsecureLoopback
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              TeleporterURLSession.isAllowedURL(nextURL, allowInsecureLoopback: allowInsecureLoopback) else {
            completionHandler(nil)
            return
        }

        var sanitized = request
        if let originalHost = task.originalRequest?.url?.host?.lowercased(),
           let nextHost = nextURL.host?.lowercased(),
           originalHost != nextHost {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "PRIVATE-TOKEN")
        }
        completionHandler(sanitized)
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    /// Case-insensitive HTTP header lookup.
    public func headerValue(for name: String) -> String? {
        let target = name.lowercased()
        for (key, value) in headers where key.lowercased() == target {
            return value
        }
        return nil
    }
}

public protocol HTTPTransport: Sendable {
    func get(url: URL, headers: [String: String]) async throws -> HTTPResponse
}

public extension HTTPTransport {
    func get(url: URL) async throws -> HTTPResponse {
        try await get(url: url, headers: [:])
    }
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession
    private let allowInsecureLoopback: Bool

    public init(
        session: URLSession? = nil,
        allowInsecureLoopback: Bool = false
    ) {
        self.allowInsecureLoopback = allowInsecureLoopback
        self.session = session ?? (allowInsecureLoopback
            ? TeleporterURLSession.makeEphemeralSession(requestTimeout: 30, resourceTimeout: 300, allowInsecureLoopback: true)
            : TeleporterURLSession.apiSession)
    }

    public func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        guard TeleporterURLSession.isAllowedURL(url, allowInsecureLoopback: allowInsecureLoopback) else {
            throw HTTPTransportError.insecureURL(url.absoluteString)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            return HTTPResponse(statusCode: -1, headers: [:], body: data)
        }
        var headerMap: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                headerMap[ks] = vs
            }
        }
        return HTTPResponse(statusCode: http.statusCode, headers: headerMap, body: data)
    }
}
