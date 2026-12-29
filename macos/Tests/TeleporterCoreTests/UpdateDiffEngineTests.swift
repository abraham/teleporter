import Foundation
import Testing
@testable import TeleporterCore

@Suite("Unified Installed vs. Source Update Diff Engine")
struct UpdateDiffEngineTests {
    private let pixel17 = AndroidDeviceProperties(
        manufacturer: "Google",
        model: "Pixel 11 Pro XL",
        device: "kodiak",
        androidRelease: "17",
        sdkInt: 37,
        supportedABIs: ["arm64-v8a"],
        supported32BitABIs: []
    )

    @Test("VersionComparator orders numeric SemVer, prefixes, and prereleases accurately")
    func versionComparatorSemantics() throws {
        let v1_2 = try #require(VersionComparator.parse("v1.2.0"))
        let v1_10 = try #require(VersionComparator.parse("v1.10.0"))
        let v1_2_beta1 = try #require(VersionComparator.parse("1.2.0-beta.1"))
        let v1_2_beta2 = try #require(VersionComparator.parse("1.2.0-beta.2"))
        let releasePrefix = try #require(VersionComparator.parse("release-2.0.1"))

        #expect(v1_2 < v1_10)
        #expect(v1_2_beta1 < v1_2_beta2)
        #expect(v1_2_beta2 < v1_2)
        #expect(v1_10 < releasePrefix)
        #expect(VersionComparator.parse("nightly-build") == nil)
        #expect(VersionComparator.normalizeTag("v1.2.3") == "1.2.3")
        #expect(VersionComparator.normalizeTag("V1.2.3") == "1.2.3")
    }

    @Test("UpdateDiffEngine computes unified F-Droid and GitHub updates, respects ABI/SDK/signer rules, ignores, and flags signature mismatches")
    func unifiedDiffReport() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let signerFDroid = String(repeating: "A", count: 64)
        let signerPlay = String(repeating: "B", count: 64)
        let signerGit = String(repeating: "C", count: 64)
        let signerGitPast = String(repeating: "D", count: 64)

