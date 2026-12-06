import Foundation

/// Composite SQLite storage facade delegating to four focused repositories:
/// `FDroidCatalogRepository`, `GitReleaseRepository`, `PackagePreferencesRepository`, and `SyncStateRepository`.
public struct CatalogStore:
    FDroidCatalogRepositoryProtocol,
    GitReleaseRepositoryProtocol,
    PackagePreferencesRepositoryProtocol,
    SyncStateRepositoryProtocol
{
    public static let epochTimestamp = StorageMetadata.epochTimestamp

    public let fdroid: FDroidCatalogRepository
    public let gitReleases: GitReleaseRepository
    public let packagePreferences: PackagePreferencesRepository
    public let syncState: SyncStateRepository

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

    public func seedFDroidRepoIfEmpty(_ config: FDroidRepoConfig) throws {
        try fdroid.seedFDroidRepoIfEmpty(config)
    }

    public func upsertFDroidRepo(_ config: FDroidRepoConfig, updatedAt: Date = Date()) throws {
        try fdroid.upsertFDroidRepo(config, updatedAt: updatedAt)
    }

    public func listFDroidRepos() throws -> [StoredFDroidRepo] {
        try fdroid.listFDroidRepos()
    }

    public func listFDroidReposAsync() async throws -> [StoredFDroidRepo] {
        try await fdroid.listFDroidReposAsync()
    }

    public func deleteFDroidRepo(id: String, updatedAt: Date = Date()) throws {
        try fdroid.deleteFDroidRepo(id: id, updatedAt: updatedAt)
    }

    public func fdroidSyncState(for repoId: String) throws -> FDroidSyncState? {
        try fdroid.fdroidSyncState(for: repoId)
    }

    public func fdroidSyncStateAsync(for repoId: String) async throws -> FDroidSyncState? {
        try await fdroid.fdroidSyncStateAsync(for: repoId)
    }

    public func saveFDroidIndex(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) throws {
        try fdroid.saveFDroidIndex(index, for: repoId, rawIndexV2Data: rawIndexV2Data, syncedAt: syncedAt)
    }

    public func saveFDroidIndexAsync(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) async throws {
        try await fdroid.saveFDroidIndexAsync(index, for: repoId, rawIndexV2Data: rawIndexV2Data, syncedAt: syncedAt)
    }

    public func searchFDroidApps(
        query: String,
        repoId: String? = nil,
        category: String? = nil,
        limit: Int = 100
    ) throws -> [StoredFDroidApp] {
        try fdroid.searchFDroidApps(query: query, repoId: repoId, category: category, limit: limit)
    }

    public func searchFDroidAppsAsync(
        query: String,
        repoId: String? = nil,
        category: String? = nil,
        limit: Int = 100
    ) async throws -> [StoredFDroidApp] {
        try await fdroid.searchFDroidAppsAsync(query: query, repoId: repoId, category: category, limit: limit)
    }

    public func listCategories(repoId: String? = nil) throws -> [String] {
        try fdroid.listCategories(repoId: repoId)
    }

    public func listCategoriesAsync(repoId: String? = nil) async throws -> [String] {
        try await fdroid.listCategoriesAsync(repoId: repoId)
    }

    public func fdroidApp(packageName: String, repoId: String) throws -> StoredFDroidApp? {
        try fdroid.fdroidApp(packageName: packageName, repoId: repoId)
    }

    public func fdroidMatches(forPackages packageNames: [String]) throws -> [String: InstalledFDroidMatch] {
        try fdroid.fdroidMatches(forPackages: packageNames)
    }

    public func fdroidMatchesAsync(forPackages packageNames: [String]) async throws -> [String: InstalledFDroidMatch] {
        try await fdroid.fdroidMatchesAsync(forPackages: packageNames)
    }

    public func versions(
        forPackage packageName: String,
        repoId: String? = nil
    ) throws -> [FDroidPackageVersion] {
        try fdroid.versions(forPackage: packageName, repoId: repoId)
    }

    public func versionsAsync(
        forPackage packageName: String,
        repoId: String? = nil
    ) async throws -> [FDroidPackageVersion] {
        try await fdroid.versionsAsync(forPackage: packageName, repoId: repoId)
    }

    static func buildFTS5MatchQuery(from raw: String) -> String? {
        FDroidCatalogRepository.buildFTS5MatchQuery(from: raw)
    }

    // MARK: - Tracked Git Release Apps

    public func upsertGitReleaseApp(_ config: GitReleaseAppConfig, updatedAt: Date = Date()) throws {
        try gitReleases.upsertGitReleaseApp(config, updatedAt: updatedAt)
    }

    public func listGitReleaseApps() throws -> [StoredGitReleaseApp] {
        try gitReleases.listGitReleaseApps()
    }

    public func listGitReleaseAppsAsync() async throws -> [StoredGitReleaseApp] {
        try await gitReleases.listGitReleaseAppsAsync()
    }

    public func gitReleaseApp(id: String) throws -> StoredGitReleaseApp? {
        try gitReleases.gitReleaseApp(id: id)
    }

    public func gitReleaseAppAsync(id: String) async throws -> StoredGitReleaseApp? {
        try await gitReleases.gitReleaseAppAsync(id: id)
    }

    public func deleteGitReleaseApp(id: String, updatedAt: Date = Date()) throws {
        try gitReleases.deleteGitReleaseApp(id: id, updatedAt: updatedAt)
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        release: GitRelease?,
        checkedAt: Date = Date()
    ) throws {
        try gitReleases.updateGitReleaseCache(id: id, etag: etag, release: release, checkedAt: checkedAt)
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) throws {
        try gitReleases.updateGitReleaseCache(id: id, etag: etag, releases: releases, checkedAt: checkedAt)
    }

    public func updateGitReleaseCacheAsync(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) async throws {
        try await gitReleases.updateGitReleaseCacheAsync(id: id, etag: etag, releases: releases, checkedAt: checkedAt)
    }

    public func updateGitInstallPin(
        id: String,
        packageName: String,
        signerSha256: String,
        tag: String,
        releaseId: String,
        versionCode: Int,
        updatedAt: Date = Date()
    ) throws {
        try gitReleases.updateGitInstallPin(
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

    public func setIgnored(_ ignored: Bool, packageName: String, updatedAt: Date = Date()) throws {
        try packagePreferences.setIgnored(ignored, packageName: packageName, updatedAt: updatedAt)
    }

    public func listIgnoredPackages() throws -> [String] {
        try packagePreferences.listIgnoredPackages()
    }

    public func listIgnoredPackagesAsync() async throws -> [String] {
        try await packagePreferences.listIgnoredPackagesAsync()
    }

    public func pinSource(_ sourceId: String?, forPackage packageName: String, updatedAt: Date = Date()) throws {
        try packagePreferences.pinSource(sourceId, forPackage: packageName, updatedAt: updatedAt)
    }

    public func listPinnedPackageSources() throws -> [String: String] {
        try packagePreferences.listPinnedPackageSources()
    }

    public func listPinnedPackageSourcesAsync() async throws -> [String: String] {
        try await packagePreferences.listPinnedPackageSourcesAsync()
    }

    // MARK: - Sync State

    public func configUpdatedAt() throws -> String? {
        try syncState.configUpdatedAt()
    }

    public func lastSyncedConfig(forDeviceSerial serial: String) throws -> SyncConfig? {
        try syncState.lastSyncedConfig(forDeviceSerial: serial)
    }

    public func lastSyncedConfigAsync(forDeviceSerial serial: String) async throws -> SyncConfig? {
        try await syncState.lastSyncedConfigAsync(forDeviceSerial: serial)
    }

    public func saveLastSyncedConfig(_ config: SyncConfig, forDeviceSerial serial: String) throws {
        try syncState.saveLastSyncedConfig(config, forDeviceSerial: serial)
    }

    public func saveLastSyncedConfigAsync(_ config: SyncConfig, forDeviceSerial serial: String) async throws {
        try await syncState.saveLastSyncedConfigAsync(config, forDeviceSerial: serial)
    }

    public func exportSyncConfig(updatedAt: Date? = nil) throws -> SyncConfig {
        try syncState.exportSyncConfig(updatedAt: updatedAt)
    }

    public func exportSyncConfigAsync(updatedAt: Date? = nil) async throws -> SyncConfig {
        try await syncState.exportSyncConfigAsync(updatedAt: updatedAt)
    }

    public func importSyncConfig(_ config: SyncConfig) throws {
        try syncState.importSyncConfig(config)
    }

    public func importSyncConfigAsync(_ config: SyncConfig) async throws {
        try await syncState.importSyncConfigAsync(config)
    }
}
