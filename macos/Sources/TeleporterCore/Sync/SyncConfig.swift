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
        let lhsFDroid = Dictionary(
            fdroidRepos.map { ($0.id, $0.normalizedForComparison()) },
            uniquingKeysWith: { _, latest in latest }
        )
        let rhsFDroid = Dictionary(
            other.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) },
            uniquingKeysWith: { _, latest in latest }
        )
        guard lhsFDroid == rhsFDroid else { return false }

        let lhsGit = Dictionary(
            gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) },
            uniquingKeysWith: { _, latest in latest }
        )
        let rhsGit = Dictionary(
            other.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) },
            uniquingKeysWith: { _, latest in latest }
        )
        guard lhsGit == rhsGit else { return false }

        return Set(ignoredPackages) == Set(other.ignoredPackages)
            && pinnedPackageSources == other.pinnedPackageSources
    }
}

public enum SyncConfigValidationError: Error, Equatable, Sendable, LocalizedError {
    case invalidField(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidField(message):
            return message
        }
    }
}

/// Validates `SyncConfig` payloads strictly against `shared/protocol/sync-config.schema.json`.
public enum SyncConfigValidator {
    private static let allowedTopLevelKeys: Set<String> = [
        "schemaVersion", "updatedAt", "fdroidRepos", "gitReleaseApps", "ignoredPackages", "pinnedPackageSources",
    ]
    private static let allowedFDroidKeys: Set<String> = [
        "id", "name", "url", "fingerprintSha256", "enabled", "priority",
    ]
    private static let allowedGitKeys: Set<String> = [
        "id", "provider", "displayName", "repoUrl", "owner", "repo",
        "assetFilterRegex", "includePrereleases", "pinnedPackageName", "pinnedSignerSha256",
        "lastInstalledTag", "lastInstalledReleaseId", "lastInstalledVersionCode", "enabled",
    ]

    public static func isValidRepoSlug(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment.count <= 128, segment != ".", segment != ".." else {
            return false
        }
        return segment.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }

