import Foundation

public enum CompanionSyncError: Error, Equatable, Sendable {
    case companionNotInstalled
    case malformedBundle(String)
    case remoteError(String)
    case invalidBase64Payload
    case decodingFailed(String)
    case socketFallbackFailed(String)
    case adbError(ADBError)
}

public struct CompanionPingResult: Equatable, Sendable {
    public let protocolVersion: Int
    public let companionVersionCode: Int64
    public let advancedProtectionEnabled: Bool

    public init(
        protocolVersion: Int,
        companionVersionCode: Int64,
        advancedProtectionEnabled: Bool
    ) {
        self.protocolVersion = protocolVersion
        self.companionVersionCode = companionVersionCode
        self.advancedProtectionEnabled = advancedProtectionEnabled
    }
}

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

/// Parses `adb shell content call` stdout (`Result: Bundle[{k1=v1, k2=v2}]`) and handles base64url encoding.
public enum ADBContentBundleParser {
    public static func parse(_ stdout: String) throws -> [String: String] {
        guard let startMarker = stdout.range(of: "Bundle[{"),
              let endMarker = stdout.range(of: "}]", options: .backwards, range: startMarker.upperBound..<stdout.endIndex) else {
            throw CompanionSyncError.malformedBundle(stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let body = String(stdout[startMarker.upperBound..<endMarker.lowerBound])
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }

        // Split on ", " only when followed by a valid key name + "=" (preserving commas inside error messages).
        var result: [String: String] = [:]
        let pattern = try! NSRegularExpression(pattern: #"(?:^|, )([A-Za-z][A-Za-z0-9_]*)="#)
        let nsBody = body as NSString
        let matches = pattern.matches(in: body, range: NSRange(location: 0, length: nsBody.length))

        for (idx, match) in matches.enumerated() {
            let key = nsBody.substring(with: match.range(at: 1))
            let valStart = match.range.location + match.range.length
            let valEnd = (idx + 1 < matches.count) ? matches[idx + 1].range.location : nsBody.length
            let value = nsBody.substring(with: NSRange(location: valStart, length: max(0, valEnd - valStart)))
            result[key] = value
        }
        return result
    }

    public static func base64UrlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64UrlDecode(_ encoded: String) -> Data? {
        var standard = encoded
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder > 0 {
            standard += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: standard)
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

    public static func mergeDetailed(
        local: SyncConfig,
        remote: SyncConfig,
        base: SyncConfig? = nil,
        now: Date = Date()
    ) -> SyncMergeResult {
        let localDate = SyncTimestampParser.parse(local.updatedAt) ?? .distantPast
        let remoteDate = SyncTimestampParser.parse(remote.updatedAt) ?? .distantPast
        let localWinsOnConflict = localDate >= remoteDate
        let winnerLabel = localWinsOnConflict ? "local" : "remote"
        var conflicts: [SyncConflict] = []

        // 1. F-Droid repositories (keyed by id)
        let mergedFDroidMap = mergeKeyed(
            base: base.map { Dictionary(uniqueKeysWithValues: $0.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) }) },
            local: Dictionary(uniqueKeysWithValues: local.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) }),
            remote: Dictionary(uniqueKeysWithValues: remote.fdroidRepos.map { ($0.id, $0.normalizedForComparison()) }),
            localWinsOnConflict: localWinsOnConflict,
            domain: "fdroidRepos",
            winnerLabel: winnerLabel,
            conflicts: &conflicts,
            combineBothPresent: { preferred, _ in preferred }
        )
        let mergedFDroid = mergedFDroidMap.values.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        // 2. Tracked Git release apps (keyed by id)
        let mergedGitMap = mergeKeyed(
            base: base.map { Dictionary(uniqueKeysWithValues: $0.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) }) },
            local: Dictionary(uniqueKeysWithValues: local.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) }),
            remote: Dictionary(uniqueKeysWithValues: remote.gitReleaseApps.map { ($0.id, $0.normalizedForComparison()) }),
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

/// Mac-side client for local USB ADB synchronization with Teleporter Companion
/// via `adb shell content call --uri content://studio.teleporter.companion.sync/config`,
/// with automatic fallback to `adb forward tcp:<ephemeral> localabstract:teleporter_sync`
/// for payloads exceeding 256 KB.
public struct CompanionSyncClient: Sendable {
    public static let companionPackageName = "studio.teleporter.companion"
    public static let contentURI = "content://studio.teleporter.companion.sync/config"
    public static let socketName = "teleporter_sync"
    public static let binderFallbackThresholdBytes = 256 * 1024

    private let executor: any ADBExecuting
    private let socketTransport: any SyncSocketTransport
    private let binderFallbackThresholdBytes: Int

    public init(
        executor: any ADBExecuting = ADBProcessRunner(),
        socketTransport: any SyncSocketTransport = LoopbackSyncSocketTransport(),
        binderFallbackThresholdBytes: Int = CompanionSyncClient.binderFallbackThresholdBytes
    ) {
        self.executor = executor
        self.socketTransport = socketTransport
        self.binderFallbackThresholdBytes = max(1, binderFallbackThresholdBytes)
    }

