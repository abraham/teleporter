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

public struct InstalledFDroidMatch: Equatable, Sendable {
    public let repo: FDroidRepoConfig
    public let app: StoredFDroidApp
    public let signerSha256s: [String]

    public init(repo: FDroidRepoConfig, app: StoredFDroidApp, signerSha256s: [String]) {
        self.repo = repo
        self.app = app
        self.signerSha256s = signerSha256s
    }
}

public protocol FDroidCatalogRepositoryProtocol: Sendable {
    func seedFDroidRepoIfEmpty(_ config: FDroidRepoConfig) throws
    func upsertFDroidRepo(_ config: FDroidRepoConfig, updatedAt: Date) throws
    func listFDroidRepos() throws -> [StoredFDroidRepo]
    func listFDroidReposAsync() async throws -> [StoredFDroidRepo]
    func deleteFDroidRepo(id: String, updatedAt: Date) throws
    func fdroidSyncState(for repoId: String) throws -> FDroidSyncState?
    func fdroidSyncStateAsync(for repoId: String) async throws -> FDroidSyncState?
    func saveFDroidIndex(_ index: FDroidRepositoryIndex, for repoId: String, rawIndexV2Data: Data?, syncedAt: Date) throws
    func saveFDroidIndexAsync(_ index: FDroidRepositoryIndex, for repoId: String, rawIndexV2Data: Data?, syncedAt: Date) async throws
    func searchFDroidApps(query: String, repoId: String?, category: String?, limit: Int) throws -> [StoredFDroidApp]
    func searchFDroidAppsAsync(query: String, repoId: String?, category: String?, limit: Int) async throws -> [StoredFDroidApp]
    func listCategories(repoId: String?) throws -> [String]
    func listCategoriesAsync(repoId: String?) async throws -> [String]
    func fdroidApp(packageName: String, repoId: String) throws -> StoredFDroidApp?
    func fdroidMatches(forPackages packageNames: [String]) throws -> [String: InstalledFDroidMatch]
    func fdroidMatchesAsync(forPackages packageNames: [String]) async throws -> [String: InstalledFDroidMatch]
    func versions(forPackage packageName: String, repoId: String?) throws -> [FDroidPackageVersion]
    func versionsAsync(forPackage packageName: String, repoId: String?) async throws -> [FDroidPackageVersion]
}