        // 1. Seed F-Droid repo with:
        //    - org.fdroid.eligible: installed v1 (signerFDroid) -> v2 arm64 (signerFDroid) => ELIGIBLE UPDATE
        //    - org.fdroid.playcollision: installed v4 via Google Play (signerPlay) -> v5 (signerFDroid) => SKIPPED (the store keeps updating it), warns only if not store-installed or pinned to F-Droid
        //    - org.fdroid.only32bit: installed v1 (signerFDroid) -> v2 armeabi-v7a only => NOT eligible on 64-bit-only Pixel!
        //    - org.fdroid.ignored: installed v1 -> v2 => IGNORED
        let repo = FDroidRepoConfig(
            id: "fdroid-official",
            name: "F-Droid",
            url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "1", count: 64)
        )
        try await store.upsertFDroidRepo(repo)

        func makeVer(_ pkg: String, code: Int64, name: String, signer: String, abis: [String], minSdk: Int = 29) -> FDroidPackageVersion {
            let abiTag = abis.isEmpty ? "uni" : abis.joined(separator: "-")
            return FDroidPackageVersion(
                packageName: pkg, versionCode: code, versionName: name,
                apkPath: "/\(pkg)_\(code)_\(abiTag).apk", sha256: "\(pkg)-\(code)-\(abiTag)", size: 1000,
                minSdkVersion: minSdk, targetSdkVersion: 36, maxSdkVersion: nil,
                signerSha256s: [signer], nativeCode: abis, added: nil, whatsNew: "Changelog \(name)"
            )
        }

        let fdroidIndex = FDroidRepositoryIndex(
            format: .v2,
            name: "F-Droid",
            description: "",
            address: repo.url,
            timestamp: 1000,
            apps: [
                "org.fdroid.eligible": FDroidApp(
                    packageName: "org.fdroid.eligible", name: "Eligible App",
                    summary: "", description: "",
                    versions: [
                        makeVer("org.fdroid.eligible", code: 2, name: "2.0", signer: signerFDroid, abis: ["arm64-v8a"]),
                        makeVer("org.fdroid.eligible", code: 2, name: "2.0", signer: signerFDroid, abis: ["armeabi-v7a"]),
                    ]
                ),
                "org.fdroid.playcollision": FDroidApp(
                    packageName: "org.fdroid.playcollision", name: "Play Collision App",
                    summary: "", description: "",
                    versions: [
                        makeVer("org.fdroid.playcollision", code: 5, name: "5.0", signer: signerFDroid, abis: []),
                    ]
                ),
                "org.fdroid.only32bit": FDroidApp(
                    packageName: "org.fdroid.only32bit", name: "32-bit Only App",
                    summary: "", description: "",
                    versions: [
                        makeVer("org.fdroid.only32bit", code: 2, name: "2.0", signer: signerFDroid, abis: ["armeabi-v7a"]),
                    ]
                ),
                "org.fdroid.ignored": FDroidApp(
                    packageName: "org.fdroid.ignored", name: "Ignored App",
                    summary: "", description: "",
                    versions: [
                        makeVer("org.fdroid.ignored", code: 2, name: "2.0", signer: signerFDroid, abis: []),
                    ]
                ),
                "org.fdroid.uptodate": FDroidApp(
                    packageName: "org.fdroid.uptodate", name: "Up To Date App",
                    summary: "", description: "",
                    versions: [
                        makeVer("org.fdroid.uptodate", code: 3, name: "3.0", signer: signerFDroid, abis: []),
                    ]
                ),
            ]
        )
        try await store.saveFDroidIndex(fdroidIndex, for: repo.id, rawIndexV2Data: nil)
        try await store.setIgnored(true, packageName: "org.fdroid.ignored")

        // 2. Seed GitHub Release apps:
        //    - org.git.eligible: installed v1.2.0 (rotated past signer -> matches signerGit!) -> v1.10.0 arm64 => ELIGIBLE UPDATE
        //    - org.git.uptodate: installed v2.0.0 -> latest release is v2.0.0 (even with new release ID) => UP TO DATE (SemVer guard)
        //    - org.git.mismatch: installed signerPlay != pinned signerGit => SIGNATURE MISMATCH WARNING
        let dlURL = URL(string: "https://example.com/app.apk")!
        let gitEligibleCfg = GitReleaseAppConfig(
            id: "gh-eligible", provider: .github, displayName: "Git Eligible",
            repoUrl: "https://github.com/o/eligible", owner: "o", repo: "eligible",
            includePrereleases: false,
            pinnedPackageName: "org.git.eligible",
            pinnedSignerSha256: signerGit,
            lastInstalledTag: "v1.2.0",
            lastInstalledReleaseId: "100",
            lastInstalledVersionCode: 12
        )
        try await store.upsertGitReleaseApp(gitEligibleCfg)
        try await store.updateGitReleaseCache(
            id: gitEligibleCfg.id,
            etag: "\"e1\"",
            release: GitRelease(
                id: "101", tagName: "v1.10.0", name: "v1.10.0", body: "Big release",
                isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil,
                assets: [
                    GitReleaseAsset(id: "a1", name: "app-v1.10.0-armeabi-v7a.apk", size: 100, downloadURL: dlURL),
                    GitReleaseAsset(id: "a2", name: "app-v1.10.0-arm64-v8a.apk", size: 100, downloadURL: dlURL),
                ]
            )
        )

        let gitUpToDateCfg = GitReleaseAppConfig(
            id: "gh-uptodate", provider: .github, displayName: "Git UpToDate",
            repoUrl: "https://github.com/o/uptodate", owner: "o", repo: "uptodate",
            includePrereleases: false,
            pinnedPackageName: "org.git.uptodate",
            pinnedSignerSha256: signerGit,
            lastInstalledTag: "v2.0.0",
            lastInstalledReleaseId: "200",
            lastInstalledVersionCode: 20
        )
        try await store.upsertGitReleaseApp(gitUpToDateCfg)
        try await store.updateGitReleaseCache(
            id: gitUpToDateCfg.id,
            etag: "\"e2\"",
            release: GitRelease(
                id: "201", tagName: "v2.0.0", name: "v2.0.0", body: "",
                isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil,
                assets: [GitReleaseAsset(id: "a3", name: "app-universal.apk", size: 100, downloadURL: dlURL)]
            )
        )

        let gitMismatchCfg = GitReleaseAppConfig(
            id: "gh-mismatch", provider: .github, displayName: "Git Mismatch",
            repoUrl: "https://github.com/o/mismatch", owner: "o", repo: "mismatch",
            includePrereleases: false,
            pinnedPackageName: "org.git.mismatch",
            pinnedSignerSha256: signerGit
        )
        try await store.upsertGitReleaseApp(gitMismatchCfg)
        try await store.updateGitReleaseCache(
            id: gitMismatchCfg.id,
            etag: "\"e3\"",
            release: GitRelease(
                id: "301", tagName: "v3.0.0", name: "v3.0.0", body: "",
                isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil,
                assets: [GitReleaseAsset(id: "a4", name: "app-arm64-v8a.apk", size: 100, downloadURL: dlURL)]
            )
        )

        let installed: [String: InstalledPackageInfo] = [
            "org.fdroid.eligible": InstalledPackageInfo(packageName: "org.fdroid.eligible", versionCode: 1, versionName: "1.0", signerSha256s: [signerFDroid]),
            "org.fdroid.playcollision": InstalledPackageInfo(packageName: "org.fdroid.playcollision", versionCode: 4, versionName: "4.0", installerPackageName: "com.android.vending", signerSha256s: [signerPlay]),
            "org.fdroid.only32bit": InstalledPackageInfo(packageName: "org.fdroid.only32bit", versionCode: 1, versionName: "1.0", signerSha256s: [signerFDroid]),
            "org.fdroid.ignored": InstalledPackageInfo(packageName: "org.fdroid.ignored", versionCode: 1, versionName: "1.0", signerSha256s: [signerFDroid]),
            "org.fdroid.uptodate": InstalledPackageInfo(packageName: "org.fdroid.uptodate", versionCode: 3, versionName: "3.0", signerSha256s: [signerFDroid]),
            "org.git.eligible": InstalledPackageInfo(packageName: "org.git.eligible", versionCode: 12, versionName: "1.2.0", signerSha256s: [signerGitPast], pastSignerSha256s: [signerGit]),
            "org.git.uptodate": InstalledPackageInfo(packageName: "org.git.uptodate", versionCode: 20, versionName: "2.0.0", signerSha256s: [signerGit]),
            "org.git.mismatch": InstalledPackageInfo(packageName: "org.git.mismatch", versionCode: 2, versionName: "2.0.0", installerPackageName: "com.android.vending", signerSha256s: [signerPlay]),
        ]

        let engine = UpdateDiffEngine(catalogStore: store)
        let report = try await engine.computeReport(installedPackages: installed, deviceProperties: pixel17)

        // Exactly 2 eligible updates: org.fdroid.eligible (arm64) + org.git.eligible (arm64 v1.10.0)
        #expect(report.eligibleUpdates.map(\.packageName) == ["org.fdroid.eligible", "org.git.eligible"])
        if case let .fdroid(_, _, version) = report.eligibleUpdates[0].source {
            #expect(version.nativeCode == ["arm64-v8a"])
            #expect(version.versionCode == 2)
        } else {
            Issue.record("Expected F-Droid source for org.fdroid.eligible")
        }
        if case let .gitRelease(_, release, asset) = report.eligibleUpdates[1].source {
            #expect(release.tagName == "v1.10.0")
            #expect(asset.name == "app-v1.10.0-arm64-v8a.apk")
        } else {
            Issue.record("Expected Git release source for org.git.eligible")
        }

        // Only the tracked Git app warns; the store-installed F-Droid collision is skipped (and neither is eligible).
        #expect(report.signatureMismatches.map(\.packageName) == ["org.git.mismatch"])
        #expect(report.disabledAppUpdates.isEmpty)
        #expect(report.ignoredCount == 1)
        #expect(report.upToDateCount == 2) // org.fdroid.uptodate + org.git.uptodate

        func reportWithCollision(installer: String?, initiator: String? = nil) async throws -> UpdateDiffReport {
            var variant = installed
            variant["org.fdroid.playcollision"] = InstalledPackageInfo(
                packageName: "org.fdroid.playcollision", versionCode: 4, versionName: "4.0",
                installerPackageName: installer, initiatingPackageName: initiator, signerSha256s: [signerPlay]
            )
            return try await engine.computeReport(installedPackages: variant, deviceProperties: pixel17)
        }

        // Any other app store is treated like Play...
        #expect(try await reportWithCollision(installer: "com.sec.android.app.samsungapps").signatureMismatches.map(\.packageName) == ["org.git.mismatch"])
        #expect(try await reportWithCollision(installer: "org.fdroid.fdroid").signatureMismatches.map(\.packageName) == ["org.git.mismatch"])

        // ...but ADB and manual APK installs still warn...
        #expect(try await reportWithCollision(installer: nil, initiator: "com.android.shell").signatureMismatches.map(\.packageName) == ["org.git.mismatch", "org.fdroid.playcollision"])
        #expect(try await reportWithCollision(installer: "com.google.android.packageinstaller").signatureMismatches.map(\.packageName) == ["org.git.mismatch", "org.fdroid.playcollision"])

        // ...or when the user explicitly pinned the Play-installed app to the F-Droid repo.
        try await store.pinSource(repo.id, forPackage: "org.fdroid.playcollision")
        let pinnedReport = try await engine.computeReport(installedPackages: installed, deviceProperties: pixel17)
        #expect(pinnedReport.signatureMismatches.map(\.packageName) == ["org.git.mismatch", "org.fdroid.playcollision"])
        #expect(pinnedReport.eligibleUpdates.map(\.packageName) == ["org.fdroid.eligible", "org.git.eligible"])
        try await store.pinSource(nil, forPackage: "org.fdroid.playcollision")

        // Disabled apps with updates are separated into disabledAppUpdates (excluded from Update All, available for manual update).
        var installedWithDisabled = installed
        installedWithDisabled["org.fdroid.eligible"] = InstalledPackageInfo(
            packageName: "org.fdroid.eligible",
            versionCode: 1,
            versionName: "1.0",
            signerSha256s: [signerFDroid],
            isDisabled: true
        )
        let disabledReport = try await engine.computeReport(installedPackages: installedWithDisabled, deviceProperties: pixel17)
        #expect(disabledReport.eligibleUpdates.map(\.packageName) == ["org.git.eligible"])
        #expect(disabledReport.disabledAppUpdates.map(\.packageName) == ["org.fdroid.eligible"])
        #expect(disabledReport.disabledAppUpdates[0].isDisabled)
    }

    @Test("UpdateDiffEngine respects explicit pinnedPackageSources across F-Droid and GitHub")
    func pinnedSourceOverridesPriority() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let signer = String(repeating: "A", count: 64)
        let repo = FDroidRepoConfig(
            id: "fdroid-official", name: "F-Droid", url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "1", count: 64)
        )
        try await store.upsertFDroidRepo(repo)
        let fdroidIndex = FDroidRepositoryIndex(
            format: .v2, name: "F-Droid", description: "", address: repo.url, timestamp: 100,
            apps: [
                "org.dual.app": FDroidApp(
                    packageName: "org.dual.app", name: "Dual App", summary: "", description: "",
                    versions: [
                        FDroidPackageVersion(
                            packageName: "org.dual.app", versionCode: 10, versionName: "2.0",
                            apkPath: "/dual.apk", sha256: "abc", size: 100,
                            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
                            signerSha256s: [signer], nativeCode: [], added: nil, whatsNew: nil
                        ),
                    ]
                ),
            ]
        )
        try await store.saveFDroidIndex(fdroidIndex, for: repo.id, rawIndexV2Data: nil)

        let gitCfg = GitReleaseAppConfig(
            id: "gh-dual", provider: .github, displayName: "Dual App",
            repoUrl: "https://github.com/o/dual", owner: "o", repo: "dual",
            pinnedPackageName: "org.dual.app", pinnedSignerSha256: signer,
            lastInstalledTag: "v1.0.0", lastInstalledReleaseId: "1"
        )
        try await store.upsertGitReleaseApp(gitCfg)
        try await store.updateGitReleaseCache(
            id: gitCfg.id, etag: nil,
            release: GitRelease(
                id: "2", tagName: "v3.0.0", name: "v3.0.0", body: "",
                isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil,
                assets: [GitReleaseAsset(id: "1", name: "dual-arm64-v8a.apk", size: 100, downloadURL: URL(string: "https://example.com/d.apk")!)]
            )
        )

        // Pin explicitly to F-Droid -> must pick F-Droid v2.0 instead of GitHub v3.0.0.
        try await store.pinSource("fdroid-official", forPackage: "org.dual.app")

        let installed = [
            "org.dual.app": InstalledPackageInfo(packageName: "org.dual.app", versionCode: 5, versionName: "1.0.0", signerSha256s: [signer]),
        ]
        let report = try await UpdateDiffEngine(catalogStore: store).computeReport(installedPackages: installed, deviceProperties: pixel17)
        #expect(report.eligibleUpdates.count == 1)
        #expect(report.eligibleUpdates[0].source.sourceId == "fdroid-official")
    }

    @Test("F-Droid versions are compared by version code", arguments: [
        (nil, .install), (9, .update), (10, .reinstall), (11, .installOlder),
    ] as [(Int64?, InstallAction)])
    func fdroidInstallAction(installedCode: Int64?, expected: InstallAction) {
        let version = FDroidPackageVersion(
            packageName: "org.example", versionCode: 10, versionName: "1.0", apkPath: "/a.apk",
            sha256: "", size: 1, minSdkVersion: nil, targetSdkVersion: nil, maxSdkVersion: nil,
            signerSha256s: [], nativeCode: [], added: nil, whatsNew: nil
        )
        let installed = installedCode.map {
            InstalledPackageInfo(packageName: "org.example", versionCode: $0, versionName: "1.0")
        }
        #expect(InstallAction(version: version, installed: installed) == expected)
    }

    @Test("Git releases are compared by the recorded install, then by the version in the tag", arguments: [
        ("v1.2", "1.1", nil, .update),
        ("v1.2", "1.2.0", nil, .reinstall),
        ("v1.2", "1.3", nil, .installOlder),
        // The app's own version doesn't follow the tags, so the recorded tag decides.
        ("v5.0", "1.0", "v5.0", .reinstall),
        ("v4.0", "1.0", "v5.0", .installOlder),
        ("v6.0", "1.0", "v5.0", .update),
        ("nightly", "1.0", "nightly", .reinstall),
        ("nightly", "1.0", nil, .update),
    ] as [(String, String, String?, InstallAction)])
    func gitInstallAction(tag: String, installedName: String, lastTag: String?, expected: InstallAction) {
        let app = GitReleaseAppConfig(
            id: "gh", provider: .github, displayName: "App", repoUrl: "https://github.com/o/r", owner: "o", repo: "r",
            lastInstalledTag: lastTag
        )
        let release = GitRelease(
            id: "1", tagName: tag, name: tag, body: "", isDraft: false, isPrerelease: false,
            publishedAt: nil, htmlURL: nil, assets: []
        )
        let installed = InstalledPackageInfo(packageName: "org.example", versionCode: 1, versionName: installedName)
        #expect(InstallAction(release: release, app: app, installed: installed) == expected)
        #expect(InstallAction(release: release, app: app, installed: nil) == .install)
    }

    @Test("An install recorded on another phone does not hide this phone's update")
    func lastInstallFromAnotherPhone() async throws {
        let store = CatalogStore(database: try AppDatabase.inMemory())
        let signer = String(repeating: "A", count: 64)
        try await store.upsertGitReleaseApp(GitReleaseAppConfig(
            id: "gh-shared", provider: .github, displayName: "Shared",
            repoUrl: "https://github.com/o/shared", owner: "o", repo: "shared",
            pinnedPackageName: "org.git.shared", pinnedSignerSha256: signer,
            lastInstalledTag: "nightly-15", lastInstalledReleaseId: "15", lastInstalledVersionCode: 15
        ))
        try await store.updateGitReleaseCache(id: "gh-shared", etag: nil, release: GitRelease(
            id: "15", tagName: "nightly-15", name: "nightly-15", body: "",
            isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil,
            assets: [GitReleaseAsset(id: "a", name: "app.apk", size: 1, downloadURL: URL(string: "https://example.com/a.apk")!)]
        ))
        func updates(installedCode: Int64) async throws -> [String] {
            let installed = InstalledPackageInfo(
                packageName: "org.git.shared", versionCode: installedCode, versionName: "nightly", signerSha256s: [signer]
            )
            return try await UpdateDiffEngine(catalogStore: store)
                .computeReport(installedPackages: [installed.packageName: installed], deviceProperties: pixel17)
                .eligibleUpdates.map(\.availableVersionLabel)
        }
        #expect(try await updates(installedCode: 10) == ["nightly-15"])
        #expect(try await updates(installedCode: 15).isEmpty)
    }
}
