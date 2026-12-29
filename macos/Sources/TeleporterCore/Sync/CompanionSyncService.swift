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
        self.syncState = store
    }

    /// How many times to pull and merge again when the phone's settings keep changing mid-sync.
    private static let maxAttempts = 3

    /// Pulls Companion's config, performs a deletion-safe 3-way merge against local state
    /// and the device's last-synced baseline, persists changes locally, pushes when needed, and
    /// updates the saved per-device sync baseline. Starts over if the phone's settings change before the push lands.
    public func reconcileAndSync(
        serial: String,
        now: Date = Date()
    ) async throws -> SyncReconcileResult {
        var attempt = 1
        var didChangeLocal = false
        var conflicts: [SyncConflict] = []

        while true {
            let base = try await syncState.lastSyncedConfig(forDeviceSerial: serial)
            let pulled = try await transport.pullConfig(serial: serial)
            let remote = pulled.config

            // Merge against the configuration as it is now, not as it was before the pull, so edits made
            // while waiting on the phone are part of the merge instead of being overwritten by it.
            let (local, mergeResult) = try await syncState.updateSyncConfig { local in
                guard !local.hasSameContent(as: remote) else {
                    return (config: nil, result: (local, SyncMergeResult?.none))
                }
                let mergeResult = SyncConfigReconciler.mergeDetailed(local: local, remote: remote, base: base, now: now)
                return (config: mergeResult.merged, result: (local, mergeResult))
            }

            guard let mergeResult else {
                let localDate = SyncTimestampParser.parse(local.updatedAt) ?? .distantPast
                let remoteDate = SyncTimestampParser.parse(remote.updatedAt) ?? .distantPast
                var syncedSnapshot = local
                syncedSnapshot.updatedAt = (localDate >= remoteDate) ? local.updatedAt : remote.updatedAt
                try await syncState.saveLastSyncedConfig(syncedSnapshot, forDeviceSerial: serial)
                return SyncReconcileResult(
                    mergedConfig: syncedSnapshot,
                    appliedUpdatedAt: syncedSnapshot.updatedAt,
                    didChangeLocal: didChangeLocal,
                    didPushRemote: false,
                    conflicts: conflicts
                )
            }

            let merged = mergeResult.merged
            didChangeLocal = didChangeLocal || !merged.hasSameContent(as: local)
            conflicts += mergeResult.conflicts
            let didPushRemote = !merged.hasSameContent(as: remote)

            let appliedAt: String
            if didPushRemote || remote.updatedAt != merged.updatedAt {
                // Local settings now include everything in `remote`, so it is the common ancestor for the next merge
                // if this push is rejected or never arrives.
                try await syncState.saveLastSyncedConfig(remote, forDeviceSerial: serial)
                do {
                    appliedAt = try await transport.pushConfig(
                        serial: serial,
                        config: merged,
                        expectedRevision: pulled.revision
                    )
                } catch CompanionSyncError.configChangedOnCompanion where attempt < Self.maxAttempts {
                    attempt += 1
                    continue
                }
            } else {
                appliedAt = remote.updatedAt
            }
            try await syncState.saveLastSyncedConfig(merged, forDeviceSerial: serial)

            return SyncReconcileResult(
                mergedConfig: merged,
                appliedUpdatedAt: appliedAt,
                didChangeLocal: didChangeLocal,
                didPushRemote: didPushRemote,
                conflicts: conflicts
            )
        }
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
