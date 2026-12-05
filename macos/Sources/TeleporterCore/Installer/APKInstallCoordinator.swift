import Foundation

public enum APKInstallStage: Equatable, Sendable {
    case downloading(APKDownloadProgress)
    case verifying
    case awaitingTOFU(
        packageName: String,
        versionName: String,
        versionCode: Int64,
        signerSha256: String,
        signingSchemeVersion: Int
    )
    case installing
    case completed(packageName: String, versionName: String, versionCode: Int64)
}

public enum APKInstallError: Error, Equatable, Sendable {
    case invalidDownloadURL(String)
    case downloadFailed(APKDownloadError)
    case inspectionFailed(APKInspectionError)
    case packageNameMismatch(expected: String, actual: String)
    case signerMismatch(expected: String, actual: String)
    case installedSignerMismatch(packageName: String, installed: [String], actual: String)
    case abiIncompatible(deviceABIs: [String], apkABIs: [String])
    case sdkIncompatible(deviceSDK: Int, minSDK: Int)
    case tofuRejected
    case adbError(ADBError)

    public var userFriendlyMessage: String {
        switch self {
        case let .invalidDownloadURL(raw):
            return "Invalid APK download URL: \(raw)"
        case let .downloadFailed(err):
            switch err {
            case let .insecureURL(raw):
                return "Blocked insecure (non-HTTPS) APK download URL: \(raw)"
            case let .checksumMismatch(expected, actual):
                return "Downloaded APK failed SHA-256 verification (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
            case let .httpError(_, code):
                return "APK download failed with HTTP \(code)."
            case .emptyDownload:
                return "Downloaded APK was empty."
            case let .fileSystemError(msg):
                return "Could not save APK to disk: \(msg)"
            }
        case let .inspectionFailed(err):
            return "APK verification failed: \(err)"
        case let .packageNameMismatch(expected, actual):
            return "APK package ID '\(actual)' does not match expected '\(expected)'."
        case let .signerMismatch(expected, actual):
            return "APK signing certificate mismatch! Expected \(expected.prefix(12))…, got \(actual.prefix(12))…. Installation blocked."
        case .installedSignerMismatch:
            return "This APK is signed with a different key than the app currently installed on the device (for example, Google Play vs F-Droid). Uninstall the existing app first to switch signers."
        case let .abiIncompatible(deviceABIs, apkABIs):
            return "Incompatible CPU architecture: device supports \(deviceABIs.joined(separator: ", ")) but APK only contains \(apkABIs.joined(separator: ", "))."
        case let .sdkIncompatible(deviceSDK, minSDK):
            return "APK requires Android API \(minSDK), but device is API \(deviceSDK)."
        case .tofuRejected:
            return "Installation cancelled during signing certificate verification."
        case let .adbError(adbErr):
            switch adbErr {
            case let .installFailed(code, _):
                return code.userFriendlyMessage
            case .adbNotFound:
                return "ADB not found. Install via: brew install --cask android-platform-tools"
            case let .timedOut(_, seconds):
                return "ADB command timed out after \(seconds)s. Check that your phone is unlocked and responsive over USB."
            default:
                return "ADB error: \(adbErr)"
            }
        }
    }
}

/// Orchestrates interactive single-app APK installation and uninstallation, delegating shared
/// download, verification, ADB install, and pin-persistence steps to `APKInstallPipeline`.
public struct APKInstallCoordinator: Sendable {
    private let pipeline: APKInstallPipeline

    public init(pipeline: APKInstallPipeline) {
        self.pipeline = pipeline
    }

    public init(
        downloadManager: APKDownloadManager,
        adbClient: ADBClient,
        catalogStore: CatalogStore,
        checksumResolver: SiblingChecksumResolver = SiblingChecksumResolver(),
        maxCacheBytes: Int64 = 512 * 1024 * 1024
    ) {
        self.pipeline = APKInstallPipeline(
            downloadManager: downloadManager,
            adbClient: adbClient,
            catalogStore: catalogStore,
            checksumResolver: checksumResolver,
            maxCacheBytes: maxCacheBytes
        )
    }

