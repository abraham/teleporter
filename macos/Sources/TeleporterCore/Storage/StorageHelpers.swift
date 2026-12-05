import Foundation
import GRDB

enum StorageMetadata {
    static let epochTimestamp = "1970-01-01T00:00:00Z"
    static let configUpdatedAtKey = "config_updated_at"
    static let lastSyncedConfigPrefix = "last_synced_config::"

    static func setConfigUpdatedAt(_ date: Date, in db: Database) throws {
        try setConfigUpdatedAt(SyncTimestampParser.format(date), in: db)
    }

    static func setConfigUpdatedAt(_ isoTimestamp: String, in db: Database) throws {
        try db.execute(
            sql: """
            INSERT INTO sync_metadata (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [configUpdatedAtKey, isoTimestamp]
        )
    }

    static func decodeStringArray(_ json: String?) -> [String] {
        guard let data = json?.data(using: .utf8),
              let array = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return array
    }
}
