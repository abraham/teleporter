import Foundation

public struct SyncReconcileResult: Equatable, Sendable {
    public let mergedConfig: SyncConfig
    public let appliedUpdatedAt: String
    public let didChangeLocal: Bool
    public let didPushRemote: Bool
    public let conflicts: [SyncConflict]

    public init(
        mergedConfig: SyncConfig,
        appliedUpdatedAt: String,
        didChangeLocal: Bool = true,
        didPushRemote: Bool = true,
        conflicts: [SyncConflict] = []
    ) {
        self.mergedConfig = mergedConfig
        self.appliedUpdatedAt = appliedUpdatedAt
        self.didChangeLocal = didChangeLocal
        self.didPushRemote = didPushRemote
        self.conflicts = conflicts
    }
}

/// Orchestrates 3-way config reconciliation between a local `SyncStateRepositoryProtocol`
/// and a remote `CompanionSyncTransport` (Teleporter Companion over USB ADB).
public struct CompanionSyncService: Sendable {
    private let transport: any CompanionSyncTransport
    private let syncState: any SyncStateRepositoryProtocol

    public init(
        transport: any CompanionSyncTransport,
        syncState: any SyncStateRepositoryProtocol
    ) {
        self.transport = transport
        self.syncState = syncState
    }

    public init(
        transport: any CompanionSyncTransport,
        store: CatalogStore
    ) {
        self.transport = transport
        self.syncState = store.syncState
    }

    /// Pulls Companion's config, performs a deletion-safe 3-way merge against local state
    /// and the device's last-synced baseline, persists changes locally, pushes when needed, and
    /// updates the saved per-device sync baseline.
    public func reconcileAndSync(
        serial: String,
        now: Date = Date()
    ) async throws -> SyncReconcileResult {
        let base = try await syncState.lastSyncedConfigAsync(forDeviceSerial: serial)
        let local = try await syncState.exportSyncConfigAsync(updatedAt: nil)
        let remote = try await transport.pullConfig(serial: serial)

        if local.hasSameContent(as: remote) {
            let localDate = SyncTimestampParser.parse(local.updatedAt) ?? .distantPast
            let remoteDate = SyncTimestampParser.parse(remote.updatedAt) ?? .distantPast
            let canonicalTimestamp = (localDate >= remoteDate) ? local.updatedAt : remote.updatedAt
            let syncedSnapshot = SyncConfig(
                schemaVersion: 1,
                updatedAt: canonicalTimestamp,
                fdroidRepos: local.fdroidRepos,
                gitReleaseApps: local.gitReleaseApps,
                ignoredPackages: local.ignoredPackages,
                pinnedPackageSources: local.pinnedPackageSources
            )
            try await syncState.saveLastSyncedConfigAsync(syncedSnapshot, forDeviceSerial: serial)
            return SyncReconcileResult(
                mergedConfig: syncedSnapshot,
                appliedUpdatedAt: canonicalTimestamp,
                didChangeLocal: false,
                didPushRemote: false,
                conflicts: []
            )
        }

        let mergeResult = SyncConfigReconciler.mergeDetailed(
            local: local,
            remote: remote,
            base: base,
            now: now
        )
        let merged = mergeResult.merged
        let didChangeLocal = !merged.hasSameContent(as: local)
        let didPushRemote = !merged.hasSameContent(as: remote)

        try await syncState.importSyncConfigAsync(merged)
        let appliedAt: String
        if didPushRemote || remote.updatedAt != merged.updatedAt {
            appliedAt = try await transport.pushConfig(serial: serial, config: merged)
        } else {
            appliedAt = remote.updatedAt
        }
        try await syncState.saveLastSyncedConfigAsync(merged, forDeviceSerial: serial)

        return SyncReconcileResult(
            mergedConfig: merged,
            appliedUpdatedAt: appliedAt,
            didChangeLocal: didChangeLocal,
            didPushRemote: didPushRemote,
            conflicts: mergeResult.conflicts
        )
    }
}

public extension CompanionSyncClient {
    /// Convenience wrapper delegating reconciliation to `CompanionSyncService`.
    func reconcileAndSync(
        serial: String,
        store: CatalogStore,
        now: Date = Date()
    ) async throws -> SyncReconcileResult {
        try await CompanionSyncService(transport: self, store: store)
            .reconcileAndSync(serial: serial, now: now)
    }
}
