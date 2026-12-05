import Foundation
import GRDB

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

public protocol GitReleaseRepositoryProtocol: Sendable {
    func upsertGitReleaseApp(_ config: GitReleaseAppConfig, updatedAt: Date) throws
    func listGitReleaseApps() throws -> [StoredGitReleaseApp]
    func listGitReleaseAppsAsync() async throws -> [StoredGitReleaseApp]
    func gitReleaseApp(id: String) throws -> StoredGitReleaseApp?
    func gitReleaseAppAsync(id: String) async throws -> StoredGitReleaseApp?
    func deleteGitReleaseApp(id: String, updatedAt: Date) throws
    func updateGitReleaseCache(id: String, etag: String?, release: GitRelease?, checkedAt: Date) throws
    func updateGitReleaseCache(id: String, etag: String?, releases: [GitRelease]?, checkedAt: Date) throws
    func updateGitReleaseCacheAsync(id: String, etag: String?, releases: [GitRelease]?, checkedAt: Date) async throws
    func updateGitInstallPin(
        id: String,
        packageName: String,
        signerSha256: String,
        tag: String,
        releaseId: String,
        versionCode: Int,
        updatedAt: Date
    ) throws
}

/// GRDB-backed repository for tracked GitHub/Git release apps, release caches, and TOFU install pins.
public struct GitReleaseRepository: GitReleaseRepositoryProtocol {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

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
                    config.pinnedSignerSha256.map(CertificateFingerprint.normalize),
                    config.lastInstalledTag,
                    config.lastInstalledReleaseId,
                    config.lastInstalledVersionCode,
                    config.enabled,
                ]
            )
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    public func listGitReleaseApps() throws -> [StoredGitReleaseApp] {
        try database.writer.read { db in
            try Self.fetchAll(in: db)
        }
    }

    public func listGitReleaseAppsAsync() async throws -> [StoredGitReleaseApp] {
        try await database.writer.read { db in
            try Self.fetchAll(in: db)
        }
    }

    public func gitReleaseApp(id: String) throws -> StoredGitReleaseApp? {
        try database.writer.read { db in
            try Self.fetchOne(id: id, in: db)
        }
    }

    public func gitReleaseAppAsync(id: String) async throws -> StoredGitReleaseApp? {
        try await database.writer.read { db in
            try Self.fetchOne(id: id, in: db)
        }
    }

    public func deleteGitReleaseApp(id: String, updatedAt: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM git_release_apps WHERE id = ?", arguments: [id])
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        release: GitRelease?,
        checkedAt: Date = Date()
    ) throws {
        try updateGitReleaseCache(id: id, etag: etag, releases: release.map { [$0] }, checkedAt: checkedAt)
    }

    public func updateGitReleaseCache(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) throws {
        let prepared = try Self.encodeReleaseCache(releases: releases)
        let isoNow = SyncTimestampParser.format(checkedAt)
        try database.writer.write { db in
            try Self.writeReleaseCache(id: id, etag: etag, prepared: prepared, isoNow: isoNow, in: db)
        }
    }

    public func updateGitReleaseCacheAsync(
        id: String,
        etag: String?,
        releases: [GitRelease]?,
        checkedAt: Date = Date()
    ) async throws {
        let prepared = try Self.encodeReleaseCache(releases: releases)
        let isoNow = SyncTimestampParser.format(checkedAt)
        try await database.writer.write { db in
            try Self.writeReleaseCache(id: id, etag: etag, prepared: prepared, isoNow: isoNow, in: db)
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
                    CertificateFingerprint.normalize(signerSha256),
                    tag,
                    releaseId,
                    versionCode,
                    id,
                ]
            )
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    // MARK: - Private Helpers

    private struct EncodedReleaseCache: Sendable {
        let latest: GitRelease?
        let assetsJSON: String?
        let recentReleasesJSON: String?
    }

    private static func encodeReleaseCache(releases: [GitRelease]?) throws -> EncodedReleaseCache {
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
        return EncodedReleaseCache(latest: latest, assetsJSON: assetsJSON, recentReleasesJSON: recentReleasesJSON)
    }

    private static func writeReleaseCache(
        id: String,
        etag: String?,
        prepared: EncodedReleaseCache,
        isoNow: String,
        in db: Database
    ) throws {
        if let latest = prepared.latest {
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
                    prepared.assetsJSON,
                    prepared.recentReleasesJSON,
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

    private static func fetchAll(in db: Database) throws -> [StoredGitReleaseApp] {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM git_release_apps ORDER BY display_name ASC")
        return rows.map(Self.decodeStoredGitApp)
    }

    private static func fetchOne(id: String, in db: Database) throws -> StoredGitReleaseApp? {
        try Row.fetchOne(db, sql: "SELECT * FROM git_release_apps WHERE id = ?", arguments: [id])
            .map(Self.decodeStoredGitApp)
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