    public func installFDroidVersion(
        repo: FDroidRepoConfig,
        version: FDroidPackageVersion,
        serial: String,
        deviceProperties: AndroidDeviceProperties? = nil,
        installedPackage: InstalledPackageInfo? = nil,
        onStage: @escaping @Sendable (APKInstallStage) -> Void = { _ in }
    ) async throws -> APKInspectionResult {
        let target = APKInstallTarget.fdroid(repo: repo, version: version)

        // 1. Download & verify exact SHA-256 against signed F-Droid index.
        let localAPK = try await pipeline.download(target: target) { progress in
            onStage(.downloading(progress))
        }

        // 2. Inspect APK manifest & cryptographically verify signature, device compatibility, and signers.
        onStage(.verifying)
        let prepared = try pipeline.inspectAndVerify(
            localAPK: localAPK,
            target: target,
            deviceProperties: deviceProperties,
            installedPackage: installedPackage
        )

        // 3. Execute `adb install -r` and prune old cached APKs.
        onStage(.installing)
        try await pipeline.installPrepared(prepared, serial: serial)
        await pipeline.pruneCache()

        onStage(.completed(
            packageName: prepared.inspection.manifest.packageName,
            versionName: prepared.inspection.manifest.versionName ?? version.versionName,
            versionCode: prepared.inspection.manifest.versionCode
        ))
        return prepared.inspection
    }

    public func installGitReleaseAsset(
        app: GitReleaseAppConfig,
        release: GitRelease,
        asset: GitReleaseAsset,
        serial: String,
        deviceProperties: AndroidDeviceProperties? = nil,
        installedPackage: InstalledPackageInfo? = nil,
        installedPackageLookup: (@Sendable (String) -> InstalledPackageInfo?)? = nil,
        onStage: @escaping @Sendable (APKInstallStage) -> Void = { _ in },
        confirmTOFU: @escaping @Sendable (TOFUPinDecision) async -> Bool
    ) async throws -> APKInspectionResult {
        let target = APKInstallTarget.gitRelease(app: app, release: release, asset: asset)

        // 1. Resolve expected SHA-256 and download & verify APK.
        let localAPK = try await pipeline.download(target: target) { progress in
            onStage(.downloading(progress))
        }

        // 2. Local pure-Swift APK manifest/signature inspection and TOFU policy evaluation.
        onStage(.verifying)
        let prepared = try pipeline.inspectAndVerify(
            localAPK: localAPK,
            target: target,
            deviceProperties: deviceProperties,
            installedPackage: installedPackage,
            installedPackageLookup: installedPackageLookup
        )

        if let decision = prepared.tofuDecision,
           case let .requiresTOFUConfirmation(pkg, vName, vCode, signer, scheme) = decision {
            onStage(.awaitingTOFU(
                packageName: pkg,
                versionName: vName,
                versionCode: vCode,
                signerSha256: signer,
                signingSchemeVersion: scheme
            ))
            let approved = await confirmTOFU(decision)
            guard approved else {
                throw APKInstallError.tofuRejected
            }
        }

        // 3. Execute `adb install -r`, persist TOFU pin, and prune old cached APKs.
        onStage(.installing)
        try await pipeline.installPrepared(prepared, serial: serial)
        await pipeline.pruneCache()

        onStage(.completed(
            packageName: prepared.inspection.manifest.packageName,
            versionName: prepared.inspection.manifest.versionName ?? release.tagName,
            versionCode: prepared.inspection.manifest.versionCode
        ))
        return prepared.inspection
    }

    public func uninstallPackage(serial: String, packageName: String) async throws {
        try await pipeline.uninstallPackage(serial: serial, packageName: packageName)
    }
}
