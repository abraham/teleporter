import Foundation

public enum HTTPTransportError: Error, Equatable, Sendable {
    case insecureURL(String)
}

/// Shared URL validation and hardened ephemeral `URLSession` factories enforcing TLS 1.2+
/// and blocking HTTPS-to-HTTP downgrade redirects.
public enum TeleporterURLSession {
    /// Permits `https://` URLs with a non-empty host, or plaintext `http://` exclusively for local loopback hosts.
    public static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http", host == "localhost" || host == "127.0.0.1" || host == "::1" {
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

    private static func makeEphemeralSession(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: HTTPSRedirectGuardDelegate.shared, delegateQueue: nil)
    }
}

private final class HTTPSRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = HTTPSRedirectGuardDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url, TeleporterURLSession.isAllowedURL(nextURL) else {
            completionHandler(nil)
            return
        }

        var sanitized = request
        if let originalHost = task.originalRequest?.url?.host?.lowercased(),
           let nextHost = nextURL.host?.lowercased(),
           originalHost != nextHost {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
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

    public init(session: URLSession = TeleporterURLSession.apiSession) {
        self.session = session
    }

    public func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        guard TeleporterURLSession.isAllowedURL(url) else {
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
