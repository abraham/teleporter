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
}