    /// Pings Teleporter Companion over USB ADB. Returns `nil` if Companion is not installed.
    public func ping(serial: String) async throws -> CompanionPingResult? {
        let bundle: [String: String]
        do {
            bundle = try await call(serial: serial, method: "ping", arg: nil)
        } catch CompanionSyncError.companionNotInstalled {
            return nil
        }

        let protocolVersion = Int(bundle["protocolVersion"] ?? "") ?? 1
        let versionCode = Int64(bundle["companionVersionCode"] ?? "") ?? 0
        let aapm = (bundle["advancedProtectionEnabled"]?.lowercased() == "true")

        return CompanionPingResult(
            protocolVersion: protocolVersion,
            companionVersionCode: versionCode,
            advancedProtectionEnabled: aapm
        )
    }

    public func pullConfig(serial: String) async throws -> SyncConfig {
        let encoded: String
        do {
            let bundle = try await call(serial: serial, method: "pullConfig", arg: nil)
            if bundle["useSocketFallback"]?.lowercased() == "true" {
                let response = try await callViaForwardedSocket(
                    serial: serial,
                    socketName: bundle["socketName"] ?? Self.socketName,
                    method: "pullConfig",
                    arg: nil,
                    alreadyStarted: true
                )
                guard let b64 = response.configBase64 else {
                    throw CompanionSyncError.invalidBase64Payload
                }
                encoded = b64
            } else if let b64 = bundle["configBase64"] {
                encoded = b64
            } else {
                throw CompanionSyncError.invalidBase64Payload
            }
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: Self.socketName,
                method: "pullConfig",
                arg: nil,
                alreadyStarted: false
            )
            guard let b64 = response.configBase64 else {
                throw CompanionSyncError.invalidBase64Payload
            }
            encoded = b64
        }

