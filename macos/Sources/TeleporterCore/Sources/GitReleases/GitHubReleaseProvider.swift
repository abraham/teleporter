import Foundation

/// GitHub Releases implementation of `GitReleaseProvider` supporting:
/// - Conditional `If-None-Match` ETag requests (`304 Not Modified` without consuming quota)
/// - Optional Personal Access Token via `TokenStore` (Keychain in production)
/// - Pre-release toggle and automatic fallback when `/releases/latest` has no `.apk` assets
/// - Structured rate-limit parsing (`X-RateLimit-*` / `Retry-After`)
public struct GitHubReleaseProvider: GitReleaseProvider {
    public static let tokenAccount = "github"

    public let kind: GitProviderKind = .github
    private let apiBaseURL: URL
    private let transport: any HTTPTransport
    private let tokenStore: (any TokenStore)?
    private let userAgent: String

    public init(
        apiBaseURL: URL = URL(string: "https://api.github.com")!,
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        tokenStore: (any TokenStore)? = KeychainTokenStore(),
        userAgent: String = TeleporterVersion.userAgent()
    ) {
        self.apiBaseURL = apiBaseURL
        self.transport = transport
        self.tokenStore = tokenStore
        self.userAgent = userAgent
    }

    public func fetchReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String? = nil
    ) async throws -> GitReleaseFetchResult {
        let cleanOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SyncConfigValidator.isValidRepoSlug(cleanOwner),
              SyncConfigValidator.isValidRepoSlug(cleanRepo) else {
            throw GitReleaseError.invalidRepositoryReference("\(owner)/\(repo)")
        }

        if includePrereleases {
            return try await fetchReleaseList(
                owner: cleanOwner,
                repo: cleanRepo,
                includePrereleases: true,
                etag: etag
            )
        }

        // Prefer `/releases/latest` for stable releases (smaller payload & fast ETag hits).
        let latestURL = buildURL(path: "/repos/\(cleanOwner)/\(cleanRepo)/releases/latest")
        let response = try await sendRequest(url: latestURL, etag: etag)
        let rateLimit = parseRateLimit(from: response)
        let responseEtag = response.headerValue(for: "ETag") ?? etag

        switch response.statusCode {
        case 304:
            return .notModified(etag: responseEtag, rateLimit: rateLimit)
        case 200:
            let latest = try decodeSingleRelease(from: response.body)
            if !latest.apkAssets.isEmpty {
                return .releases([latest], etag: responseEtag, rateLimit: rateLimit)
            }
            // Latest release had no APK assets (e.g., desktop-only or docs release); inspect recent stable releases.
            return try await fetchReleaseList(
                owner: cleanOwner,
                repo: cleanRepo,
                includePrereleases: false,
                etag: nil
            )
        case 404:
            // Repos with no "latest" release (or only prereleases) return 404 on `/releases/latest`.
            return try await fetchReleaseList(
                owner: cleanOwner,
                repo: cleanRepo,
                includePrereleases: false,
                etag: nil
            )
        default:
            throw mapHTTPError(response: response, url: latestURL, owner: cleanOwner, repo: cleanRepo, rateLimit: rateLimit)
        }
    }

    /// Fetches up to `limit` recent non-draft releases (honoring `includePrereleases` and ETag `304`),
    /// used by Teleporter Studio to populate the recent-releases picker in GitHub App Detail.
    public func fetchRecentReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        limit: Int = 10,
        etag: String? = nil
    ) async throws -> GitReleaseFetchResult {
        let cleanOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SyncConfigValidator.isValidRepoSlug(cleanOwner),
              SyncConfigValidator.isValidRepoSlug(cleanRepo) else {
            throw GitReleaseError.invalidRepositoryReference("\(owner)/\(repo)")
        }
        return try await fetchReleaseList(
            owner: cleanOwner,
            repo: cleanRepo,
            includePrereleases: includePrereleases,
            limit: max(1, min(limit, 30)),
            etag: etag
        )
    }

    private func fetchReleaseList(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        limit: Int = 10,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        let listURL = buildURL(path: "/repos/\(owner)/\(repo)/releases", query: "per_page=\(limit)")
        let response = try await sendRequest(url: listURL, etag: etag)
        let rateLimit = parseRateLimit(from: response)
        let responseEtag = response.headerValue(for: "ETag") ?? etag

        switch response.statusCode {
        case 304:
            return .notModified(etag: responseEtag, rateLimit: rateLimit)
        case 200:
            let decoded = try decodeReleaseList(from: response.body)
            let filtered = decoded.filter { release in
                if release.isDraft { return false }
                if !includePrereleases && release.isPrerelease { return false }
                return true
            }
            return .releases(filtered, etag: responseEtag, rateLimit: rateLimit)
        default:
            throw mapHTTPError(response: response, url: listURL, owner: owner, repo: repo, rateLimit: rateLimit)
        }
    }

    private func sendRequest(url: URL, etag: String?) async throws -> HTTPResponse {
        var headers: [String: String] = [
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": userAgent,
        ]
        if let etag, !etag.isEmpty {
            headers["If-None-Match"] = etag
        }
        if let token = try? await tokenStore?.readToken(for: Self.tokenAccount), !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }
        return try await transport.get(url: url, headers: headers)
    }

    private func buildURL(path: String, query: String? = nil) -> URL {
        var base = apiBaseURL.absoluteString
        if base.hasSuffix("/") {
            base.removeLast()
        }
        let full = query.map { "\(base)\(path)?\($0)" } ?? "\(base)\(path)"
        return URL(string: full) ?? apiBaseURL.appendingPathComponent(path)
    }

    private func parseRateLimit(from response: HTTPResponse) -> GitRateLimitInfo? {
        let limit = response.headerValue(for: "X-RateLimit-Limit").flatMap(Int.init)
        let remaining = response.headerValue(for: "X-RateLimit-Remaining").flatMap(Int.init)
        let resetAt: Date? = {
            if let epochStr = response.headerValue(for: "X-RateLimit-Reset"),
               let epoch = TimeInterval(epochStr) {
                return Date(timeIntervalSince1970: epoch)
            }
            if let retryAfterStr = response.headerValue(for: "Retry-After"),
               let seconds = TimeInterval(retryAfterStr) {
                return Date().addingTimeInterval(seconds)
            }
            return nil
        }()

        if limit == nil && remaining == nil && resetAt == nil {
            return nil
        }
        return GitRateLimitInfo(limit: limit, remaining: remaining, resetAt: resetAt)
    }

    private func mapHTTPError(
        response: HTTPResponse,
        url: URL,
        owner: String,
        repo: String,
        rateLimit: GitRateLimitInfo?
    ) -> GitReleaseError {
        switch response.statusCode {
        case 401:
            return .unauthorized
        case 404:
            return .repositoryNotFound(owner: owner, repo: repo)
        case 429:
            return .rateLimited(resetAt: rateLimit?.resetAt, message: extractErrorMessage(response.body))
        case 403:
            let message = extractErrorMessage(response.body)
            let isRateLimit = (rateLimit?.remaining == 0)
                || (response.headerValue(for: "Retry-After") != nil)
                || (message?.lowercased().contains("rate limit") == true)
            if isRateLimit {
                return .rateLimited(resetAt: rateLimit?.resetAt, message: message)
            }
            return .httpError(url: url.absoluteString, statusCode: 403)
        default:
            return .httpError(url: url.absoluteString, statusCode: response.statusCode)
        }
    }

    private func extractErrorMessage(_ data: Data) -> String? {
        struct ErrorBody: Decodable { let message: String? }
        return (try? JSONDecoder().decode(ErrorBody.self, from: data))?.message
    }

    private func decodeSingleRelease(from data: Data) throws -> GitRelease {
        do {
            let raw = try JSONDecoder().decode(RawGitHubRelease.self, from: data)
            return raw.toDomain()
        } catch {
            throw GitReleaseError.decodingFailed("GitHub release decode failed: \(error.localizedDescription)")
        }
    }

    private func decodeReleaseList(from data: Data) throws -> [GitRelease] {
        do {
            let raw = try JSONDecoder().decode([RawGitHubRelease].self, from: data)
            return raw.map { $0.toDomain() }
        } catch {
            throw GitReleaseError.decodingFailed("GitHub releases list decode failed: \(error.localizedDescription)")
        }
    }

    private struct RawGitHubRelease: Decodable {
        let id: Int64
        let tag_name: String
        let name: String?
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let published_at: String?
        let html_url: String?
        let assets: [RawGitHubAsset]?

        func toDomain() -> GitRelease {
            GitRelease(
                id: String(id),
                tagName: tag_name,
                name: (name?.isEmpty == false ? name! : tag_name),
                body: body ?? "",
                isDraft: draft ?? false,
                isPrerelease: prerelease ?? false,
                publishedAt: published_at,
                htmlURL: html_url.flatMap(URL.init(string:)),
                assets: (assets ?? []).compactMap { $0.toDomain() }
            )
        }
    }

    private struct RawGitHubAsset: Decodable {
        let id: Int64
        let name: String
        let content_type: String?
        let size: Int64?
        let digest: String?
        let browser_download_url: String

        func toDomain() -> GitReleaseAsset? {
            guard let downloadURL = URL(string: browser_download_url) else {
                return nil
            }
            return GitReleaseAsset(
                id: String(id),
                name: name,
                contentType: content_type,
                size: size ?? 0,
                downloadURL: downloadURL,
                sha256Digest: parseSHA256Digest(digest)
            )
        }

        private func parseSHA256Digest(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hex = lower.hasPrefix("sha256:") ? String(lower.dropFirst("sha256:".count)) : lower
            guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
            return hex
        }
    }
}
