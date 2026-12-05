import CryptoKit
import Foundation
import Testing
@testable import TeleporterCore

private final class PipelineMockDownloader: APKStreamingDownloader, @unchecked Sendable {
    private let fileByURL: [URL: Data]

    init(fileByURL: [URL: Data]) {
        self.fileByURL = fileByURL
    }

    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        guard let data = fileByURL[url] else {
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: 404)
        }
        try data.write(to: destinationURL, options: [.atomic])
        let total = Int64(data.count)
        onProgress(APKDownloadProgress(bytesWritten: total, totalBytes: total))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class PipelineStubADBExecutor: ADBExecuting, @unchecked Sendable {
    private let handler: ([String]) -> ADBProcessResult
    private(set) var commands: [[String]] = []

    init(handler: @escaping ([String]) -> ADBProcessResult = { _ in
        ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
    }) {
        self.handler = handler
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        commands.append(arguments)
        return handler(arguments)
    }
}

@Suite("APK Install Pipeline & Verifier")
struct APKInstallPipelineTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    private func loadAPK(_ name: String) throws -> (Data, APKInspectionResult) {
        let url = Self.fixturesDir.appendingPathComponent("apks/\(name)")
        let data = try Data(contentsOf: url)
        let inspection = try APKInspector.inspect(data: data)
        return (data, inspection)
    }

    @Test("APKInstallTarget resolves F-Droid APK URLs consistently with and without slashes")
    func resolveFDroidAPKURLNormalization() {
        #expect(
            APKInstallTarget.resolveFDroidAPKURL(
                repoURL: "https://f-droid.org/repo/",
                apkPath: "/org.example_1.apk"
            )?.absoluteString == "https://f-droid.org/repo/org.example_1.apk"
        )
        #expect(
            APKInstallTarget.resolveFDroidAPKURL(
                repoURL: "https://f-droid.org/repo",
                apkPath: "org.example_1.apk"
            )?.absoluteString == "https://f-droid.org/repo/org.example_1.apk"
        )
    }

    @Test("APKInstallVerifier maps missing signer, v3 rotated lineage, and invalid F-Droid URL errors")
    func verifierEdgeCasesAndErrorMapping() async throws {
        let signerA = String(repeating: "A", count: 64)
        let signerOld = String(repeating: "C", count: 64)
        let sha = String(repeating: "1", count: 64)

        let unsignedAPK = APKInspectionResult(
            manifest: APKManifestInfo(packageName: "com.example.app", versionCode: 2, versionName: "1.1.0", minSdkVersion: 29, targetSdkVersion: 35, maxSdkVersion: nil),
            fileSha256: sha,
            fileSize: 1024,
            nativeABIs: [],
            signingSchemeVersion: 3,
            signerSha256s: [],
            pastSignerSha256s: []
        )
        let rotatedAPK = APKInspectionResult(
            manifest: APKManifestInfo(packageName: "com.example.app", versionCode: 2, versionName: "1.1.0", minSdkVersion: 29, targetSdkVersion: 35, maxSdkVersion: nil),
            fileSha256: sha,
            fileSize: 1024,
            nativeABIs: [],
            signingSchemeVersion: 3,
            signerSha256s: [signerA],
            pastSignerSha256s: [signerOld]
        )

        let gitApp = GitReleaseAppConfig(
            id: "gh-example",
            provider: .github,
            displayName: "Example",
            repoUrl: "https://github.com/o/r",
            owner: "o",
            repo: "r",
            pinnedPackageName: "com.example.app",
            pinnedSignerSha256: signerOld
        )
        let release = GitRelease(id: "1", tagName: "v1.1.0", name: "v1.1.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let asset = GitReleaseAsset(id: "a1", name: "app.apk", size: 1024, downloadURL: URL(string: "https://github.com/o/r/releases/download/v1.1.0/app.apk")!)
        let gitTarget = APKInstallTarget.gitRelease(app: gitApp, release: release, asset: asset)

        // Unsigned APK maps TOFUVerificationError.missingAPKSigner -> APKInstallError.inspectionFailed(.signatureError(.noSigners)).
        #expect(throws: APKInstallError.inspectionFailed(.signatureError(.noSigners))) {
            _ = try APKInstallVerifier.verify(apk: unsignedAPK, target: gitTarget)
        }

        // Rotated v3 APK whose lineage contains the pinned prior signer is automatically verified.
        let decision = try APKInstallVerifier.verify(apk: rotatedAPK, target: gitTarget)
        #expect(decision == .verified(packageName: "com.example.app", signerSha256: signerA))

        // F-Droid target accepts installed app whose pastSignerSha256s matches the candidate signer.
        let fdroidRepo = FDroidRepoConfig(id: "fd", name: "F-Droid", url: "https://f-droid.org/repo", fingerprintSha256: signerA)
        let fdroidVersion = FDroidPackageVersion(
            packageName: "com.example.app",
            versionCode: 2,
            versionName: "1.1.0",
            apkPath: "/app.apk",
            sha256: sha,
            size: 1024,
            minSdkVersion: 29,
            targetSdkVersion: 35,
            maxSdkVersion: nil,
            signerSha256s: [signerA],
            nativeCode: [],
            added: nil,
            whatsNew: nil
        )
        let installedRotated = InstalledPackageInfo(
            packageName: "com.example.app",
            versionCode: 1,
            versionName: "1.0.0",
            signerSha256s: [String(repeating: "D", count: 64)],
            pastSignerSha256s: [signerA]
        )
        let fdroidDecision = try APKInstallVerifier.verify(
            apk: rotatedAPK,
            target: .fdroid(repo: fdroidRepo, version: fdroidVersion),
            installedPackage: installedRotated
        )
        #expect(fdroidDecision == nil)
    }

    @Test("APKInstallPipeline handles invalid URLs, corrupt APKs, ADB install/uninstall failures, and coordinator injection")
    func pipelineErrorWrappingAndCoordinatorInjection() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-pipeline-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v1Data, v1Info) = try loadAPK("sample-app-v1.apk")
        let signerA = try #require(v1Info.primarySignerSha256)
        let apkURL = URL(string: "https://fixtures.teleporter.studio/repo/sample-app-v1.apk")!

        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let downloadManager = APKDownloadManager(
            cacheDirectory: cacheDir,
            downloader: PipelineMockDownloader(fileByURL: [apkURL: v1Data])
        )

        // 1. Invalid F-Droid URL throws .invalidDownloadURL before any network call.
        let badRepo = FDroidRepoConfig(id: "bad", name: "Bad", url: "https://[invalid host", fingerprintSha256: signerA)
        let validVersion = FDroidPackageVersion(
            packageName: "studio.teleporter.fixtureapp",
            versionCode: 1,
            versionName: "1.0.0",
            apkPath: "/sample-app-v1.apk",
            sha256: v1Info.fileSha256,
            size: v1Info.fileSize,
            minSdkVersion: 29,
            targetSdkVersion: 36,
            maxSdkVersion: nil,
            signerSha256s: [signerA],
            nativeCode: [],
            added: nil,
            whatsNew: nil
        )
        let okADB = PipelineStubADBExecutor()
        let pipeline = APKInstallPipeline(
            downloadManager: downloadManager,
            adbClient: ADBClient(executor: okADB),
            catalogStore: store
        )

        await #expect(throws: APKInstallError.invalidDownloadURL("https://[invalid host/sample-app-v1.apk")) {
            _ = try await pipeline.resolveDownloadRequest(for: .fdroid(repo: badRepo, version: validVersion))
        }

        // 2. Corrupt APK file on disk wraps APKInspectionError into APKInstallError.inspectionFailed.
        let corruptURL = cacheDir.appendingPathComponent("corrupt.apk")
        try Data("not-a-zip".utf8).write(to: corruptURL)
        let goodRepo = FDroidRepoConfig(id: "ok", name: "OK", url: "https://fixtures.teleporter.studio/repo", fingerprintSha256: signerA)
        do {
            _ = try pipeline.inspectAndVerify(localAPK: corruptURL, target: .fdroid(repo: goodRepo, version: validVersion))
            Issue.record("Expected inspectionFailed for corrupt APK")
        } catch let err as APKInstallError {
            guard case .inspectionFailed = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        }

        // 3. ADB install and uninstall errors wrap into APKInstallError.adbError without persisting pins.
        let failingADB = PipelineStubADBExecutor { args in
            if args.contains("install") {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]")
            }
            return ADBProcessResult(exitCode: 1, stdout: "", stderr: "Failure [DELETE_FAILED_INTERNAL_ERROR]")
        }
        let failingPipeline = APKInstallPipeline(
            downloadManager: downloadManager,
            adbClient: ADBClient(executor: failingADB),
            catalogStore: store
        )

        let localAPK = try await failingPipeline.download(target: .fdroid(repo: goodRepo, version: validVersion))
        let prepared = try failingPipeline.inspectAndVerify(localAPK: localAPK, target: .fdroid(repo: goodRepo, version: validVersion))

        await #expect(throws: APKInstallError.adbError(.installFailed(code: .insufficientStorage, rawOutput: "Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]"))) {
            try await failingPipeline.installPrepared(prepared, serial: "PIXEL123")
        }

        do {
            try await failingPipeline.uninstallPackage(serial: "PIXEL123", packageName: "studio.teleporter.fixtureapp")
            Issue.record("Expected adbError on failing uninstall")
        } catch let err as APKInstallError {
            guard case .adbError = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        }

        // 4. APKInstallCoordinator(pipeline:) initializer works end-to-end.
        let injectedCoordinator = APKInstallCoordinator(pipeline: pipeline)
        let inspected = try await injectedCoordinator.installFDroidVersion(
            repo: goodRepo,
            version: validVersion,
            serial: "PIXEL123"
        )
        #expect(inspected.manifest.packageName == "studio.teleporter.fixtureapp")
        #expect(okADB.commands.count == 1)
    }
}
