import Foundation

public struct SyncConflict: Equatable, Sendable {
    public let domain: String
    public let key: String
    public let winner: String

    public init(domain: String, key: String, winner: String) {
        self.domain = domain
        self.key = key
        self.winner = winner
    }
}

public struct SyncMergeResult: Equatable, Sendable {
    public let merged: SyncConfig
    public let conflicts: [SyncConflict]

    public init(merged: SyncConfig, conflicts: [SyncConflict]) {
        self.merged = merged
        self.conflicts = conflicts
    }
}

/// Parses and formats ISO-8601 UTC timestamps across both fractional-second and whole-second representations.
public enum SyncTimestampParser {
    public static func parse(_ iso: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFractional.date(from: iso) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: iso)
    }

    public static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

/// Deterministic 3-way merge between Mac (`local`) and Android Companion (`remote`) `SyncConfig` snapshots.
///
/// When a `base` snapshot from the last successful sync with the device is supplied, deletions and edits
/// made on only one side are preserved accurately without resurrecting deleted repos or un-ignored apps.
/// True concurrent conflicts on the same entry resolve via parsed `updatedAt` timestamps (with higher
/// `lastInstalledVersionCode` / non-nil pins preserved on Git apps).
public enum SyncConfigReconciler {
    public static func merge(
        local: SyncConfig,
        remote: SyncConfig,
        base: SyncConfig? = nil,
        now: Date = Date()
    ) -> SyncConfig {
        mergeDetailed(local: local, remote: remote, base: base, now: now).merged
    }

    /// Maximum allowed forward clock skew accepted from a remote device's `updatedAt` timestamp.
    private static let maxRemoteClockSkewSeconds: TimeInterval = 300

