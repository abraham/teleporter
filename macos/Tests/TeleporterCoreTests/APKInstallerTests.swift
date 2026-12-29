import CryptoKit
import Foundation
import Testing
@testable import TeleporterCore

private final class MockAPKDownloader: APKStreamingDownloader, @unchecked Sendable {
    private let fileByURL: [URL: Data]
    private(set) var downloadCount = 0

    init(fileByURL: [URL: Data]) {
        self.fileByURL = fileByURL
    }

    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        downloadCount += 1
        guard let data = fileByURL[url] else {
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: 404)
        }
        let total = Int64(data.count)
        let mid = total / 2
        onProgress(APKDownloadProgress(bytesWritten: mid, totalBytes: total))
        try data.write(to: destinationURL, options: [.atomic])
        onProgress(APKDownloadProgress(bytesWritten: total, totalBytes: total))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class RecordingADBExecutor: ADBExecuting, @unchecked Sendable {
    private let response: ([String]) -> ADBProcessResult
    private(set) var commands: [[String]] = []

    init(response: @escaping ([String]) -> ADBProcessResult = { _ in
        ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
    }) {
        self.response = response
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        commands.append(arguments)
        return response(arguments)
    }
}

@Suite("APK Download Manager & Install Coordinator")
struct APKInstallerTests {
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

