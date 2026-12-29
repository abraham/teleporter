import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("FDroidCatalogStore")
struct FDroidCatalogStoreTests {
    @Test("FDroidCatalogStore loads catalog, performs debounced search, filters by category/repo, selects compatible version, and mutates repos")
    func catalogSearchFilterAndRepoMutations() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-fdroidstore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fp = String(repeating: "A", count: 64)
        let repo1 = FDroidRepoConfig(id: "r1", name: "Primary", url: "https://primary.example/repo", fingerprintSha256: fp, enabled: true, priority: 0)
        let repo2 = FDroidRepoConfig(id: "r2", name: "Secondary", url: "https://secondary.example/repo", fingerprintSha256: fp, enabled: true, priority: 1)

        let container = try PresentationTestFixtures.makeContainer(tempDir: tempDir)
        try await container.store.upsertFDroidRepo(repo1)
        try await container.store.upsertFDroidRepo(repo2)

        let vArm64 = FDroidPackageVersion(
            packageName: "org.example.calc", versionCode: 2, versionName: "2.0",
            apkPath: "/calc-arm64.apk", sha256: String(repeating: "1", count: 64), size: 1000,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [fp], nativeCode: ["arm64-v8a"], added: nil, whatsNew: nil
        )
        let vArm32 = FDroidPackageVersion(
            packageName: "org.example.calc", versionCode: 3, versionName: "3.0-32bit",
            apkPath: "/calc-v7a.apk", sha256: String(repeating: "2", count: 64), size: 1000,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [fp], nativeCode: ["armeabi-v7a"], added: nil, whatsNew: nil
        )
        let index1 = FDroidRepositoryIndex(
            format: .v2,
            name: "Primary",
            description: "",
            address: repo1.url,
            timestamp: 1000,
            apps: [
                "org.example.calc": FDroidApp(
                    packageName: "org.example.calc",
                    name: "Open Calculator",
                    summary: "Simple calculator",
                    description: "Open source math",
                    categories: ["Science"],
                    iconPath: "icons/calc.png",
                    screenshots: ["screens/1.png"],
                    versions: [vArm32, vArm64]
                ),
            ]
        )
        let index2 = FDroidRepositoryIndex(
            format: .v2,
            name: "Secondary",
            description: "",
            address: repo2.url,
            timestamp: 1000,
            apps: [
                "org.example.notes": FDroidApp(
                    packageName: "org.example.notes",
                    name: "Quill Notes",
                    summary: "Markdown notes",
                    description: "Take notes offline",
                    categories: ["Writing"],
                    versions: []
                ),
            ]
        )
        try await container.store.saveFDroidIndex(index1, for: "r1", rawIndexV2Data: nil)
        try await container.store.saveFDroidIndex(index2, for: "r2", rawIndexV2Data: nil)

        let alerts = InstallAlertsStore()
        let store = FDroidCatalogStore(container: container, alerts: alerts, searchDebounceInterval: .milliseconds(10))
        store.deviceContextProvider = {
            let props = AndroidDeviceProperties(
                manufacturer: "Google", model: "Pixel", device: "kodiak",
                androidRelease: "17", sdkInt: 37,
                supportedABIs: ["arm64-v8a"], supported32BitABIs: []
            )
            return (props, [:])
        }

        var mutations = 0
        store.onReposMutated = {
            mutations += 1
            await store.reload()
        }

        await store.reload()
        #expect(store.repos.count == 2)
        #expect(store.catalogApps.count == 2)
        #expect(store.categories == ["Science", "Writing"])

        // Selecting an app loads its versions asynchronously and prefers arm64-v8a over 32-bit even with higher versionCode.
        store.selectedAppId = "r1::org.example.calc"
        await PresentationTestFixtures.waitUntil { store.selectedAppVersions.count == 2 }
        #expect(store.selectedApp?.name == "Open Calculator")
        #expect(store.selectedAppVersions.count == 2)
        #expect(store.selectedAppVersionOptions.count == 2)
        #expect(store.selectedAppVersionOptions.first(where: { $0.id == vArm64.sha256 })?.isCompatible == true)
        #expect(store.selectedAppVersionOptions.first(where: { $0.id == vArm32.sha256 })?.isCompatible == false)
        #expect(store.selectedVersionSha256 == vArm64.sha256)

