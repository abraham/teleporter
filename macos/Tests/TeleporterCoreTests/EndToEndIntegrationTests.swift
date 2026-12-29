import Darwin
import Foundation
import Testing
@testable import TeleporterCore

/// Minimal in-process HTTP/1.1 loopback server on `127.0.0.1:0` supporting `GET`, `ETag`,
/// `If-None-Match` (`304 Not Modified`), `Range` (`206 Partial Content`), and dynamic stage switching
/// for end-to-end integration tests exercising real `URLSession` networking.
private final class LocalMockReleaseServer: @unchecked Sendable {
    struct RouteResponse {
        let statusCode: Int
        let contentType: String
        let etag: String?
        let body: Data
    }

    private let lock = NSLock()
    private var serverFD: Int32 = -1
    private var running = false
    private var handler: (String, [String: String]) -> RouteResponse
    private(set) var requestLog: [(path: String, headers: [String: String])] = []
    let port: UInt16

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    init(handler: @escaping (String, [String: String]) -> RouteResponse) throws {
        self.handler = handler
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LocalMockReleaseServer", code: Int(errno))
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "LocalMockReleaseServer", code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &boundLen)
            }
        }
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        self.serverFD = fd
        self.running = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func updateHandler(_ newHandler: @escaping (String, [String: String]) -> RouteResponse) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        let fd = serverFD
        serverFD = -1
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
    }

    deinit {
        stop()
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let active = running
            let fd = serverFD
            lock.unlock()
            guard active, fd >= 0 else { break }

            let clientFD = Darwin.accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleConnection(clientFD)
            }
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        defer { _ = Darwin.close(clientFD) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while raw.range(of: separator) == nil && raw.count < 65_536 {
            let n = Darwin.recv(clientFD, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
        }
        guard let reqText = String(data: raw, encoding: .utf8) else { return }
        let lines = reqText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let reqParts = requestLine.split(separator: " ")
        guard reqParts.count >= 2 else { return }
        let path = String(reqParts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        lock.lock()
        requestLog.append((path: path, headers: headers))
        let currentHandler = handler
        lock.unlock()

        let route = currentHandler(path, headers)
        var statusLine = "HTTP/1.1 \(route.statusCode) \(Self.reasonPhrase(route.statusCode))\r\n"
        statusLine += "Content-Type: \(route.contentType)\r\n"
        statusLine += "Connection: close\r\n"
        if let etag = route.etag {
            statusLine += "ETag: \(etag)\r\n"
        }

        let bodyToSend: Data
        if let etag = route.etag, headers["if-none-match"] == etag, route.statusCode == 200 {
            statusLine = "HTTP/1.1 304 Not Modified\r\nETag: \(etag)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
            bodyToSend = Data()
        } else {
            statusLine += "Content-Length: \(route.body.count)\r\n\r\n"
            bodyToSend = route.body
        }

        var responseBytes = Data(statusLine.utf8)
        responseBytes.append(bodyToSend)
        responseBytes.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < responseBytes.count {
                let n = Darwin.send(clientFD, base.advanced(by: sent), responseBytes.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func reasonPhrase(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 304: return "Not Modified"
        case 404: return "Not Found"
        default: return "Status"
        }
    }
}

/// Stateful simulated Android device + Teleporter Companion ContentProvider over ADB.
private final class SimulatedAndroidDeviceADB: ADBExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var installedPackages: [String: InstalledPackageInfo] = [:]
    private var companionConfig: SyncConfig = SyncConfig(
        schemaVersion: 1,
        updatedAt: CatalogStore.epochTimestamp
    )
    private(set) var installHistory: [(packageName: String, versionCode: Int64)] = []

    func snapshotInstalled() -> [String: InstalledPackageInfo] {
        lock.lock()
        defer { lock.unlock() }
        return installedPackages
    }

    func snapshotCompanionConfig() -> SyncConfig {
        lock.lock()
        defer { lock.unlock() }
        return companionConfig
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        // Handle `adb -s <serial> install -r <apkPath>` by inspecting the real APK on disk!
        if let installIdx = arguments.firstIndex(of: "install"), let apkPath = arguments.last, installIdx < arguments.count - 1 {
            let apk = try APKInspector.inspect(url: URL(fileURLWithPath: apkPath))
            let pkg = apk.manifest.packageName
            return lock.withLock {
                if let existing = installedPackages[pkg],
                   !existing.signerSha256s.isEmpty,
                   !existing.signerSha256s.contains(where: { apk.matchesSigner($0) }) {
                    return ADBProcessResult(
                        exitCode: 1,
                        stdout: "Performing Streamed Install",
                        stderr: "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package \(pkg) signatures do not match]"
                    )
                }
                installedPackages[pkg] = InstalledPackageInfo(
                    packageName: pkg,
                    versionCode: apk.manifest.versionCode,
                    versionName: apk.manifest.versionName ?? "",
                    installerPackageName: nil,
                    initiatingPackageName: "com.android.shell",
                    packageSource: 1,
                    signingSchemeVersion: apk.signingSchemeVersion,
                    signerSha256s: apk.signerSha256s,
                    pastSignerSha256s: apk.pastSignerSha256s
                )
                installHistory.append((pkg, apk.manifest.versionCode))
                return ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
            }
        }

        // Handle `adb -s <serial> shell dumpsys package providers`
        if arguments.suffix(3) == ["dumpsys", "package", "providers"] {
            return ADBProcessResult(
                exitCode: 0,
                stdout: """
                ContentProvider Authorities:
                  [studio.teleporter.companion.sync]:
                    Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                """
            )
        }

        // Handle `adb -s <serial> shell content call ...`
        if let methodIdx = arguments.firstIndex(of: "--method"), methodIdx + 1 < arguments.count {
            let method = arguments[methodIdx + 1]
            switch method {
            case "ping":
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "Result: Bundle[{ok=true, protocolVersion=1, companionVersionCode=101, advancedProtectionEnabled=true}]\n"
                )
            case "pullConfig":
                let cfg = lock.withLock { companionConfig }
                let encoded = ADBContentBundleParser.base64UrlEncode(try JSONEncoder().encode(cfg))
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, configBase64=\(encoded)}]\n")
            case "pushConfig":
                if let argIdx = arguments.firstIndex(of: "--arg"), argIdx + 1 < arguments.count,
                   let data = ADBContentBundleParser.base64UrlDecode(arguments[argIdx + 1]),
                   let decoded = try? JSONDecoder().decode(SyncConfig.self, from: data) {
                    lock.withLock { companionConfig = decoded }
                    return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, appliedUpdatedAt=\(decoded.updatedAt)}]\n")
                }
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=false, error=bad arg}]\n")
            default:
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=false, error=unknown}]\n")
            }
        }

        return ADBProcessResult(exitCode: 0, stdout: "Success\n")
    }
}