    public static func mergeDetailed(
        local: SyncConfig,
        remote: SyncConfig,
        base: SyncConfig? = nil,
        now: Date = Date()
    ) -> SyncMergeResult {
        let localDate = SyncTimestampParser.parse(local.updatedAt) ?? .distantPast
        let rawRemoteDate = SyncTimestampParser.parse(remote.updatedAt) ?? .distantPast
        // Clamp remote timestamps to prevent a far-future `updatedAt` from overriding local state
        // or poisoning `config_updated_at`.
        let remoteDate = min(rawRemoteDate, now.addingTimeInterval(maxRemoteClockSkewSeconds))
        let localWinsOnConflict = localDate >= remoteDate
        let winnerLabel = localWinsOnConflict ? "local" : "remote"
        var conflicts: [SyncConflict] = []

        let localFDroidMap = Dictionary(
            local.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) },
            uniquingKeysWith: { _, latest in latest }
        )
        let remoteFDroidMap = Dictionary(
            remote.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) },
            uniquingKeysWith: { _, latest in latest }
        )

        // 1. F-Droid repositories (keyed by id). Never allow remote sync to silently alter the URL
        // or pinned signing fingerprint of an already-configured local repository.
        var mergedFDroidMap = mergeKeyed(
            base: base.map {
                Dictionary($0.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) }, uniquingKeysWith: { _, latest in latest })
            },
            local: localFDroidMap,
            remote: remoteFDroidMap,
            localWinsOnConflict: localWinsOnConflict,
            domain: "fdroidRepos",
            winnerLabel: winnerLabel,
            conflicts: &conflicts,
            combineBothPresent: { preferred, _ in preferred }
        )
        for (id, localRepo) in localFDroidMap {
            if var mergedRepo = mergedFDroidMap[id],
               (mergedRepo.url != localRepo.url || mergedRepo.fingerprintSha256 != localRepo.fingerprintSha256) {
                mergedRepo.url = localRepo.url
                mergedRepo.fingerprintSha256 = localRepo.fingerprintSha256
                mergedFDroidMap[id] = mergedRepo
            }
        }
        let mergedFDroid = mergedFDroidMap.values.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        // 2. Tracked Git release apps (keyed by id)
        let mergedGitMap = mergeKeyed(
            base: base.map {
                Dictionary($0.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) }, uniquingKeysWith: { _, latest in latest })
            },
            local: Dictionary(
                local.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) },
                uniquingKeysWith: { _, latest in latest }
            ),
            remote: Dictionary(
                remote.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) },
                uniquingKeysWith: { _, latest in latest }
            ),
            localWinsOnConflict: localWinsOnConflict,
            domain: "gitReleaseApps",
            winnerLabel: winnerLabel,
            conflicts: &conflicts,
            combineBothPresent: { preferred, other in
                mergeGitApp(preferred: preferred, other: other)
            }
        )
        let mergedGit = mergedGitMap.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }

        // 3. Ignored packages (set)
        let mergedIgnored: [String]
        if let base {
            let baseSet = Set(base.ignoredPackages)
            let localSet = Set(local.ignoredPackages)
            let remoteSet = Set(remote.ignoredPackages)
            let allPkgs = baseSet.union(localSet).union(remoteSet)
            var kept: [String] = []
            for pkg in allPkgs {
                let inB = baseSet.contains(pkg)
                let inL = localSet.contains(pkg)
                let inR = remoteSet.contains(pkg)
                let localChanged = (inL != inB)
                let remoteChanged = (inR != inB)
                let include: Bool
                if localChanged && !remoteChanged {
                    include = inL
                } else if !localChanged && remoteChanged {
                    include = inR
                } else if !localChanged && !remoteChanged {
                    include = inB
                } else if inL == inR {
                    include = inL
                } else {
                    conflicts.append(SyncConflict(domain: "ignoredPackages", key: pkg, winner: winnerLabel))
                    include = localWinsOnConflict ? inL : inR
                }
                if include {
                    kept.append(pkg)
                }
            }
            mergedIgnored = kept.sorted()
        } else {
            mergedIgnored = Array(Set(local.ignoredPackages).union(remote.ignoredPackages)).sorted()
        }

        // 4. Pinned package sources (keyed by packageName)
        let mergedPins = mergeKeyed(
            base: base?.pinnedPackageSources,
            local: local.pinnedPackageSources,
            remote: remote.pinnedPackageSources,
            localWinsOnConflict: localWinsOnConflict,
            domain: "pinnedPackageSources",
            winnerLabel: winnerLabel,
            conflicts: &conflicts,
            combineBothPresent: { preferred, _ in preferred }
        )

        // Ensure merged timestamp is monotonically >= both inputs even with minor clock skew.
        let effectiveDate = max(now, max(localDate, remoteDate))

        let merged = SyncConfig(
            schemaVersion: 1,
            updatedAt: SyncTimestampParser.format(effectiveDate),
            fdroidRepos: mergedFDroid,
            gitReleaseApps: mergedGit,
            ignoredPackages: mergedIgnored,
            pinnedPackageSources: mergedPins
        )
        return SyncMergeResult(merged: merged, conflicts: conflicts)
    }

    private static func mergeKeyed<Value: Equatable>(
        base: [String: Value]?,
        local: [String: Value],
        remote: [String: Value],
        localWinsOnConflict: Bool,
        domain: String,
        winnerLabel: String,
        conflicts: inout [SyncConflict],
        combineBothPresent: (_ preferred: Value, _ other: Value) -> Value
    ) -> [String: Value] {
        guard let base else {
            // First-ever sync without a baseline: preserve additions from both sides.
            var merged: [String: Value] = [:]
            let allKeys = Set(local.keys).union(remote.keys)
            for key in allKeys {
                switch (local[key], remote[key]) {
                case let (.some(l), .none):
                    merged[key] = l
                case let (.none, .some(r)):
                    merged[key] = r
                case let (.some(l), .some(r)):
                    if l == r {
                        merged[key] = l
                    } else {
                        conflicts.append(SyncConflict(domain: domain, key: key, winner: winnerLabel))
                        merged[key] = localWinsOnConflict
                            ? combineBothPresent(l, r)
                            : combineBothPresent(r, l)
                    }
                case (.none, .none):
                    break
                }
            }
            return merged
        }

        var merged: [String: Value] = [:]
        let allKeys = Set(base.keys).union(local.keys).union(remote.keys)
        for key in allKeys {
            let b = base[key]
            let l = local[key]
            let r = remote[key]
            let localChanged = (l != b)
            let remoteChanged = (r != b)

            if !localChanged && !remoteChanged {
                if let b { merged[key] = b }
            } else if localChanged && !remoteChanged {
                if let l { merged[key] = l }
            } else if !localChanged && remoteChanged {
                if let r { merged[key] = r }
            } else if l == r {
                if let l { merged[key] = l }
            } else {
                conflicts.append(SyncConflict(domain: domain, key: key, winner: winnerLabel))
                switch (l, r) {
                case let (.some(lv), .some(rv)):
                    merged[key] = localWinsOnConflict
                        ? combineBothPresent(lv, rv)
                        : combineBothPresent(rv, lv)
                case let (.some(lv), .none):
                    if localWinsOnConflict { merged[key] = lv }
                case let (.none, .some(rv)):
                    if !localWinsOnConflict { merged[key] = rv }
                case (.none, .none):
                    break
                }
            }
        }
        return merged
    }

    private static func mergeGitApp(
        preferred: GitReleaseAppConfig,
        other: GitReleaseAppConfig
    ) -> GitReleaseAppConfig {
        let prefCode = preferred.lastInstalledVersionCode ?? 0
        let otherCode = other.lastInstalledVersionCode ?? 0
        let useOtherInstallMeta = otherCode > prefCode

        return GitReleaseAppConfig(
            id: preferred.id,
            provider: preferred.provider,
            displayName: preferred.displayName,
            repoUrl: preferred.repoUrl,
            owner: preferred.owner,
            repo: preferred.repo,
            assetFilterRegex: preferred.assetFilterRegex ?? other.assetFilterRegex,
            includePrereleases: preferred.includePrereleases,
            pinnedPackageName: preferred.pinnedPackageName ?? other.pinnedPackageName,
            pinnedSignerSha256: preferred.pinnedSignerSha256 ?? other.pinnedSignerSha256,
            lastInstalledTag: useOtherInstallMeta ? other.lastInstalledTag : (preferred.lastInstalledTag ?? other.lastInstalledTag),
            lastInstalledReleaseId: useOtherInstallMeta ? other.lastInstalledReleaseId : (preferred.lastInstalledReleaseId ?? other.lastInstalledReleaseId),
            lastInstalledVersionCode: useOtherInstallMeta ? other.lastInstalledVersionCode : (preferred.lastInstalledVersionCode ?? other.lastInstalledVersionCode),
            enabled: preferred.enabled
        )
    }
}
