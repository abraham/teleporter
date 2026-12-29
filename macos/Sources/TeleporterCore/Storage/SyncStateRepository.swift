import Foundation
import GRDB

public protocol SyncStateRepositoryProtocol: Sendable {
    func configUpdatedAt() async throws -> String?
    func lastSyncedConfig(forDeviceSerial serial: String) async throws -> SyncConfig?
    func saveLastSyncedConfig(_ config: SyncConfig, forDeviceSerial serial: String) async throws
    func exportSyncConfig(updatedAt: Date?) async throws -> SyncConfig
    /// Atomically reads the current configuration, passes it to `update`, and saves the returned `config`
    /// (or saves nothing when it is `nil`). No other write can land between the read and the save.
    func updateSyncConfig<Result: Sendable>(
        _ update: @escaping @Sendable (SyncConfig) throws -> (config: SyncConfig?, result: Result)
    ) async throws -> Result
}

/// GRDB-backed repository for `SyncConfig` export/import and per-device sync baseline snapshots.
struct SyncStateRepository: SyncStateRepositoryProtocol {
    private let database: AppDatabase
    private let allowInsecureLoopback: Bool

    init(
        database: AppDatabase,
        allowInsecureLoopback: Bool = false
    ) {
        self.database = database
        self.allowInsecureLoopback = allowInsecureLoopback
    }

    func configUpdatedAt() async throws -> String? {
        try await database.read { db in
            try Self.fetchConfigUpdatedAt(in: db)
        }
    }