/// GRDB-backed repository for F-Droid repositories, indexed apps, FTS5 full-text search, and versions.
public struct FDroidCatalogRepository: FDroidCatalogRepositoryProtocol {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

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
                    CertificateFingerprint.normalize(config.fingerprintSha256),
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
                    CertificateFingerprint.normalize(config.fingerprintSha256),
                    config.enabled,
                    config.priority,
                ]
            )
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    public func listFDroidRepos() throws -> [StoredFDroidRepo] {
        try database.writer.read { db in
            try Self.fetchFDroidRepos(in: db)
        }
    }

    public func listFDroidReposAsync() async throws -> [StoredFDroidRepo] {
        try await database.writer.read { db in
            try Self.fetchFDroidRepos(in: db)
        }
    }

    public func deleteFDroidRepo(id: String, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM fdroid_repos WHERE id = ?", arguments: [id])
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    public func fdroidSyncState(for repoId: String) throws -> FDroidSyncState? {
        try database.writer.read { db in
            try Self.fetchSyncState(for: repoId, in: db)
        }
    }

    public func fdroidSyncStateAsync(for repoId: String) async throws -> FDroidSyncState? {
        try await database.writer.read { db in
            try Self.fetchSyncState(for: repoId, in: db)
        }
    }

    public func saveFDroidIndex(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) throws {
        try database.writer.write { db in
            try Self.writeFDroidIndex(index, for: repoId, rawIndexV2Data: rawIndexV2Data, syncedAt: syncedAt, in: db)
        }
    }

    public func saveFDroidIndexAsync(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date = Date()
    ) async throws {
        try await database.writer.write { db in
            try Self.writeFDroidIndex(index, for: repoId, rawIndexV2Data: rawIndexV2Data, syncedAt: syncedAt, in: db)
        }
    }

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

    public func fdroidMatches(forPackages packageNames: [String]) throws -> [String: InstalledFDroidMatch] {
        try database.writer.read { db in
            try Self.fetchFDroidMatches(forPackages: packageNames, in: db)
        }
    }

    public func fdroidMatchesAsync(forPackages packageNames: [String]) async throws -> [String: InstalledFDroidMatch] {
        try await database.writer.read { db in
            try Self.fetchFDroidMatches(forPackages: packageNames, in: db)
        }
    }

    public func versions(
        forPackage packageName: String,
        repoId: String? = nil
    ) throws -> [FDroidPackageVersion] {
        try database.writer.read { db in
            try Self.fetchVersions(forPackage: packageName, repoId: repoId, in: db)
        }
    }

    public func versionsAsync(
        forPackage packageName: String,
        repoId: String? = nil
    ) async throws -> [FDroidPackageVersion] {
        try await database.writer.read { db in
            try Self.fetchVersions(forPackage: packageName, repoId: repoId, in: db)
        }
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

    // MARK: - Private Query Helpers

    private static func fetchFDroidRepos(in db: Database) throws -> [StoredFDroidRepo] {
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

    private static func fetchSyncState(for repoId: String, in db: Database) throws -> FDroidSyncState? {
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

    private static func writeFDroidIndex(
        _ index: FDroidRepositoryIndex,
        for repoId: String,
        rawIndexV2Data: Data?,
        syncedAt: Date,
        in db: Database
    ) throws {
        let isoNow = SyncTimestampParser.format(syncedAt)
        let encoder = JSONEncoder()

        try db.execute(
            sql: "UPDATE fdroid_repos SET last_timestamp = ?, raw_index_v2 = ?, last_synced_at = ? WHERE id = ?",
            arguments: [index.timestamp, rawIndexV2Data, isoNow, repoId]
        )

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

    private static func fetchFDroidMatches(
        forPackages packageNames: [String],
        in db: Database
    ) throws -> [String: InstalledFDroidMatch] {
        let unique = Array(Set(packageNames))
        guard !unique.isEmpty else { return [:] }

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
            let signers = StorageMetadata.decodeStringArray(row["signer_sha256s_json"])
            signersByKey["\(repoId)::\(pkg)", default: []].formUnion(signers)
        }

        var result: [String: InstalledFDroidMatch] = [:]
        for (pkg, pair) in appByPkg {
            let signers = Array(signersByKey["\(pair.repo.id)::\(pkg)"] ?? []).sorted()
            result[pkg] = InstalledFDroidMatch(repo: pair.repo, app: pair.app, signerSha256s: signers)
        }
        return result
    }

    private static func fetchVersions(
        forPackage packageName: String,
        repoId: String?,
        in db: Database
    ) throws -> [FDroidPackageVersion] {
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

    private static func decodeStoredApp(_ row: Row) -> StoredFDroidApp {
        StoredFDroidApp(
            repoId: row["repo_id"],
            packageName: row["package_name"],
            name: row["name"],
            summary: row["summary"],
            description: row["description"],
            license: row["license"],
            categories: StorageMetadata.decodeStringArray(row["categories_json"]),
            sourceCode: row["source_code"],
            iconPath: row["icon_path"],
            screenshots: StorageMetadata.decodeStringArray(row["screenshots_json"]),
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
            signerSha256s: StorageMetadata.decodeStringArray(row["signer_sha256s_json"]),
            nativeCode: StorageMetadata.decodeStringArray(row["native_code_json"]),
            permissions: StorageMetadata.decodeStringArray(row["permissions_json"]),
            added: row["added"],
            whatsNew: row["whats_new"]
        )
    }
}
