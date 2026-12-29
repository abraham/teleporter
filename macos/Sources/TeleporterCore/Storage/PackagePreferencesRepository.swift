import Foundation
import GRDB

public protocol PackagePreferencesRepositoryProtocol: Sendable {
    func setIgnored(_ ignored: Bool, packageName: String, updatedAt: Date) async throws
    func listIgnoredPackages() async throws -> [String]
    func pinSource(_ sourceId: String?, forPackage packageName: String, updatedAt: Date) async throws
    func listPinnedPackageSources() async throws -> [String: String]
}

/// GRDB-backed repository for per-package update ignores and explicit source pins.
struct PackagePreferencesRepository: PackagePreferencesRepositoryProtocol {
    private let database: AppDatabase

    init(database: AppDatabase) {
        self.database = database
    }

    func setIgnored(_ ignored: Bool, packageName: String, updatedAt: Date = Date()) async throws {
        try await database.write { db in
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
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    func listIgnoredPackages() async throws -> [String] {
        try await database.read { db in
            try Self.fetchIgnoredPackages(in: db)
        }
    }

    func pinSource(_ sourceId: String?, forPackage packageName: String, updatedAt: Date = Date()) async throws {
        try await database.write { db in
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
            try StorageMetadata.setConfigUpdatedAt(updatedAt, in: db)
        }
    }

    func listPinnedPackageSources() async throws -> [String: String] {
        try await database.read { db in
            try Self.fetchPinnedSources(in: db)
        }
    }

    static func fetchIgnoredPackages(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT package_name FROM ignored_packages ORDER BY package_name ASC")
    }

    static func fetchPinnedSources(in db: Database) throws -> [String: String] {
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