    public static func isValidPackageName(_ name: String) -> Bool {
        name.range(of: #"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$"#, options: .regularExpression) != nil
    }

    public static func isValidSha256Hex(_ hex: String) -> Bool {
        hex.range(of: #"^[0-9A-Fa-f]{64}$"#, options: .regularExpression) != nil
    }

    /// The revision comes from the device and is passed back on an `adb shell` command line,
    /// so only characters that are inert in a shell are accepted.
    static func isValidConfigRevision(_ revision: String) -> Bool {
        revision.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
    }

    public static func isValidSocketName(_ name: String) -> Bool {
        name.range(of: #"^teleporter_sync_[0-9a-f]{16,64}$"#, options: .regularExpression) != nil
    }

    /// Decodes a remote `SyncConfig` JSON payload while enforcing `additionalProperties: false`
    /// and all schema constraints.
    public static func decodeAndValidate(from data: Data, allowInsecureLoopback: Bool = false) throws -> SyncConfig {
        try rejectUnknownKeys(in: data)
        let config = try JSONDecoder().decode(SyncConfig.self, from: data)
        try validate(config, allowInsecureLoopback: allowInsecureLoopback)
        return config
    }

    public static func validate(_ config: SyncConfig, allowInsecureLoopback: Bool = false) throws {
        guard config.schemaVersion == 1 else {
            throw SyncConfigValidationError.invalidField("Unsupported schemaVersion: \(config.schemaVersion)")
        }
        guard SyncTimestampParser.parse(config.updatedAt) != nil else {
            throw SyncConfigValidationError.invalidField("Invalid updatedAt timestamp: \(config.updatedAt)")
        }

        var seenFDroidIds = Set<String>()
        for repo in config.fdroidRepos {
            guard !repo.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, repo.id.count <= 128 else {
                throw SyncConfigValidationError.invalidField("Invalid fdroidRepos id: \(repo.id)")
            }
            guard seenFDroidIds.insert(repo.id).inserted else {
                throw SyncConfigValidationError.invalidField("Duplicate fdroidRepos id: \(repo.id)")
            }
            guard !repo.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, repo.name.count <= 128 else {
                throw SyncConfigValidationError.invalidField("Invalid fdroidRepos name for \(repo.id)")
            }
            _ = try requireAllowedURL(repo.url, field: "fdroidRepos.url", allowInsecureLoopback: allowInsecureLoopback)
            let normalizedFp = CertificateFingerprint.normalize(repo.fingerprintSha256)
            guard isValidSha256Hex(normalizedFp) else {
                throw SyncConfigValidationError.invalidField("Invalid fdroidRepos fingerprintSha256 for \(repo.id)")
            }
            guard repo.priority >= 0 else {
                throw SyncConfigValidationError.invalidField("Negative fdroidRepos priority for \(repo.id)")
            }
        }

        var seenGitIds = Set<String>()
        for app in config.gitReleaseApps {
            guard !app.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, app.id.count <= 128 else {
                throw SyncConfigValidationError.invalidField("Invalid gitReleaseApps id: \(app.id)")
            }
            guard seenGitIds.insert(app.id).inserted else {
                throw SyncConfigValidationError.invalidField("Duplicate gitReleaseApps id: \(app.id)")
            }
            guard !app.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, app.displayName.count <= 128 else {
                throw SyncConfigValidationError.invalidField("Invalid gitReleaseApps displayName for \(app.id)")
            }
            let repoURL = try requireAllowedURL(app.repoUrl, field: "gitReleaseApps.repoUrl", allowInsecureLoopback: false)
            guard isValidRepoSlug(app.owner), isValidRepoSlug(app.repo) else {
                throw SyncConfigValidationError.invalidField("Invalid gitReleaseApps owner/repo for \(app.id)")
            }
            if app.provider == .github {
                guard repoURL.host?.lowercased() == "github.com" else {
                    throw SyncConfigValidationError.invalidField("GitHub repoUrl must use github.com for \(app.id)")
                }
                let pathParts = repoURL.path.split(separator: "/").map(String.init)
                let repoPart = pathParts.count >= 2 ? pathParts[1].replacingOccurrences(of: ".git", with: "") : ""
                guard pathParts.count >= 2,
                      pathParts[0].caseInsensitiveCompare(app.owner) == .orderedSame,
                      repoPart.caseInsensitiveCompare(app.repo) == .orderedSame else {
                    throw SyncConfigValidationError.invalidField("GitHub repoUrl does not match owner/repo for \(app.id)")
                }
            }
            if let pattern = app.assetFilterRegex {
                guard pattern.count <= 256 else {
                    throw SyncConfigValidationError.invalidField("assetFilterRegex exceeds 256 chars for \(app.id)")
                }
                do {
                    _ = try NSRegularExpression(pattern: pattern)
                } catch {
                    throw SyncConfigValidationError.invalidField("Invalid assetFilterRegex for \(app.id): \(error.localizedDescription)")
                }
            }
            if let pkg = app.pinnedPackageName {
                guard isValidPackageName(pkg) else {
                    throw SyncConfigValidationError.invalidField("Invalid pinnedPackageName for \(app.id): \(pkg)")
                }
            }
            if let signer = app.pinnedSignerSha256 {
                guard isValidSha256Hex(CertificateFingerprint.normalize(signer)) else {
                    throw SyncConfigValidationError.invalidField("Invalid pinnedSignerSha256 for \(app.id)")
                }
            }
            if let tag = app.lastInstalledTag, tag.count > 128 {
                throw SyncConfigValidationError.invalidField("lastInstalledTag exceeds 128 chars for \(app.id)")
            }
            if let relId = app.lastInstalledReleaseId, relId.count > 128 {
                throw SyncConfigValidationError.invalidField("lastInstalledReleaseId exceeds 128 chars for \(app.id)")
            }
            if let code = app.lastInstalledVersionCode, code < 1 {
                throw SyncConfigValidationError.invalidField("lastInstalledVersionCode must be >= 1 for \(app.id)")
            }
        }

        var seenIgnored = Set<String>()
        for pkg in config.ignoredPackages {
            guard isValidPackageName(pkg) else {
                throw SyncConfigValidationError.invalidField("Invalid ignoredPackages entry: \(pkg)")
            }
            guard seenIgnored.insert(pkg).inserted else {
                throw SyncConfigValidationError.invalidField("Duplicate ignoredPackages entry: \(pkg)")
            }
        }

        for (pkg, sourceId) in config.pinnedPackageSources {
            guard isValidPackageName(pkg) else {
                throw SyncConfigValidationError.invalidField("Invalid pinnedPackageSources package key: \(pkg)")
            }
            guard !sourceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, sourceId.count <= 128 else {
                throw SyncConfigValidationError.invalidField("Invalid pinnedPackageSources target for \(pkg)")
            }
        }
    }

    private static func requireAllowedURL(_ raw: String, field: String, allowInsecureLoopback: Bool) throws -> URL {
        guard let url = URL(string: raw),
              TeleporterURLSession.isAllowedURL(url, allowInsecureLoopback: allowInsecureLoopback) else {
            throw SyncConfigValidationError.invalidField("\(field) must be a valid https:// URL: \(raw)")
        }
        return url
    }

    private static func rejectUnknownKeys(in data: Data) throws {
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        guard let root = obj as? [String: Any] else {
            throw SyncConfigValidationError.invalidField("SyncConfig root must be a JSON object")
        }
        let unknownTop = Set(root.keys).subtracting(allowedTopLevelKeys)
        if !unknownTop.isEmpty {
            throw SyncConfigValidationError.invalidField("Unknown SyncConfig keys: \(unknownTop.sorted().joined(separator: ", "))")
        }
        if let repos = root["fdroidRepos"] as? [[String: Any]] {
            for repo in repos {
                let unknown = Set(repo.keys).subtracting(allowedFDroidKeys)
                if !unknown.isEmpty {
                    throw SyncConfigValidationError.invalidField("Unknown fdroidRepos keys: \(unknown.sorted().joined(separator: ", "))")
                }
            }
        }
        if let apps = root["gitReleaseApps"] as? [[String: Any]] {
            for app in apps {
                let unknown = Set(app.keys).subtracting(allowedGitKeys)
                if !unknown.isEmpty {
                    throw SyncConfigValidationError.invalidField("Unknown gitReleaseApps keys: \(unknown.sorted().joined(separator: ", "))")
                }
            }
        }
    }
}

public extension FDroidRepoConfig {
    func normalizedForComparison() -> FDroidRepoConfig {
        FDroidRepoConfig(
            id: id,
            name: name,
            url: url,
            fingerprintSha256: CertificateFingerprint.normalize(fingerprintSha256),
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
            pinnedSignerSha256: pinnedSignerSha256.map(CertificateFingerprint.normalize),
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

public extension GitReleaseAppConfig {
    /// Whether the `lastInstalled…` fields can describe this phone's copy of the app. They are shared by every phone
    /// that syncs, so they may record an install made on another one.
    func lastInstallApplies(to installed: InstalledPackageInfo) -> Bool {
        guard let lastInstalledVersionCode else { return true }
        return installed.versionCode >= Int64(lastInstalledVersionCode)
    }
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