        guard let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
            throw CompanionSyncError.invalidBase64Payload
        }
        do {
            return try JSONDecoder().decode(SyncConfig.self, from: rawData)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
    }

    public func pushConfig(serial: String, config: SyncConfig) async throws -> String {
        let data: Data
        do {
            data = try JSONEncoder().encode(config)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
        let encoded = ADBContentBundleParser.base64UrlEncode(data)

        if encoded.utf8.count > binderFallbackThresholdBytes {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: Self.socketName,
                method: "pushConfig",
                arg: encoded,
                alreadyStarted: false
            )
            return response.appliedUpdatedAt ?? config.updatedAt
        }

        do {
            let bundle = try await call(serial: serial, method: "pushConfig", arg: encoded)
            return bundle["appliedUpdatedAt"] ?? config.updatedAt
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: Self.socketName,
                method: "pushConfig",
                arg: encoded,
                alreadyStarted: false
            )
            return response.appliedUpdatedAt ?? config.updatedAt
        }
    }

    /// Fast structured installed-package & signing-cert query via Teleporter Companion (<100 ms),
    /// automatically falling back to `adb forward` if the package list exceeds 256 KB.
    public func getInstalledPackages(serial: String) async throws -> [InstalledPackageInfo] {
        let encoded: String
        do {
            let bundle = try await call(serial: serial, method: "getInstalledPackages", arg: nil)
            if bundle["useSocketFallback"]?.lowercased() == "true" {
                let response = try await callViaForwardedSocket(
                    serial: serial,
                    socketName: bundle["socketName"] ?? Self.socketName,
                    method: "getInstalledPackages",
                    arg: nil,
                    alreadyStarted: true
                )
                guard let b64 = response.packagesBase64 else {
                    throw CompanionSyncError.invalidBase64Payload
                }
                encoded = b64
            } else if let b64 = bundle["packagesBase64"] {
                encoded = b64
            } else {
                throw CompanionSyncError.invalidBase64Payload
            }
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: Self.socketName,
                method: "getInstalledPackages",
                arg: nil,
                alreadyStarted: false
            )
            guard let b64 = response.packagesBase64 else {
                throw CompanionSyncError.invalidBase64Payload
            }
            encoded = b64
        }

        guard let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
            throw CompanionSyncError.invalidBase64Payload
        }

        struct CompanionInstalledDTO: Decodable {
            let packageName: String
            let versionCode: Int64
            let versionName: String
            let installerPackageName: String?
            let initiatingPackageName: String?
            let signerSha256s: [String]
            let pastSignerSha256s: [String]
            let isSystemApp: Bool
            let isUpdatedSystemApp: Bool
            let isDisabled: Bool?
        }

        do {
            let dtos = try JSONDecoder().decode([CompanionInstalledDTO].self, from: rawData)
            return dtos.map { dto in
                InstalledPackageInfo(
                    packageName: dto.packageName,
                    versionCode: dto.versionCode,
                    versionName: dto.versionName,
                    installerPackageName: dto.installerPackageName,
                    initiatingPackageName: dto.initiatingPackageName,
                    signerSha256s: dto.signerSha256s,
                    pastSignerSha256s: dto.pastSignerSha256s,
                    isSystemApp: dto.isSystemApp,
                    isUpdatedSystemApp: dto.isUpdatedSystemApp,
                    isDisabled: dto.isDisabled ?? false
                )
            }
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
    }

    /// Pulls Companion's config, performs a deletion-safe 3-way merge against Mac's `CatalogStore`
    /// and the device's last-synced baseline, persists changes locally, pushes when needed, and
    /// updates the saved per-device sync baseline.
    public func reconcileAndSync(
        serial: String,
        store: CatalogStore,
        now: Date = Date()
    ) async throws -> SyncReconcileResult {
        let base = try store.lastSyncedConfig(forDeviceSerial: serial)
        let local = try store.exportSyncConfig()
        let remote = try await pullConfig(serial: serial)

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
            try store.saveLastSyncedConfig(syncedSnapshot, forDeviceSerial: serial)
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

        try store.importSyncConfig(merged)
        let appliedAt: String
        if didPushRemote || remote.updatedAt != merged.updatedAt {
            appliedAt = try await pushConfig(serial: serial, config: merged)
        } else {
            appliedAt = remote.updatedAt
        }
        try store.saveLastSyncedConfig(merged, forDeviceSerial: serial)

        return SyncReconcileResult(
            mergedConfig: merged,
            appliedUpdatedAt: appliedAt,
            didChangeLocal: didChangeLocal,
            didPushRemote: didPushRemote,
            conflicts: mergeResult.conflicts
        )
    }

    private func call(serial: String, method: String, arg: String?) async throws -> [String: String] {
        var args = [
            "-s", serial, "shell", "content", "call",
            "--uri", Self.contentURI,
            "--method", method,
        ]
        if let arg {
            args.append(contentsOf: ["--arg", arg])
        }

        let result: ADBProcessResult
        do {
            result = try await executor.run(arguments: args)
        } catch let adbErr as ADBError {
            throw CompanionSyncError.adbError(adbErr)
        }

        let combined = [result.stdout, result.stderr].joined(separator: "\n")
        if combined.contains("Could not find provider") || combined.contains("Unknown authority") {
            throw CompanionSyncError.companionNotInstalled
        }
        guard result.exitCode == 0 else {
            throw CompanionSyncError.adbError(.commandFailed(arguments: args, exitCode: result.exitCode, stderr: combined))
        }

        let bundle = try ADBContentBundleParser.parse(result.stdout)
        if bundle["ok"]?.lowercased() != "true" {
            throw CompanionSyncError.remoteError(bundle["error"] ?? "Companion returned ok=false")
        }
        return bundle
    }

    private func callViaForwardedSocket(
        serial: String,
        socketName: String,
        method: String,
        arg: String?,
        alreadyStarted: Bool
    ) async throws -> SyncSocketResponse {
        var resolvedSocketName = socketName
        if !alreadyStarted {
            let startBundle = try await call(serial: serial, method: "startSocketServer", arg: nil)
            if let returnedName = startBundle["socketName"], !returnedName.isEmpty {
                resolvedSocketName = returnedName
            }
        }

        guard resolvedSocketName.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw CompanionSyncError.socketFallbackFailed("Invalid socket name: \(resolvedSocketName)")
        }

        let forwardArgs = ["-s", serial, "forward", "tcp:0", "localabstract:\(resolvedSocketName)"]
        let forwardResult: ADBProcessResult
        do {
            forwardResult = try await executor.run(arguments: forwardArgs)
        } catch let adbErr as ADBError {
            throw CompanionSyncError.adbError(adbErr)
        }
        guard forwardResult.exitCode == 0 else {
            let detail = [forwardResult.stdout, forwardResult.stderr]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CompanionSyncError.socketFallbackFailed("adb forward failed: \(detail)")
        }

        let portString = forwardResult.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init) ?? ""
        guard let port = UInt16(portString), port > 0 else {
            throw CompanionSyncError.socketFallbackFailed("Invalid ephemeral port returned by adb forward: '\(portString)'")
        }

        do {
            let response = try await socketTransport.exchange(
                port: port,
                request: SyncSocketRequest(method: method, arg: arg)
            )
            await removeForward(serial: serial, port: port)
            guard response.ok else {
                throw CompanionSyncError.remoteError(response.error ?? "Companion socket returned ok=false")
            }
            return response
        } catch {
            await removeForward(serial: serial, port: port)
            throw error
        }
    }

    private func removeForward(serial: String, port: UInt16) async {
        _ = try? await executor.run(arguments: ["-s", serial, "forward", "--remove", "tcp:\(port)"])
    }

    private func isBinderSizeFailure(_ error: Error) -> Bool {
        guard case let CompanionSyncError.adbError(.commandFailed(_, _, stderr)) = error else {
            return false
        }
        return stderr.contains("TransactionTooLargeException")
            || stderr.contains("Argument list too long")
    }
}