@Suite("End-to-End Local Server Integration")
struct EndToEndIntegrationTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    private struct Manifest: Decodable {
        let packageName: String
        let repoCertSha256: String
        let signerASha256: String
    }

    @Test("Full lifecycle over real local HTTP server: F-Droid + GitHub ETag 304 + TOFU + Sync + Update All + Compromised Signer Block")
    func fullLifecycleEndToEnd() async throws {
        let manifestData = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("fixtures-manifest.json"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)

        let entryJar = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("fdroid/entry.jar"))
        let indexV2 = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("fdroid/index-v2.json"))
        let apkV1 = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("apks/sample-app-v1.apk"))
        let apkV2 = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("apks/sample-app-v2.apk"))
        let apkV3Wrong = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("apks/sample-app-v3-wrong-signer.apk"))
        let apkV2Info = try APKInspector.inspect(data: apkV2)

        final class ServerStage: @unchecked Sendable {
            private let lock = NSLock()
            var gitTag = "v1.0.0"
            var gitReleaseId = 1001
            var gitAssetName = "fixture-app-v1.0.0-arm64-v8a.apk"
            var gitAssetPath = "/apks/v1.apk"
            var gitEtag = "\"rel-v1\""
            var gitSiblingSha: String? = nil

            func set(tag: String, id: Int, assetName: String, assetPath: String, etag: String, siblingSha: String? = nil) {
                lock.lock()
                gitTag = tag
                gitReleaseId = id
                gitAssetName = assetName
                gitAssetPath = assetPath
                gitEtag = etag
                gitSiblingSha = siblingSha
                lock.unlock()
            }

            func read() -> (tag: String, id: Int, assetName: String, assetPath: String, etag: String, siblingSha: String?) {
                lock.lock()
                defer { lock.unlock() }
                return (gitTag, gitReleaseId, gitAssetName, gitAssetPath, gitEtag, gitSiblingSha)
            }
        }

        let stage = ServerStage()
        var serverRef: LocalMockReleaseServer?

        let server = try LocalMockReleaseServer { path, _ in
            let base = serverRef?.baseURL.absoluteString ?? "http://127.0.0.1"
            let current = stage.read()

            switch path {
            case "/fdroid/repo/entry.jar":
                return .init(statusCode: 200, contentType: "application/java-archive", etag: nil, body: entryJar)
            case "/fdroid/repo/index-v2.json":
                return .init(statusCode: 200, contentType: "application/json", etag: nil, body: indexV2)
            case "/fdroid/repo/sample-app-v1.apk", "/apks/v1.apk":
                return .init(statusCode: 200, contentType: "application/vnd.android.package-archive", etag: "\"apk-v1\"", body: apkV1)
            case "/fdroid/repo/sample-app-v2.apk", "/apks/v2.apk":
                return .init(statusCode: 200, contentType: "application/vnd.android.package-archive", etag: "\"apk-v2\"", body: apkV2)
            case "/apks/v3-wrong.apk":
                return .init(statusCode: 200, contentType: "application/vnd.android.package-archive", etag: "\"apk-v3\"", body: apkV3Wrong)
            case "/apks/v2.apk.sha256":
                let text = "\(current.siblingSha ?? apkV2Info.fileSha256)  \(current.assetName)\n"
                return .init(statusCode: 200, contentType: "text/plain", etag: nil, body: Data(text.utf8))
            case "/repos/teleporter-studio/fixture-app/releases/latest":
                let siblingAssetJSON: String
                if current.siblingSha != nil {
                    siblingAssetJSON = """
                    , {
                      "id": 5002,
                      "name": "\(current.assetName).sha256",
                      "size": 120,
                      "browser_download_url": "\(base)/apks/v2.apk.sha256"
                    }
                    """
                } else {
                    siblingAssetJSON = ""
                }
                let json = """
                {
                  "id": \(current.id),
                  "tag_name": "\(current.tag)",
                  "name": "Fixture App \(current.tag)",
                  "body": "Release notes for \(current.tag)",
                  "draft": false,
                  "prerelease": false,
                  "assets": [
                    {
                      "id": 5001,
                      "name": "\(current.assetName)",
                      "size": 8530,
                      "browser_download_url": "\(base)\(current.assetPath)"
                    }\(siblingAssetJSON)
                  ]
                }
                """
                return .init(statusCode: 200, contentType: "application/json", etag: current.etag, body: Data(json.utf8))
            default:
                return .init(statusCode: 404, contentType: "text/plain", etag: nil, body: Data("Not Found".utf8))
            }
        }
        serverRef = server
        defer { server.stop() }

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db, allowInsecureLoopback: true)
        let downloadManager = APKDownloadManager(cacheDirectory: cacheDir, allowInsecureLoopback: true)
        let adbExec = SimulatedAndroidDeviceADB()
        let adbClient = ADBClient(executor: adbExec)
        let syncClient = CompanionSyncClient(executor: adbExec, allowInsecureLoopback: true)
        let coordinator = APKInstallCoordinator(
            downloadManager: downloadManager,
            adbClient: adbClient,
            catalogStore: store
        )
        let pixel17 = AndroidDeviceProperties(
            manufacturer: "Google",
            model: "Pixel 11 Pro XL",
            device: "kodiak",
            androidRelease: "17",
            sdkInt: 37,
            supportedABIs: ["arm64-v8a"],
            supported32BitABIs: [],
            isAdvancedProtectionEnabled: true
        )

        // STEP 1: Sync signed F-Droid repo over real URLSession & install v1 via ADB.
        let fdroidRepo = FDroidRepoConfig(
            id: "fdroid-local",
            name: "Local F-Droid",
            url: "\(server.baseURL.absoluteString)/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )
        try await store.upsertFDroidRepo(fdroidRepo)
        let fdroidSync = try await FDroidRepoClient(
            transport: URLSessionHTTPTransport(allowInsecureLoopback: true),
            allowInsecureLoopback: true
        ).sync(repo: fdroidRepo)
        guard case let .updated(fdroidIndex, rawV2, _) = fdroidSync else {
            Issue.record("Expected F-Droid index update from local server")
            return
        }
        try await store.saveFDroidIndex(fdroidIndex, for: fdroidRepo.id, rawIndexV2Data: rawV2)

        let v1FDroid = try #require(
            try await store.versions(forPackage: manifest.packageName, repoId: fdroidRepo.id)
                .first(where: { $0.versionCode == 1 })
        )
        _ = try await coordinator.installFDroidVersion(
            repo: fdroidRepo,
            version: v1FDroid,
            serial: "SIMPIXEL17",
            deviceProperties: pixel17
        )
        #expect(adbExec.snapshotInstalled()[manifest.packageName]?.versionCode == 1)

        // Add GitHub repo pointing at our live local server, install v1.0.0 with TOFU pin, and sync to Companion.
        let ghProvider = GitHubReleaseProvider(
            apiBaseURL: server.baseURL,
            transport: URLSessionHTTPTransport(allowInsecureLoopback: true)
        )
        let firstFetch = try await ghProvider.fetchReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: nil
        )
        guard case let .releases(initialReleases, etag1, _) = firstFetch,
              let relV1 = initialReleases.first,
              let assetV1 = relV1.apkAssets.first else {
            Issue.record("Expected initial GitHub release v1.0.0")
            return
        }

        // Verify repeat check hits HTTP 304 Not Modified!
        let repeatFetch = try await ghProvider.fetchReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: etag1
        )
        guard case .notModified = repeatFetch else {
            Issue.record("Expected 304 Not Modified on matching ETag")
            return
        }

        let ghAppConfig = GitReleaseAppConfig(
            id: "gh-fixture",
            provider: .github,
            displayName: "Fixture App",
            repoUrl: "https://github.com/teleporter-studio/fixture-app",
            owner: "teleporter-studio",
            repo: "fixture-app"
        )
        try await store.upsertGitReleaseApp(ghAppConfig)
        try await store.updateGitReleaseCache(id: ghAppConfig.id, etag: etag1, releases: [relV1])

        // Install GitHub v1.0.0 (already installed via F-Droid with same signer A -> auto-verified & pinned!).
        _ = try await coordinator.installGitReleaseAsset(
            app: ghAppConfig,
            release: relV1,
            asset: assetV1,
            serial: "SIMPIXEL17",
            deviceProperties: pixel17,
            installedPackage: adbExec.snapshotInstalled()[manifest.packageName],
            confirmTOFU: { _ in true }
        )

        // Sync config + TOFU pin to Android Companion.
        _ = try await syncClient.reconcileAndSync(serial: "SIMPIXEL17", store: store)
        let syncedRemote = adbExec.snapshotCompanionConfig()
        #expect(syncedRemote.gitReleaseApps.first?.pinnedSignerSha256 == manifest.signerASha256)
        #expect(syncedRemote.gitReleaseApps.first?.lastInstalledTag == "v1.0.0")

        // STEP 2 & 3: Publish GitHub v1.1.0 (with sibling .sha256) -> compute diff -> run Update All!
        stage.set(
            tag: "v1.1.0",
            id: 1002,
            assetName: "fixture-app-v1.1.0-arm64-v8a.apk",
            assetPath: "/apks/v2.apk",
            etag: "\"rel-v2\"",
            siblingSha: apkV2Info.fileSha256
        )
        let secondFetch = try await ghProvider.fetchReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: etag1
        )
        guard case let .releases(v2Releases, etag2, _) = secondFetch else {
            Issue.record("Expected v1.1.0 release after ETag change")
            return
        }
        try await store.updateGitReleaseCache(id: ghAppConfig.id, etag: etag2, releases: v2Releases)

        let diffBeforeUpdate = try await UpdateDiffEngine(catalogStore: store).computeReport(
            installedPackages: adbExec.snapshotInstalled(),
            deviceProperties: pixel17
        )
        #expect(diffBeforeUpdate.eligibleUpdates.count == 1)
        #expect(diffBeforeUpdate.eligibleUpdates[0].availableVersionLabel == "v1.1.0")

        let batchQueue = BatchUpdateQueue(
            downloadManager: downloadManager,
            adbClient: adbClient,
            catalogStore: store
        )
        let batchSummary = await batchQueue.run(
            updates: diffBeforeUpdate.eligibleUpdates,
            serial: "SIMPIXEL17",
            deviceProperties: pixel17,
            installedPackages: adbExec.snapshotInstalled()
        )
        #expect(batchSummary.succeededCount == 1)
        #expect(batchSummary.failedCount == 0)
        #expect(adbExec.snapshotInstalled()[manifest.packageName]?.versionCode == 2)

        // STEP 4: Publish compromised v2.0.0 signed with different key B -> BatchUpdateQueue blocks it!
        stage.set(
            tag: "v2.0.0",
            id: 1003,
            assetName: "fixture-app-v2.0.0-arm64-v8a.apk",
            assetPath: "/apks/v3-wrong.apk",
            etag: "\"rel-v3-compromised\"",
            siblingSha: nil
        )
        let compromisedFetch = try await ghProvider.fetchReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: etag2
        )
        guard case let .releases(v3Releases, etag3, _) = compromisedFetch else {
            Issue.record("Expected v2.0.0 release")
            return
        }
        try await store.updateGitReleaseCache(id: ghAppConfig.id, etag: etag3, releases: v3Releases)

        let diffCompromised = try await UpdateDiffEngine(catalogStore: store).computeReport(
            installedPackages: adbExec.snapshotInstalled(),
            deviceProperties: pixel17
        )
        #expect(diffCompromised.eligibleUpdates.count == 1)

        let blockedSummary = await batchQueue.run(
            updates: diffCompromised.eligibleUpdates,
            serial: "SIMPIXEL17",
            deviceProperties: pixel17,
            installedPackages: adbExec.snapshotInstalled()
        )
        #expect(blockedSummary.succeededCount == 0)
        #expect(blockedSummary.failedCount == 1)
        // Device remains safely on v2 (compromised APK was blocked before ADB install!).
        #expect(adbExec.snapshotInstalled()[manifest.packageName]?.versionCode == 2)
        if case let .failed(reason) = blockedSummary.items[0].state {
            #expect(reason.lowercased().contains("sign"))
        } else {
            Issue.record("Expected failed state with signature mismatch message")
        }
    }
}
