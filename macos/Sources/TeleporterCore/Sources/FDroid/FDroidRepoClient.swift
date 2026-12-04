import CryptoKit
import Foundation

public struct HTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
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

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FDroidError.httpError(url: url.absoluteString, statusCode: -1)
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

/// Cached repository state used for rollback protection and incremental Index v2 diffs.
public struct FDroidSyncState: Equatable, Sendable {
    public let timestamp: Int64
    public let rawIndexV2Data: Data?

    public init(timestamp: Int64, rawIndexV2Data: Data? = nil) {
        self.timestamp = timestamp
        self.rawIndexV2Data = rawIndexV2Data
    }
}

public enum FDroidSyncResult: Equatable, Sendable {
    case notModified(timestamp: Int64)
    case updated(index: FDroidRepositoryIndex, rawIndexV2Data: Data?, usedDiff: Bool)
}

/// Fetches, verifies, and parses F-Droid repositories:
/// - Prefers Index v2 (`entry.jar` + incremental JSON Merge Patch diffs or full `index-v2.json`).
/// - Falls back to Index v1 (`index-v1.jar`) when `entry.jar` returns 404.
/// - Enforces JAR signature verification, pinned SHA-256 cert fingerprint, file SHA-256 checks,
///   and strict timestamp rollback protection.
public struct FDroidRepoClient: Sendable {
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func sync(
        repo: FDroidRepoConfig,
        previousState: FDroidSyncState? = nil
    ) async throws -> FDroidSyncResult {
        guard let baseURL = normalizedBaseURL(repo.url) else {
            throw FDroidError.invalidRepositoryURL(repo.url)
        }

        let entryURL = resolve(relativePath: "/entry.jar", against: baseURL)
        let entryResponse = try await transport.get(url: entryURL)

        switch entryResponse.statusCode {
        case 200:
            return try await syncV2(
                entryJarData: entryResponse.body,
                baseURL: baseURL,
                expectedFingerprintSha256: repo.fingerprintSha256,
                previousState: previousState
            )
        case 404:
            return try await syncV1(
                baseURL: baseURL,
                expectedFingerprintSha256: repo.fingerprintSha256,
                previousState: previousState
            )
        default:
            throw FDroidError.httpError(url: entryURL.absoluteString, statusCode: entryResponse.statusCode)
        }
    }

    private func syncV2(
        entryJarData: Data,
        baseURL: URL,
        expectedFingerprintSha256: String,
        previousState: FDroidSyncState?
    ) async throws -> FDroidSyncResult {
        let verifiedEntry = try verifyJAR(
            jarData: entryJarData,
            entryName: "entry.json",
            expectedFingerprintSha256: expectedFingerprintSha256
        )

        let entry: FDroidEntry
        do {
            entry = try JSONDecoder().decode(FDroidEntry.self, from: verifiedEntry.data)
        } catch {
            throw FDroidError.decodingFailed("entry.json decode failed: \(error.localizedDescription)")
        }

        if let prev = previousState {
            if entry.timestamp < prev.timestamp {
                throw FDroidError.timestampRollback(previous: prev.timestamp, received: entry.timestamp)
            }
            if entry.timestamp == prev.timestamp {
                return .notModified(timestamp: entry.timestamp)
            }
        }

        // Incremental JSON Merge Patch path when cached raw index-v2 exists and repo offers matching diff.
        if let prev = previousState,
           let cachedRawIndex = prev.rawIndexV2Data,
           let diffMeta = entry.diffs?[String(prev.timestamp)] {
            let diffURL = resolve(relativePath: diffMeta.name, against: baseURL)
            let diffResponse = try await transport.get(url: diffURL)
            guard diffResponse.statusCode == 200 else {
                throw FDroidError.httpError(url: diffURL.absoluteString, statusCode: diffResponse.statusCode)
            }

            try verifyFileIntegrity(data: diffResponse.body, meta: diffMeta)

            let mergedData: Data
            do {
                mergedData = try JSONMergePatch.apply(target: cachedRawIndex, patch: diffResponse.body)
            } catch let patchError as JSONMergePatchError {
                throw FDroidError.mergePatchFailed(patchError)
            }

            let index = try FDroidIndexV2Parser.parse(data: mergedData)
            guard index.timestamp == entry.timestamp else {
                throw FDroidError.timestampMismatch(entryTimestamp: entry.timestamp, indexTimestamp: index.timestamp)
            }
            return .updated(index: index, rawIndexV2Data: mergedData, usedDiff: true)
        }

        // Full index-v2.json path.
        let indexURL = resolve(relativePath: entry.index.name, against: baseURL)
        let indexResponse = try await transport.get(url: indexURL)
        guard indexResponse.statusCode == 200 else {
            throw FDroidError.httpError(url: indexURL.absoluteString, statusCode: indexResponse.statusCode)
        }

        try verifyFileIntegrity(data: indexResponse.body, meta: entry.index)

        let index = try FDroidIndexV2Parser.parse(data: indexResponse.body)
        guard index.timestamp == entry.timestamp else {
            throw FDroidError.timestampMismatch(entryTimestamp: entry.timestamp, indexTimestamp: index.timestamp)
        }
        return .updated(index: index, rawIndexV2Data: indexResponse.body, usedDiff: false)
    }