    func lastSyncedConfig(forDeviceSerial serial: String) async throws -> SyncConfig? {
        let raw: String? = try await database.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_metadata WHERE key = ?",
                arguments: [StorageMetadata.lastSyncedConfigPrefix + serial]
            )
        }
        return Self.decodeSyncConfig(raw)
    }

    func saveLastSyncedConfig(_ config: SyncConfig, forDeviceSerial serial: String) async throws {
        let data = try JSONEncoder().encode(config)
        guard let jsonString = String(data: data, encoding: .utf8) else { return }
        try await database.write { db in
            try Self.writeLastSyncedConfig(jsonString, serial: serial, in: db)
        }
    }

    func exportSyncConfig(updatedAt: Date? = nil) async throws -> SyncConfig {
        try await database.read { db in
            try Self.fetchSyncConfig(updatedAt: updatedAt, in: db)
        }
    }

    func updateSyncConfig<Result: Sendable>(
        _ update: @escaping @Sendable (SyncConfig) throws -> (config: SyncConfig?, result: Result)
    ) async throws -> Result {
        let allowInsecureLoopback = self.allowInsecureLoopback
        return try await database.write { db in
            let (config, result) = try update(Self.fetchSyncConfig(updatedAt: nil, in: db))
            if let config {
                try SyncConfigValidator.validate(config, allowInsecureLoopback: allowInsecureLoopback)
                try Self.writeImportSyncConfig(config, in: db)
            }
            return result
        }
    }

    /// Replaces the local configuration outright, discarding anything not in `config`.
    /// Sync must use `updateSyncConfig` instead so it merges with the current configuration.
    func importSyncConfig(_ config: SyncConfig) async throws {
        try await updateSyncConfig { _ in (config, ()) }
    }

    // MARK: - Private Helpers

    private static func fetchSyncConfig(updatedAt: Date?, in db: Database) throws -> SyncConfig {
        SyncConfig(
            schemaVersion: 1,
            updatedAt: try updatedAt.map(SyncTimestampParser.format)
                ?? fetchConfigUpdatedAt(in: db)
                ?? StorageMetadata.epochTimestamp,
            fdroidRepos: try FDroidCatalogRepository.fetchFDroidRepos(in: db).map(\.config),
            gitReleaseApps: try GitReleaseRepository.fetchGitReleaseApps(in: db).map(\.config),
            ignoredPackages: try PackagePreferencesRepository.fetchIgnoredPackages(in: db),
            pinnedPackageSources: try PackagePreferencesRepository.fetchPinnedSources(in: db)
        )
    }

    private static func fetchConfigUpdatedAt(in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT value FROM sync_metadata WHERE key = ?",
            arguments: [StorageMetadata.configUpdatedAtKey]
        )
    }

    private static func decodeSyncConfig(_ raw: String?) -> SyncConfig? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SyncConfig.self, from: data)
    }

    private static func writeLastSyncedConfig(_ jsonString: String, serial: String, in db: Database) throws {
        try db.execute(
            sql: """
            INSERT INTO sync_metadata (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [StorageMetadata.lastSyncedConfigPrefix + serial, jsonString]
        )
    }

    private static func writeImportSyncConfig(_ config: SyncConfig, in db: Database) throws {
        let incomingRepoIds = Set(config.fdroidRepos.map(\.id))
        let existingRepoIds = try String.fetchAll(db, sql: "SELECT id FROM fdroid_repos")
        for oldId in existingRepoIds where !incomingRepoIds.contains(oldId) {
            try db.execute(sql: "DELETE FROM fdroid_repos WHERE id = ?", arguments: [oldId])
        }
        for repo in config.fdroidRepos {
            try db.execute(
                sql: """
                INSERT INTO fdroid_repos (id, name, url, fingerprint_sha256, enabled, priority)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    url = excluded.url,
                    fingerprint_sha256 = excluded.fingerprint_sha256,
                    enabled = excluded.enabled,
                    priority = excluded.priority
                """,
                arguments: [
                    repo.id,
                    repo.name,
                    repo.url,
                    CertificateFingerprint.normalize(repo.fingerprintSha256),
                    repo.enabled,
                    repo.priority,
                ]
            )
        }

        let incomingGitIds = Set(config.gitReleaseApps.map(\.id))
        let existingGitIds = try String.fetchAll(db, sql: "SELECT id FROM git_release_apps")
        for oldId in existingGitIds where !incomingGitIds.contains(oldId) {
            try db.execute(sql: "DELETE FROM git_release_apps WHERE id = ?", arguments: [oldId])
        }
        for app in config.gitReleaseApps {
            try db.execute(
                sql: """
                INSERT INTO git_release_apps (
                    id, provider, display_name, repo_url, owner, repo,
                    asset_filter_regex, include_prereleases,
                    pinned_package_name, pinned_signer_sha256,
                    last_installed_tag, last_installed_release_id, last_installed_version_code,
                    enabled
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    provider = excluded.provider,
                    display_name = excluded.display_name,
                    repo_url = excluded.repo_url,
                    owner = excluded.owner,
                    repo = excluded.repo,
                    asset_filter_regex = excluded.asset_filter_regex,
                    include_prereleases = excluded.include_prereleases,
                    pinned_package_name = excluded.pinned_package_name,
                    pinned_signer_sha256 = excluded.pinned_signer_sha256,
                    last_installed_tag = excluded.last_installed_tag,
                    last_installed_release_id = excluded.last_installed_release_id,
                    last_installed_version_code = excluded.last_installed_version_code,
                    enabled = excluded.enabled
                """,
                arguments: [
                    app.id,
                    app.provider.rawValue,
                    app.displayName,
                    app.repoUrl,
                    app.owner,
                    app.repo,
                    app.assetFilterRegex,
                    app.includePrereleases,
                    app.pinnedPackageName,
                    app.pinnedSignerSha256.map(CertificateFingerprint.normalize),
                    app.lastInstalledTag,
                    app.lastInstalledReleaseId,
                    app.lastInstalledVersionCode,
                    app.enabled,
                ]
            )
        }

        try db.execute(sql: "DELETE FROM ignored_packages")
        for pkg in config.ignoredPackages {
            try db.execute(sql: "INSERT OR IGNORE INTO ignored_packages (package_name) VALUES (?)", arguments: [pkg])
        }

        try db.execute(sql: "DELETE FROM pinned_package_sources")
        for (pkg, sourceId) in config.pinnedPackageSources {
            try db.execute(
                sql: "INSERT INTO pinned_package_sources (package_name, source_id) VALUES (?, ?)",
                arguments: [pkg, sourceId]
            )
        }

        try StorageMetadata.setConfigUpdatedAt(config.updatedAt, in: db)
    }
}
