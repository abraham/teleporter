import Foundation
import Testing
@testable import TeleporterCore

private struct StubGitReleaseProvider: GitReleaseProvider {
    let kind: GitProviderKind = .github
    let result: GitReleaseFetchResult

    func fetchReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        result
    }
}

@Suite("Add Git Repo Flow & TOFU Signer Pinning")
struct GitRepoOnboardingTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    @Test("GitRepoOnboardingService previews repo, auto-detects compatible APKs, and builds config with expected fingerprint")
    func previewAndBuildConfig() async throws {
        let url = URL(string: "https://example.com/a.apk")!
        let release = GitRelease(
            id: "9001002",
            tagName: "v1.1.0",
            name: "Fixture App v1.1.0",
            body: "Changelog",
            isDraft: false,
            isPrerelease: false,
            publishedAt: "2026-12-01T18:00:00Z",
            htmlURL: URL(string: "https://github.com/teleporter-studio/fixture-app/releases/tag/v1.1.0"),
            assets: [
                GitReleaseAsset(id: "1", name: "fixture-app-v1.1.0-arm64-v8a.apk", size: 8500, downloadURL: url),
                GitReleaseAsset(id: "2", name: "fixture-app-v1.1.0-armeabi-v7a.apk", size: 8500, downloadURL: url),
                GitReleaseAsset(id: "3", name: "fixture-app-v1.1.0-universal.apk", size: 9000, downloadURL: url),
            ]
        )

        let service = GitRepoOnboardingService(
            githubProvider: StubGitReleaseProvider(result: .releases([release], etag: "\"e1\"", rateLimit: nil))
        )

        let preview = try await service.preview(
            input: "teleporter-studio/fixture-app",
            includePrereleases: false,
            supportedABIs: ["arm64-v8a"]
        )

        #expect(preview.reference.owner == "teleporter-studio")
        #expect(preview.reference.repo == "fixture-app")
        #expect(preview.recommendedAsset?.name == "fixture-app-v1.1.0-arm64-v8a.apk")
        #expect(preview.rankedAssets.count == 2)
        #expect(preview.skippedIncompatibleCount == 1) // armeabi-v7a skipped on 64-bit-only device

        // Suggested regex uniquely matches arm64-v8a across future versions.
        let recommended = try #require(preview.recommendedAsset)
        let suggested = try #require(
            GitRepoOnboardingService.suggestedRegex(
                for: recommended,
                among: preview.allAPKAssets
            )
        )
        #expect(suggested == #".*arm64-v8a\.apk$"#)

        // Valid colon-separated expected fingerprint normalizes into pinnedSignerSha256.
        let rawHex = String(repeating: "ab", count: 32)
        let colonFormatted = FingerprintValidator.formatColonSeparated(rawHex).lowercased()
        let config = try service.buildConfig(
            from: preview,
            displayName: "My Fixture App",
            assetFilterRegex: suggested,
            includePrereleases: false,
            expectedCertFingerprint: colonFormatted
        )
        #expect(config.id == "github-teleporter-studio-fixture-app")
        #expect(config.displayName == "My Fixture App")
        #expect(config.assetFilterRegex == suggested)
        #expect(config.pinnedSignerSha256 == rawHex.uppercased())

        // Invalid expected fingerprint is rejected.
        #expect(throws: GitRepoOnboardingError.invalidExpectedFingerprint("not-a-sha256")) {
            _ = try service.buildConfig(
                from: preview,
                includePrereleases: false,
                expectedCertFingerprint: "not-a-sha256"
            )
        }

        // Flavor + ABI regex suggestion & version-generalized fallback.
        let fossAssets = [
            GitReleaseAsset(id: "1", name: "app-v2.3.4-foss-arm64-v8a.apk", size: 10, downloadURL: url),
            GitReleaseAsset(id: "2", name: "app-v2.3.4-play-arm64-v8a.apk", size: 10, downloadURL: url),
        ]
        #expect(GitRepoOnboardingService.suggestedRegex(for: fossAssets[0], among: fossAssets) == #".*foss.*arm64-v8a.*\.apk$"#)

        let versionedAssets = [
            GitReleaseAsset(id: "1", name: "coolapp-v1.2.3-lite.apk", size: 10, downloadURL: url),
            GitReleaseAsset(id: "2", name: "coolapp-v1.2.3-pro.apk", size: 10, downloadURL: url),
        ]
        #expect(GitRepoOnboardingService.suggestedRegex(for: versionedAssets[0], among: versionedAssets) == #"^coolapp-.*-lite\.apk$"#)

        // Non-GitHub provider returns structured unsupportedProvider error in v1.
        await #expect(throws: GitRepoOnboardingError.unsupportedProvider(.gitlab)) {
            _ = try await service.preview(
                input: "https://gitlab.com/org/app",
                includePrereleases: false,
                supportedABIs: ["arm64-v8a"]
            )
        }

        // Non-github.com GitHub Enterprise host is also gated in v1.
        await #expect(throws: GitRepoOnboardingError.unsupportedHost("enterprise.github.com")) {
            _ = try await service.preview(
                input: "https://enterprise.github.com/org/app",
                includePrereleases: false,
                supportedABIs: ["arm64-v8a"]
            )
        }
    }

    @Test("TOFUVerifier requires confirmation on unpinned first install, verifies matching pre-pinned certs, and blocks signer changes")
    func tofuVerificationLifecycle() throws {
        let v1APK = try APKInspector.inspect(url: Self.fixturesDir.appendingPathComponent("apks/sample-app-v1.apk"))
        let v2APK = try APKInspector.inspect(url: Self.fixturesDir.appendingPathComponent("apks/sample-app-v2.apk"))
        let v3WrongSignerAPK = try APKInspector.inspect(url: Self.fixturesDir.appendingPathComponent("apks/sample-app-v3-wrong-signer.apk"))

        let signerA = try #require(v1APK.primarySignerSha256)
        let signerB = try #require(v3WrongSignerAPK.primarySignerSha256)

        // 1. Brand-new unpinned repo -> requires TOFU confirmation with inspected fingerprint.
        var config = GitReleaseAppConfig(
            id: "gh-fixture",
            provider: .github,
            displayName: "Fixture App",
            repoUrl: "https://github.com/teleporter-studio/fixture-app",
            owner: "teleporter-studio",
            repo: "fixture-app"
        )
        let firstDecision = try TOFUVerifier.evaluateBeforeInstall(apk: v1APK, trackedApp: config)
        #expect(firstDecision == .requiresTOFUConfirmation(
            packageName: "studio.teleporter.fixtureapp",
            versionName: "1.0.0",
            versionCode: 1,
            signerSha256: signerA,
            signingSchemeVersion: 3
        ))

        // 2. Pre-pinned expected cert (or post-TOFU pin) -> auto-verified for matching v2 upgrade.
        config.pinnedPackageName = "studio.teleporter.fixtureapp"
        config.pinnedSignerSha256 = signerA
        let installedV1 = InstalledPackageInfo(
            packageName: "studio.teleporter.fixtureapp",
            versionCode: 1,
            versionName: "1.0.0",
            initiatingPackageName: "com.android.shell",
            signerSha256s: [signerA]
        )
        let upgradeDecision = try TOFUVerifier.evaluateBeforeInstall(
            apk: v2APK,
            trackedApp: config,
            installedPackage: installedV1,
            requireHigherVersionWhenInstalled: true
        )
        #expect(upgradeDecision == .verified(packageName: "studio.teleporter.fixtureapp", signerSha256: signerA))

        // 3. Compromised release signed with different key B -> blocked with pinnedSignerMismatch!
        #expect(throws: TOFUVerificationError.pinnedSignerMismatch(expected: signerA, actual: signerB)) {
            _ = try TOFUVerifier.evaluateBeforeInstall(
                apk: v3WrongSignerAPK,
                trackedApp: config,
                installedPackage: installedV1
            )
        }

        // 4. Same or older versionCode when requireHigherVersionWhenInstalled is true -> blocked!
        #expect(throws: TOFUVerificationError.versionNotNewer(installed: 1, candidate: 1)) {
            _ = try TOFUVerifier.evaluateBeforeInstall(
                apk: v1APK,
                trackedApp: config,
                installedPackage: installedV1,
                requireHigherVersionWhenInstalled: true
            )
        }

        // 5. Unpinned repo attempting to overwrite an existing Play Store app signed with a different key -> blocked!
        let unpinnedConfig = GitReleaseAppConfig(
            id: "gh-other",
            provider: .github,
            displayName: "Fixture App",
            repoUrl: "https://github.com/teleporter-studio/fixture-app",
            owner: "teleporter-studio",
            repo: "fixture-app"
        )
        let playInstalled = InstalledPackageInfo(
            packageName: "studio.teleporter.fixtureapp",
            versionCode: 1,
            versionName: "1.0.0",
            installerPackageName: "com.android.vending",
            signerSha256s: [signerB]
        )
        #expect(throws: TOFUVerificationError.installedSignerMismatch(installed: [signerB], actual: signerA)) {
            _ = try TOFUVerifier.evaluateBeforeInstall(
                apk: v1APK,
                trackedApp: unpinnedConfig,
                installedPackage: playInstalled
            )
        }
    }
}
