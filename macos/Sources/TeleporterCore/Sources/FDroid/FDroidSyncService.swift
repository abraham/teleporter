import Foundation

/// Pure URL resolver for F-Droid repository assets (icons, screenshots, APKs).
public enum FDroidRepositoryURLBuilder {
    public static func resolve(relativePath: String, against repoURL: String) -> URL? {
        guard !relativePath.isEmpty else { return nil }
        let cleanBase = repoURL.hasSuffix("/") ? String(repoURL.dropLast()) : repoURL
        let cleanPath = relativePath.hasPrefix("/") ? relativePath : "/\(relativePath)"
        return URL(string: cleanBase + cleanPath)
    }

    public static func iconURL(for app: StoredFDroidApp, in repos: [StoredFDroidRepo]) -> URL? {
        guard let iconPath = app.iconPath, !iconPath.isEmpty,
              let repo = repos.first(where: { $0.id == app.repoId }) else {
            return nil
        }
        return resolve(relativePath: iconPath, against: repo.config.url)
    }

    public static func screenshotURLs(for app: StoredFDroidApp, in repos: [StoredFDroidRepo]) -> [URL] {
        guard !app.screenshots.isEmpty,
              let repo = repos.first(where: { $0.id == app.repoId }) else {
            return []
        }
        return app.screenshots.compactMap { resolve(relativePath: $0, against: repo.config.url) }
    }
}

public struct FDroidSyncSummary: Equatable, Sendable {
    public let checkedCount: Int
    public let updatedCount: Int

    public init(checkedCount: Int, updatedCount: Int) {
        self.checkedCount = checkedCount
        self.updatedCount = updatedCount
    }
}

/// Core application service managing F-Droid repository configuration validation and multi-repo index syncing.
public struct FDroidSyncService: Sendable {
    public static let officialRepo = FDroidRepoConfig(
        id: "fdroid-official",
        name: "F-Droid",
        url: "https://f-droid.org/repo",
        fingerprintSha256: "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
        enabled: true,
        priority: 0
    )

    private let repository: any FDroidCatalogRepositoryProtocol
    private let client: FDroidRepoClient

    public init(repository: any FDroidCatalogRepositoryProtocol, client: FDroidRepoClient = FDroidRepoClient()) {
        self.repository = repository
        self.client = client
    }

    public init(store: CatalogStore, client: FDroidRepoClient = FDroidRepoClient()) {
        self.repository = store.fdroid
        self.client = client
    }

    /// Validates user-entered F-Droid repository parameters and builds a normalized `FDroidRepoConfig`.
    public static func buildConfig(
        name: String,
        url: String,
        fingerprint: String,
        priority: Int,
        id: String? = nil
    ) throws -> FDroidRepoConfig {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedURL.hasPrefix("https://"), let parsedURL = URL(string: trimmedURL),
              let host = parsedURL.host, !host.isEmpty else {
            throw FDroidError.invalidRepositoryURL(trimmedURL)
        }
        guard let normalizedFP = try FingerprintValidator.validateOptional(fingerprint) else {
            throw GitRepoOnboardingError.invalidExpectedFingerprint(fingerprint)
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId = id ?? "fdroid-\(UUID().uuidString.prefix(8).lowercased())"
        return FDroidRepoConfig(
            id: resolvedId,
            name: cleanName.isEmpty ? host : cleanName,
            url: trimmedURL,
            fingerprintSha256: normalizedFP,
            enabled: true,
            priority: priority
        )
    }

    public func syncEnabledRepositories() async throws -> FDroidSyncSummary {
        let repos = try await repository.listFDroidReposAsync().filter(\.config.enabled)
        var updatedCount = 0
        for repo in repos {
            let prevState = try await repository.fdroidSyncStateAsync(for: repo.id)
            let result = try await client.sync(repo: repo.config, previousState: prevState)
            if case let .updated(index, rawV2, _) = result {
                try await repository.saveFDroidIndexAsync(index, for: repo.id, rawIndexV2Data: rawV2, syncedAt: Date())
                updatedCount += 1
            }
        }
        return FDroidSyncSummary(checkedCount: repos.count, updatedCount: updatedCount)
    }
}
