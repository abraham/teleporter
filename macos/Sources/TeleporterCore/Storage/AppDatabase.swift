import Foundation
import GRDB

/// GRDB-backed SQLite database for Teleporter Studio's F-Droid catalog (with FTS5 search),
/// tracked Git release repos, pinned signing certs, and ignored packages.
///
/// This is the only type that touches the GRDB connection. It exposes async access only, so queries run on
/// GRDB's own queues and callers (including the main actor) suspend instead of blocking behind a long write.
/// Code outside `Storage/` goes through `CatalogStore`.
public final class AppDatabase: Sendable {
    private let writer: any DatabaseWriter

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    func read<T: Sendable>(_ value: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.read(value)
    }

    func write<T: Sendable>(_ updates: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.write(updates)
    }

    /// Opens a WAL-mode SQLite database pool on disk, creating parent directories if needed.
    public static func open(at url: URL) throws -> AppDatabase {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: url.path, configuration: config)
        return try AppDatabase(writer: pool)
    }

    /// Creates an isolated in-memory SQLite database for unit tests.
    public static func inMemory() throws -> AppDatabase {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(configuration: config)
        return try AppDatabase(writer: queue)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_catalog_and_repos") { db in
            try db.create(table: "fdroid_repos") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("url", .text).notNull()
                t.column("fingerprint_sha256", .text).notNull()
                t.column("enabled", .boolean).notNull().defaults(to: true)
                t.column("priority", .integer).notNull().defaults(to: 0)
                t.column("last_timestamp", .integer)
                t.column("raw_index_v2", .blob)
                t.column("last_synced_at", .text)
            }

            try db.create(table: "fdroid_apps") { t in
                t.column("repo_id", .text)
                    .notNull()
                    .references("fdroid_repos", onDelete: .cascade)
                t.column("package_name", .text).notNull()
                t.column("name", .text).notNull()
                t.column("summary", .text).notNull()
                t.column("description", .text).notNull()
                t.column("license", .text)
                t.column("categories_json", .text).notNull()
                t.column("source_code", .text)
                t.column("icon_path", .text)
                t.column("added", .integer)
                t.column("last_updated", .integer)
                t.primaryKey(["repo_id", "package_name"])
            }
            try db.create(
                index: "idx_fdroid_apps_package_name",
                on: "fdroid_apps",
                columns: ["package_name"]
            )

            // External-content FTS5 table synced via triggers for fast, zero-duplication full-text search.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE fdroid_apps_fts USING fts5(
                    name,
                    summary,
                    description,
                    package_name,
                    content='fdroid_apps',
                    content_rowid='rowid',
                    tokenize='unicode61'
                );

                CREATE TRIGGER fdroid_apps_ai AFTER INSERT ON fdroid_apps BEGIN
                    INSERT INTO fdroid_apps_fts(rowid, name, summary, description, package_name)
                    VALUES (new.rowid, new.name, new.summary, new.description, new.package_name);
                END;

                CREATE TRIGGER fdroid_apps_ad AFTER DELETE ON fdroid_apps BEGIN
                    INSERT INTO fdroid_apps_fts(fdroid_apps_fts, rowid, name, summary, description, package_name)
                    VALUES ('delete', old.rowid, old.name, old.summary, old.description, old.package_name);
                END;

                CREATE TRIGGER fdroid_apps_au AFTER UPDATE ON fdroid_apps BEGIN
                    INSERT INTO fdroid_apps_fts(fdroid_apps_fts, rowid, name, summary, description, package_name)
                    VALUES ('delete', old.rowid, old.name, old.summary, old.description, old.package_name);
                    INSERT INTO fdroid_apps_fts(rowid, name, summary, description, package_name)
                    VALUES (new.rowid, new.name, new.summary, new.description, new.package_name);
                END;
                """)

            try db.create(table: "fdroid_versions") { t in
                t.column("repo_id", .text).notNull()
                t.column("package_name", .text).notNull()
                t.column("sha256", .text).notNull()
                t.column("version_code", .integer).notNull()
                t.column("version_name", .text).notNull()
                t.column("apk_path", .text).notNull()
                t.column("size", .integer).notNull()
                t.column("min_sdk_version", .integer)
                t.column("target_sdk_version", .integer)
                t.column("max_sdk_version", .integer)
                t.column("signer_sha256s_json", .text).notNull()
                t.column("native_code_json", .text).notNull()
                t.column("added", .integer)
                t.column("whats_new", .text)
                t.primaryKey(["repo_id", "package_name", "sha256"])
                t.foreignKey(
                    ["repo_id", "package_name"],
                    references: "fdroid_apps",
                    columns: ["repo_id", "package_name"],
                    onDelete: .cascade
                )
            }
            try db.create(
                index: "idx_fdroid_versions_pkg_code",
                on: "fdroid_versions",
                columns: ["package_name", "version_code"]
            )

            try db.create(table: "git_release_apps") { t in
                t.primaryKey("id", .text)
                t.column("provider", .text).notNull()
                t.column("display_name", .text).notNull()
                t.column("repo_url", .text).notNull()
                t.column("owner", .text).notNull()
                t.column("repo", .text).notNull()
                t.column("asset_filter_regex", .text)
                t.column("include_prereleases", .boolean).notNull().defaults(to: false)
                t.column("pinned_package_name", .text)
                t.column("pinned_signer_sha256", .text)
                t.column("last_installed_tag", .text)
                t.column("last_installed_release_id", .text)
                t.column("last_installed_version_code", .integer)
                t.column("enabled", .boolean).notNull().defaults(to: true)
                t.column("etag", .text)
                t.column("latest_release_id", .text)
                t.column("latest_release_tag", .text)
                t.column("latest_release_name", .text)
                t.column("latest_release_body", .text)
                t.column("latest_release_is_prerelease", .boolean).notNull().defaults(to: false)
                t.column("latest_release_published_at", .text)
                t.column("latest_release_html_url", .text)
                t.column("latest_assets_json", .text)
                t.column("last_checked_at", .text)
            }

            try db.create(table: "ignored_packages") { t in
                t.primaryKey("package_name", .text)
            }

            try db.create(table: "pinned_package_sources") { t in
                t.primaryKey("package_name", .text)
                t.column("source_id", .text).notNull()
            }
        }

        migrator.registerMigration("v2_sync_metadata") { db in
            try db.create(table: "sync_metadata") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }

        migrator.registerMigration("v3_screenshots_permissions_and_recent_releases") { db in
            try db.alter(table: "fdroid_apps") { t in
                t.add(column: "screenshots_json", .text).notNull().defaults(to: "[]")
            }
            try db.alter(table: "fdroid_versions") { t in
                t.add(column: "permissions_json", .text).notNull().defaults(to: "[]")
            }
            try db.alter(table: "git_release_apps") { t in
                t.add(column: "recent_releases_json", .text)
            }
        }

        return migrator
    }
}
