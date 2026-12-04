import Foundation

/// Shared configuration synced over USB ADB between Teleporter Studio and Teleporter Companion.
/// Matches `shared/protocol/sync-config.schema.json`.
public struct SyncConfig: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var updatedAt: String
    public var fdroidRepos: [FDroidRepoConfig]
    public var gitReleaseApps: [GitReleaseAppConfig]
    public var ignoredPackages: [String]
    public var pinnedPackageSources: [String: String]

    public init(
        schemaVersion: Int = 1,
        updatedAt: String,
        fdroidRepos: [FDroidRepoConfig] = [],
        gitReleaseApps: [GitReleaseAppConfig] = [],
        ignoredPackages: [String] = [],
        pinnedPackageSources: [String: String] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.fdroidRepos = fdroidRepos
        self.gitReleaseApps = gitReleaseApps
        self.ignoredPackages = ignoredPackages
        self.pinnedPackageSources = pinnedPackageSources
    }

    /// Compares synced configuration content ignoring `updatedAt` and collection ordering.
    public func hasSameContent(as other: SyncConfig) -> Bool {
        let lhsFDroid = Dictionary(uniqueKeysWithValues: fdroidRepos.map { ($0.id, $0.normalizedForComparison()) })
        let rhsFDroid = Dictionary(uniqueKeysWithValues: other.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) })
        guard lhsFDroid == rhsFDroid else { return false }

        let lhsGit = Dictionary(uniqueKeysWithValues: gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) })
        let rhsGit = Dictionary(uniqueKeysWithValues: other.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) })
        guard lhsGit == rhsGit else { return false }

        return Set(ignoredPackages) == Set(other.ignoredPackages)
            && pinnedPackageSources == other.pinnedPackageSources
    }
}

public extension FDroidRepoConfig {
    func normalizedForComparison() -> FDroidRepoConfig {
        FDroidRepoConfig(
            id: id,
            name: name,
            url: url,
            fingerprintSha256: JARVerifier.normalizeFingerprint(fingerprintSha256),
            enabled: enabled,
            priority: priority
        )
    }
}

public extension GitReleaseAppConfig {
    func normalizedForComparison() -> GitReleaseAppConfig {
        GitReleaseAppConfig(
            id: id,
            provider: provider,
            displayName: displayName,
            repoUrl: repoUrl,
            owner: owner,
            repo: repo,
            assetFilterRegex: assetFilterRegex,
            includePrereleases: includePrereleases,
            pinnedPackageName: pinnedPackageName,
            pinnedSignerSha256: pinnedSignerSha256.map(JARVerifier.normalizeFingerprint),
            lastInstalledTag: lastInstalledTag,
            lastInstalledReleaseId: lastInstalledReleaseId,
            lastInstalledVersionCode: lastInstalledVersionCode,
            enabled: enabled
        )
    }
}

public struct FDroidRepoConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var url: String
    public var fingerprintSha256: String
    public var enabled: Bool
    public var priority: Int

    public init(
        id: String,
        name: String,
        url: String,
        fingerprintSha256: String,
        enabled: Bool = true,
        priority: Int = 0
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.fingerprintSha256 = fingerprintSha256
        self.enabled = enabled
        self.priority = priority
    }
}

public enum GitProviderKind: String, Codable, Equatable, Sendable {
    case github
    case gitlab
    case gitea
}

public struct GitReleaseAppConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var provider: GitProviderKind
    public var displayName: String
    public var repoUrl: String
    public var owner: String
    public var repo: String
    public var assetFilterRegex: String?
    public var includePrereleases: Bool
    public var pinnedPackageName: String?
    public var pinnedSignerSha256: String?
    public var lastInstalledTag: String?
    public var lastInstalledReleaseId: String?
    public var lastInstalledVersionCode: Int?
    public var enabled: Bool

    public init(
        id: String,
        provider: GitProviderKind,
        displayName: String,
        repoUrl: String,
        owner: String,
        repo: String,
        assetFilterRegex: String? = nil,
        includePrereleases: Bool = false,
        pinnedPackageName: String? = nil,
        pinnedSignerSha256: String? = nil,
        lastInstalledTag: String? = nil,
        lastInstalledReleaseId: String? = nil,
        lastInstalledVersionCode: Int? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.repoUrl = repoUrl
        self.owner = owner
        self.repo = repo
        self.assetFilterRegex = assetFilterRegex
        self.includePrereleases = includePrereleases
        self.pinnedPackageName = pinnedPackageName
        self.pinnedSignerSha256 = pinnedSignerSha256
        self.lastInstalledTag = lastInstalledTag
        self.lastInstalledReleaseId = lastInstalledReleaseId
        self.lastInstalledVersionCode = lastInstalledVersionCode
        self.enabled = enabled
    }
}
