import Foundation

public enum GitReleaseError: Error, Equatable, Sendable {
    case invalidRepositoryReference(String)
    case invalidAssetFilterRegex(String)
    case unauthorized
    case repositoryNotFound(owner: String, repo: String)
    case rateLimited(resetAt: Date?, message: String?)
    case httpError(url: String, statusCode: Int)
    case decodingFailed(String)
    case noMatchingAPKAsset(releaseTag: String)
}

public struct GitRateLimitInfo: Equatable, Sendable {
    public let limit: Int?
    public let remaining: Int?
    public let resetAt: Date?

    public init(limit: Int? = nil, remaining: Int? = nil, resetAt: Date? = nil) {
        self.limit = limit
        self.remaining = remaining
        self.resetAt = resetAt
    }
}

public struct GitReleaseAsset: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let contentType: String?
    public let size: Int64
    public let downloadURL: URL
    /// Normalized lowercase 64-char SHA-256 hex digest when provided by the host (e.g. GitHub `digest: "sha256:..."`).
    public let sha256Digest: String?

    public init(
        id: String,
        name: String,
        contentType: String? = nil,
        size: Int64,
        downloadURL: URL,
        sha256Digest: String? = nil
    ) {
        self.id = id
        self.name = name
        self.contentType = contentType
        self.size = size
        self.downloadURL = downloadURL
        self.sha256Digest = sha256Digest
    }

    public var isAPK: Bool {
        name.lowercased().hasSuffix(".apk")
    }
}

public struct GitRelease: Equatable, Identifiable, Sendable {
    public let id: String
    public let tagName: String
    public let name: String
    public let body: String
    public let isDraft: Bool
    public let isPrerelease: Bool
    public let publishedAt: String?
    public let htmlURL: URL?
    public let assets: [GitReleaseAsset]

    public init(
        id: String,
        tagName: String,
        name: String,
        body: String,
        isDraft: Bool,
        isPrerelease: Bool,
        publishedAt: String?,
        htmlURL: URL?,
        assets: [GitReleaseAsset]
    ) {
        self.id = id
        self.tagName = tagName
        self.name = name
        self.body = body
        self.isDraft = isDraft
        self.isPrerelease = isPrerelease
        self.publishedAt = publishedAt
        self.htmlURL = htmlURL
        self.assets = assets
    }

    public var apkAssets: [GitReleaseAsset] {
        assets.filter(\.isAPK)
    }
}

public enum GitReleaseFetchResult: Equatable, Sendable {
    case notModified(etag: String?, rateLimit: GitRateLimitInfo?)
    case releases([GitRelease], etag: String?, rateLimit: GitRateLimitInfo?)
}

public enum LatestCompatibleReleaseResult: Equatable, Sendable {
    case notModified(etag: String?, rateLimit: GitRateLimitInfo?)
    case found(release: GitRelease, asset: GitReleaseAsset, etag: String?, rateLimit: GitRateLimitInfo?)
    case noCompatibleRelease(etag: String?, rateLimit: GitRateLimitInfo?)
}

/// Extensible provider interface implemented by GitHub (MVP) and ready for GitLab & Gitea/Forgejo/Codeberg.
public protocol GitReleaseProvider: Sendable {
    var kind: GitProviderKind { get }

    func fetchReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String?
    ) async throws -> GitReleaseFetchResult

    func fetchRecentReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        limit: Int,
        etag: String?
    ) async throws -> GitReleaseFetchResult
}

public extension GitReleaseProvider {
    func fetchRecentReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        limit: Int = 10,
        etag: String? = nil
    ) async throws -> GitReleaseFetchResult {
        try await fetchReleases(
            owner: owner,
            repo: repo,
            includePrereleases: includePrereleases,
            etag: etag
        )
    }

    /// Convenience helper combining `fetchReleases` with ABI/regex `.apk` asset resolution.
    func latestCompatibleRelease(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String?,
        supportedABIs: [String],
        assetFilterRegex: String? = nil
    ) async throws -> LatestCompatibleReleaseResult {
        let fetched = try await fetchReleases(
            owner: owner,
            repo: repo,
            includePrereleases: includePrereleases,
            etag: etag
        )
        switch fetched {
        case let .notModified(returnedEtag, rateLimit):
            return .notModified(etag: returnedEtag, rateLimit: rateLimit)
        case let .releases(releases, returnedEtag, rateLimit):
            for release in releases where !release.isDraft {
                if !includePrereleases && release.isPrerelease {
                    continue
                }
                if let best = try APKAssetResolver.selectBest(
                    from: release.assets,
                    supportedABIs: supportedABIs,
                    assetFilterRegex: assetFilterRegex
                ) {
                    return .found(release: release, asset: best, etag: returnedEtag, rateLimit: rateLimit)
                }
            }
            return .noCompatibleRelease(etag: returnedEtag, rateLimit: rateLimit)
        }
    }
}

/// Parses user-entered repo inputs (`owner/repo`, GitHub/GitLab/Codeberg URLs) into normalized references.
public struct GitRepoReference: Equatable, Sendable {
    public let provider: GitProviderKind
    public let host: String
    public let owner: String
    public let repo: String
    public let canonicalURL: URL

    public static func parse(_ input: String) throws -> GitRepoReference {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GitReleaseError.invalidRepositoryReference(input)
        }

        // Shorthand `owner/repo` defaults to GitHub.
        if !trimmed.contains("://") {
            let clean = trimmed
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .replacingOccurrences(of: ".git", with: "", options: [.anchored, .backwards])
            let parts = clean.split(separator: "/").map(String.init)
            guard parts.count == 2, isValidSlug(parts[0]), isValidSlug(parts[1]) else {
                throw GitReleaseError.invalidRepositoryReference(input)
            }
            let url = URL(string: "https://github.com/\(parts[0])/\(parts[1])")!
            return GitRepoReference(
                provider: .github,
                host: "github.com",
                owner: parts[0],
                repo: parts[1],
                canonicalURL: url
            )
        }

        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            throw GitReleaseError.invalidRepositoryReference(input)
        }

        let pathParts = url.path
            .split(separator: "/")
            .map(String.init)
        guard pathParts.count >= 2 else {
            throw GitReleaseError.invalidRepositoryReference(input)
        }

        let owner = pathParts[0]
        let repo = pathParts[1].hasSuffix(".git")
            ? String(pathParts[1].dropLast(4))
            : pathParts[1]
        guard isValidSlug(owner), isValidSlug(repo) else {
            throw GitReleaseError.invalidRepositoryReference(input)
        }

        let provider: GitProviderKind
        if host == "github.com" || host.hasSuffix(".github.com") {
            provider = .github
        } else if host == "gitlab.com" || host.contains("gitlab") {
            provider = .gitlab
        } else {
            provider = .gitea
        }

        let canonical = URL(string: "https://\(host)/\(owner)/\(repo)")!
        return GitRepoReference(
            provider: provider,
            host: host,
            owner: owner,
            repo: repo,
            canonicalURL: canonical
        )
    }

    private static func isValidSlug(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != ".." else { return false }
        return value.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }
}
