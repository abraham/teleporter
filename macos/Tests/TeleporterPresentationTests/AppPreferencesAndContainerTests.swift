import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@Suite("AppPreferences & AppContainer")
struct AppPreferencesAndContainerTests {
    @Test("AppPreferences reads defaults and persists overrides via InMemoryPreferencesStore and UserDefaultsPreferencesStore")
    func preferencesPersistenceAndDefaults() throws {
        let memStore = InMemoryPreferencesStore()
        let prefs = AppPreferences(store: memStore)

        #expect(prefs.adbOverridePath == "")
        #expect(prefs.companionRepoSlug == AppPreferences.defaultCompanionRepoSlug)

        prefs.adbOverridePath = "/custom/bin/adb"
        prefs.companionRepoSlug = "acme/companion"
        #expect(prefs.adbOverridePath == "/custom/bin/adb")
        #expect(prefs.companionRepoSlug == "acme/companion")

        // UserDefaultsPreferencesStore with isolated suite
        let suiteName = "studio.teleporter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let udStore = UserDefaultsPreferencesStore(defaults: defaults)
        #expect(udStore.string(forKey: "k") == nil)
        udStore.set("val", forKey: "k")
        #expect(udStore.string(forKey: "k") == "val")
        udStore.set(nil, forKey: "k")
        #expect(udStore.string(forKey: "k") == nil)
    }

    @Test("AppContainer builds live and injected service graphs cleanly")
    func containerFactories() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-container-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try PresentationTestFixtures.makeContainer(tempDir: tempDir)
        _ = container.makeInstallPipeline(overrideADBPath: nil)
        _ = container.makeInstallCoordinator(overrideADBPath: nil)
        _ = container.makeBatchUpdateQueue(overrideADBPath: nil)
        _ = container.makeCompanionInstallerService(repoSlug: "abraham/teleporter", overrideADBPath: nil)
        #expect(container.databaseFallbackWarning == nil)

        // Verify live factory opens cleanly under an isolated test bundle identifier and cleans up.
        let testBundleID = "studio.teleporter.tests.live.\(UUID().uuidString)"
        let live = AppContainer.live(bundleIdentifier: testBundleID)
        #expect(live.databaseFallbackWarning == nil)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(testBundleID, isDirectory: true)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent(testBundleID, isDirectory: true)
        try? FileManager.default.removeItem(at: appSupport)
        try? FileManager.default.removeItem(at: caches)
    }
}
