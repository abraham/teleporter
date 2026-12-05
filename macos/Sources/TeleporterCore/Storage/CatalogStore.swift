import Foundation
import GRDB

public struct StoredFDroidRepo: Equatable, Identifiable, Sendable {
    public let config: FDroidRepoConfig
    public let lastTimestamp: Int64?
    public let lastSyncedAt: String?

    public var id: String { config.id }
}

public struct StoredFDroidApp: Equatable, Identifiable, Sendable {
    public let repoId: String
    public let packageName: String
    public let name: String
    public let summary: String
    public let description: String
    public let license: String?
    public let categories: [String]
    public let sourceCode: String?
    public let iconPath: String?
    public let screenshots: [String]
    public let added: Int64?
    public let lastUpdated: Int64?

    public var id: String { "\(repoId)::\(packageName)" }

    public init(
        repoId: String,
        packageName: String,
        name: String,
        summary: String,
        description: String,
        license: String? = nil,
        categories: [String] = [],
        sourceCode: String? = nil,
        iconPath: String? = nil,
        screenshots: [String] = [],
        added: Int64? = nil,
        lastUpdated: Int64? = nil
    ) {
        self.repoId = repoId
        self.packageName = packageName
        self.name = name
        self.summary = summary
        self.description = description
        self.license = license
        self.categories = categories
        self.sourceCode = sourceCode
        self.iconPath = iconPath
        self.screenshots = screenshots
        self.added = added
        self.lastUpdated = lastUpdated
    }
}

public struct StoredGitReleaseApp: Equatable, Identifiable, Sendable {
    public let config: GitReleaseAppConfig
    public let etag: String?
    public let latestRelease: GitRelease?
    public let recentReleases: [GitRelease]
    public let lastCheckedAt: String?

    public var id: String { config.id }

    public init(
        config: GitReleaseAppConfig,
        etag: String? = nil,
        latestRelease: GitRelease? = nil,
        recentReleases: [GitRelease]? = nil,
        lastCheckedAt: String? = nil
    ) {
        self.config = config
        self.etag = etag
        self.latestRelease = latestRelease
        if let recentReleases, !recentReleases.isEmpty {
            self.recentReleases = recentReleases
        } else if let latestRelease {
            self.recentReleases = [latestRelease]
        } else {
            self.recentReleases = []
        }
        self.lastCheckedAt = lastCheckedAt
    }
}

public struct InstalledFDroidMatch: Equatable, Sendable {
    public let repo: FDroidRepoConfig
    public let app: StoredFDroidApp
    public let signerSha256s: [String]
}

