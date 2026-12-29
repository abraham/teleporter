import Foundation

/// Describes a concrete APK source to download, verify, and install.
public enum APKInstallTarget: Equatable, Sendable {
    case fdroid(repo: FDroidRepoConfig, version: FDroidPackageVersion)
    case gitRelease(app: GitReleaseAppConfig, release: GitRelease, asset: GitReleaseAsset)

    public init(updateSource: UpdateSource) {
        switch updateSource {
        case let .fdroid(repo, _, version):
            self = .fdroid(repo: repo, version: version)
        case let .gitRelease(app, release, asset):
            self = .gitRelease(app: app, release: release, asset: asset)
        }
    }

    public static func resolveFDroidAPKURL(repoURL: String, apkPath: String) -> URL? {
        let base = repoURL.hasSuffix("/") ? String(repoURL.dropLast()) : repoURL
        let path = apkPath.hasPrefix("/") ? apkPath : "/\(apkPath)"
        return URL(string: base + path)
    }
}

public struct APKDownloadRequest: Equatable, Sendable {
    public let url: URL
    public let expectedSha256: String?

    public init(url: URL, expectedSha256: String? = nil) {
        self.url = url
        self.expectedSha256 = expectedSha256
    }
}

/// An APK that has been downloaded, locally inspected, and verified against device/source policy.
public struct PreparedAPKInstall: Equatable, Sendable {
    public let target: APKInstallTarget
    public let localAPKURL: URL
    public let inspection: APKInspectionResult
    /// Non-nil for Git release installs; `.requiresTOFUConfirmation` requires explicit approval before install.
    public let tofuDecision: TOFUPinDecision?

    public init(
        target: APKInstallTarget,
        localAPKURL: URL,
        inspection: APKInspectionResult,
        tofuDecision: TOFUPinDecision?
    ) {
        self.target = target
        self.localAPKURL = localAPKURL
        self.inspection = inspection
        self.tofuDecision = tofuDecision
    }
}

/// Pure, I/O-free pre-install verification policy shared by single-app installs and batch updates.
public enum APKInstallVerifier {
    public static func verifyDeviceCompatibility(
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

    public static func verifyInstalledSignerCompatibility(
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

    /// Evaluates device compatibility, source identity, signing certificates, and TOFU policy.
    /// Returns `nil` for F-Droid targets and a `TOFUPinDecision` for Git release targets.
    public static func verify(
        apk: APKInspectionResult,
        target: APKInstallTarget,
        deviceProperties: AndroidDeviceProperties? = nil,
        installedPackage: InstalledPackageInfo? = nil,
        installedPackageLookup: ((String) -> InstalledPackageInfo?)? = nil,
        requireHigherVersionWhenInstalled: Bool = false
    ) throws -> TOFUPinDecision? {
        switch target {
        case let .fdroid(_, version):
            guard apk.manifest.packageName == version.packageName else {
                throw APKInstallError.packageNameMismatch(
                    expected: version.packageName,
                    actual: apk.manifest.packageName
                )
            }
            try verifyDeviceCompatibility(apk: apk, device: deviceProperties)

            if let expectedSigner = version.signerSha256s.first {
                guard apk.matchesSigner(expectedSigner) else {
                    throw APKInstallError.signerMismatch(
                        expected: expectedSigner,
                        actual: apk.primarySignerSha256 ?? "none"
                    )
                }
            }

            let resolvedInstalled = installedPackage ?? installedPackageLookup?(apk.manifest.packageName)
            try verifyInstalledSignerCompatibility(apk: apk, installed: resolvedInstalled)
            return nil

        case let .gitRelease(app, _, _):
            try verifyDeviceCompatibility(apk: apk, device: deviceProperties)
            let resolvedInstalled = installedPackage ?? installedPackageLookup?(apk.manifest.packageName)
            do {
                return try TOFUVerifier.evaluateBeforeInstall(
                    apk: apk,
                    trackedApp: app,
                    installedPackage: resolvedInstalled,
                    requireHigherVersionWhenInstalled: requireHigherVersionWhenInstalled
                )
            } catch let tofuErr as TOFUVerificationError {
                throw mapTOFUError(tofuErr, packageName: apk.manifest.packageName)
            }
        }
    }

    private static func mapTOFUError(_ err: TOFUVerificationError, packageName: String) -> APKInstallError {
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
            return .adbError(.installFailed(code: .versionDowngrade, rawOutput: "Candidate versionCode is not newer"))
        }
    }
}

/// Shared download, local APK inspection/verification, ADB installation, and pin-persistence pipeline
/// used by both `APKInstallCoordinator` (interactive single installs) and `BatchUpdateQueue` (batch updates).
public struct APKInstallPipeline: Sendable {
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

