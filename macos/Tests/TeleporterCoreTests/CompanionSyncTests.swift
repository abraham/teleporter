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
        try store.upsertFDroidRepo(
            FDroidRepoConfig(
                id: "fdroid-official", name: "F-Droid", url: "https://f-droid.org/repo",
                fingerprintSha256: String(repeating: "1", count: 64)
            )
        )
        try store.upsertGitReleaseApp(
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
        #expect(try store.listGitReleaseApps().count == 2)
        #expect(captured.pushedArg != nil)

        // 4. Not-installed provider returns nil cleanly on ping
        let missingExec = MockSyncADBExecutor { _ in
            ADBProcessResult(exitCode: 0, stdout: "", stderr: "Error while accessing provider:studio.teleporter.companion.sync\nCould not find provider: studio.teleporter.companion.sync")
        }
        let missingPing = try await CompanionSyncClient(executor: missingExec).ping(serial: "PIXEL123")
        #expect(missingPing == nil)
    }

    @Test("CatalogStore tracks real configUpdatedAt and SyncTimestampParser handles fractional vs whole-second ISO-8601")
    func configUpdatedAtAndTimestampComparison() throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let official = FDroidRepoConfig(
            id: "fdroid-official",
            name: "F-Droid",
            url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "1", count: 64)
        )
        // Seeding default does not fabricate a recent timestamp.
        try store.seedFDroidRepoIfEmpty(official)
        #expect(try store.exportSyncConfig().updatedAt == CatalogStore.epochTimestamp)

        // Real mutation records its exact timestamp and exportSyncConfig reuses it across calls.
        let t1 = Date(timeIntervalSince1970: 1_764_870_000.250)
        try store.setIgnored(true, packageName: "org.example.app", updatedAt: t1)
        let firstExport = try store.exportSyncConfig()
        let secondExport = try store.exportSyncConfig()
        #expect(firstExport.updatedAt == secondExport.updatedAt)
        #expect(SyncTimestampParser.parse(firstExport.updatedAt) == t1)

        // Fractional-second timestamp is strictly newer than whole-second timestamp for the same second
        // (raw lexicographical string compare would wrongly put ".250Z" < "Z").
        let wholeSecond = try #require(SyncTimestampParser.parse("2026-12-04T19:00:00Z"))
        let fractional = try #require(SyncTimestampParser.parse("2026-12-04T19:00:00.250Z"))
        #expect(fractional > wholeSecond)

        // Importing a config persists its exact updatedAt rather than Date().
        let imported = SyncConfig(updatedAt: "2026-12-04T19:05:00Z", fdroidRepos: [official])
        try store.importSyncConfig(imported)
        #expect(try store.exportSyncConfig().updatedAt == "2026-12-04T19:05:00Z")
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
        try store.upsertFDroidRepo(official, updatedAt: initialTime)
        try store.upsertGitReleaseApp(appA, updatedAt: initialTime)
        try store.upsertGitReleaseApp(appB, updatedAt: initialTime)
        try store.setIgnored(true, packageName: "org.example.muted", updatedAt: initialTime)

        let phone = MockPhoneState(config: SyncConfig(
            schemaVersion: 1,
            updatedAt: CatalogStore.epochTimestamp,
            fdroidRepos: [official]
        ))

        let exec = MockSyncADBExecutor { args in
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
        try store.deleteGitReleaseApp(id: "gh-a", updatedAt: tEdit)
        try store.setIgnored(false, packageName: "org.example.muted", updatedAt: tEdit)
        var disabledOfficial = official
        disabledOfficial.enabled = false
        try store.upsertFDroidRepo(disabledOfficial, updatedAt: tEdit)

        let r3 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(35))
        #expect(r3.didPushRemote)
        #expect(!r3.didChangeLocal)
        #expect(r3.conflicts.isEmpty)
        #expect(phone.config.gitReleaseApps.map(\.id) == ["gh-b"])
        #expect(phone.config.ignoredPackages.isEmpty)
        #expect(phone.config.fdroidRepos.first?.enabled == false)
        #expect(try store.listGitReleaseApps().map(\.id) == ["gh-b"])

        // 4. Disconnected changes on BOTH sides: phone deletes gh-b while Mac adds gh-c -> both apply cleanly!
        let appC = GitReleaseAppConfig(
            id: "gh-c", provider: .github, displayName: "App C",
            repoUrl: "https://github.com/o/c", owner: "o", repo: "c"
        )
        try store.upsertGitReleaseApp(appC, updatedAt: initialTime.addingTimeInterval(50))
        phone.config.gitReleaseApps.removeAll { $0.id == "gh-b" }
        phone.config.updatedAt = SyncTimestampParser.format(initialTime.addingTimeInterval(60))

        let r4 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(65))
        #expect(r4.didChangeLocal)
        #expect(r4.didPushRemote)
        #expect(r4.conflicts.isEmpty)
        #expect(phone.config.gitReleaseApps.map(\.id) == ["gh-c"])
        #expect(try store.listGitReleaseApps().map(\.id) == ["gh-c"])

        // 5. True concurrent conflict on the same repo (Mac sets regex A at t+70, phone sets regex B at t+80 -> phone wins).
        var macEditedC = appC
        macEditedC.assetFilterRegex = ".*-arm64\\.apk$"
        try store.upsertGitReleaseApp(macEditedC, updatedAt: initialTime.addingTimeInterval(70))
        var phoneEditedC = appC
        phoneEditedC.assetFilterRegex = ".*-foss\\.apk$"
        phone.config.gitReleaseApps = [phoneEditedC]
        phone.config.updatedAt = SyncTimestampParser.format(initialTime.addingTimeInterval(80))

        let r5 = try await client.reconcileAndSync(serial: "PIXEL1", store: store, now: initialTime.addingTimeInterval(85))
        #expect(r5.conflicts.count == 1)
        #expect(r5.conflicts[0] == SyncConflict(domain: "gitReleaseApps", key: "gh-c", winner: "remote"))
        #expect(try store.gitReleaseApp(id: "gh-c")?.config.assetFilterRegex == ".*-foss\\.apk$")
    }
}