    @Test("APKDownloadManager verifies SHA-256, reports progress, reuses cache, rejects mismatch, and prunes")
    func downloadManagerLifecycle() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-apk-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v1Data, v1Info) = try loadAPK("sample-app-v1.apk")
        let (v2Data, v2Info) = try loadAPK("sample-app-v2.apk")
        let url1 = URL(string: "https://fixtures.teleporter.studio/v1.apk")!
        let url2 = URL(string: "https://fixtures.teleporter.studio/v2.apk")!

        let downloader = MockAPKDownloader(fileByURL: [url1: v1Data, url2: v2Data])
        let manager = APKDownloadManager(cacheDirectory: cacheDir, downloader: downloader)

        final class ProgressBox: @unchecked Sendable {
            var fractions: [Double] = []
        }
        let box = ProgressBox()

        let path1 = try await manager.downloadAPK(from: url1, expectedSha256: v1Info.fileSha256) { p in
            if let f = p.fractionCompleted { box.fractions.append(f) }
        }
        #expect(FileManager.default.fileExists(atPath: path1.path))
        #expect(box.fractions.last == 1.0)
        #expect(downloader.downloadCount == 1)

        // Second download with same expected SHA-256 reuses verified cache (no network hit).
        let cachedPath = try await manager.downloadAPK(from: url1, expectedSha256: v1Info.fileSha256)
        #expect(cachedPath == path1)
        #expect(downloader.downloadCount == 1)

        // Mismatched SHA-256 fails and leaves no .part file behind.
        let wrongSha = String(repeating: "0", count: 64)
        await #expect(throws: APKDownloadError.checksumMismatch(expected: wrongSha, actual: v2Info.fileSha256)) {
            _ = try await manager.downloadAPK(from: url2, expectedSha256: wrongSha)
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        #expect(!entries.contains(where: { $0.hasSuffix(".part") }))

        // Download v2, then prune cache to smaller than 2 APKs -> evicts older v1.
        try await Task.sleep(for: .milliseconds(20))
        _ = try await manager.downloadAPK(from: url2, expectedSha256: v2Info.fileSha256)
        try await manager.pruneCache(maxBytes: v2Info.fileSize + 512)
        let afterPrune = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        #expect(afterPrune == ["\(v2Info.fileSha256).apk"])
    }

    @Test("APKInstallCoordinator verifies F-Droid SHA-256, signer, SDK compatibility, and executes adb install -r")
    func installFDroidPipelineAndGuards() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-fdroid-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v1Data, v1Info) = try loadAPK("sample-app-v1.apk")
        let signerA = try #require(v1Info.primarySignerSha256)
        let otherSigner = String(repeating: "F", count: 64)

        let apkURL = URL(string: "https://fixtures.teleporter.studio/fdroid/repo/sample-app-v1.apk")!
        let downloader = MockAPKDownloader(fileByURL: [apkURL: v1Data])
        let manager = APKDownloadManager(cacheDirectory: cacheDir, downloader: downloader)
        let adbExec = RecordingADBExecutor()
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let coordinator = APKInstallCoordinator(
            downloadManager: manager,
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store
        )

        let repo = FDroidRepoConfig(
            id: "fixture",
            name: "Fixture",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: String(repeating: "A", count: 64)
        )
        let version = FDroidPackageVersion(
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
            nativeCode: ["arm64-v8a"],
            added: nil,
            whatsNew: nil
        )
        let pixelProps = AndroidDeviceProperties(
            manufacturer: "Google",
            model: "Pixel 11 Pro XL",
            device: "kodiak",
            androidRelease: "17",
            sdkInt: 37,
            supportedABIs: ["arm64-v8a"],
            supported32BitABIs: []
        )

        // 1. Happy path executes `adb -s <serial> install -r <path>`
        let installedResult = try await coordinator.installFDroidVersion(
            repo: repo,
            version: version,
            serial: "PIXEL123",
            deviceProperties: pixelProps
        )
        #expect(installedResult.manifest.versionCode == 1)
        #expect(adbExec.commands.count == 1)
        #expect(adbExec.commands[0].prefix(4) == ["-s", "PIXEL123", "install", "-r"])

        // 2. Installed Play Store app with different signer is blocked before ADB is called.
        let playInstalled = InstalledPackageInfo(
            packageName: "studio.teleporter.fixtureapp",
            versionCode: 1,
            versionName: "1.0.0",
            installerPackageName: "com.android.vending",
            signerSha256s: [otherSigner]
        )
        await #expect(throws: APKInstallError.installedSignerMismatch(packageName: "studio.teleporter.fixtureapp", installed: [otherSigner], actual: signerA)) {
            _ = try await coordinator.installFDroidVersion(
                repo: repo,
                version: version,
                serial: "PIXEL123",
                deviceProperties: pixelProps,
                installedPackage: playInstalled
            )
        }
        #expect(adbExec.commands.count == 1) // ADB was NOT called

        // 2b. F-Droid index packageName mismatch & signer mismatch are caught before ADB runs.
        let wrongPkgVersion = FDroidPackageVersion(
            packageName: "com.wrong.pkg",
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
        await #expect(throws: APKInstallError.packageNameMismatch(expected: "com.wrong.pkg", actual: "studio.teleporter.fixtureapp")) {
            _ = try await coordinator.installFDroidVersion(repo: repo, version: wrongPkgVersion, serial: "PIXEL123")
        }

        let wrongSignerVersion = FDroidPackageVersion(
            packageName: "studio.teleporter.fixtureapp",
            versionCode: 1,
            versionName: "1.0.0",
            apkPath: "/sample-app-v1.apk",
            sha256: v1Info.fileSha256,
            size: v1Info.fileSize,
            minSdkVersion: 29,
            targetSdkVersion: 36,
            maxSdkVersion: nil,
            signerSha256s: [otherSigner],
            nativeCode: [],
            added: nil,
            whatsNew: nil
        )
        await #expect(throws: APKInstallError.signerMismatch(expected: otherSigner, actual: signerA)) {
            _ = try await coordinator.installFDroidVersion(repo: repo, version: wrongSignerVersion, serial: "PIXEL123")
        }
        #expect(adbExec.commands.count == 1)

        // 3. Old Android device below minSdkVersion (29) is blocked before ADB is called.
        let oldPhone = AndroidDeviceProperties(
            manufacturer: "Old",
            model: "Legacy",
            device: "old",
            androidRelease: "9",
            sdkInt: 28,
            supportedABIs: ["arm64-v8a"],
            supported32BitABIs: ["armeabi-v7a"]
        )
        await #expect(throws: APKInstallError.sdkIncompatible(deviceSDK: 28, minSDK: 29)) {
            _ = try await coordinator.installFDroidVersion(
                repo: repo,
                version: version,
                serial: "OLD123",
                deviceProperties: oldPhone
            )
        }
        #expect(adbExec.commands.count == 1)

        // 4. Uninstall executes `adb -s <serial> uninstall <pkg>`.
        try await coordinator.uninstallPackage(serial: "PIXEL123", packageName: "studio.teleporter.fixtureapp")
        #expect(adbExec.commands.last == ["-s", "PIXEL123", "uninstall", "studio.teleporter.fixtureapp"])
    }

    @Test("APKInstallCoordinator handles GitHub TOFU rejection, approval + SQLite pin, auto-verified upgrade, and compromised signer block")
    func installGitReleaseTOFUAndPinning() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-git-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v1Data, v1Info) = try loadAPK("sample-app-v1.apk")
        let (v2Data, v2Info) = try loadAPK("sample-app-v2.apk")
        let (v3Data, v3Info) = try loadAPK("sample-app-v3-wrong-signer.apk")
        let signerA = try #require(v1Info.primarySignerSha256)
        let signerB = try #require(v3Info.primarySignerSha256)

        let url1 = URL(string: "https://github.com/teleporter-studio/fixture-app/releases/download/v1.0.0/app.apk")!
        let url2 = URL(string: "https://github.com/teleporter-studio/fixture-app/releases/download/v1.1.0/app.apk")!
        let url3 = URL(string: "https://github.com/teleporter-studio/fixture-app/releases/download/v2.0.0/app.apk")!

        let downloader = MockAPKDownloader(fileByURL: [url1: v1Data, url2: v2Data, url3: v3Data])
        let manager = APKDownloadManager(cacheDirectory: cacheDir, downloader: downloader)
        let adbExec = RecordingADBExecutor()
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let trackedConfig = GitReleaseAppConfig(
            id: "gh-fixture",
            provider: .github,
            displayName: "Fixture App",
            repoUrl: "https://github.com/teleporter-studio/fixture-app",
            owner: "teleporter-studio",
            repo: "fixture-app"
        )
        try await store.upsertGitReleaseApp(trackedConfig)

        let coordinator = APKInstallCoordinator(
            downloadManager: manager,
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store
        )

        let rel1 = GitRelease(id: "1", tagName: "v1.0.0", name: "v1.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let asset1 = GitReleaseAsset(id: "a1", name: "app-arm64-v8a.apk", size: v1Info.fileSize, downloadURL: url1, sha256Digest: v1Info.fileSha256)

        // 0. Unpinned first-install colliding with an existing Play-signed app is caught via installedPackageLookup
        // BEFORE TOFU or ADB runs, and carries the discovered packageName for Uninstall & Reinstall recovery.
        let playCollision = InstalledPackageInfo(
            packageName: "studio.teleporter.fixtureapp",
            versionCode: 1,
            versionName: "1.0.0",
            installerPackageName: "com.android.vending",
            signerSha256s: [signerB]
        )
        do {
            _ = try await coordinator.installGitReleaseAsset(
                app: trackedConfig,
                release: rel1,
                asset: asset1,
                serial: "PIXEL123",
                installedPackageLookup: { pkg in pkg == playCollision.packageName ? playCollision : nil },
                confirmTOFU: { _ in Issue.record("TOFU should not prompt on installed signer mismatch"); return true }
            )
            Issue.record("Expected installedSignerMismatch")
        } catch let err as APKInstallError {
            #expect(err == .installedSignerMismatch(packageName: "studio.teleporter.fixtureapp", installed: [signerB], actual: signerA))
            let diag = ErrorDiagnosticMapper.map(err)
            #expect(diag.recoveryAction == .uninstallAndReinstall(packageName: "studio.teleporter.fixtureapp"))
        }
        #expect(adbExec.commands.isEmpty)

        // 1. User rejects TOFU confirmation -> throws .tofuRejected and never calls ADB.
        await #expect(throws: APKInstallError.tofuRejected) {
            _ = try await coordinator.installGitReleaseAsset(
                app: trackedConfig,
                release: rel1,
                asset: asset1,
                serial: "PIXEL123",
                confirmTOFU: { _ in false }
            )
        }
        #expect(adbExec.commands.isEmpty)

        // 2. User approves TOFU -> installs via ADB AND persists pin into SQLite.
        _ = try await coordinator.installGitReleaseAsset(
            app: trackedConfig,
            release: rel1,
            asset: asset1,
            serial: "PIXEL123",
            confirmTOFU: { _ in true }
        )
        #expect(adbExec.commands.count == 1)

        let pinnedApp = try await #require(try store.gitReleaseApp(id: "gh-fixture"))
        #expect(pinnedApp.config.pinnedPackageName == "studio.teleporter.fixtureapp")
        #expect(pinnedApp.config.pinnedSignerSha256 == signerA)
        #expect(pinnedApp.config.lastInstalledTag == "v1.0.0")
        #expect(pinnedApp.config.lastInstalledVersionCode == 1)

        // 3. Subsequent v2 upgrade with same signer A skips TOFU prompt automatically.
        let rel2 = GitRelease(id: "2", tagName: "v1.1.0", name: "v1.1.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let asset2 = GitReleaseAsset(id: "a2", name: "app-arm64-v8a.apk", size: v2Info.fileSize, downloadURL: url2, sha256Digest: v2Info.fileSha256)

        final class Counter: @unchecked Sendable { var tofuPrompted = false }
        let counter = Counter()

        _ = try await coordinator.installGitReleaseAsset(
            app: pinnedApp.config,
            release: rel2,
            asset: asset2,
            serial: "PIXEL123",
            confirmTOFU: { _ in counter.tofuPrompted = true; return false }
        )
        #expect(!counter.tofuPrompted)
        #expect(adbExec.commands.count == 2)
        #expect(try await store.gitReleaseApp(id: "gh-fixture")?.config.lastInstalledVersionCode == 2)

        // 4. Compromised v3 signed with key B is blocked with .signerMismatch before ADB runs.
        let rel3 = GitRelease(id: "3", tagName: "v2.0.0", name: "v2.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let asset3 = GitReleaseAsset(id: "a3", name: "app-arm64-v8a.apk", size: v3Info.fileSize, downloadURL: url3, sha256Digest: v3Info.fileSha256)

        await #expect(throws: APKInstallError.signerMismatch(expected: signerA, actual: signerB)) {
            _ = try await coordinator.installGitReleaseAsset(
                app: pinnedApp.config,
                release: rel3,
                asset: asset3,
                serial: "PIXEL123",
                confirmTOFU: { _ in true }
            )
        }
        #expect(adbExec.commands.count == 2)
    }

    @Test("TeleporterURLSession, APKDownloadManager, and URLSessionHTTPTransport reject insecure HTTP URLs by default")
    func enforceHTTPSForDownloadsAndHTTPTransport() async throws {
        #expect(TeleporterURLSession.isAllowedURL(URL(string: "https://example.com/app.apk")!))
        #expect(!TeleporterURLSession.isAllowedURL(URL(string: "http://localhost:8080/app.apk")!))
        #expect(!TeleporterURLSession.isAllowedURL(URL(string: "http://127.0.0.1:9000/app.apk")!))
        #expect(TeleporterURLSession.isAllowedURL(URL(string: "http://localhost:8080/app.apk")!, allowInsecureLoopback: true))
        #expect(TeleporterURLSession.isAllowedURL(URL(string: "http://127.0.0.1:9000/app.apk")!, allowInsecureLoopback: true))
        #expect(!TeleporterURLSession.isAllowedURL(URL(string: "http://example.com/app.apk")!))
        #expect(!TeleporterURLSession.isAllowedURL(URL(string: "ftp://example.com/app.apk")!))
        #expect(!TeleporterURLSession.isAllowedURL(URL(string: "file:///tmp/app.apk")!))

        let insecureURL = URL(string: "http://example.com/evil.apk")!
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-https-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let manager = APKDownloadManager(cacheDirectory: cacheDir, downloader: MockAPKDownloader(fileByURL: [:]))
        await #expect(throws: APKDownloadError.insecureURL(insecureURL.absoluteString)) {
            _ = try await manager.downloadAPK(from: insecureURL)
        }

        let transport = URLSessionHTTPTransport()
        await #expect(throws: HTTPTransportError.insecureURL(insecureURL.absoluteString)) {
            _ = try await transport.get(url: insecureURL)
        }
    }

    @Test("URLSessionAPKDownloader streams multi-chunk downloads, computes SHA-256, and cleans up on HTTP errors")
    func urlSessionStreamingDownloaderChunksAndErrors() async throws {
        final class StubAPKURLProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var payloadByURL: [URL: (status: Int, data: Data)] = [:]

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                guard let url = request.url, let stub = Self.payloadByURL[url] else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let headers = ["Content-Length": "\(stub.data.count)"]
                let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                // Emit in multiple 40 KiB chunks to exercise streaming progress & incremental SHA-256.
                var offset = 0
                while offset < stub.data.count {
                    let end = min(offset + 40_960, stub.data.count)
                    client?.urlProtocol(self, didLoad: stub.data[offset..<end])
                    offset = end
                    // Without a pause URLSession merges the chunks into a few large deliveries.
                    Thread.sleep(forTimeInterval: 0.003)
                }
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        let payload = Data((0..<(100 * 40_960)).map { UInt8($0 & 0xFF) })
        let expectedSha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let okURL = URL(string: "https://downloads.teleporter.studio/chunked.apk")!
        let missingURL = URL(string: "https://downloads.teleporter.studio/missing.apk")!
        StubAPKURLProtocol.payloadByURL = [
            okURL: (200, payload),
            missingURL: (404, Data("Not Found".utf8)),
        ]
        defer { StubAPKURLProtocol.payloadByURL = [:] }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubAPKURLProtocol.self]
        let session = URLSession(configuration: config)
        let downloader = URLSessionAPKDownloader(session: session)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-stream-dl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dest = dir.appendingPathComponent("out.apk")
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _values: [APKDownloadProgress] = []
            func append(_ p: APKDownloadProgress) { lock.lock(); _values.append(p); lock.unlock() }
            var values: [APKDownloadProgress] { lock.lock(); defer { lock.unlock() }; return _values }
        }
        let recorder = ProgressRecorder()

        let start = ContinuousClock.now
        let sha = try await downloader.download(from: okURL, to: dest) { progress in
            recorder.append(progress)
        }
        let elapsed = ContinuousClock.now - start
        #expect(sha == expectedSha)
        // 100 chunks arrive, but progress is limited by time: the first chunk, one per interval, and the final count.
        #expect(recorder.values.count <= Int(elapsed / ProgressThrottle.interval) + 2)
        #expect(try Data(contentsOf: dest) == payload)
        #expect(recorder.values.count >= 2)
        #expect(recorder.values.last?.bytesWritten == Int64(payload.count))
        #expect(recorder.values.last?.fractionCompleted == 1.0)

        let badDest = dir.appendingPathComponent("missing.apk")
        await #expect(throws: APKDownloadError.httpError(url: missingURL.absoluteString, statusCode: 404)) {
            _ = try await downloader.download(from: missingURL, to: badDest) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: badDest.path))
    }

    @Test("APKDownloadManager supports HTTP Range/If-Range 206 resume, 416 recovery, 200 fallback, and ETag 304 cache validation")
    func httpETagAndRangeResumeFlows() async throws {
        // 1. Content-Range and If-Range validator unit checks
        let parsed = HTTPContentRange.parse("bytes 100-199/300")
        #expect(parsed == HTTPContentRange(start: 100, end: 199, total: 300))
        #expect(HTTPContentRange.parse("bytes 0-9/*") == HTTPContentRange(start: 0, end: 9, total: nil))
        #expect(HTTPContentRange.parse("invalid") == nil)

        #expect(APKDownloadMetadata(etag: "\"strong-1\"", lastModified: "Wed, 01 Jan 2026 00:00:00 GMT").ifRangeValidator == "\"strong-1\"")
        #expect(APKDownloadMetadata(etag: "W/\"weak-1\"", lastModified: "Wed, 01 Jan 2026 00:00:00 GMT").ifRangeValidator == "Wed, 01 Jan 2026 00:00:00 GMT")
        #expect(APKDownloadMetadata(etag: "W/\"weak-1\"", lastModified: nil).ifRangeValidator == nil)

        // 2. Real URLProtocol-driven resume & ETag 304 scenarios
        final class ResumableStubURLProtocol: URLProtocol, @unchecked Sendable {
            enum Mode {
                case failMidway(cutAt: Int, etag: String)
                case serveFull(etag: String)
                case force416ThenFull(etag: String)
            }
            nonisolated(unsafe) static var payload: Data = Data()
            nonisolated(unsafe) static var mode: Mode = .serveFull(etag: "\"v1\"")
            nonisolated(unsafe) static var recordedRequests: [URLRequest] = []
            nonisolated(unsafe) static var served416Once = false

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                Self.recordedRequests.append(request)
                guard let url = request.url else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }

                let data = Self.payload
                let rangeHeader = request.value(forHTTPHeaderField: "Range")
                let ifRange = request.value(forHTTPHeaderField: "If-Range")
                let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")

                switch Self.mode {
                case let .failMidway(cutAt, etag):
                    let headers = [
                        "Content-Length": "\(data.count)",
                        "ETag": etag,
                        "Accept-Ranges": "bytes",
                    ]
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data[0..<cutAt])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                        guard let self else { return }
                        self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }

                case let .force416ThenFull(etag):
                    if rangeHeader != nil && !Self.served416Once {
                        Self.served416Once = true
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 416,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Range": "bytes */\(data.count)"]
                        )!
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocolDidFinishLoading(self)
                    } else {
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Length": "\(data.count)", "ETag": etag]
                        )!
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocol(self, didLoad: data)
                        client?.urlProtocolDidFinishLoading(self)
                    }

                case let .serveFull(etag):
                    if let ifNoneMatch, ifNoneMatch == etag {
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 304,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["ETag": etag]
                        )!
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocolDidFinishLoading(self)
                        return
                    }

                    if let rangeHeader,
                       rangeHeader.hasPrefix("bytes="),
                       (ifRange == nil || ifRange == etag),
                       let start = Int(rangeHeader.dropFirst("bytes=".count).replacingOccurrences(of: "-", with: "")),
                       start > 0, start < data.count {
                        let slice = data[start..<data.count]
                        let headers = [
                            "Content-Length": "\(slice.count)",
                            "Content-Range": "bytes \(start)-\(data.count - 1)/\(data.count)",
                            "ETag": etag,
                        ]
                        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocol(self, didLoad: slice)
                        client?.urlProtocolDidFinishLoading(self)
                        return
                    }

                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Length": "\(data.count)", "ETag": etag]
                    )!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                }
            }

            override func stopLoading() {}
        }

        let payload = Data((0..<(160 * 1024)).map { UInt8(($0 * 7) & 0xFF) })
        let expectedSha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let apkURL = URL(string: "https://downloads.teleporter.studio/resumable.apk")!

        ResumableStubURLProtocol.payload = payload
        ResumableStubURLProtocol.recordedRequests = []
        ResumableStubURLProtocol.served416Once = false
        defer {
            ResumableStubURLProtocol.payload = Data()
            ResumableStubURLProtocol.recordedRequests = []
            ResumableStubURLProtocol.served416Once = false
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResumableStubURLProtocol.self]
        let downloader = URLSessionAPKDownloader(session: URLSession(configuration: config))

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-resume-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let manager = APKDownloadManager(cacheDirectory: cacheDir, downloader: downloader)

        // A) First attempt drops halfway -> partial file & resume metadata are preserved on disk.
        let cutAt = 64 * 1024
        ResumableStubURLProtocol.mode = .failMidway(cutAt: cutAt, etag: "\"etag-v1\"")
        await #expect(throws: Error.self) {
            _ = try await manager.downloadAPK(from: apkURL, expectedSha256: nil)
        }
        let entriesAfterDrop = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        #expect(entriesAfterDrop.contains(where: { $0.hasSuffix(".apk.part") }))
        #expect(entriesAfterDrop.contains(where: { $0.hasSuffix(".resume.json") }))

        // B) Second attempt sends Range + If-Range and resumes via 206 Partial Content!
        ResumableStubURLProtocol.mode = .serveFull(etag: "\"etag-v1\"")
        let resumedURL = try await manager.downloadAPK(from: apkURL, expectedSha256: nil)
        #expect(try Data(contentsOf: resumedURL) == payload)
        #expect(try APKDownloadManager.sha256File(at: resumedURL) == expectedSha)
        let resumeRequest = try #require(ResumableStubURLProtocol.recordedRequests.last)
        #expect(resumeRequest.value(forHTTPHeaderField: "Range") == "bytes=\(cutAt)-")
        #expect(resumeRequest.value(forHTTPHeaderField: "If-Range") == "\"etag-v1\"")

        // C) Subsequent download without expectedSha256 sends If-None-Match -> 304 reuses cached APK!
        let countBefore304 = ResumableStubURLProtocol.recordedRequests.count
        let cachedURL = try await manager.downloadAPK(from: apkURL, expectedSha256: nil)
        #expect(cachedURL == resumedURL)
        #expect(ResumableStubURLProtocol.recordedRequests.count == countBefore304 + 1)
        #expect(ResumableStubURLProtocol.recordedRequests.last?.value(forHTTPHeaderField: "If-None-Match") == "\"etag-v1\"")

        // D) Changed ETag on server forces clean 200 full replacement on resume (no corrupted stitch).
        let apkURL2 = URL(string: "https://downloads.teleporter.studio/changed-etag.apk")!
        ResumableStubURLProtocol.mode = .failMidway(cutAt: 32 * 1024, etag: "\"old-etag\"")
        await #expect(throws: Error.self) {
            _ = try await manager.downloadAPK(from: apkURL2, expectedSha256: nil)
        }
        ResumableStubURLProtocol.mode = .serveFull(etag: "\"new-etag\"")
        let replacedURL = try await manager.downloadAPK(from: apkURL2, expectedSha256: nil)
        #expect(try Data(contentsOf: replacedURL) == payload)

        // E) 416 Range Not Satisfiable clears stale partial and retries from byte 0 cleanly.
        let apkURL3 = URL(string: "https://downloads.teleporter.studio/recover-416.apk")!
        ResumableStubURLProtocol.mode = .failMidway(cutAt: 16 * 1024, etag: "\"etag-416\"")
        await #expect(throws: Error.self) {
            _ = try await manager.downloadAPK(from: apkURL3, expectedSha256: nil)
        }
        ResumableStubURLProtocol.mode = .force416ThenFull(etag: "\"etag-416\"")
        let recoveredURL = try await manager.downloadAPK(from: apkURL3, expectedSha256: nil)
        #expect(try Data(contentsOf: recoveredURL) == payload)
        #expect(ResumableStubURLProtocol.served416Once)
    }

    @Test("SiblingChecksumResolver parses GNU/BSD/bare .sha256 assets and APKInstallCoordinator enforces them on GitHub installs")
    func siblingChecksumResolutionAndEnforcement() async throws {
        let hexA = String(repeating: "a", count: 64)
        let hexB = String(repeating: "b", count: 64)

        // 1. Parser format coverage
        #expect(
            SiblingChecksumResolver.parseSHA256(
                from: "\(hexA)  ./dist/app-arm64-v8a.apk\n",
                forAPKName: "app-arm64-v8a.apk",
                allowBareDigest: false
            ) == hexA
        )
        #expect(
            SiblingChecksumResolver.parseSHA256(
                from: "\(hexA) *app-arm64-v8a.apk\n\(hexB) *app-universal.apk\n",
                forAPKName: "app-universal.apk",
                allowBareDigest: false
            ) == hexB
        )
        #expect(
            SiblingChecksumResolver.parseSHA256(
                from: "SHA256 (app-arm64-v8a.apk) = \(hexA.uppercased())\n",
                forAPKName: "app-arm64-v8a.apk",
                allowBareDigest: false
            ) == hexA
        )
        #expect(
            SiblingChecksumResolver.parseSHA256(
                from: "\(hexA)\n",
                forAPKName: "app-arm64-v8a.apk",
                allowBareDigest: true
            ) == hexA
        )
        // Bare digest rejected for aggregate SHA256SUMS files
        #expect(
            SiblingChecksumResolver.parseSHA256(
                from: "\(hexA)\n",
                forAPKName: "app-arm64-v8a.apk",
                allowBareDigest: false
            ) == nil
        )

        // 2. Resolver priority & end-to-end enforcement in APKInstallCoordinator
        final class StubChecksumTransport: HTTPTransport, @unchecked Sendable {
            private let responses: [URL: HTTPResponse]
            private(set) var requestedURLs: [URL] = []
            init(responses: [URL: HTTPResponse]) { self.responses = responses }
            func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
                requestedURLs.append(url)
                return responses[url] ?? HTTPResponse(statusCode: 404)
            }
        }

        let (v1Data, v1Info) = try loadAPK("sample-app-v1.apk")
        let apkURL = URL(string: "https://github.com/o/r/releases/download/v1.0.0/sample-app-v1.apk")!
        let siblingURL = URL(string: "https://github.com/o/r/releases/download/v1.0.0/sample-app-v1.apk.sha256")!
        let sumsURL = URL(string: "https://github.com/o/r/releases/download/v1.0.0/SHA256SUMS.txt")!

        // Native digest wins with zero network requests
        let nativeTransport = StubChecksumTransport(responses: [:])
        let nativeResolver = SiblingChecksumResolver(transport: nativeTransport)
        let nativeAsset = GitReleaseAsset(id: "1", name: "sample-app-v1.apk", size: v1Info.fileSize, downloadURL: apkURL, sha256Digest: v1Info.fileSha256)
        let siblingAsset = GitReleaseAsset(id: "2", name: "sample-app-v1.apk.sha256", size: 100, downloadURL: siblingURL)
        let sumsAsset = GitReleaseAsset(id: "3", name: "SHA256SUMS.txt", size: 200, downloadURL: sumsURL)
        let relWithNative = GitRelease(id: "10", tagName: "v1.0.0", name: "v1.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [nativeAsset, siblingAsset])
        #expect(await nativeResolver.resolveExpectedSHA256(for: nativeAsset, in: relWithNative) == v1Info.fileSha256)
        #expect(nativeTransport.requestedURLs.isEmpty)

        // Aggregate SHA256SUMS.txt fallback when no per-asset .sha256 exists
        let sumsTransport = StubChecksumTransport(responses: [
            sumsURL: HTTPResponse(statusCode: 200, body: Data("\(v1Info.fileSha256)  sample-app-v1.apk\n".utf8)),
        ])
        let sumsResolver = SiblingChecksumResolver(transport: sumsTransport)
        let noDigestAsset = GitReleaseAsset(id: "1", name: "sample-app-v1.apk", size: v1Info.fileSize, downloadURL: apkURL, sha256Digest: nil)
        let relWithSums = GitRelease(id: "11", tagName: "v1.0.0", name: "v1.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [noDigestAsset, sumsAsset])
        #expect(await sumsResolver.resolveExpectedSHA256(for: noDigestAsset, in: relWithSums) == v1Info.fileSha256)

        // End-to-end APKInstallCoordinator: tampered sibling .sha256 blocks install before ADB runs!
        let badSha = String(repeating: "f", count: 64)
        let badTransport = StubChecksumTransport(responses: [
            siblingURL: HTTPResponse(statusCode: 200, body: Data("\(badSha)  sample-app-v1.apk\n".utf8)),
        ])
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-sibling-sha-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let adbExec = RecordingADBExecutor()
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let appConfig = GitReleaseAppConfig(
            id: "gh-sibling",
            provider: .github,
            displayName: "Sibling Test",
            repoUrl: "https://github.com/o/r",
            owner: "o",
            repo: "r",
            pinnedSignerSha256: try #require(v1Info.primarySignerSha256)
        )
        try await store.upsertGitReleaseApp(appConfig)

        let relWithSibling = GitRelease(id: "12", tagName: "v1.0.0", name: "v1.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [noDigestAsset, siblingAsset])
        let failingCoordinator = APKInstallCoordinator(
            downloadManager: APKDownloadManager(cacheDirectory: cacheDir, downloader: MockAPKDownloader(fileByURL: [apkURL: v1Data])),
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store,
            checksumResolver: SiblingChecksumResolver(transport: badTransport)
        )
        await #expect(throws: APKInstallError.downloadFailed(.checksumMismatch(expected: badSha, actual: v1Info.fileSha256))) {
            _ = try await failingCoordinator.installGitReleaseAsset(
                app: appConfig,
                release: relWithSibling,
                asset: noDigestAsset,
                serial: "PIXEL123",
                confirmTOFU: { _ in true }
            )
        }
        #expect(adbExec.commands.isEmpty)

        // Matching sibling .sha256 allows install to proceed and invoke ADB.
        let goodTransport = StubChecksumTransport(responses: [
            siblingURL: HTTPResponse(statusCode: 200, body: Data("\(v1Info.fileSha256)  sample-app-v1.apk\n".utf8)),
        ])
        let passingCoordinator = APKInstallCoordinator(
            downloadManager: APKDownloadManager(cacheDirectory: cacheDir, downloader: MockAPKDownloader(fileByURL: [apkURL: v1Data])),
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store,
            checksumResolver: SiblingChecksumResolver(transport: goodTransport)
        )
        let inspected = try await passingCoordinator.installGitReleaseAsset(
            app: appConfig,
            release: relWithSibling,
            asset: noDigestAsset,
            serial: "PIXEL123",
            confirmTOFU: { _ in true }
        )
        #expect(inspected.fileSha256 == v1Info.fileSha256)
        #expect(adbExec.commands.count == 1)
    }

    @Test("APKInstallVerifier enforces SDK, ABI, F-Droid signer, and Git TOFU/downgrade rules without I/O")
    func pureInstallVerifierPolicyChecks() throws {
        let signerA = String(repeating: "A", count: 64)
        let signerB = String(repeating: "B", count: 64)
        let sha = String(repeating: "1", count: 64)

        let apk32 = APKInspectionResult(
            manifest: APKManifestInfo(packageName: "com.example.app", versionCode: 2, versionName: "1.1.0", minSdkVersion: 29, targetSdkVersion: 35, maxSdkVersion: nil),
            fileSha256: sha,
            fileSize: 1024,
            nativeABIs: ["armeabi-v7a"],
            signingSchemeVersion: 3,
            signerSha256s: [signerA],
            pastSignerSha256s: []
        )
        let apk64 = APKInspectionResult(
            manifest: APKManifestInfo(packageName: "com.example.app", versionCode: 2, versionName: "1.1.0", minSdkVersion: 29, targetSdkVersion: 35, maxSdkVersion: nil),
            fileSha256: sha,
            fileSize: 1024,
            nativeABIs: ["arm64-v8a"],
            signingSchemeVersion: 3,
            signerSha256s: [signerA],
            pastSignerSha256s: []
        )
        let device64 = AndroidDeviceProperties(
            manufacturer: "Google",
            model: "Pixel",
            device: "kodiak",
            androidRelease: "17",
            sdkInt: 37,
            supportedABIs: ["arm64-v8a"],
            supported32BitABIs: []
        )

        let gitAppUnpinned = GitReleaseAppConfig(
            id: "gh-example",
            provider: .github,
            displayName: "Example",
            repoUrl: "https://github.com/o/r",
            owner: "o",
            repo: "r"
        )
        let release = GitRelease(id: "1", tagName: "v1.1.0", name: "v1.1.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let asset = GitReleaseAsset(id: "a1", name: "app.apk", size: 1024, downloadURL: URL(string: "https://github.com/o/r/releases/download/v1.1.0/app.apk")!)
        let gitTarget = APKInstallTarget.gitRelease(app: gitAppUnpinned, release: release, asset: asset)

        // 32-bit APK rejected on 64-bit-only device
        #expect(throws: APKInstallError.abiIncompatible(deviceABIs: ["arm64-v8a"], apkABIs: ["armeabi-v7a"])) {
            _ = try APKInstallVerifier.verify(apk: apk32, target: gitTarget, deviceProperties: device64)
        }

        // Unpinned Git APK requires TOFU confirmation
        let tofuDecision = try APKInstallVerifier.verify(apk: apk64, target: gitTarget, deviceProperties: device64)
        #expect(tofuDecision == .requiresTOFUConfirmation(
            packageName: "com.example.app",
            versionName: "1.1.0",
            versionCode: 2,
            signerSha256: signerA,
            signingSchemeVersion: 3
        ))

        // Non-newer versionCode rejected when requireHigherVersionWhenInstalled is true (batch update guard)
        let installedSameVersion = InstalledPackageInfo(
            packageName: "com.example.app",
            versionCode: 2,
            versionName: "1.1.0",
            signerSha256s: [signerA]
        )
        #expect(throws: APKInstallError.adbError(.installFailed(code: .versionDowngrade, rawOutput: "Candidate versionCode is not newer"))) {
            _ = try APKInstallVerifier.verify(
                apk: apk64,
                target: gitTarget,
                deviceProperties: device64,
                installedPackage: installedSameVersion,
                requireHigherVersionWhenInstalled: true
            )
        }

        // F-Droid target resolves installed signer via installedPackageLookup and blocks mismatch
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
            nativeCode: ["arm64-v8a"],
            added: nil,
            whatsNew: nil
        )
        let installedOtherSigner = InstalledPackageInfo(
            packageName: "com.example.app",
            versionCode: 1,
            versionName: "1.0.0",
            signerSha256s: [signerB]
        )
        #expect(throws: APKInstallError.installedSignerMismatch(packageName: "com.example.app", installed: [signerB], actual: signerA)) {
            _ = try APKInstallVerifier.verify(
                apk: apk64,
                target: .fdroid(repo: fdroidRepo, version: fdroidVersion),
                deviceProperties: device64,
                installedPackageLookup: { $0 == "com.example.app" ? installedOtherSigner : nil }
            )
        }
    }
}