    /// Resolves the download URL and expected SHA-256 digest (including GitHub sibling checksum lookup).
    public func resolveDownloadRequest(for target: APKInstallTarget) async throws -> APKDownloadRequest {
        switch target {
        case let .fdroid(repo, version):
            guard let downloadURL = APKInstallTarget.resolveFDroidAPKURL(
                repoURL: repo.url,
                apkPath: version.apkPath
            ) else {
                throw APKInstallError.invalidDownloadURL("\(repo.url)\(version.apkPath)")
            }
            return APKDownloadRequest(url: downloadURL, expectedSha256: version.sha256)

        case let .gitRelease(_, release, asset):
            let expectedSha256 = await checksumResolver.resolveExpectedSHA256(for: asset, in: release)
            return APKDownloadRequest(url: asset.downloadURL, expectedSha256: expectedSha256)
        }
    }

    public func download(
        request: APKDownloadRequest,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        do {
            return try await downloadManager.downloadAPK(
                from: request.url,
                expectedSha256: request.expectedSha256,
                onProgress: onProgress
            )
        } catch let err as APKDownloadError {
            throw APKInstallError.downloadFailed(err)
        }
    }

    public func download(
        target: APKInstallTarget,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        let request = try await resolveDownloadRequest(for: target)
        onProgress(APKDownloadProgress(bytesWritten: 0, totalBytes: nil))
        return try await download(request: request, onProgress: onProgress)
    }

    /// Inspects a downloaded APK on disk and verifies it against device, source, and TOFU policy.
    public func inspectAndVerify(
        localAPK: URL,
        target: APKInstallTarget,
        deviceProperties: AndroidDeviceProperties? = nil,
        installedPackage: InstalledPackageInfo? = nil,
        installedPackageLookup: ((String) -> InstalledPackageInfo?)? = nil,
        requireHigherVersionWhenInstalled: Bool = false
    ) throws -> PreparedAPKInstall {
        let inspection: APKInspectionResult
        do {
            inspection = try APKInspector.inspect(url: localAPK)
        } catch let err as APKInspectionError {
            throw APKInstallError.inspectionFailed(err)
        }

        let tofuDecision = try APKInstallVerifier.verify(
            apk: inspection,
            target: target,
            deviceProperties: deviceProperties,
            installedPackage: installedPackage,
            installedPackageLookup: installedPackageLookup,
            requireHigherVersionWhenInstalled: requireHigherVersionWhenInstalled
        )

        return PreparedAPKInstall(
            target: target,
            localAPKURL: localAPK,
            inspection: inspection,
            tofuDecision: tofuDecision
        )
    }

    /// Executes `adb install -r` for a verified APK and persists Git TOFU/version pin metadata on success.
    public func installPrepared(
        _ prepared: PreparedAPKInstall,
        serial: String
    ) async throws {
        do {
            try await adbClient.installAPK(serial: serial, apkURL: prepared.localAPKURL, replaceExisting: true)
        } catch let err as ADBError {
            throw APKInstallError.adbError(err)
        }

        if case let .gitRelease(app, release, _) = prepared.target,
           let signer = prepared.inspection.primarySignerSha256 {
            try? await catalogStore.updateGitInstallPin(
                id: app.id,
                packageName: prepared.inspection.manifest.packageName,
                signerSha256: signer,
                tag: release.tagName,
                releaseId: release.id,
                versionCode: Int(prepared.inspection.manifest.versionCode)
            )
        }
    }

    public func pruneCache() async {
        try? await downloadManager.pruneCache(maxBytes: maxCacheBytes)
    }

    public func uninstallPackage(serial: String, packageName: String) async throws {
        do {
            try await adbClient.uninstallPackage(serial: serial, packageName: packageName)
        } catch let err as ADBError {
            throw APKInstallError.adbError(err)
        }
    }
}
