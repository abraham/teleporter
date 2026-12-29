import Foundation
import os
import Testing
@testable import TeleporterCore

private final class CountingIconTransport: HTTPTransport, @unchecked Sendable {
    private let responses: [URL: HTTPResponse]
    private(set) var requestCount = 0

    init(responses: [URL: HTTPResponse]) {
        self.responses = responses
    }

    func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        requestCount += 1
        return responses[url] ?? HTTPResponse(statusCode: 404)
    }
}

@Suite("SQLite GRDB Catalog Store, FTS5 Search & Icon Cache")
struct CatalogStoreTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    @Test("CatalogStore persists F-Droid index, supports FTS5 prefix/ranked search, filters, and cascading delete")
    func fdroidCatalogAndFTS5Search() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let repo = FDroidRepoConfig(
            id: "fdroid-official",
            name: "F-Droid",
            url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "A", count: 64)
        )
        try await store.upsertFDroidRepo(repo)

        let calcApp = FDroidApp(
            packageName: "com.darkempire78.opencalculator",
            name: "OpenCalc",
            summary: "Simple and beautiful calculator",
            description: "An open source calculator app for Android.",
            license: "GPL-3.0",
            categories: ["Utilities", "Science"],
            iconPath: "/icons-640/opencalc.png",
            screenshots: ["/com.darkempire78.opencalculator/en-US/phoneScreenshots/1.png"],
            lastUpdated: 200,
            versions: [
                FDroidPackageVersion(
                    packageName: "com.darkempire78.opencalculator",
                    versionCode: 53,
                    versionName: "3.2.0",
                    apkPath: "/opencalc_53.apk",
                    sha256: String(repeating: "1", count: 64),
                    size: 2_200_000,
                    minSdkVersion: 21,
                    targetSdkVersion: 34,
                    maxSdkVersion: nil,
                    signerSha256s: [String(repeating: "B", count: 64)],
                    nativeCode: [],
                    permissions: ["android.permission.VIBRATE"],
                    added: 200,
                    whatsNew: "Fixes"
                ),
            ]
        )

        let notesApp = FDroidApp(
            packageName: "org.example.notes",
            name: "Quick Notes",
            summary: "Markdown notes with basic math",
            description: "Not a full calculator, just quick notes.",
            license: "MIT",
            categories: ["Writing"],
            lastUpdated: 300,
            versions: []
        )

        let index = FDroidRepositoryIndex(
            format: .v2,
            name: "F-Droid",
            description: "Official repo",
            address: "https://f-droid.org/repo",
            timestamp: 1_700_086_400_000,
            apps: [
                calcApp.packageName: calcApp,
                notesApp.packageName: notesApp,
            ]
        )
        let rawBlob = Data(#"{"repo":{"timestamp":1700086400000}}"#.utf8)
        try await store.saveFDroidIndex(index, for: repo.id, rawIndexV2Data: rawBlob)

        // Verify sync state persisted
        let syncState = try await #require(try store.fdroidSyncState(for: repo.id))
        #expect(syncState.timestamp == 1_700_086_400_000)
        #expect(syncState.rawIndexV2Data == rawBlob)

        // FTS5 prefix search ranks "OpenCalc" (summary/name match) ahead of "Quick Notes" (description-only match).
        let calcMatches = try await store.searchFDroidApps(query: "calculat")
        #expect(calcMatches.count == 2)
        #expect(calcMatches[0].packageName == "com.darkempire78.opencalculator")
        #expect(calcMatches[0].iconPath == "/icons-640/opencalc.png")

        // Punctuation/special characters in user query do not break FTS5 syntax.
        let punctuated = try await store.searchFDroidApps(query: #"open-source: "calculator" (android)!"#)
        #expect(punctuated.first?.packageName == "com.darkempire78.opencalculator")
        let punctuationOnly = try await store.searchFDroidApps(query: #"--- ::: """ ()"#)
        #expect(punctuationOnly.count == 2)

        // Category filter + category listing.
        #expect(try await store.listCategories() == ["Science", "Utilities", "Writing"])
        let writingOnly = try await store.searchFDroidApps(query: "", category: "Writing")
        #expect(writingOnly.map(\.packageName) == ["org.example.notes"])

        // Version lookup.
        let versions = try await store.versions(forPackage: "com.darkempire78.opencalculator")
        #expect(versions.count == 1)
        #expect(versions[0].versionCode == 53)
        #expect(versions[0].permissions == ["android.permission.VIBRATE"])
        #expect(calcMatches[0].screenshots == ["/com.darkempire78.opencalculator/en-US/phoneScreenshots/1.png"])

        // Batch F-Droid match lookup for installed packages returns repo metadata and signers.
        let matches = try await store.fdroidMatches(forPackages: ["com.darkempire78.opencalculator", "org.unknown.pkg"])
        #expect(matches.count == 1)
        let calcMatch = try #require(matches["com.darkempire78.opencalculator"])
        #expect(calcMatch.repo.id == "fdroid-official")
        #expect(calcMatch.app.name == "OpenCalc")
        #expect(calcMatch.signerSha256s == [String(repeating: "B", count: 64)])

        // Disabling repo hides it from search without deleting cached data.
        var disabled = repo
        disabled.enabled = false
        try await store.upsertFDroidRepo(disabled)
        #expect(try await store.searchFDroidApps(query: "OpenCalc").isEmpty)

        // Re-enable then delete repo -> cascades to apps, versions, and FTS5 index.
        try await store.upsertFDroidRepo(repo)
        #expect(try await store.searchFDroidApps(query: "OpenCalc").count == 1)
        try await store.deleteFDroidRepo(id: repo.id)
        #expect(try await store.searchFDroidApps(query: "OpenCalc").isEmpty)
        #expect(try await store.versions(forPackage: "com.darkempire78.opencalculator").isEmpty)
    }

    @Test("CatalogStore persists Git release cache, TOFU pins, and SyncConfig round-trip without losing caches")
    func gitReleaseStoreAndSyncConfigRoundTrip() async throws {
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let sampleURL = Self.fixturesDir.appendingPathComponent("sync-config.sample.json")
        let sampleConfig = try JSONDecoder().decode(SyncConfig.self, from: Data(contentsOf: sampleURL))

        try await store.importSyncConfig(sampleConfig)

        // Attach local caches (ETag + latest release on Git app, timestamp on F-Droid repo).
        let asset = GitReleaseAsset(
            id: "5001",
            name: "fixture-app-v1.1.0-arm64-v8a.apk",
            size: 8500,
            downloadURL: URL(string: "https://example.com/fixture.apk")!,
            sha256Digest: String(repeating: "c", count: 64)
        )
        let release = GitRelease(
            id: "9001002",
            tagName: "v1.1.0-beta.1",
            name: "Fixture App v1.1.0-beta.1",
            body: "Release notes",
            isDraft: false,
            isPrerelease: true,
            publishedAt: "2026-12-01T18:00:00Z",
            htmlURL: URL(string: "https://github.com/teleporter-studio/fixture-app/releases/tag/v1.1.0-beta.1"),
            assets: [asset]
        )
        let olderRelease = GitRelease(
            id: "9001001",
            tagName: "v1.0.0",
            name: "Fixture App v1.0.0",
            body: "Initial release",
            isDraft: false,
            isPrerelease: false,
            publishedAt: "2026-11-01T18:00:00Z",
            htmlURL: URL(string: "https://github.com/teleporter-studio/fixture-app/releases/tag/v1.0.0"),
            assets: [asset]
        )
        try await store.updateGitReleaseCache(id: "gh-fixture-app", etag: "\"etag-1\"", releases: [release, olderRelease])
        try await store.updateGitInstallPin(
            id: "gh-fixture-app",
            packageName: "studio.teleporter.fixtureapp",
            signerSha256: String(repeating: "d", count: 64),
            tag: "v1.1.0-beta.1",
            releaseId: "9001002",
            versionCode: 2
        )

        let storedGit = try await #require(try store.gitReleaseApp(id: "gh-fixture-app"))
        #expect(storedGit.etag == "\"etag-1\"")
        #expect(storedGit.latestRelease?.tagName == "v1.1.0-beta.1")
        #expect(storedGit.latestRelease?.isPrerelease == true)
        #expect(storedGit.latestRelease?.assets.count == 1)
        #expect(storedGit.recentReleases.map(\.tagName) == ["v1.1.0-beta.1", "v1.0.0"])
        #expect(storedGit.config.lastInstalledVersionCode == 2)
        #expect(storedGit.config.pinnedSignerSha256 == String(repeating: "D", count: 64))

        // 304 touch preserves cached releases while updating checked timestamp & ETag.
        try await store.updateGitReleaseCache(id: "gh-fixture-app", etag: "\"etag-2\"", release: nil)
        let after304 = try await #require(try store.gitReleaseApp(id: "gh-fixture-app"))
        #expect(after304.etag == "\"etag-2\"")
        #expect(after304.latestRelease?.tagName == "v1.1.0-beta.1")
        #expect(after304.recentReleases.map(\.tagName) == ["v1.1.0-beta.1", "v1.0.0"])

        // Test setIgnored, pinSource, and importSyncConfig deletions.
        try await store.setIgnored(true, packageName: "org.example.mute")
        try await store.setIgnored(false, packageName: "com.example.ignored")
        #expect(try await store.listIgnoredPackages() == ["org.example.mute"])

        try await store.pinSource("fdroid-official", forPackage: "org.example.pinned")
        #expect(try await store.listPinnedPackageSources()["org.example.pinned"] == "fdroid-official")
        try await store.pinSource(nil, forPackage: "org.example.pinned")
        #expect(try await store.listPinnedPackageSources()["org.example.pinned"] == nil)

        // Export SyncConfig and re-import -> local ETag cache must be preserved for existing source ID.
        let exported = try await store.exportSyncConfig()
        #expect(exported.fdroidRepos.count == 1)
        #expect(exported.gitReleaseApps.count == 1)
        #expect(exported.gitReleaseApps[0].lastInstalledTag == "v1.1.0-beta.1")

        try await store.importSyncConfig(exported)
        let afterReimport = try await #require(try store.gitReleaseApp(id: "gh-fixture-app"))
        #expect(afterReimport.etag == "\"etag-2\"")
        #expect(afterReimport.latestRelease?.isPrerelease == true)

        // Importing an empty config removes old repos and tracked Git apps cleanly.
        try await store.importSyncConfig(SyncConfig(updatedAt: "2026-12-04T12:30:00Z"))
        #expect(try await store.listFDroidRepos().isEmpty)
        #expect(try await store.listGitReleaseApps().isEmpty)
    }

    @Test("Editing Git release settings preserves the persisted signer pin")
    func gitReleaseSettingsPreserveInstallPin() async throws {
        let store = CatalogStore(database: try AppDatabase.inMemory())
        try await store.upsertGitReleaseApp(GitReleaseAppConfig(
            id: "gh", provider: .github, displayName: "App",
            repoUrl: "https://github.com/o/r", owner: "o", repo: "r"
        ))
        let signer = String(repeating: "A", count: 64)
        try await store.updateGitInstallPin(
            id: "gh", packageName: "org.example.app", signerSha256: signer,
            tag: "v1", releaseId: "1", versionCode: 1
        )

        try await store.updateGitReleaseSettings(id: "gh", assetFilterRegex: "arm64", includePrereleases: true)

        let config = try #require(try await store.gitReleaseApp(id: "gh")?.config)
        #expect(config.assetFilterRegex == "arm64")
        #expect(config.includePrereleases)
        #expect(config.pinnedPackageName == "org.example.app")
        #expect(config.pinnedSignerSha256 == signer)
    }

    @Test("AppDatabase.open(at:) creates WAL DatabasePool on disk and persists across reopen")
    func diskWALDatabasePersistence() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-db-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("nested/catalog.sqlite")

        do {
            let db = try AppDatabase.open(at: dbURL)
            let store = CatalogStore(database: db)
            try await store.upsertGitReleaseApp(
                GitReleaseAppConfig(
                    id: "gh-1",
                    provider: .github,
                    displayName: "Demo",
                    repoUrl: "https://github.com/a/b",
                    owner: "a",
                    repo: "b"
                )
            )
        }

        let reopened = try AppDatabase.open(at: dbURL)
        let store = CatalogStore(database: reopened)
        #expect(try await store.listGitReleaseApps().map(\.id) == ["gh-1"])
        try await store.deleteGitReleaseApp(id: "gh-1")
        #expect(try await store.listGitReleaseApps().isEmpty)
    }

    @Test("IconCache serves memory and disk cache hits, enforces max size, and prunes oldest files")
    func iconCacheBehavior() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-icon-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let icon1URL = URL(string: "https://f-droid.org/repo/icons/app1.png")!
        let icon2URL = URL(string: "https://f-droid.org/repo/icons/app2.png")!
        let oversizeURL = URL(string: "https://f-droid.org/repo/icons/huge.png")!

        let png1 = Data(repeating: 0xAA, count: 600)
        let png2 = Data(repeating: 0xBB, count: 600)
        let huge = Data(repeating: 0xCC, count: 2048)

        let transport = CountingIconTransport(responses: [
            icon1URL: HTTPResponse(statusCode: 200, body: png1),
            icon2URL: HTTPResponse(statusCode: 200, body: png2),
            oversizeURL: HTTPResponse(statusCode: 200, body: huge),
        ])

        let cache = IconCache(cacheDirectory: tempDir, transport: transport, maxIconBytes: 1024)

        // First fetch hits network; second hits memory cache.
        #expect(try await cache.iconData(for: icon1URL) == png1)
        #expect(try await cache.iconData(for: icon1URL) == png1)
        #expect(transport.requestCount == 1)

        // Fresh IconCache pointing to same disk directory hits disk without network.
        let coldCache = IconCache(cacheDirectory: tempDir, transport: transport, maxIconBytes: 1024)
        #expect(try await coldCache.iconData(for: icon1URL) == png1)
        #expect(transport.requestCount == 1)

        // Oversized icon is rejected.
        await #expect(throws: IconCacheError.payloadTooLarge(actual: 2048, max: 1024)) {
            _ = try await cache.iconData(for: oversizeURL)
        }

        // Download second icon with a newer mtime, then prune to 700 bytes -> evicts older icon1.
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await cache.iconData(for: icon2URL) == png2)
        try await cache.prune(maxBytes: 700)

        let remaining = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(remaining == [IconCache.cacheKey(for: icon2URL)])
    }

    @Test("IconCache coalesces concurrent downloads for the same URL and CatalogStore async APIs work")
    func iconCacheCoalescingAndAsyncCatalogQueries() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-icon-coalesce-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class SlowCountingTransport: HTTPTransport, Sendable {
            private let counter = OSAllocatedUnfairLock(initialState: 0)
            let body: Data
            var count: Int {
                counter.withLock { $0 }
            }
            init(body: Data) { self.body = body }
            func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
                counter.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(40))
                return HTTPResponse(statusCode: 200, body: body)
            }
        }

        let payload = Data(repeating: 0x55, count: 256)
        let transport = SlowCountingTransport(body: payload)
        let cache = IconCache(cacheDirectory: tempDir, transport: transport)
        let iconURL = URL(string: "https://f-droid.org/repo/icons/shared.png")!

        let results = try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<6 {
                group.addTask { try await cache.iconData(for: iconURL) }
            }
            var items: [Data] = []
            for try await data in group { items.append(data) }
            return items
        }

        #expect(results.count == 6)
        #expect(results.allSatisfy { $0 == payload })
        #expect(transport.count == 1)

        // Verify async GRDB write + FTS5 search + categories APIs.
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let repo = FDroidRepoConfig(
            id: "fdroid-async",
            name: "Async Repo",
            url: "https://f-droid.org/repo",
            fingerprintSha256: String(repeating: "A", count: 64)
        )
        try await store.upsertFDroidRepo(repo)
        let index = FDroidRepositoryIndex(
            format: .v2,
            name: "Async Repo",
            description: "Async test repo",
            address: repo.url,
            timestamp: 1_700_000_000_000,
            apps: [
                "org.example.async": FDroidApp(
                    packageName: "org.example.async",
                    name: "Async Browser",
                    summary: "Fast off-main-actor search",
                    description: "Description",
                    license: "MIT",
                    categories: ["Internet"],
                    sourceCode: nil,
                    iconPath: nil,
                    added: nil,
                    lastUpdated: 1_700_000_000_000,
                    versions: []
                )
            ]
        )
        try await store.saveFDroidIndex(index, for: repo.id, rawIndexV2Data: nil)
        let found = try await store.searchFDroidApps(query: "Async")
        #expect(found.map(\.packageName) == ["org.example.async"])
        let cats = try await store.listCategories(repoId: repo.id)
        #expect(cats == ["Internet"])
    }
}