        // Icon & screenshot URL helpers
        let calcApp = try #require(store.selectedApp)
        #expect(store.iconURL(for: calcApp)?.absoluteString == "https://primary.example/repo/icons/calc.png")
        #expect(store.screenshotURLs(for: calcApp).map(\.absoluteString) == ["https://primary.example/repo/screens/1.png"])

        // Debounced search query
        store.searchQuery = "Quill"
        await PresentationTestFixtures.waitUntil { store.catalogApps.map(\.packageName) == ["org.example.notes"] }
        #expect(store.catalogApps.map(\.packageName) == ["org.example.notes"])

        // Clearing search & filtering by repo reloads categories
        store.searchQuery = ""
        await PresentationTestFixtures.waitUntil { store.catalogApps.count == 2 }
        store.selectedRepoId = "r1"
        await PresentationTestFixtures.waitUntil { store.categories == ["Science"] && store.catalogApps.map(\.packageName) == ["org.example.calc"] }
        #expect(store.categories == ["Science"])
        #expect(store.catalogApps.map(\.packageName) == ["org.example.calc"])

        // openApp clears filters and selects the target app
        let notesApp = StoredFDroidApp(repoId: "r2", packageName: "org.example.notes", name: "Quill Notes", summary: "", description: "")
        await store.openApp(notesApp)
        #expect(store.selectedRepoId == nil)
        #expect(store.selectedCategory == nil)
        #expect(store.selectedAppId == "r2::org.example.notes")

        // Repo add / toggle / delete mutations
        try await store.addRepo(name: "Custom", url: "https://custom.example/repo", fingerprint: fp)
        await PresentationTestFixtures.waitUntil { store.repos.count == 3 }
        #expect(store.repos.count == 3)
        let customId = try #require(store.repos.first(where: { $0.config.name == "Custom" })?.id)

        store.toggleRepo(id: customId, enabled: false)
        await PresentationTestFixtures.waitUntil { store.repos.first(where: { $0.id == customId })?.config.enabled == false }
        #expect(store.repos.first(where: { $0.id == customId })?.config.enabled == false)

        store.selectedRepoId = customId
        store.deleteRepo(id: customId)
        await PresentationTestFixtures.waitUntil { store.repos.count == 2 && mutations == 3 }
        #expect(store.selectedRepoId == nil)
        #expect(store.repos.count == 2)
        #expect(mutations == 3)

        store.shutdown()
    }

    @Test("FDroidCatalogStore.syncRepos reports updated, up-to-date, and sync error banners")
    func syncReposStatusAndErrorHandling() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-fdroidsync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fdroidFixtureDir = PresentationTestFixtures.fixturesDir.appendingPathComponent("fdroid")
        let entryJar = try Data(contentsOf: fdroidFixtureDir.appendingPathComponent("entry.jar"))
        let indexV2 = try Data(contentsOf: fdroidFixtureDir.appendingPathComponent("index-v2.json"))
        let fpText = try JARVerifier.verifyAndExtractUnpinned(jarData: entryJar, entryName: "entry.json").signerFingerprintSha256

        let transport = MockPresentationHTTPTransport(responses: [
            URL(string: "https://fixtures.teleporter.studio/repo/entry.jar")!: HTTPResponse(statusCode: 200, body: entryJar),
            URL(string: "https://fixtures.teleporter.studio/repo/index-v2.json")!: HTTPResponse(statusCode: 200, body: indexV2),
        ])
        let container = try PresentationTestFixtures.makeContainer(tempDir: tempDir, fdroidTransport: transport)
        try await container.store.upsertFDroidRepo(
            FDroidRepoConfig(id: "fix", name: "Fixture", url: "https://fixtures.teleporter.studio/repo", fingerprintSha256: fpText)
        )

        let alerts = InstallAlertsStore()
        let store = FDroidCatalogStore(container: container, alerts: alerts)

        await store.syncRepos()
        #expect(alerts.statusMessage == "Synced 1 F-Droid repository index(es).")
        #expect(!store.catalogApps.isEmpty)

        await store.syncRepos()
        #expect(alerts.statusMessage == "F-Droid repositories are up to date.")

        // Missing repo produces error banner
        try await container.store.upsertFDroidRepo(
            FDroidRepoConfig(id: "broken", name: "Broken", url: "https://broken.example/repo", fingerprintSha256: fpText)
        )
        await store.syncRepos()
        #expect(alerts.errorMessage?.contains("F-Droid sync failed") == true)
        #expect(alerts.statusMessage == nil)
    }
}
