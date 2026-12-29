import Foundation

public struct CompanionReleaseSource: Equatable, Sendable {
    public static let defaultOwner = "abraham"
    public static let defaultRepo = "teleporter"
    public static let packageName = CompanionSyncClient.companionPackageName
    public static let defaultAssetRegex = #"teleporter-companion.*\.apk$"#

    public let owner: String
    public let repo: String
    public let assetFilterRegex: String
    public let expectedSignerSha256: String?
    public let includePrereleases: Bool

    public init(
        owner: String = defaultOwner,
        repo: String = defaultRepo,
        assetFilterRegex: String = defaultAssetRegex,
        expectedSignerSha256: String? = nil,
        includePrereleases: Bool = false
    ) {
        self.owner = owner
        self.repo = repo
        self.assetFilterRegex = assetFilterRegex
        self.expectedSignerSha256 = expectedSignerSha256
        self.includePrereleases = includePrereleases
    }

    public var repoURL: String {
        "https://github.com/\(owner)/\(repo)"
    }

    public static func fromSlug(_ slug: String) -> CompanionReleaseSource {
        let parts = slug
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
        return CompanionReleaseSource(
            owner: parts.count == 2 && !parts[0].isEmpty ? parts[0] : defaultOwner,
            repo: parts.count == 2 && !parts[1].isEmpty ? parts[1] : defaultRepo
        )
    }

    public func asGitReleaseAppConfig(
        existing: GitReleaseAppConfig? = nil
    ) -> GitReleaseAppConfig {
        GitReleaseAppConfig(
            id: CompanionInstallerService.trackedAppId,
            provider: .github,
            displayName: "Teleporter Companion",
            repoUrl: repoURL,
            owner: owner,
            repo: repo,
            assetFilterRegex: assetFilterRegex,
            includePrereleases: includePrereleases,
            pinnedPackageName: Self.packageName,
            pinnedSignerSha256: expectedSignerSha256 ?? existing?.pinnedSignerSha256,
            lastInstalledTag: existing?.lastInstalledTag,
            lastInstalledReleaseId: existing?.lastInstalledReleaseId,
            lastInstalledVersionCode: existing?.lastInstalledVersionCode,
            enabled: true
        )
    }
}

public enum CompanionAvailability: Equatable, Sendable {
    case notInstalled(release: GitRelease?, asset: GitReleaseAsset?)
    case upToDate(installed: InstalledPackageInfo, latestTag: String?)
    case updateAvailable(installed: InstalledPackageInfo, release: GitRelease, asset: GitReleaseAsset)
}

public enum CompanionInstallError: Error, Equatable, Sendable {
    case noReleaseWithCompanionAPK
}

/// Manages checking, one-click installing, and updating `studio.teleporter.companion`
/// directly from Teleporter's GitHub Releases (and tracking it in `CatalogStore` for Update All).
public struct CompanionInstallerService: Sendable {
    public static let trackedAppId = "teleporter-companion"

    private let source: CompanionReleaseSource
    private let releaseProvider: any GitReleaseProvider
    private let installCoordinator: APKInstallCoordinator
    private let catalogStore: CatalogStore

    public init(
        source: CompanionReleaseSource = CompanionReleaseSource(),
        releaseProvider: any GitReleaseProvider = GitHubReleaseProvider(),
        installCoordinator: APKInstallCoordinator,
        catalogStore: CatalogStore
    ) {
        self.source = source
        self.releaseProvider = releaseProvider
        self.installCoordinator = installCoordinator
        self.catalogStore = catalogStore
    }

    public func checkAvailability(
        installed: InstalledPackageInfo?,
        supportedABIs: [String]
    ) async throws -> CompanionAvailability {
        let fetched = try await releaseProvider.latestCompatibleRelease(
            owner: source.owner,
            repo: source.repo,
            includePrereleases: source.includePrereleases,
            etag: nil,
            supportedABIs: supportedABIs,
            assetFilterRegex: source.assetFilterRegex
        )

        let latestRelease: GitRelease?
        let latestAsset: GitReleaseAsset?
        switch fetched {
        case let .found(release, asset, _, _):
            latestRelease = release
            latestAsset = asset
        case .notModified, .noCompatibleRelease:
            latestRelease = nil
            latestAsset = nil
        }

        guard let installed else {
            return .notInstalled(release: latestRelease, asset: latestAsset)
        }

        guard let release = latestRelease, let asset = latestAsset else {
            return .upToDate(installed: installed, latestTag: nil)
        }

        let existingCfg = try? await catalogStore.gitReleaseApp(id: Self.trackedAppId)?.config
        let isNewer: Bool = {
            if let lastId = existingCfg?.lastInstalledReleaseId, lastId == release.id {
                return false
            }
            if let candidateSemVer = VersionComparator.parse(release.tagName),
               let installedSemVer = VersionComparator.parse(installed.versionName) {
                return candidateSemVer > installedSemVer
            }
            return VersionComparator.normalizeTag(release.tagName) != VersionComparator.normalizeTag(installed.versionName)
        }()

        if isNewer {
            return .updateAvailable(installed: installed, release: release, asset: asset)
        }
        return .upToDate(installed: installed, latestTag: release.tagName)
    }

    /// One-click installs or updates Teleporter Companion from GitHub Releases and registers it
    /// in `CatalogStore` so subsequent releases are handled automatically by Update All.
    public func installOrUpdate(
        serial: String,
        deviceProperties: AndroidDeviceProperties? = nil,
        installed: InstalledPackageInfo? = nil,
        onStage: @escaping @Sendable (APKInstallStage) -> Void = { _ in },
        confirmTOFU: @escaping @Sendable (TOFUPinDecision) async -> Bool
    ) async throws -> APKInspectionResult {
        let abis = (deviceProperties?.supportedABIs.isEmpty == false)
            ? deviceProperties!.supportedABIs
            : ["arm64-v8a"]

        let fetched = try await releaseProvider.latestCompatibleRelease(
            owner: source.owner,
            repo: source.repo,
            includePrereleases: source.includePrereleases,
            etag: nil,
            supportedABIs: abis,
            assetFilterRegex: source.assetFilterRegex
        )

        guard case let .found(release, asset, etag, _) = fetched else {
            throw CompanionInstallError.noReleaseWithCompanionAPK
        }

        let existingCfg = try? await catalogStore.gitReleaseApp(id: Self.trackedAppId)?.config
        let cfg = source.asGitReleaseAppConfig(existing: existingCfg)
        try await catalogStore.upsertGitReleaseApp(cfg)
        try await catalogStore.updateGitReleaseCache(id: cfg.id, etag: etag, release: release)

        return try await installCoordinator.installGitReleaseAsset(
            app: cfg,
            release: release,
            asset: asset,
            serial: serial,
            deviceProperties: deviceProperties,
            installedPackage: installed,
            onStage: onStage,
            confirmTOFU: confirmTOFU
        )
    }
}