/// High-level SQLite catalog, tracked-repo, FTS5 search, and `SyncConfig` persistence store.
public struct CatalogStore: Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    // MARK: - F-Droid Repositories & Catalog

    public static let epochTimestamp = "1970-01-01T00:00:00Z"
    private static let configUpdatedAtKey = "config_updated_at"
    private static let lastSyncedConfigPrefix = "last_synced_config::"

    /// Inserts a default F-Droid repository only when none exist yet, without bumping `config_updated_at`
    /// so an untouched fresh install does not override an already-configured companion device.
    public func seedFDroidRepoIfEmpty(_ config: FDroidRepoConfig) throws {
        try database.writer.write { db in
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fdroid_repos") ?? 0
            guard count == 0 else { return }
            try db.execute(
                sql: """
                INSERT INTO fdroid_repos (id, name, url, fingerprint_sha256, enabled, priority)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    config.id,
                    config.name,
                    config.url,
                    JARVerifier.normalizeFingerprint(config.fingerprintSha256),
                    config.enabled,
                    config.priority,
                ]
            )
        }
    }

    public func upsertFDroidRepo(_ config: FDroidRepoConfig, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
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
                    config.id,
                    config.name,
                    config.url,
                    JARVerifier.normalizeFingerprint(config.fingerprintSha256),
                    config.enabled,
                    config.priority,
                ]
            )
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    public func listFDroidRepos() throws -> [StoredFDroidRepo] {
        try database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, name, url, fingerprint_sha256, enabled, priority, last_timestamp, last_synced_at FROM fdroid_repos ORDER BY priority ASC, name ASC"
            )
            return rows.map { row in
                StoredFDroidRepo(
                    config: FDroidRepoConfig(
                        id: row["id"],
                        name: row["name"],
                        url: row["url"],
                        fingerprintSha256: row["fingerprint_sha256"],
                        enabled: row["enabled"],
                        priority: row["priority"]
                    ),
                    lastTimestamp: row["last_timestamp"],
                    lastSyncedAt: row["last_synced_at"]
                )
            }
        }
    }

    public func deleteFDroidRepo(id: String, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM fdroid_repos WHERE id = ?", arguments: [id])
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    public func fdroidSyncState(for repoId: String) throws -> FDroidSyncState? {
        try database.writer.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT last_timestamp, raw_index_v2 FROM fdroid_repos WHERE id = ?",
                arguments: [repoId]
            ),
            let ts: Int64 = row["last_timestamp"] else {
                return nil
            }
            let rawData: Data? = row["raw_index_v2"]
            return FDroidSyncState(timestamp: ts, rawIndexV2Data: rawData)
        }
    }

    /// Replaces the cached catalog for `repoId` in a single transaction, updating FTS5 via triggers.
    public func saveFDroidIndex(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) throws {
        try database.writer.write { db in
            try Self.writeFDroidIndex(
                index,
                for: repoId,
                rawIndexV2Data: rawIndexV2Data,
                syncedAt: syncedAt,
                in: db
            )
        }
    }

    /// Asynchronously replaces the cached catalog for `repoId` off the caller's actor.
    public func saveFDroidIndexAsync(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) async throws {
        try await database.writer.write { db in
            try Self.writeFDroidIndex(
                index,
                for: repoId,
                rawIndexV2Data: rawIndexV2Data,
                syncedAt: syncedAt,
                in: db
            )
        }
    }

    private static func writeFDroidIndex(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date,
        in db: Database
    ) throws {
        let isoNow = Self.iso8601String(from: syncedAt)
        let encoder = JSONEncoder()

        try db.execute(
            sql: "UPDATE fdroid_repos SET last_timestamp = ?, raw_index_v2 = ?, last_synced_at = ? WHERE id = ?",
            arguments: [index.timestamp, rawIndexV2Data, isoNow, repoId]
        )

        // Deleting repo's apps cascades to fdroid_versions and deletes FTS5 entries cleanly.
        try db.execute(sql: "DELETE FROM fdroid_apps WHERE repo_id = ?", arguments: [repoId])

        let insertApp = try db.makeStatement(sql: """
            INSERT INTO fdroid_apps (
                repo_id, package_name, name, summary, description,
                license, categories_json, source_code, icon_path, screenshots_json, added, last_updated
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)

        let insertVersion = try db.makeStatement(sql: """
            INSERT INTO fdroid_versions (
                repo_id, package_name, sha256, version_code, version_name,
                apk_path, size, min_sdk_version, target_sdk_version, max_sdk_version,
                signer_sha256s_json, native_code_json, permissions_json, added, whats_new
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)

        for app in index.apps.values {
            let categoriesJSON = String(data: try encoder.encode(app.categories), encoding: .utf8) ?? "[]"
            let screenshotsJSON = String(data: try encoder.encode(app.screenshots), encoding: .utf8) ?? "[]"
            try insertApp.execute(arguments: [
                repoId,
                app.packageName,
                app.name,
                app.summary,
                app.description,
                app.license,
                categoriesJSON,
                app.sourceCode,
                app.iconPath,
                screenshotsJSON,
                app.added,
                app.lastUpdated,
            ])

            for v in app.versions {
                let signersJSON = String(data: try encoder.encode(v.signerSha256s), encoding: .utf8) ?? "[]"
                let nativeJSON = String(data: try encoder.encode(v.nativeCode), encoding: .utf8) ?? "[]"
                let permissionsJSON = String(data: try encoder.encode(v.permissions), encoding: .utf8) ?? "[]"
                try insertVersion.execute(arguments: [
                    repoId,
                    v.packageName,
                    v.sha256,
                    v.versionCode,
                    v.versionName,
                    v.apkPath,
                    v.size,
                    v.minSdkVersion,
                    v.targetSdkVersion,
                    v.maxSdkVersion,
                    signersJSON,
                    nativeJSON,
                    permissionsJSON,
                    v.added,
                    v.whatsNew,
                ])
            }
        }
    }

    // MARK: - FTS5 Search & Queries

    public func searchFDroidApps(
        query: String,
        repoId: String? = nil,
        category: String? = nil,
        limit: Int = 100
    ) throws -> [StoredFDroidApp] {
        try database.writer.read { db in
            try Self.fetchFDroidApps(query: query, repoId: repoId, category: category, limit: limit, in: db)
        }
    }

    public func searchFDroidAppsAsync(
        query: String,
        repoId: String? = nil,
        category: String? = nil,
        limit: Int = 100
    ) async throws -> [StoredFDroidApp] {
        try await database.writer.read { db in
            try Self.fetchFDroidApps(query: query, repoId: repoId, category: category, limit: limit, in: db)
        }
    }

    private static func fetchFDroidApps(
        query: String,
        repoId: String?,
        category: String?,
        limit: Int,
        in db: Database
    ) throws -> [StoredFDroidApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows: [Row]

        if let matchExpr = Self.buildFTS5MatchQuery(from: trimmed) {
            var sql = """
                SELECT a.repo_id, a.package_name, a.name, a.summary, a.description,
                       a.license, a.categories_json, a.source_code, a.icon_path,
                       a.screenshots_json, a.added, a.last_updated
                FROM fdroid_apps_fts f
                JOIN fdroid_apps a ON a.rowid = f.rowid
                JOIN fdroid_repos r ON r.id = a.repo_id
                WHERE fdroid_apps_fts MATCH ? AND r.enabled = 1
                """
            var args: [any DatabaseValueConvertible] = [matchExpr]
            if let repoId {
                sql += " AND a.repo_id = ?"
                args.append(repoId)
            }
            if let category {
                sql += " AND EXISTS (SELECT 1 FROM json_each(a.categories_json) WHERE value = ?)"
                args.append(category)
            }
            sql += " ORDER BY bm25(fdroid_apps_fts, 10.0, 4.0, 1.0, 6.0), a.name ASC LIMIT ?"
            args.append(limit)
            rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
        } else {
            var sql = """
                SELECT a.repo_id, a.package_name, a.name, a.summary, a.description,
                       a.license, a.categories_json, a.source_code, a.icon_path,
                       a.screenshots_json, a.added, a.last_updated
                FROM fdroid_apps a
                JOIN fdroid_repos r ON r.id = a.repo_id
                WHERE r.enabled = 1
                """
            var args: [any DatabaseValueConvertible] = []
            if let repoId {
                sql += " AND a.repo_id = ?"
                args.append(repoId)
            }
            if let category {
                sql += " AND EXISTS (SELECT 1 FROM json_each(a.categories_json) WHERE value = ?)"
                args.append(category)
            }
            sql += " ORDER BY COALESCE(a.last_updated, 0) DESC, a.name ASC LIMIT ?"
            args.append(limit)
            rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
        }

        return rows.map(Self.decodeStoredApp)
    }

    public func listCategories(repoId: String? = nil) throws -> [String] {
        try database.writer.read { db in
            try Self.fetchCategories(repoId: repoId, in: db)
        }
    }

    public func listCategoriesAsync(repoId: String? = nil) async throws -> [String] {
        try await database.writer.read { db in
            try Self.fetchCategories(repoId: repoId, in: db)
        }
    }

    private static func fetchCategories(repoId: String?, in db: Database) throws -> [String] {
        var sql = """
            SELECT DISTINCT j.value AS category
            FROM fdroid_apps a
            JOIN fdroid_repos r ON r.id = a.repo_id
            JOIN json_each(a.categories_json) j
            WHERE r.enabled = 1
            """
        var args: [any DatabaseValueConvertible] = []
        if let repoId {
            sql += " AND a.repo_id = ?"
            args.append(repoId)
        }
        sql += " ORDER BY category ASC"
        return try String.fetchAll(db, sql: sql, arguments: StatementArguments(args))
    }

    public func fdroidApp(packageName: String, repoId: String) throws -> StoredFDroidApp? {
        try database.writer.read { db in
            try Row.fetchOne(
                db,
                sql: """
                SELECT repo_id, package_name, name, summary, description,
                       license, categories_json, source_code, icon_path,
                       screenshots_json, added, last_updated
                FROM fdroid_apps
                WHERE repo_id = ? AND package_name = ?
                """,
                arguments: [repoId, packageName]
            ).map(Self.decodeStoredApp)
        }
    }

    /// Resolves enabled F-Droid catalog matches (and known APK signers) for a set of installed packages,
    /// picking the highest-priority enabled repository per package.
    public func fdroidMatches(forPackages packageNames: [String]) throws -> [String: InstalledFDroidMatch] {
        let unique = Array(Set(packageNames))
        guard !unique.isEmpty else { return [:] }

        return try database.writer.read { db in
            let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ", ")
            let appRows = try Row.fetchAll(
                db,
                sql: """
                SELECT a.repo_id, a.package_name, a.name, a.summary, a.description,
                       a.license, a.categories_json, a.source_code, a.icon_path,
                       a.screenshots_json, a.added, a.last_updated,
                       r.name AS repo_name, r.url AS repo_url, r.fingerprint_sha256 AS repo_fp,
                       r.enabled AS repo_enabled, r.priority AS repo_priority
                FROM fdroid_apps a
                JOIN fdroid_repos r ON r.id = a.repo_id
                WHERE r.enabled = 1 AND a.package_name IN (\(placeholders))
                ORDER BY r.priority ASC, r.name ASC
                """,
                arguments: StatementArguments(unique)
            )

            var appByPkg: [String: (repo: FDroidRepoConfig, app: StoredFDroidApp)] = [:]
            for row in appRows {
                let pkg: String = row["package_name"]
                if appByPkg[pkg] != nil { continue }
                let repo = FDroidRepoConfig(
                    id: row["repo_id"],
                    name: row["repo_name"],
                    url: row["repo_url"],
                    fingerprintSha256: row["repo_fp"],
                    enabled: row["repo_enabled"],
                    priority: row["repo_priority"]
                )
                appByPkg[pkg] = (repo, Self.decodeStoredApp(row))
            }

            guard !appByPkg.isEmpty else { return [:] }

            let matchedPkgs = Array(appByPkg.keys)
            let vPlaceholders = Array(repeating: "?", count: matchedPkgs.count).joined(separator: ", ")
            let versionRows = try Row.fetchAll(
                db,
                sql: """
                SELECT repo_id, package_name, signer_sha256s_json
                FROM fdroid_versions
                WHERE package_name IN (\(vPlaceholders))
                """,
                arguments: StatementArguments(matchedPkgs)
            )

            var signersByKey: [String: Set<String>] = [:]
            for row in versionRows {
                let repoId: String = row["repo_id"]
                let pkg: String = row["package_name"]
                let signers = Self.decodeStringArray(row["signer_sha256s_json"])
                signersByKey["\(repoId)::\(pkg)", default: []].formUnion(signers)
            }

            var result: [String: InstalledFDroidMatch] = [:]
            for (pkg, pair) in appByPkg {
                let signers = Array(signersByKey["\(pair.repo.id)::\(pkg)"] ?? []).sorted()
                result[pkg] = InstalledFDroidMatch(repo: pair.repo, app: pair.app, signerSha256s: signers)
            }
            return result
        }
    }

    public func versions(
        forPackage packageName: String,
        repoId: String? = nil
    ) throws -> [FDroidPackageVersion] {
        try database.writer.read { db in
            var sql = """
                SELECT v.package_name, v.sha256, v.version_code, v.version_name,
                       v.apk_path, v.size, v.min_sdk_version, v.target_sdk_version,
                       v.max_sdk_version, v.signer_sha256s_json, v.native_code_json,
                       v.permissions_json, v.added, v.whats_new
                FROM fdroid_versions v
                JOIN fdroid_repos r ON r.id = v.repo_id
                WHERE v.package_name = ? AND r.enabled = 1
                """
            var args: [any DatabaseValueConvertible] = [packageName]
            if let repoId {
                sql += " AND v.repo_id = ?"
                args.append(repoId)
            }
            sql += " ORDER BY v.version_code DESC, r.priority ASC, v.sha256 ASC"
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            return rows.map(Self.decodeVersion)
        }
    }

    // MARK: - Tracked Git Release Apps

    public func upsertGitReleaseApp(_ config: GitReleaseAppConfig, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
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
                    config.id,
                    config.provider.rawValue,
                    config.displayName,
                    config.repoUrl,
                    config.owner,
                    config.repo,
                    config.assetFilterRegex,
                    config.includePrereleases,
                    config.pinnedPackageName,
                    config.pinnedSignerSha256.map(JARVerifier.normalizeFingerprint),
                    config.lastInstalledTag,
                    config.lastInstalledReleaseId,
                    config.lastInstalledVersionCode,
                    config.enabled,
                ]
            )
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    public func listGitReleaseApps() throws -> [StoredGitReleaseApp] {
        try database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM git_release_apps ORDER BY display_name ASC"
            )
            return rows.map(Self.decodeStoredGitApp)
        }
    }

    public func gitReleaseApp(id: String) throws -> StoredGitReleaseApp? {
        try database.writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM git_release_apps WHERE id = ?", arguments: [id])
                .map(Self.decodeStoredGitApp)
        }
    }

    public func deleteGitReleaseApp(id: String, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM git_release_apps WHERE id = ?", arguments: [id])
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        release: GitRelease?,
        checkedAt: Date = Date()
    ) throws {
        try updateGitReleaseCache(
            id: id,
            etag: etag,
            releases: release.map { [$0] },
            checkedAt: checkedAt
        )
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) throws {
        let isoNow = Self.iso8601String(from: checkedAt)
        let trimmedReleases = releases.map { Array($0.prefix(10)) }
        let latest = trimmedReleases?.first
        let assetsJSON: String?
        let recentReleasesJSON: String?
        if let latest {
            let codableAssets = latest.assets.map(StoredAssetPayload.init)
            assetsJSON = String(data: try JSONEncoder().encode(codableAssets), encoding: .utf8)
            let codableRecent = (trimmedReleases ?? [latest]).map(StoredReleasePayload.init)
            recentReleasesJSON = String(data: try JSONEncoder().encode(codableRecent), encoding: .utf8)
        } else {
            assetsJSON = nil
            recentReleasesJSON = nil
        }

        try database.writer.write { db in
            if let latest {
                try db.execute(
                    sql: """
                    UPDATE git_release_apps SET
                        etag = ?,
                        latest_release_id = ?,
                        latest_release_tag = ?,
                        latest_release_name = ?,
                        latest_release_body = ?,
                        latest_release_is_prerelease = ?,
                        latest_release_published_at = ?,
                        latest_release_html_url = ?,
                        latest_assets_json = ?,
                        recent_releases_json = ?,
                        last_checked_at = ?
                    WHERE id = ?
                    """,
                    arguments: [
                        etag,
                        latest.id,
                        latest.tagName,
                        latest.name,
                        latest.body,
                        latest.isPrerelease,
                        latest.publishedAt,
                        latest.htmlURL?.absoluteString,
                        assetsJSON,
                        recentReleasesJSON,
                        isoNow,
                        id,
                    ]
                )
            } else {
                try db.execute(
                    sql: "UPDATE git_release_apps SET etag = COALESCE(?, etag), last_checked_at = ? WHERE id = ?",
                    arguments: [etag, isoNow, id]
                )
            }
        }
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
        try database.writer.write { db in
            try db.execute(
                sql: """
                UPDATE git_release_apps SET
                    pinned_package_name = ?,
                    pinned_signer_sha256 = ?,
                    last_installed_tag = ?,
                    last_installed_release_id = ?,
                    last_installed_version_code = ?
                WHERE id = ?
                """,
                arguments: [
                    packageName,
                    JARVerifier.normalizeFingerprint(signerSha256),
                    tag,
                    releaseId,
                    versionCode,
                    id,
                ]
            )
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    // MARK: - Ignores, Source Pinning & SyncConfig Export/Import

    public func setIgnored(_ ignored: Bool, packageName: String, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
            if ignored {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO ignored_packages (package_name) VALUES (?)",
                    arguments: [packageName]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM ignored_packages WHERE package_name = ?",
                    arguments: [packageName]
                )
            }
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    public func listIgnoredPackages() throws -> [String] {
        try database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT package_name FROM ignored_packages ORDER BY package_name ASC")
        }
    }

    public func pinSource(_ sourceId: String?, forPackage packageName: String, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
            if let sourceId {
                try db.execute(
                    sql: """
                    INSERT INTO pinned_package_sources (package_name, source_id)
                    VALUES (?, ?)
                    ON CONFLICT(package_name) DO UPDATE SET source_id = excluded.source_id
                    """,
                    arguments: [packageName, sourceId]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM pinned_package_sources WHERE package_name = ?",
                    arguments: [packageName]
                )
            }
            try Self.setConfigUpdatedAt(Self.iso8601String(from: updatedAt), in: db)
        }
    }

    public func listPinnedPackageSources() throws -> [String: String] {
        try database.writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT package_name, source_id FROM pinned_package_sources")
            var map: [String: String] = [:]
            for row in rows {
                let pkg: String = row["package_name"]
                let src: String = row["source_id"]
                map[pkg] = src
            }
            return map
        }
    }

    public func configUpdatedAt() throws -> String? {
        try database.writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_metadata WHERE key = ?",
                arguments: [Self.configUpdatedAtKey]
            )
        }
    }

    public func lastSyncedConfig(forDeviceSerial serial: String) throws -> SyncConfig? {
        let raw: String? = try database.writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_metadata WHERE key = ?",
                arguments: [Self.lastSyncedConfigPrefix + serial]
            )
        }
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SyncConfig.self, from: data)
    }

    public func saveLastSyncedConfig(_ config: SyncConfig, forDeviceSerial serial: String) throws {
        let data = try JSONEncoder().encode(config)
        guard let jsonString = String(data: data, encoding: .utf8) else { return }
        try database.writer.write { db in
            try db.execute(
                sql: """
                INSERT INTO sync_metadata (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
                arguments: [Self.lastSyncedConfigPrefix + serial, jsonString]
            )
        }
    }

    public func exportSyncConfig(updatedAt: Date? = nil) throws -> SyncConfig {
        let fdroidRepos = try listFDroidRepos().map(\.config)
        let gitApps = try listGitReleaseApps().map(\.config)
        let ignored = try listIgnoredPackages()
        let pins = try listPinnedPackageSources()
        let resolvedUpdatedAt: String
        if let updatedAt {
            resolvedUpdatedAt = Self.iso8601String(from: updatedAt)
        } else {
            resolvedUpdatedAt = try configUpdatedAt() ?? Self.epochTimestamp
        }
        return SyncConfig(
            schemaVersion: 1,
            updatedAt: resolvedUpdatedAt,
            fdroidRepos: fdroidRepos,
            gitReleaseApps: gitApps,
            ignoredPackages: ignored,
            pinnedPackageSources: pins
        )
    }

    /// Reconciles local configuration from a `SyncConfig` while preserving cached indexes and ETags
    /// for sources whose IDs remain present.
    public func importSyncConfig(_ config: SyncConfig) throws {
        try database.writer.write { db in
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
                        JARVerifier.normalizeFingerprint(repo.fingerprintSha256),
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
                        app.pinnedSignerSha256.map(JARVerifier.normalizeFingerprint),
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

            try Self.setConfigUpdatedAt(config.updatedAt, in: db)
        }
    }

    // MARK: - Async Store Operations (off MainActor)

    public func listFDroidReposAsync() async throws -> [StoredFDroidRepo] {
        try await Task.detached(priority: .userInitiated) {
            try self.listFDroidRepos()
        }.value
    }

    public func fdroidSyncStateAsync(for repoId: String) async throws -> FDroidSyncState? {
        try await Task.detached(priority: .userInitiated) {
            try self.fdroidSyncState(for: repoId)
        }.value
    }

    public func fdroidMatchesAsync(forPackages packageNames: [String]) async throws -> [String: InstalledFDroidMatch] {
        try await Task.detached(priority: .userInitiated) {
            try self.fdroidMatches(forPackages: packageNames)
        }.value
    }

    public func versionsAsync(
        forPackage packageName: String,
        repoId: String? = nil
    ) async throws -> [FDroidPackageVersion] {
        try await Task.detached(priority: .userInitiated) {
            try self.versions(forPackage: packageName, repoId: repoId)
        }.value
    }

    public func listGitReleaseAppsAsync() async throws -> [StoredGitReleaseApp] {
        try await Task.detached(priority: .userInitiated) {
            try self.listGitReleaseApps()
        }.value
    }

    public func gitReleaseAppAsync(id: String) async throws -> StoredGitReleaseApp? {
        try await Task.detached(priority: .userInitiated) {
            try self.gitReleaseApp(id: id)
        }.value
    }

    public func updateGitReleaseCacheAsync(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try self.updateGitReleaseCache(id: id, etag: etag, releases: releases, checkedAt: checkedAt)
        }.value
    }

    public func listIgnoredPackagesAsync() async throws -> [String] {
        try await Task.detached(priority: .userInitiated) {
            try self.listIgnoredPackages()
        }.value
    }

    // MARK: - Helpers

    private static func setConfigUpdatedAt(_ isoTimestamp: String, in db: Database) throws {
        try db.execute(
            sql: """
            INSERT INTO sync_metadata (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [configUpdatedAtKey, isoTimestamp]
        )
    }

    /// Converts free-form user input into a safe FTS5 prefix query (`"tok1"* "tok2"*`).
    static func buildFTS5MatchQuery(from raw: String) -> String? {
        let tokens = raw
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens
            .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"*" }
            .joined(separator: " ")
    }

    private static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func decodeStringArray(_ json: String?) -> [String] {
        guard let data = json?.data(using: .utf8),
              let array = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return array
    }

    private static func decodeStoredApp(_ row: Row) -> StoredFDroidApp {
        StoredFDroidApp(
            repoId: row["repo_id"],
            packageName: row["package_name"],
            name: row["name"],
            summary: row["summary"],
            description: row["description"],
            license: row["license"],
            categories: decodeStringArray(row["categories_json"]),
            sourceCode: row["source_code"],
            iconPath: row["icon_path"],
            screenshots: decodeStringArray(row["screenshots_json"]),
            added: row["added"],
            lastUpdated: row["last_updated"]
        )
    }

    private static func decodeVersion(_ row: Row) -> FDroidPackageVersion {
        FDroidPackageVersion(
            packageName: row["package_name"],
            versionCode: row["version_code"],
            versionName: row["version_name"],
            apkPath: row["apk_path"],
            sha256: row["sha256"],
            size: row["size"],
            minSdkVersion: row["min_sdk_version"],
            targetSdkVersion: row["target_sdk_version"],
            maxSdkVersion: row["max_sdk_version"],
            signerSha256s: decodeStringArray(row["signer_sha256s_json"]),
            nativeCode: decodeStringArray(row["native_code_json"]),
            permissions: decodeStringArray(row["permissions_json"]),
            added: row["added"],
            whatsNew: row["whats_new"]
        )
    }

    private static func decodeStoredGitApp(_ row: Row) -> StoredGitReleaseApp {
        let providerRaw: String = row["provider"]
        let config = GitReleaseAppConfig(
            id: row["id"],
            provider: GitProviderKind(rawValue: providerRaw) ?? .github,
            displayName: row["display_name"],
            repoUrl: row["repo_url"],
            owner: row["owner"],
            repo: row["repo"],
            assetFilterRegex: row["asset_filter_regex"],
            includePrereleases: row["include_prereleases"],
            pinnedPackageName: row["pinned_package_name"],
            pinnedSignerSha256: row["pinned_signer_sha256"],
            lastInstalledTag: row["last_installed_tag"],
            lastInstalledReleaseId: row["last_installed_release_id"],
            lastInstalledVersionCode: row["last_installed_version_code"],
            enabled: row["enabled"]
        )

        let latestRelease: GitRelease?
        if let releaseId: String = row["latest_release_id"],
           let releaseTag: String = row["latest_release_tag"] {
            let assetsJSON: String? = row["latest_assets_json"]
            let assets: [GitReleaseAsset] = {
                guard let data = assetsJSON?.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode([StoredAssetPayload].self, from: data) else {
                    return []
                }
                return decoded.compactMap { $0.toDomain() }
            }()
            let htmlURLStr: String? = row["latest_release_html_url"]
            latestRelease = GitRelease(
                id: releaseId,
                tagName: releaseTag,
                name: row["latest_release_name"] ?? releaseTag,
                body: row["latest_release_body"] ?? "",
                isDraft: false,
                isPrerelease: row["latest_release_is_prerelease"] ?? false,
                publishedAt: row["latest_release_published_at"],
                htmlURL: htmlURLStr.flatMap(URL.init(string:)),
                assets: assets
            )
        } else {
            latestRelease = nil
        }

        let recentReleasesJSON: String? = row["recent_releases_json"]
        let decodedRecent: [GitRelease] = {
            guard let data = recentReleasesJSON?.data(using: .utf8),
                  let payloads = try? JSONDecoder().decode([StoredReleasePayload].self, from: data) else {
                return latestRelease.map { [$0] } ?? []
            }
            let mapped = payloads.map { $0.toDomain() }
            if !mapped.isEmpty { return mapped }
            return latestRelease.map { [$0] } ?? []
        }()

        return StoredGitReleaseApp(
            config: config,
            etag: row["etag"],
            latestRelease: latestRelease,
            recentReleases: decodedRecent,
            lastCheckedAt: row["last_checked_at"]
        )
    }

    private struct StoredReleasePayload: Codable {
        let id: String
        let tagName: String
        let name: String
        let body: String
        let isPrerelease: Bool
        let publishedAt: String?
        let htmlURL: String?
        let assets: [StoredAssetPayload]

        init(_ release: GitRelease) {
            self.id = release.id
            self.tagName = release.tagName
            self.name = release.name
            self.body = release.body
            self.isPrerelease = release.isPrerelease
            self.publishedAt = release.publishedAt
            self.htmlURL = release.htmlURL?.absoluteString
            self.assets = release.assets.map(StoredAssetPayload.init)
        }

        func toDomain() -> GitRelease {
            GitRelease(
                id: id,
                tagName: tagName,
                name: name,
                body: body,
                isDraft: false,
                isPrerelease: isPrerelease,
                publishedAt: publishedAt,
                htmlURL: htmlURL.flatMap(URL.init(string:)),
                assets: assets.compactMap { $0.toDomain() }
            )
        }
    }

    private struct StoredAssetPayload: Codable {
        let id: String
        let name: String
        let contentType: String?
        let size: Int64
        let downloadURL: String
        let sha256Digest: String?

        init(_ asset: GitReleaseAsset) {
            self.id = asset.id
            self.name = asset.name
            self.contentType = asset.contentType
            self.size = asset.size
            self.downloadURL = asset.downloadURL.absoluteString
            self.sha256Digest = asset.sha256Digest
        }

        func toDomain() -> GitReleaseAsset? {
            guard let url = URL(string: downloadURL) else { return nil }
            return GitReleaseAsset(
                id: id,
                name: name,
                contentType: contentType,
                size: size,
                downloadURL: url,
                sha256Digest: sha256Digest
            )
        }
    }
}
