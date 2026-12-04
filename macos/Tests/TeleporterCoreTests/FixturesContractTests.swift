import Foundation
import Testing
@testable import TeleporterCore

@Suite("Shared Fixtures & Core Scaffold")
struct FixturesContractTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // TeleporterCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // repo root
    }

    @Test("Sample sync-config.json decodes into SyncConfig")
    func decodeSampleSyncConfig() throws {
        let sampleURL = Self.repoRoot.appendingPathComponent("shared/fixtures/sync-config.sample.json")
        let data = try Data(contentsOf: sampleURL)
        let config = try JSONDecoder().decode(SyncConfig.self, from: data)

        #expect(config.schemaVersion == 1)
        #expect(config.fdroidRepos.count == 1)
        #expect(config.fdroidRepos[0].id == "fdroid-official")
        #expect(config.gitReleaseApps.count == 1)
        #expect(config.gitReleaseApps[0].provider == .github)
        #expect(config.gitReleaseApps[0].pinnedPackageName == "studio.teleporter.fixtureapp")
        #expect(config.ignoredPackages == ["com.example.ignored"])
        #expect(config.pinnedPackageSources["studio.teleporter.fixtureapp"] == "gh-fixture-app")
    }

    @Test("ADBLocator prioritizes override over default paths")
    func adbLocatorPrecedence() {
        let resolved = ADBLocator.locate(
            overridePath: "/custom/bin/adb",
            environment: ["PATH": "/usr/bin"],
            isExecutable: { $0 == "/custom/bin/adb" || $0 == "/opt/homebrew/bin/adb" }
        )
        #expect(resolved == "/custom/bin/adb")

        let homebrew = ADBLocator.locate(
            overridePath: nil,
            environment: ["PATH": "/usr/bin"],
            isExecutable: { $0 == "/opt/homebrew/bin/adb" }
        )
        #expect(homebrew == "/opt/homebrew/bin/adb")
    }

    @Test("TeleporterVersion resolves bundle version, rejects placeholders, and formats User-Agent")
    func versionResolutionAndUserAgent() {
        #expect(TeleporterVersion.current(infoDictionary: ["CFBundleShortVersionString": "1.2.3"]) == "1.2.3")
        #expect(TeleporterVersion.userAgent(infoDictionary: ["CFBundleShortVersionString": "1.2.3"]) == "TeleporterStudio/1.2.3")
        #expect(TeleporterVersion.current(infoDictionary: ["CFBundleShortVersionString": "__VERSION__"]) == TeleporterVersion.fallbackVersion)
        #expect(TeleporterVersion.current(infoDictionary: ["CFBundleShortVersionString": "   "]) == TeleporterVersion.fallbackVersion)
        #expect(TeleporterVersion.current(infoDictionary: nil) == TeleporterVersion.fallbackVersion)
    }
}
