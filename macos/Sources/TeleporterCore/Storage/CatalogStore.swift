import Foundation

/// The single entry point for reading and writing app data. Every operation is async and runs off the caller's actor.
/// Delegates to four internal repositories: `FDroidCatalogRepository`, `GitReleaseRepository`,
/// `PackagePreferencesRepository`, and `SyncStateRepository`.
public struct CatalogStore:
    FDroidCatalogRepositoryProtocol,
    GitReleaseRepositoryProtocol,
    PackagePreferencesRepositoryProtocol,
    SyncStateRepositoryProtocol
{
    public static let epochTimestamp = StorageMetadata.epochTimestamp

    private let fdroid: FDroidCatalogRepository
    private let gitReleases: GitReleaseRepository
    private let packagePreferences: PackagePreferencesRepository
    private let syncState: SyncStateRepository

    public init(database: AppDatabase, allowInsecureLoopback: Bool = false) {
        let fdroidRepo = FDroidCatalogRepository(database: database)
        let gitRepo = GitReleaseRepository(database: database)
        let prefsRepo = PackagePreferencesRepository(database: database)
        self.fdroid = fdroidRepo
        self.gitReleases = gitRepo
        self.packagePreferences = prefsRepo
        self.syncState = SyncStateRepository(
            database: database,
            fdroid: fdroidRepo,
            gitReleases: gitRepo,
            packagePreferences: prefsRepo,
            allowInsecureLoopback: allowInsecureLoopback
        )
    }

    // MARK: - F-Droid Catalog

    public func seedFDroidRepoIfEmpty(_ config: FDroidRepoConfig) async throws {
        try await fdroid.seedFDroidRepoIfEmpty(config)
    }

    public func upsertFDroidRepo(_ config: FDroidRepoConfig, updatedAt: Date = Date()) async throws {
        try await fdroid.upsertFDroidRepo(config, updatedAt: updatedAt)
    }

    public func listFDroidRepos() async throws -> [StoredFDroidRepo] {
        try await fdroid.listFDroidRepos()
    }

    public func setFDroidRepoEnabled(_ enabled: Bool, id: String, updatedAt: Date = Date()) async throws {
        try await fdroid.setFDroidRepoEnabled(enabled, id: id, updatedAt: updatedAt)
    }

    public func deleteFDroidRepo(id: String, updatedAt: Date = Date()) async throws {
        try await fdroid.deleteFDroidRepo(id: id, updatedAt: updatedAt)
    }

    public func fdroidSyncState(for repoId: String) async throws -> FDroidSyncState? {
        try await fdroid.fdroidSyncState(for: repoId)
    }

    public func saveFDroidIndex(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) async throws {
        try await fdroid.saveFDroidIndex(index, for: repoId, rawIndexV2Data: rawIndexV2Data, syncedAt: syncedAt)
    }

    public func searchFDroidApps(
        query: String,
        repoId: String? = nil,
        category: String? = nil,
        limit: Int = 100
    ) async throws -> [StoredFDroidApp] {
        try await fdroid.searchFDroidApps(query: query, repoId: repoId, category: category, limit: limit)
    }

    public func listCategories(repoId: String? = nil) async throws -> [String] {
        try await fdroid.listCategories(repoId: repoId)
    }

    public func fdroidApp(packageName: String, repoId: String) async throws -> StoredFDroidApp? {
        try await fdroid.fdroidApp(packageName: packageName, repoId: repoId)
    }

    public func fdroidMatches(forPackages packageNames: [String]) async throws -> [String: InstalledFDroidMatch] {
        try await fdroid.fdroidMatches(forPackages: packageNames)
    }

    public func versions(
        forPackage packageName: String,
        repoId: String? = nil
    ) async throws -> [FDroidPackageVersion] {
        try await fdroid.versions(forPackage: packageName, repoId: repoId)
    }

    static func buildFTS5MatchQuery(from raw: String) -> String? {
        FDroidCatalogRepository.buildFTS5MatchQuery(from: raw)
    }

    // MARK: - Tracked Git Release Apps

    public func upsertGitReleaseApp(_ config: GitReleaseAppConfig, updatedAt: Date = Date()) async throws {
        try await gitReleases.upsertGitReleaseApp(config, updatedAt: updatedAt)
    }

    public func listGitReleaseApps() async throws -> [StoredGitReleaseApp] {
        try await gitReleases.listGitReleaseApps()
    }

    public func gitReleaseApp(id: String) async throws -> StoredGitReleaseApp? {
        try await gitReleases.gitReleaseApp(id: id)
    }

    public func deleteGitReleaseApp(id: String, updatedAt: Date = Date()) async throws {
        try await gitReleases.deleteGitReleaseApp(id: id, updatedAt: updatedAt)
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        release: GitRelease?,
        checkedAt: Date = Date()
    ) async throws {
        try await gitReleases.updateGitReleaseCache(id: id, etag: etag, release: release, checkedAt: checkedAt)
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) async throws {
        try await gitReleases.updateGitReleaseCache(id: id, etag: etag, releases: releases, checkedAt: checkedAt)
    }

    public func updateGitReleaseSettings(
        id: String,
        assetFilterRegex: String?,
        includePrereleases: Bool,
        updatedAt: Date = Date()
    ) async throws {
        try await gitReleases.updateGitReleaseSettings(
            id: id,
            assetFilterRegex: assetFilterRegex,
            includePrereleases: includePrereleases,
            updatedAt: updatedAt
        )
    }

    public func updateGitInstallPin(
        id: String,
        packageName: String,
        signerSha256: String,
        tag: String,
        releaseId: String,
        versionCode: Int,
        updatedAt: Date = Date()
    ) async throws {
        try await gitReleases.updateGitInstallPin(
            id: id,
            packageName: packageName,
            signerSha256: signerSha256,
            tag: tag,
            releaseId: releaseId,
            versionCode: versionCode,
            updatedAt: updatedAt
        )
    }

    // MARK: - Package Preferences

    public func setIgnored(_ ignored: Bool, packageName: String, updatedAt: Date = Date()) async throws {
        try await packagePreferences.setIgnored(ignored, packageName: packageName, updatedAt: updatedAt)
    }

    public func listIgnoredPackages() async throws -> [String] {
        try await packagePreferences.listIgnoredPackages()
    }

    public func pinSource(_ sourceId: String?, forPackage packageName: String, updatedAt: Date = Date()) async throws {
        try await packagePreferences.pinSource(sourceId, forPackage: packageName, updatedAt: updatedAt)
    }

    public func listPinnedPackageSources() async throws -> [String: String] {
        try await packagePreferences.listPinnedPackageSources()
    }

    // MARK: - Sync State

    public func configUpdatedAt() async throws -> String? {
        try await syncState.configUpdatedAt()
    }

    public func lastSyncedConfig(forDeviceSerial serial: String) async throws -> SyncConfig? {
        try await syncState.lastSyncedConfig(forDeviceSerial: serial)
    }

    public func saveLastSyncedConfig(_ config: SyncConfig, forDeviceSerial serial: String) async throws {
        try await syncState.saveLastSyncedConfig(config, forDeviceSerial: serial)
    }

    public func exportSyncConfig(updatedAt: Date? = nil) async throws -> SyncConfig {
        try await syncState.exportSyncConfig(updatedAt: updatedAt)
    }

    public func importSyncConfig(_ config: SyncConfig) async throws {
        try await syncState.importSyncConfig(config)
    }
}
