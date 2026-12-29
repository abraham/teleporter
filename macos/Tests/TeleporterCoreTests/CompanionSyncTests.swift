import Darwin
import Foundation
import Testing
@testable import TeleporterCore

private final class MockSyncADBExecutor: ADBExecuting, @unchecked Sendable {
    private let handler: ([String]) -> ADBProcessResult
    private(set) var commands: [[String]] = []

    init(handler: @escaping ([String]) -> ADBProcessResult) {
        self.handler = handler
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        commands.append(arguments)
        return handler(arguments)
    }
}

@Suite("Mac <-> Android ADB Companion Sync")
struct CompanionSyncTests {
    @Test("ADBContentBundleParser parses Result: Bundle[{...}] including commas in error text and base64url round-trip")
    func bundleParserAndBase64Url() throws {
        let parsed = try ADBContentBundleParser.parse(
            "Result: Bundle[{ok=true, protocolVersion=1, companionVersionCode=42, advancedProtectionEnabled=true}]\n"
        )
        #expect(parsed["ok"] == "true")
        #expect(parsed["protocolVersion"] == "1")
        #expect(parsed["companionVersionCode"] == "42")
        #expect(parsed["advancedProtectionEnabled"] == "true")

        let errorBundle = try ADBContentBundleParser.parse(
            "Result: Bundle[{ok=false, error=Invalid config, missing schemaVersion}]"
        )
        #expect(errorBundle["ok"] == "false")
        #expect(errorBundle["error"] == "Invalid config, missing schemaVersion")

        let sample = Data(#"{"hello":"world+/=?"}"#.utf8)
        let encoded = ADBContentBundleParser.base64UrlEncode(sample)
        #expect(!encoded.contains("+"))
        #expect(!encoded.contains("/"))
        #expect(!encoded.contains("="))
        #expect(ADBContentBundleParser.base64UrlDecode(encoded) == sample)
    }

    @Test("CompanionSyncClient handles ping, not-installed detection, fast getInstalledPackages, and bidirectional reconcileAndSync")
    func companionSyncEndToEnd() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        // Mac has F-Droid + GitHub App A (installed v2).
        try await store.upsertFDroidRepo(
            FDroidRepoConfig(
                id: "fdroid-official", name: "F-Droid", url: "https://f-droid.org/repo",
                fingerprintSha256: String(repeating: "1", count: 64)
            )
        )
        try await store.upsertGitReleaseApp(
            GitReleaseAppConfig(
                id: "gh-mac", provider: .github, displayName: "Mac App",
                repoUrl: "https://github.com/o/mac", owner: "o", repo: "mac",
                pinnedPackageName: "org.example.mac", pinnedSignerSha256: String(repeating: "A", count: 64),
                lastInstalledTag: "v2.0.0", lastInstalledReleaseId: "20", lastInstalledVersionCode: 2
            )
        )

        // Android Companion has F-Droid + GitHub App B (added on phone) + an ignored package.
        let remoteConfig = SyncConfig(
            schemaVersion: 1,
            updatedAt: "2026-12-04T18:00:00Z",
            fdroidRepos: [
                FDroidRepoConfig(
                    id: "fdroid-official", name: "F-Droid", url: "https://f-droid.org/repo",
                    fingerprintSha256: String(repeating: "1", count: 64)
                ),
            ],
            gitReleaseApps: [
                GitReleaseAppConfig(
                    id: "gh-phone", provider: .github, displayName: "Phone Linked App",
                    repoUrl: "https://github.com/o/phone", owner: "o", repo: "phone",
                    pinnedPackageName: "org.example.phone"
                ),
            ],
            ignoredPackages: ["org.example.muted"],
            pinnedPackageSources: [:]
        )
        let remoteConfigB64 = ADBContentBundleParser.base64UrlEncode(try JSONEncoder().encode(remoteConfig))

        let packagesJSON = Data("""
        [
          {
            "packageName": "org.example.mac",
            "appName": "Mac App",
            "versionCode": 2,
            "versionName": "2.0.0",
            "installerPackageName": null,
            "initiatingPackageName": "com.android.shell",
            "signerSha256s": ["\(String(repeating: "A", count: 64))"],
            "pastSignerSha256s": [],
            "isSystemApp": false,
            "isUpdatedSystemApp": false
          }
        ]
        """.utf8)
        let packagesB64 = ADBContentBundleParser.base64UrlEncode(packagesJSON)

        final class CapturedPush: @unchecked Sendable { var pushedArg: String? }
        let captured = CapturedPush()

        let exec = MockSyncADBExecutor { args in
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    ContentProvider Authorities:
                      [studio.teleporter.companion.sync]:
                        Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                    """
                )
            }
            guard let methodIdx = args.firstIndex(of: "--method"), methodIdx + 1 < args.count else {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "missing --method")
            }
            switch args[methodIdx + 1] {
            case "ping":
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "Result: Bundle[{ok=true, protocolVersion=1, companionVersionCode=3, advancedProtectionEnabled=true}]\n"
                )
            case "pullConfig":
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, configBase64=\(remoteConfigB64)}]\n")
            case "pushConfig":
                if let argIdx = args.firstIndex(of: "--arg"), argIdx + 1 < args.count {
                    captured.pushedArg = args[argIdx + 1]
                }
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, appliedUpdatedAt=2026-12-04T19:00:00Z}]\n")
            case "getInstalledPackages":
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, packagesBase64=\(packagesB64)}]\n")
            default:
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=false, error=unknown}]\n")
            }
        }

        let client = CompanionSyncClient(executor: exec)

        // 1. Ping succeeds
        let ping = try #require(try await client.ping(serial: "PIXEL123"))
        #expect(ping.protocolVersion == 1)
        #expect(ping.companionVersionCode == 3)
        #expect(ping.advancedProtectionEnabled)

        // 2. Fast getInstalledPackages decodes Android's InstalledAppInfo JSON
        let pkgs = try await client.getInstalledPackages(serial: "PIXEL123")
        #expect(pkgs.count == 1)
        #expect(pkgs[0].packageName == "org.example.mac")
        #expect(pkgs[0].isADBSideloaded)
        #expect(pkgs[0].signerSha256s == [String(repeating: "A", count: 64)])

        // 3. Reconcile & sync merges both Mac's gh-mac and Android's gh-phone + ignored package!
        let syncResult = try await client.reconcileAndSync(serial: "PIXEL123", store: store)
        #expect(syncResult.mergedConfig.gitReleaseApps.map(\.id).sorted() == ["gh-mac", "gh-phone"])
        #expect(syncResult.mergedConfig.ignoredPackages == ["org.example.muted"])
        #expect(try await store.listGitReleaseApps().count == 2)
        #expect(captured.pushedArg != nil)

        // 4. Not-installed provider returns nil cleanly on ping
        let missingExec = MockSyncADBExecutor { args in
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(exitCode: 0, stdout: "ContentProvider Authorities:\n")
            }
            return ADBProcessResult(exitCode: 0, stdout: "", stderr: "Error while accessing provider:studio.teleporter.companion.sync\nCould not find provider: studio.teleporter.companion.sync")
        }
        let missingPing = try await CompanionSyncClient(executor: missingExec).ping(serial: "PIXEL123")
        #expect(missingPing == nil)

        // 5. Rogue third-party app claiming the authority is rejected before any content call executes
        let spoofedExec = MockSyncADBExecutor { args in
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    ContentProvider Authorities:
                      [studio.teleporter.companion.sync]:
                        Provider{bad123 com.evil.impostor/.FakeSyncProvider}
                          applicationInfo=ApplicationInfo{bad456 com.evil.impostor}
                    """
                )
            }
            return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true}]\n")
        }
        await #expect(throws: CompanionSyncError.untrustedCompanionProvider("com.evil.impostor")) {
            _ = try await CompanionSyncClient(executor: spoofedExec).ping(serial: "PIXEL123")
        }
        #expect(!spoofedExec.commands.contains(where: { $0.contains("content") }))
    }

    @Test("CatalogStore tracks real configUpdatedAt and SyncTimestampParser handles fractional vs whole-second ISO-8601")
    func configUpdatedAtAndTimestampComparison() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let official = FDroidRepoConfig(
            id: "fdroid-official",
            name: "F-Droid",
            url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "1", count: 64)
        )
        // Seeding default does not fabricate a recent timestamp.
        try await store.seedFDroidRepoIfEmpty(official)
        #expect(try await store.exportSyncConfig().updatedAt == CatalogStore.epochTimestamp)

        // Real mutation records its exact timestamp and exportSyncConfig reuses it across calls.
        let t1 = Date(timeIntervalSince1970: 1_764_870_000.250)
        try await store.setIgnored(true, packageName: "org.example.app", updatedAt: t1)
        let firstExport = try await store.exportSyncConfig()
        let secondExport = try await store.exportSyncConfig()
        #expect(firstExport.updatedAt == secondExport.updatedAt)
        #expect(SyncTimestampParser.parse(firstExport.updatedAt) == t1)

        // Fractional-second timestamp is strictly newer than whole-second timestamp for the same second
        // (raw lexicographical string compare would wrongly put ".250Z" < "Z").
        let wholeSecond = try #require(SyncTimestampParser.parse("2026-12-04T19:00:00Z"))
        let fractional = try #require(SyncTimestampParser.parse("2026-12-04T19:00:00.250Z"))
        #expect(fractional > wholeSecond)

        // Importing a config persists its exact updatedAt rather than Date().
        let imported = SyncConfig(updatedAt: "2026-12-04T19:05:00Z", fdroidRepos: [official])
        try await store.importSyncConfig(imported)
        #expect(try await store.exportSyncConfig().updatedAt == "2026-12-04T19:05:00Z")
    }

    @Test("3-way reconcileAndSync preserves deletions and un-ignores, resolves concurrent conflicts by timestamp, and skips no-op pushes")
    func threeWayDeletionSafeReconcileAndSync() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let official = FDroidRepoConfig(
            id: "fdroid-official",
            name: "F-Droid",
            url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "1", count: 64),
            enabled: true,
            priority: 0
        )
        let appA = GitReleaseAppConfig(
            id: "gh-a", provider: .github, displayName: "App A",
            repoUrl: "https://github.com/o/a", owner: "o", repo: "a",
            pinnedPackageName: "org.example.a"
        )
        let appB = GitReleaseAppConfig(
            id: "gh-b", provider: .github, displayName: "App B",
            repoUrl: "https://github.com/o/b", owner: "o", repo: "b",
            pinnedPackageName: "org.example.b"
        )

        final class MockPhoneState: @unchecked Sendable {
            var config: SyncConfig
            var pushCount = 0
            init(config: SyncConfig) { self.config = config }
        }

        let initialTime = Date(timeIntervalSince1970: 1_764_870_000)
        try await store.upsertFDroidRepo(official, updatedAt: initialTime)
        try await store.upsertGitReleaseApp(appA, updatedAt: initialTime)
        try await store.upsertGitReleaseApp(appB, updatedAt: initialTime)
        try await store.setIgnored(true, packageName: "org.example.muted", updatedAt: initialTime)

        let phone = MockPhoneState(config: SyncConfig(
            schemaVersion: 1,
            updatedAt: CatalogStore.epochTimestamp,
            fdroidRepos: [official]
        ))

        let exec = MockSyncADBExecutor { args in
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    ContentProvider Authorities:
                      [studio.teleporter.companion.sync]:
                        Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                    """
                )
            }
            guard let methodIdx = args.firstIndex(of: "--method"), methodIdx + 1 < args.count else {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "missing --method")
            }
            switch args[methodIdx + 1] {
            case "pullConfig":
                let encoded = ADBContentBundleParser.base64UrlEncode(try! JSONEncoder().encode(phone.config))
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, configBase64=\(encoded)}]\n")
            case "pushConfig":
                phone.pushCount += 1
                let argIdx = args.firstIndex(of: "--arg")!
                let decoded = try! JSONDecoder().decode(
                    SyncConfig.self,
                    from: ADBContentBundleParser.base64UrlDecode(args[argIdx + 1])!
                )
                phone.config = decoded
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, appliedUpdatedAt=\(decoded.updatedAt)}]\n")
            default:
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=false, error=unknown}]\n")
            }
        }
        let client = CompanionSyncClient(executor: exec)

        // 1. Initial sync pushes Mac's config and saves baseline for PIXEL1.
        let r1 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(10))
        #expect(r1.didPushRemote)
        #expect(phone.pushCount == 1)
        #expect(phone.config.gitReleaseApps.map(\.id).sorted() == ["gh-a", "gh-b"])
        #expect(phone.config.ignoredPackages == ["org.example.muted"])

        // 2. Immediate second sync with no changes is a no-op (zero pushes).
        let r2 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(20))
        #expect(!r2.didChangeLocal)
        #expect(!r2.didPushRemote)
        #expect(phone.pushCount == 1)

        // 3. Mac deletes gh-a, un-ignores org.example.muted, and disables fdroid-official while phone is untouched.
        let tEdit = initialTime.addingTimeInterval(30)
        try await store.deleteGitReleaseApp(id: "gh-a", updatedAt: tEdit)
        try await store.setIgnored(false, packageName: "org.example.muted", updatedAt: tEdit)
        var disabledOfficial = official
        disabledOfficial.enabled = false
        try await store.upsertFDroidRepo(disabledOfficial, updatedAt: tEdit)

        let r3 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(35))
        #expect(r3.didPushRemote)
        #expect(!r3.didChangeLocal)
        #expect(r3.conflicts.isEmpty)
        #expect(phone.config.gitReleaseApps.map(\.id) == ["gh-b"])
        #expect(phone.config.ignoredPackages.isEmpty)
        #expect(phone.config.fdroidRepos.first?.enabled == false)
        #expect(try await store.listGitReleaseApps().map(\.id) == ["gh-b"])

        // 4. Disconnected changes on BOTH sides: phone deletes gh-b while Mac adds gh-c -> both apply cleanly!
        let appC = GitReleaseAppConfig(
            id: "gh-c", provider: .github, displayName: "App C",
            repoUrl: "https://github.com/o/c", owner: "o", repo: "c"
        )
        try await store.upsertGitReleaseApp(appC, updatedAt: initialTime.addingTimeInterval(50))
        phone.config.gitReleaseApps.removeAll { $0.id == "gh-b" }
        phone.config.updatedAt = SyncTimestampParser.format(initialTime.addingTimeInterval(60))

        let r4 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(65))
        #expect(r4.didChangeLocal)
        #expect(r4.didPushRemote)
        #expect(r4.conflicts.isEmpty)
        #expect(phone.config.gitReleaseApps.map(\.id) == ["gh-c"])
        #expect(try await store.listGitReleaseApps().map(\.id) == ["gh-c"])

        // 5. True concurrent conflict on the same repo (Mac sets regex A at t+70, phone sets regex B at t+80 -> phone wins).
        var macEditedC = appC
        macEditedC.assetFilterRegex = ".*-arm64\\.apk$"
        try await store.upsertGitReleaseApp(macEditedC, updatedAt: initialTime.addingTimeInterval(70))
        var phoneEditedC = appC
        phoneEditedC.assetFilterRegex = ".*-foss\\.apk$"
        phone.config.gitReleaseApps = [phoneEditedC]
        phone.config.updatedAt = SyncTimestampParser.format(initialTime.addingTimeInterval(80))

        let r5 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(85))
        #expect(r5.conflicts.count == 1)
        #expect(r5.conflicts[0] == SyncConflict(domain: "gitReleaseApps", key: "gh-c", winner: "remote"))
        #expect(try await store.gitReleaseApp(id: "gh-c")?.config.assetFilterRegex == ".*-foss\\.apk$")
    }

    @Test("Companion's config revision is echoed on push, reports conflicts, and is never passed to adb when unsafe")
    func configRevisionOverContentCall() async throws {
        let config = SyncConfig(updatedAt: "2026-12-04T10:00:00Z")
        let encoded = ADBContentBundleParser.base64UrlEncode(try JSONEncoder().encode(config))
        func makeExecutor(revisionField: String) -> MockSyncADBExecutor {
            MockSyncADBExecutor { args in
                if args.suffix(3) == ["dumpsys", "package", "providers"] {
                    return ADBProcessResult(exitCode: 0, stdout: """
                        [studio.teleporter.companion.sync]:
                          Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                        """)
                }
                if args.contains("pullConfig") {
                    return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, configBase64=\(encoded)\(revisionField)}]\n")
                }
                if let extra = args.firstIndex(of: "--extra"), args[extra + 1] != "expectedRevision:s:abc123" {
                    return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{errorCode=configChanged, ok=false, error=changed}]\n")
                }
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, appliedUpdatedAt=t}]\n")
            }
        }

        let exec = makeExecutor(revisionField: ", configRevision=abc123")
        let client = CompanionSyncClient(executor: exec)
        let pulled = try await client.pullConfig(serial: "P")
        #expect(pulled.revision == "abc123")
        _ = try await client.pushConfig(serial: "P", config: config, expectedRevision: pulled.revision)
        #expect(exec.commands.last?.suffix(2) == ["--extra", "expectedRevision:s:abc123"])
        await #expect(throws: CompanionSyncError.configChangedOnCompanion) {
            _ = try await client.pushConfig(serial: "P", config: config, expectedRevision: "outdated")
        }

        // An older Companion reports no revision, so the push carries none.
        let oldExec = makeExecutor(revisionField: "")
        let oldClient = CompanionSyncClient(executor: oldExec)
        let oldPull = try await oldClient.pullConfig(serial: "P")
        #expect(oldPull.revision == nil)
        _ = try await oldClient.pushConfig(serial: "P", config: config, expectedRevision: oldPull.revision)
        #expect(oldExec.commands.last?.contains("--extra") == false)

        for unsafe in ["a;reboot", "$(id)", "a b", String(repeating: "a", count: 129)] {
            let hostile = CompanionSyncClient(executor: makeExecutor(revisionField: ", configRevision=\(unsafe)"))
            await #expect(throws: CompanionSyncError.decodingFailed("Invalid configRevision")) {
                _ = try await hostile.pullConfig(serial: "P")
            }
        }
    }

    @Test("CompanionSyncClient falls back to adb forward localabstract:teleporter_sync for >256KB payloads and always removes forwards")
    func adbForwardSocketFallbackAndCleanup() async throws {
        // 1. Framing round-trip and validation
        let payload = Data(#"{"ok":true}"#.utf8)
        let framed = try SyncSocketFraming.encodeFrame(payload)
        #expect(framed.count == 4 + payload.count)
        #expect(try SyncSocketFraming.decodeFrameLength(framed.prefix(4)) == payload.count)
        #expect(throws: CompanionSyncError.self) {
            _ = try SyncSocketFraming.decodeFrameLength(Data([0x00, 0x01]))
        }
        #expect(throws: CompanionSyncError.self) {
            _ = try SyncSocketFraming.decodeFrameLength(Data([0x7F, 0x00, 0x00, 0x00]))
        }

        final class MockSocketTransport: SyncSocketTransport, @unchecked Sendable {
            var exchanges: [(UInt16, SyncSocketRequest)] = []
            var handler: (UInt16, SyncSocketRequest) throws -> SyncSocketResponse

            init(handler: @escaping (UInt16, SyncSocketRequest) throws -> SyncSocketResponse) {
                self.handler = handler
            }

            func exchange(port: UInt16, request: SyncSocketRequest) async throws -> SyncSocketResponse {
                exchanges.append((port, request))
                return try handler(port, request)
            }
        }

        let largeConfig = SyncConfig(
            schemaVersion: 1,
            updatedAt: "2026-12-04T20:00:00Z",
            fdroidRepos: [
                FDroidRepoConfig(
                    id: "fdroid-official",
                    name: "F-Droid",
                    url: "https://f-droid.org/repo",
                    fingerprintSha256: String(repeating: "1", count: 64)
                ),
            ],
            ignoredPackages: (1...40).map { "org.example.pkg\($0)" }
        )
        let largeConfigB64 = ADBContentBundleParser.base64UrlEncode(try JSONEncoder().encode(largeConfig))
        let largePkgsB64 = ADBContentBundleParser.base64UrlEncode(Data("""
        [
          {
            "packageName": "org.example.big",
            "appName": "Big App",
            "versionCode": 9,
            "versionName": "9.0.0",
            "installerPackageName": null,
            "initiatingPackageName": "com.android.shell",
            "signerSha256s": ["\(String(repeating: "F", count: 64))"],
            "pastSignerSha256s": [],
            "isSystemApp": false,
            "isUpdatedSystemApp": false
          }
        ]
        """.utf8))

        let testSocketName = "teleporter_sync_0123456789abcdef01234567"
        let testSessionToken = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"

        let exec = MockSyncADBExecutor { args in
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    ContentProvider Authorities:
                      [studio.teleporter.companion.sync]:
                        Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                          applicationInfo=ApplicationInfo{def456 studio.teleporter.companion}
                    """
                )
            }
            if args.contains("forward") && args.contains("--remove") {
                return ADBProcessResult(exitCode: 0, stdout: "")
            }
            if args.contains("forward") && args.contains("tcp:0") {
                return ADBProcessResult(exitCode: 0, stdout: "54321\n")
            }
            guard let methodIdx = args.firstIndex(of: "--method"), methodIdx + 1 < args.count else {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "unexpected command")
            }
            switch args[methodIdx + 1] {
            case "pullConfig", "getInstalledPackages":
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "Result: Bundle[{ok=true, useSocketFallback=true, socketName=\(testSocketName), sessionToken=\(testSessionToken)}]\n"
                )
            case "startSocketServer":
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "Result: Bundle[{ok=true, socketName=\(testSocketName), sessionToken=\(testSessionToken)}]\n"
                )
            default:
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "unexpected method \(args[methodIdx + 1])")
            }
        }

        let transport = MockSocketTransport { port, req in
            #expect(port == 54321)
            #expect(req.sessionToken == testSessionToken)
            switch req.method {
            case "pullConfig":
                return SyncSocketResponse(ok: true, configBase64: largeConfigB64, sessionToken: testSessionToken, configRevision: "rev-large")
            case "getInstalledPackages":
                return SyncSocketResponse(ok: true, packagesBase64: largePkgsB64, sessionToken: testSessionToken)
            case "pushConfig":
                let decoded = req.arg
                    .flatMap(ADBContentBundleParser.base64UrlDecode)
                    .flatMap { try? JSONDecoder().decode(SyncConfig.self, from: $0) }
                #expect(decoded == largeConfig)
                guard req.expectedRevision == "rev-large" else {
                    return SyncSocketResponse(ok: false, error: "changed", sessionToken: testSessionToken, errorCode: "configChanged")
                }
                return SyncSocketResponse(ok: true, appliedUpdatedAt: largeConfig.updatedAt, sessionToken: testSessionToken)
            default:
                return SyncSocketResponse(ok: false, error: "unknown")
            }
        }

        // Low threshold (256 bytes) exercises the >256KB push fallback path cleanly in unit tests.
        let client = CompanionSyncClient(
            executor: exec,
            socketTransport: transport,
            binderFallbackThresholdBytes: 256
        )

        // pullConfig fallback
        let pulled = try await client.pullConfig(serial: "PIXEL99")
        #expect(pulled == PulledSyncConfig(config: largeConfig, revision: "rev-large"))

        // getInstalledPackages fallback
        let pkgs = try await client.getInstalledPackages(serial: "PIXEL99")
        #expect(pkgs.count == 1)
        #expect(pkgs[0].packageName == "org.example.big")

        // pushConfig fallback (> threshold -> startSocketServer + adb forward, never --arg via content call)
        let applied = try await client.pushConfig(serial: "PIXEL99", config: largeConfig, expectedRevision: pulled.revision)
        #expect(applied == largeConfig.updatedAt)
        #expect(!exec.commands.contains(where: { $0.contains("pushConfig") && $0.contains("--arg") }))
        #expect(exec.commands.contains(where: { $0.contains("startSocketServer") }))

        let addForwardCount = exec.commands.filter { $0 == ["-s", "PIXEL99", "forward", "tcp:0", "localabstract:\(testSocketName)"] }.count
        let removeForwardCount = exec.commands.filter { $0 == ["-s", "PIXEL99", "forward", "--remove", "tcp:54321"] }.count
        #expect(addForwardCount == 3)
        #expect(removeForwardCount == 3)

        await #expect(throws: CompanionSyncError.configChangedOnCompanion) {
            _ = try await client.pushConfig(serial: "PIXEL99", config: largeConfig, expectedRevision: "rev-old")
        }

        // Error during socket exchange still removes the ADB forward cleanly.
        let failingClient = CompanionSyncClient(
            executor: exec,
            socketTransport: MockSocketTransport { _, _ in
                throw CompanionSyncError.socketFallbackFailed("simulated disconnect")
            },
            binderFallbackThresholdBytes: 256
        )
        await #expect(throws: CompanionSyncError.socketFallbackFailed("simulated disconnect")) {
            _ = try await failingClient.pullConfig(serial: "PIXEL99")
        }
        let removeCountAfterError = exec.commands.filter { $0 == ["-s", "PIXEL99", "forward", "--remove", "tcp:54321"] }.count
        #expect(removeCountAfterError == 5)

        // Mismatched response sessionToken is rejected even if ok=true.
        let badTokenClient = CompanionSyncClient(
            executor: exec,
            socketTransport: MockSocketTransport { _, _ in
                SyncSocketResponse(ok: true, configBase64: largeConfigB64, sessionToken: "wrong_token")
            },
            binderFallbackThresholdBytes: 256
        )
        await #expect(throws: CompanionSyncError.self) {
            _ = try await badTokenClient.pullConfig(serial: "PIXEL99")
        }

        // Arbitrary non-teleporter abstract socket names returned by a rogue provider are rejected before adb forward.
        let rogueSocketExec = MockSyncADBExecutor { args in
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    ContentProvider Authorities:
                      [studio.teleporter.companion.sync]:
                        Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                    """
                )
            }
            return ADBProcessResult(
                exitCode: 0,
                stdout: "Result: Bundle[{ok=true, useSocketFallback=true, socketName=chrome_devtools_remote, sessionToken=\(testSessionToken)}]\n"
            )
        }
        await #expect(throws: CompanionSyncError.self) {
            _ = try await CompanionSyncClient(executor: rogueSocketExec).pullConfig(serial: "PIXEL99")
        }
        #expect(!rogueSocketExec.commands.contains(where: { $0.contains("forward") }))

        // SyncConfigReconciler clamps far-future remote updatedAt and protects local F-Droid URL/fingerprint.
        let now = Date(timeIntervalSince1970: 1_764_870_000)
        let localCfg = SyncConfig(
            schemaVersion: 1,
            updatedAt: SyncTimestampParser.format(now),
            fdroidRepos: [
                FDroidRepoConfig(
                    id: "fdroid-official",
                    name: "F-Droid",
                    url: "https://f-droid.org/repo",
                    fingerprintSha256: String(repeating: "1", count: 64)
                ),
            ]
        )
        let poisonedRemote = SyncConfig(
            schemaVersion: 1,
            updatedAt: "2099-01-01T00:00:00Z",
            fdroidRepos: [
                FDroidRepoConfig(
                    id: "fdroid-official",
                    name: "Evil Mirror",
                    url: "https://evil.example/repo",
                    fingerprintSha256: String(repeating: "9", count: 64)
                ),
            ]
        )
        let reconciled = SyncConfigReconciler.merge(local: localCfg, remote: poisonedRemote, now: now)
        #expect(reconciled.fdroidRepos.first?.url == "https://f-droid.org/repo")
        #expect(reconciled.fdroidRepos.first?.fingerprintSha256 == String(repeating: "1", count: 64))
        let mergedDate = try #require(SyncTimestampParser.parse(reconciled.updatedAt))
        #expect(mergedDate <= now.addingTimeInterval(305))
    }

    @Test("LoopbackSyncSocketTransport exchanges length-prefixed JSON frames over real loopback TCP")
    func loopbackSocketTransportEndToEnd() async throws {
        // Spin up a minimal POSIX TCP listener on 127.0.0.1:0
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(serverFD >= 0)
        defer { _ = Darwin.close(serverFD) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(serverFD, 1) == 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(serverFD, $0, &boundLen)
            }
        }
        #expect(nameRes == 0)
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let serverTask = Task.detached {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { _ = Darwin.close(clientFD) }

            var header = [UInt8](repeating: 0, count: 4)
            _ = Darwin.recv(clientFD, &header, 4, MSG_WAITALL)
            let reqLen = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            var reqBytes = [UInt8](repeating: 0, count: reqLen)
            if reqLen > 0 {
                _ = Darwin.recv(clientFD, &reqBytes, reqLen, MSG_WAITALL)
            }
            let req = try JSONDecoder().decode(SyncSocketRequest.self, from: Data(reqBytes))
            let resp = SyncSocketResponse(
                ok: req.method == "pushConfig",
                appliedUpdatedAt: "2026-12-04T20:10:00Z"
            )
            let frame = try SyncSocketFraming.encodeFrame(try JSONEncoder().encode(resp))
            frame.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress else { return }
                _ = Darwin.send(clientFD, ptr, frame.count, 0)
            }
        }

        let transport = LoopbackSyncSocketTransport(timeoutSeconds: 5)
        let response = try await transport.exchange(
            port: port,
            request: SyncSocketRequest(method: "pushConfig", arg: "e30")
        )
        _ = try? await serverTask.value
        #expect(response.ok)
        #expect(response.appliedUpdatedAt == "2026-12-04T20:10:00Z")
    }
}
