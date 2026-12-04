import Foundation

public enum CompanionSyncError: Error, Equatable, Sendable {
    case companionNotInstalled
    case malformedBundle(String)
    case remoteError(String)
    case invalidBase64Payload
    case decodingFailed(String)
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

public struct SyncReconcileResult: Equatable, Sendable {
    public let mergedConfig: SyncConfig
    public let appliedUpdatedAt: String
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

/// Deterministic merge between Mac (`local`) and Android Companion (`remote`) `SyncConfig` snapshots.
public enum SyncConfigReconciler {
    public static func merge(local: SyncConfig, remote: SyncConfig, now: Date = Date()) -> SyncConfig {
        let localWinsOnConflict = local.updatedAt >= remote.updatedAt

        // Merge F-Droid repos by ID (preserve additions from both sides; newer updatedAt wins on conflict).
        var fdroidById: [String: FDroidRepoConfig] = [:]
        for r in (localWinsOnConflict ? remote.fdroidRepos : local.fdroidRepos) {
            fdroidById[r.id] = r
        }
        for r in (localWinsOnConflict ? local.fdroidRepos : remote.fdroidRepos) {
            fdroidById[r.id] = r
        }
        let mergedFDroid = fdroidById.values.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        // Merge Git release apps by ID, keeping the higher lastInstalledVersionCode / Mac install pins.
        var gitById: [String: GitReleaseAppConfig] = [:]
        for g in (localWinsOnConflict ? remote.gitReleaseApps : local.gitReleaseApps) {
            gitById[g.id] = g
        }
        for g in (localWinsOnConflict ? local.gitReleaseApps : remote.gitReleaseApps) {
            if let existing = gitById[g.id] {
                gitById[g.id] = mergeGitApp(preferred: g, other: existing)
            } else {
                gitById[g.id] = g
            }
        }
        let mergedGit = gitById.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }

        let mergedIgnored = Array(Set(local.ignoredPackages).union(remote.ignoredPackages)).sorted()

        var mergedPins = localWinsOnConflict ? remote.pinnedPackageSources : local.pinnedPackageSources
        for (pkg, src) in (localWinsOnConflict ? local.pinnedPackageSources : remote.pinnedPackageSources) {
            mergedPins[pkg] = src
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return SyncConfig(
            schemaVersion: 1,
            updatedAt: formatter.string(from: now),
            fdroidRepos: mergedFDroid,
            gitReleaseApps: mergedGit,
            ignoredPackages: mergedIgnored,
            pinnedPackageSources: mergedPins
        )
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
/// via `adb shell content call --uri content://studio.teleporter.companion.sync/config`.
public struct CompanionSyncClient: Sendable {
    public static let companionPackageName = "studio.teleporter.companion"
    public static let contentURI = "content://studio.teleporter.companion.sync/config"

    private let executor: any ADBExecuting

    public init(executor: any ADBExecuting = ADBProcessRunner()) {
        self.executor = executor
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
        let bundle = try await call(serial: serial, method: "pullConfig", arg: nil)
        guard let encoded = bundle["configBase64"],
              let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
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
        let bundle = try await call(serial: serial, method: "pushConfig", arg: encoded)
        return bundle["appliedUpdatedAt"] ?? config.updatedAt
    }

    /// Fast structured installed-package & signing-cert query via Teleporter Companion (<100 ms).
    public func getInstalledPackages(serial: String) async throws -> [InstalledPackageInfo] {
        let bundle = try await call(serial: serial, method: "getInstalledPackages", arg: nil)
        guard let encoded = bundle["packagesBase64"],
              let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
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
                    isUpdatedSystemApp: dto.isUpdatedSystemApp
                )
            }
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
    }

    /// Pulls Companion's config, reconciles it with Mac's `CatalogStore`, saves locally, and pushes back.
    public func reconcileAndSync(serial: String, store: CatalogStore) async throws -> SyncReconcileResult {
        let local = try store.exportSyncConfig()
        let remote = try await pullConfig(serial: serial)
        let merged = SyncConfigReconciler.merge(local: local, remote: remote)
        try store.importSyncConfig(merged)
        let appliedAt = try await pushConfig(serial: serial, config: merged)
        return SyncReconcileResult(mergedConfig: merged, appliedUpdatedAt: appliedAt)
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
}