    private func syncV1(
        baseURL: URL,
        expectedFingerprintSha256: String,
        previousState: FDroidSyncState?
    ) async throws -> FDroidSyncResult {
        let v1URL = resolve(relativePath: "/index-v1.jar", against: baseURL)
        let response = try await transport.get(url: v1URL)
        if response.statusCode == 404 {
            throw FDroidError.indexNotAvailable
        }
        guard response.statusCode == 200 else {
            throw FDroidError.httpError(url: v1URL.absoluteString, statusCode: response.statusCode)
        }

        let verified = try verifyJAR(
            jarData: response.body,
            entryName: "index-v1.json",
            expectedFingerprintSha256: expectedFingerprintSha256
        )

        let index = try FDroidIndexV1Parser.parse(data: verified.data)

        if let prev = previousState {
            if index.timestamp < prev.timestamp {
                throw FDroidError.timestampRollback(previous: prev.timestamp, received: index.timestamp)
            }
            if index.timestamp == prev.timestamp {
                return .notModified(timestamp: index.timestamp)
            }
        }

        return .updated(index: index, rawIndexV2Data: nil, usedDiff: false)
    }

    private func verifyJAR(
        jarData: Data,
        entryName: String,
        expectedFingerprintSha256: String
    ) throws -> VerifiedJAREntry {
        do {
            return try JARVerifier.verifyAndExtract(
                jarData: jarData,
                entryName: entryName,
                expectedFingerprintSha256: expectedFingerprintSha256
            )
        } catch let err as JARVerificationError {
            throw FDroidError.jarVerificationFailed(err)
        } catch let err as ZIPArchiveError {
            throw FDroidError.archiveError(err)
        }
    }

    private func verifyFileIntegrity(data: Data, meta: FDroidIndexFile) throws {
        if let expectedSize = meta.size, data.count != expectedSize {
            throw FDroidError.sizeMismatch(file: meta.name, expected: expectedSize, actual: data.count)
        }
        let actualSha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let expectedSha = meta.sha256.lowercased()
        guard actualSha == expectedSha else {
            throw FDroidError.checksumMismatch(file: meta.name, expected: expectedSha, actual: actualSha)
        }
    }

    private func normalizedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    private func resolve(relativePath: String, against baseURL: URL) -> URL {
        let cleanBase = baseURL.absoluteString.hasSuffix("/")
            ? String(baseURL.absoluteString.dropLast())
            : baseURL.absoluteString
        let cleanRel = relativePath.hasPrefix("/") ? relativePath : "/\(relativePath)"
        return URL(string: cleanBase + cleanRel) ?? baseURL.appendingPathComponent(cleanRel)
    }
}
