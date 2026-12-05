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

/// Orchestrates downloading, SHA-256 verification, local APK manifest & signature verification,
/// TOFU signer confirmation/pinning, and `adb install -r` / `adb uninstall`.
public struct APKInstallCoordinator: Sendable {
    private let downloadManager: APKDownloadManager
    private let adbClient: ADBClient
    private let catalogStore: CatalogStore
    private let checksumResolver: SiblingChecksumResolver
    private let maxCacheBytes: Int64

    public init(
        downloadManager: APKDownloadManager,
        adbClient: ADBClient,
        catalogStore: CatalogStore,
        checksumResolver: SiblingChecksumResolver = SiblingChecksumResolver(),
        maxCacheBytes: Int64 = 512 * 1024 * 1024
    ) {
        self.downloadManager = downloadManager
        self.adbClient = adbClient
        self.catalogStore = catalogStore
        self.checksumResolver = checksumResolver
        self.maxCacheBytes = maxCacheBytes
    }

    public func installFDroidVersion(
        repo: FDroidRepoConfig,
        version: FDroidPackageVersion,
        serial: String,
        deviceProperties: AndroidDeviceProperties? = nil,
        installedPackage: InstalledPackageInfo? = nil,
        onStage: @escaping @Sendable (APKInstallStage) -> Void = { _ in }
    ) async throws -> APKInspectionResult {
        guard let downloadURL = resolveFDroidAPKURL(repoURL: repo.url, apkPath: version.apkPath) else {
            throw APKInstallError.invalidDownloadURL("\(repo.url)\(version.apkPath)")
        }

        // 1. Download & verify exact SHA-256 against signed F-Droid index.
        let localAPK = try await download(
            url: downloadURL,
            expectedSha256: version.sha256,
            onStage: onStage
        )

        // 2. Inspect APK manifest & cryptographically verify v3/v2/v1 signature.
        onStage(.verifying)
        let inspection = try inspectAPK(at: localAPK)

        // 3. Verify package name, SDK/ABI compatibility, index signer, and installed signer.
        guard inspection.manifest.packageName == version.packageName else {
            throw APKInstallError.packageNameMismatch(
                expected: version.packageName,
                actual: inspection.manifest.packageName
            )
        }
        try verifyDeviceCompatibility(apk: inspection, device: deviceProperties)

        if let expectedSigner = version.signerSha256s.first {
            guard inspection.matchesSigner(expectedSigner) else {
                throw APKInstallError.signerMismatch(
                    expected: expectedSigner,
                    actual: inspection.primarySignerSha256 ?? "none"
                )
            }
        }

        try verifyInstalledSignerCompatibility(apk: inspection, installed: installedPackage)

        // 4. Execute `adb install -r` and prune old cached APKs.
        onStage(.installing)
        try await runADBInstall(serial: serial, apkURL: localAPK)
        try? await downloadManager.pruneCache(maxBytes: maxCacheBytes)

        onStage(.completed(
            packageName: inspection.manifest.packageName,
            versionName: inspection.manifest.versionName ?? version.versionName,
            versionCode: inspection.manifest.versionCode
        ))
        return inspection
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
        // 1. Resolve expected SHA-256 from GitHub's native digest or optional sibling .sha256 asset, then download & verify.
        let expectedSha256 = await checksumResolver.resolveExpectedSHA256(for: asset, in: release)
        let localAPK = try await download(
            url: asset.downloadURL,
            expectedSha256: expectedSha256,
            onStage: onStage
        )

        // 2. Local pure-Swift APK manifest & v3/v2/v1 signature inspection.
        onStage(.verifying)
        let inspection = try inspectAPK(at: localAPK)
        try verifyDeviceCompatibility(apk: inspection, device: deviceProperties)

        // Resolve currently installed package using the inspected packageName even on unpinned first installs.
        let resolvedInstalled = installedPackage ?? installedPackageLookup?(inspection.manifest.packageName)

        // 3. Evaluate TOFU / pre-pinned / installed signer policy.
        let decision: TOFUPinDecision
        do {
            decision = try TOFUVerifier.evaluateBeforeInstall(
                apk: inspection,
                trackedApp: app,
                installedPackage: resolvedInstalled
            )
        } catch let tofuErr as TOFUVerificationError {
            throw mapTOFUError(tofuErr, packageName: inspection.manifest.packageName)
        }

        if case let .requiresTOFUConfirmation(pkg, vName, vCode, signer, scheme) = decision {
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

        // 4. Execute `adb install -r` and prune old cached APKs.
        onStage(.installing)
        try await runADBInstall(serial: serial, apkURL: localAPK)
        try? await downloadManager.pruneCache(maxBytes: maxCacheBytes)

        // 5. Persist TOFU pin & installed tag/versionCode in SQLite.
        if let signer = inspection.primarySignerSha256 {
            try? catalogStore.updateGitInstallPin(
                id: app.id,
                packageName: inspection.manifest.packageName,
                signerSha256: signer,
                tag: release.tagName,
                releaseId: release.id,
                versionCode: Int(inspection.manifest.versionCode)
            )
        }

        onStage(.completed(
            packageName: inspection.manifest.packageName,
            versionName: inspection.manifest.versionName ?? release.tagName,
            versionCode: inspection.manifest.versionCode
        ))
        return inspection
    }

    public func uninstallPackage(serial: String, packageName: String) async throws {
        do {
            try await adbClient.uninstallPackage(serial: serial, packageName: packageName)
        } catch let err as ADBError {
            throw APKInstallError.adbError(err)
        }
    }

    private func download(
        url: URL,
        expectedSha256: String?,
        onStage: @escaping @Sendable (APKInstallStage) -> Void
    ) async throws -> URL {
        onStage(.downloading(APKDownloadProgress(bytesWritten: 0, totalBytes: nil)))
        do {
            return try await downloadManager.downloadAPK(
                from: url,
                expectedSha256: expectedSha256,
                onProgress: { progress in
                    onStage(.downloading(progress))
                }
            )
        } catch let err as APKDownloadError {
            throw APKInstallError.downloadFailed(err)
        }
    }

    private func inspectAPK(at url: URL) throws -> APKInspectionResult {
        do {
            return try APKInspector.inspect(url: url)
        } catch let err as APKInspectionError {
            throw APKInstallError.inspectionFailed(err)
        }
    }

    private func verifyDeviceCompatibility(
        apk: APKInspectionResult,
        device: AndroidDeviceProperties?
    ) throws {
        guard let device else { return }

        if let minSDK = apk.manifest.minSdkVersion, device.sdkInt > 0, minSDK > device.sdkInt {
            throw APKInstallError.sdkIncompatible(deviceSDK: device.sdkInt, minSDK: minSDK)
        }

        if !apk.nativeABIs.isEmpty && !device.supportedABIs.isEmpty {
            let supportedSet = Set(device.supportedABIs.map { $0.lowercased() })
            let hasMatch = apk.nativeABIs.contains { supportedSet.contains($0.lowercased()) }
            guard hasMatch else {
                throw APKInstallError.abiIncompatible(deviceABIs: device.supportedABIs, apkABIs: apk.nativeABIs)
            }
        }
    }

    private func verifyInstalledSignerCompatibility(
        apk: APKInspectionResult,
        installed: InstalledPackageInfo?
    ) throws {
        guard let installed, !installed.signerSha256s.isEmpty else { return }
        let matches = installed.signerSha256s.contains(where: { apk.matchesSigner($0) })
            || installed.pastSignerSha256s.contains(where: { apk.matchesSigner($0) })
        guard matches else {
            throw APKInstallError.installedSignerMismatch(
                packageName: apk.manifest.packageName,
                installed: installed.signerSha256s,
                actual: apk.primarySignerSha256 ?? "none"
            )
        }
    }

    private func runADBInstall(serial: String, apkURL: URL) async throws {
        do {
            try await adbClient.installAPK(serial: serial, apkURL: apkURL, replaceExisting: true)
        } catch let err as ADBError {
            throw APKInstallError.adbError(err)
        }
    }

    private func mapTOFUError(_ err: TOFUVerificationError, packageName: String) -> APKInstallError {
        switch err {
        case .missingAPKSigner:
            return .inspectionFailed(.signatureError(.noSigners))
        case let .packageNameMismatch(expected, actual):
            return .packageNameMismatch(expected: expected, actual: actual)
        case let .pinnedSignerMismatch(expected, actual):
            return .signerMismatch(expected: expected, actual: actual)
        case let .installedSignerMismatch(installed, actual):
            return .installedSignerMismatch(packageName: packageName, installed: installed, actual: actual)
        case .versionNotNewer:
            return .adbError(.installFailed(code: .versionDowngrade, rawOutput: "Version is not newer"))
        }
    }

    private func resolveFDroidAPKURL(repoURL: String, apkPath: String) -> URL? {
        let base = repoURL.hasSuffix("/") ? String(repoURL.dropLast()) : repoURL
        let path = apkPath.hasPrefix("/") ? apkPath : "/\(apkPath)"
        return URL(string: base + path)
    }
}
