import Foundation
import Testing
@testable import TeleporterCore

private struct StubFDroidTransport: HTTPTransport {
    let responses: [URL: HTTPResponse]

    func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        responses[url] ?? HTTPResponse(statusCode: 404)
    }
}

private final class StubGitRefreshProvider: GitReleaseProvider, @unchecked Sendable {
    let kind: GitProviderKind = .github
    private let handler: (String, String, Bool, Int, String?) throws -> GitReleaseFetchResult
    private(set) var calls: [(owner: String, repo: String, etag: String?)] = []

    init(handler: @escaping (String, String, Bool, Int, String?) throws -> GitReleaseFetchResult) {
        self.handler = handler
    }

    func fetchReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        try await fetchRecentReleases(owner: owner, repo: repo, includePrereleases: includePrereleases, limit: 10, etag: etag)
    }

    func fetchRecentReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        limit: Int,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        calls.append((owner, repo, etag))
        return try handler(owner, repo, includePrereleases, limit, etag)
    }
}

@Suite("Core Domain Services & URL Builders")
struct DomainServicesTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    @Test("InstalledAppSourceResolver resolves GitHub, F-Droid signer compatibility, ADB, Play, and sideloaded apps")
    func installedAppSourceResolution() {
        let signerA = String(repeating: "A", count: 64)
        let signerB = String(repeating: "B", count: 64)

        let gitCfg = GitReleaseAppConfig(
            id: "gh-1",
            provider: .github,
            displayName: "My Git App",
            repoUrl: "https://github.com/octo/app",
            owner: "octo",
            repo: "app",
            pinnedPackageName: "com.example.git"
        )
        let storedGit = StoredGitReleaseApp(config: gitCfg)

        let fdroidRepo = FDroidRepoConfig(id: "fd", name: "F-Droid", url: "https://f-droid.org/repo", fingerprintSha256: signerA)
        let fdroidApp = StoredFDroidApp(
            repoId: "fd",
            packageName: "com.example.fdroid",
            name: "Libre App",
            summary: "",
            description: ""
        )
        let fdroidMatch = InstalledFDroidMatch(repo: fdroidRepo, app: fdroidApp, signerSha256s: [signerA])
        let matches = ["com.example.fdroid": fdroidMatch]

        // 1. Tracked GitHub app takes priority
        let gitPkg = InstalledPackageInfo(packageName: "com.example.git", versionCode: 1, versionName: "1.0", signerSha256s: [signerA])
        let gitSource = InstalledAppSourceResolver.resolve(package: gitPkg, gitApps: [storedGit], fdroidMatches: matches)
        #expect(gitSource == .gitHub(storedGit))
        #expect(gitSource.isManaged)
        #expect(gitSource.badgeLabel == "GitHub (octo/app)")
        #expect(InstalledAppSourceResolver.displayName(forPackage: "com.example.git", gitApps: [storedGit], fdroidMatches: matches) == "My Git App")

        // 2. Signer-compatible F-Droid app resolves to .fdroid
        let fdPkg = InstalledPackageInfo(packageName: "com.example.fdroid", versionCode: 1, versionName: "1.0", signerSha256s: [signerA])
        let fdSource = InstalledAppSourceResolver.resolve(package: fdPkg, gitApps: [storedGit], fdroidMatches: matches)
        #expect(fdSource == .fdroid(fdroidMatch))
        #expect(fdSource.isManaged)
        #expect(fdSource.badgeLabel == "F-Droid")
        #expect(InstalledAppSourceResolver.displayName(forPackage: "com.example.fdroid", gitApps: [storedGit], fdroidMatches: matches) == "Libre App")

        // 3. F-Droid package signed by Google Play falls through to .googlePlay instead of misattributing to F-Droid
        let playVersionOfFDroid = InstalledPackageInfo(
            packageName: "com.example.fdroid",
            versionCode: 1,
            versionName: "1.0",
            installerPackageName: "com.android.vending",
            signerSha256s: [signerB]
        )
        let playSource = InstalledAppSourceResolver.resolve(package: playVersionOfFDroid, gitApps: [], fdroidMatches: matches)
        #expect(playSource == .googlePlay)
        #expect(!playSource.isManaged)
        #expect(playSource.badgeLabel == "Google Play")

        // 4. ADB sideloaded vs unknown sideloaded
        let adbPkg = InstalledPackageInfo(
            packageName: "com.example.adb",
            versionCode: 1,
            versionName: "1.0",
            installerPackageName: nil,
            initiatingPackageName: "com.android.shell"
        )
        let adbSource = InstalledAppSourceResolver.resolve(package: adbPkg, gitApps: [], fdroidMatches: [:])
        #expect(adbSource == .adbSideloaded)
        #expect(!adbSource.isManaged)
        #expect(adbSource.badgeLabel == "ADB Sideloaded")

        let sideloadPkg = InstalledPackageInfo(packageName: "com.example.other", versionCode: 1, versionName: "1.0", installerPackageName: "com.other.installer")
        let sideSource = InstalledAppSourceResolver.resolve(package: sideloadPkg, gitApps: [], fdroidMatches: [:])
        #expect(sideSource == .sideloaded)
        #expect(!sideSource.isManaged)
        #expect(sideSource.badgeLabel == "Sideloaded")
        #expect(InstalledAppSourceResolver.displayName(forPackage: "com.example.other", gitApps: [], fdroidMatches: [:]) == "com.example.other")
    }

    @Test("FDroidRepositoryURLBuilder and FDroidSyncService validate configs and sync enabled repos")
    func fdroidURLBuilderAndSyncService() async throws {
        let validFP = String(repeating: "a", count: 64)

        // Config builder validation
        let built = try FDroidSyncService.buildConfig(
            name: "  ",
            url: "https://apt.izzysoft.de/fdroid/repo",
            fingerprint: validFP,
            priority: 1,
            id: "izzy"
        )
        #expect(built.id == "izzy")
        #expect(built.name == "apt.izzysoft.de")
        #expect(built.fingerprintSha256 == validFP.uppercased())
        #expect(built.priority == 1)

        #expect(throws: FDroidError.invalidRepositoryURL("http://insecure.example/repo")) {
            _ = try FDroidSyncService.buildConfig(name: "Bad", url: "http://insecure.example/repo", fingerprint: validFP, priority: 0)
        }
        #expect(throws: GitRepoOnboardingError.invalidExpectedFingerprint("not-hex")) {
            _ = try FDroidSyncService.buildConfig(name: "Bad", url: "https://example.org/repo", fingerprint: "not-hex", priority: 0)
        }
        #expect(throws: GitRepoOnboardingError.invalidExpectedFingerprint("")) {
            _ = try FDroidSyncService.buildConfig(name: "Bad", url: "https://example.org/repo", fingerprint: "", priority: 0)
        }

        // URL builder for icons & screenshots
        let storedRepo = StoredFDroidRepo(config: built, lastTimestamp: nil, lastSyncedAt: nil)
        let app = StoredFDroidApp(
            repoId: "izzy",
            packageName: "org.example.app",
            name: "App",
            summary: "",
            description: "",
            iconPath: "icons/app.png",
            screenshots: ["/screens/1.png", "", "screens/2.png"]
        )
        #expect(FDroidRepositoryURLBuilder.iconURL(for: app, in: [storedRepo])?.absoluteString == "https://apt.izzysoft.de/fdroid/repo/icons/app.png")
        #expect(FDroidRepositoryURLBuilder.screenshotURLs(for: app, in: [storedRepo]).map(\.absoluteString) == [
            "https://apt.izzysoft.de/fdroid/repo/screens/1.png",
            "https://apt.izzysoft.de/fdroid/repo/screens/2.png",
        ])
        #expect(FDroidRepositoryURLBuilder.iconURL(for: app, in: []) == nil)
        #expect(FDroidRepositoryURLBuilder.resolve(relativePath: "", against: built.url) == nil)

        // Multi-repo sync with real fixture index-v2 + disabled repo skipped + second sync notModified
        let fdroidFixtureDir = Self.fixturesDir.appendingPathComponent("fdroid")
        let entryJar = try Data(contentsOf: fdroidFixtureDir.appendingPathComponent("entry.jar"))
        let indexV2 = try Data(contentsOf: fdroidFixtureDir.appendingPathComponent("index-v2.json"))
        let fpText = try JARVerifier.verifyAndExtractUnpinned(jarData: entryJar, entryName: "entry.json").signerFingerprintSha256

        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let enabledRepo = FDroidRepoConfig(id: "enabled", name: "Enabled", url: "https://fixtures.teleporter.studio/repo", fingerprintSha256: fpText, enabled: true, priority: 0)
        let disabledRepo = FDroidRepoConfig(id: "disabled", name: "Disabled", url: "https://disabled.example/repo", fingerprintSha256: validFP, enabled: false, priority: 1)
        try await store.upsertFDroidRepo(enabledRepo)
        try await store.upsertFDroidRepo(disabledRepo)

        let transport = StubFDroidTransport(responses: [
            URL(string: "https://fixtures.teleporter.studio/repo/entry.jar")!: HTTPResponse(statusCode: 200, body: entryJar),
            URL(string: "https://fixtures.teleporter.studio/repo/index-v2.json")!: HTTPResponse(statusCode: 200, body: indexV2),
        ])
        let service = FDroidSyncService(store: store, client: FDroidRepoClient(transport: transport))

        let firstSync = try await service.syncEnabledRepositories()
        #expect(firstSync == FDroidSyncSummary(checkedCount: 1, updatedCount: 1))

        let secondSync = try await service.syncEnabledRepositories()
        #expect(secondSync == FDroidSyncSummary(checkedCount: 1, updatedCount: 0))
    }

    @Test("GitReleaseRefreshService handles updated, 304 notModified, unsupportedHost, notFound, and batch partial failures")
    func gitReleaseRefreshServiceLifecycle() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let okApp = GitReleaseAppConfig(id: "gh-ok", provider: .github, displayName: "OK App", repoUrl: "https://github.com/o/ok", owner: "o", repo: "ok", enabled: true)
        let cachedApp = GitReleaseAppConfig(id: "gh-304", provider: .github, displayName: "Cached App", repoUrl: "https://github.com/o/cached", owner: "o", repo: "cached", enabled: true)
        let gitlabApp = GitReleaseAppConfig(id: "gl-1", provider: .gitlab, displayName: "GitLab App", repoUrl: "https://gitlab.com/o/gl", owner: "o", repo: "gl", enabled: true)
        let failingApp = GitReleaseAppConfig(id: "gh-fail", provider: .github, displayName: "Failing App", repoUrl: "https://github.com/o/fail", owner: "o", repo: "fail", enabled: true)
        let disabledApp = GitReleaseAppConfig(id: "gh-off", provider: .github, displayName: "Disabled App", repoUrl: "https://github.com/o/off", owner: "o", repo: "off", enabled: false)

        for cfg in [okApp, cachedApp, gitlabApp, failingApp, disabledApp] {
            try await store.upsertGitReleaseApp(cfg)
        }
        try await store.updateGitReleaseCache(id: "gh-304", etag: "\"etag-304\"", releases: nil)

        let rel = GitRelease(id: "10", tagName: "v2.0.0", name: "v2.0.0", body: "Notes", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let provider = StubGitRefreshProvider { _, repo, _, _, etag in
            switch repo {
            case "ok":
                return .releases([rel], etag: "\"etag-ok\"", rateLimit: nil)
            case "cached":
                return .notModified(etag: etag, rateLimit: nil)
            default:
                throw GitReleaseError.rateLimited(resetAt: nil, message: "limit")
            }
        }

        let service = GitReleaseRefreshService(store: store, provider: provider)

        #expect(try await service.refreshRepo(id: "does-not-exist") == .notFound)
        #expect(try await service.refreshRepo(id: "gl-1") == .unsupportedHost)
        #expect(try await service.refreshRepo(id: "gh-ok") == .updated(displayName: "OK App", releaseCount: 1, latestTag: "v2.0.0"))
        #expect(try await service.refreshRepo(id: "gh-304") == .notModified(displayName: "Cached App"))

        let storedOK = try await store.gitReleaseApp(id: "gh-ok")
        #expect(storedOK?.etag == "\"etag-ok\"")
        #expect(storedOK?.latestRelease?.tagName == "v2.0.0")

        let batch = try await service.refreshEnabledRepos()
        #expect(batch.outcomes.contains(.updated(displayName: "OK App", releaseCount: 1, latestTag: "v2.0.0")))
        #expect(batch.outcomes.contains(.notModified(displayName: "Cached App")))
        #expect(batch.outcomes.contains(.unsupportedHost))
        #expect(batch.failures.count == 1)
        #expect(batch.failures[0].appId == "gh-fail")
    }

    @Test("CompanionReleaseSource.fromSlug parses valid slugs and falls back to default for invalid input")
    func companionSlugParsing() {
        let custom = CompanionReleaseSource.fromSlug("  myorg/my-companion  ")
        #expect(custom.owner == "myorg")
        #expect(custom.repo == "my-companion")

        let fallback = CompanionReleaseSource.fromSlug("invalid-slug-no-slash")
        #expect(fallback.owner == CompanionReleaseSource.defaultOwner)
        #expect(fallback.repo == CompanionReleaseSource.defaultRepo)
    }

    @Test("UpdateDiffEngine.computeReportAsync matches synchronous computeReport")
    func updateDiffEngineAsync() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let engine = UpdateDiffEngine(catalogStore: store)
        let report = try await engine.computeReport(installedPackages: [:], deviceProperties: nil)
        #expect(report == UpdateDiffReport())
    }
}
