import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("GitReposStore")
struct GitReposStoreTests {
    @Test("GitReposStore previews, commits, updates settings, refreshes (updated/304/error), and deletes repos")
    func gitReposFullLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-gitstore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rel1 = GitRelease(
            id: "1",
            tagName: "v1.0.0",
            name: "v1.0.0",
            body: "Initial release",
            isDraft: false,
            isPrerelease: false,
            publishedAt: "2026-12-01T00:00:00Z",
            htmlURL: URL(string: "https://github.com/octo/sample/releases/tag/v1.0.0"),
            assets: [
                GitReleaseAsset(
                    id: "a1",
                    name: "sample-arm64-v8a.apk",
                    size: 1024,
                    downloadURL: URL(string: "https://github.com/octo/sample/releases/download/v1.0.0/sample-arm64-v8a.apk")!
                ),
            ]
        )

        let modeBox = ModeBox()
        let provider = MockPresentationGitProvider { _, _, _, _, etag in
            switch modeBox.mode {
            case .returnRelease:
                return .releases([rel1], etag: "\"etag-1\"", rateLimit: nil)
            case .notModified:
                return .notModified(etag: etag, rateLimit: nil)
            case .fail:
                throw GitReleaseError.unauthorized
            }
        }

        let container = try PresentationTestFixtures.makeContainer(tempDir: tempDir, gitProvider: provider)
        let alerts = InstallAlertsStore()
        let store = GitReposStore(container: container, alerts: alerts)

        var mutationCount = 0
        var refreshCallbacks = 0
        store.onReposMutated = {
            mutationCount += 1
            await store.reload()
        }
        store.onReleasesRefreshed = {
            refreshCallbacks += 1
        }

        // 1. Preview & commit
        let preview = try await store.previewRepo(
            input: "octo/sample",
            includePrereleases: false,
            supportedABIs: ["arm64-v8a"],
            assetFilterRegex: nil
        )
        #expect(preview.latestRelease?.tagName == "v1.0.0")
        #expect(preview.recommendedAsset?.id == "a1")

        let cfg = try await store.commitRepo(
            from: preview,
            displayName: "Sample App",
            selectedAssetId: "a1",
            assetFilterRegex: ".*arm64.*",
            includePrereleases: false,
            expectedCertFingerprint: ""
        )
        await PresentationTestFixtures.waitUntil { store.apps.count == 1 }
        #expect(store.apps.count == 1)
        #expect(store.selectedApp?.id == cfg.id)
        #expect(store.selectedAssetIdByApp[cfg.id] == "a1")
        #expect(alerts.statusMessage == "Added Sample App (v1.0.0).")

        // 2. Update settings & exercise cached ABI/regex asset ranking
        let initialApp = try #require(store.selectedApp)
        #expect(store.displayedRelease(for: initialApp)?.id == "1")
        store.updateRankedAssets(for: initialApp, supportedABIs: ["arm64-v8a"], regexDraft: "")
        #expect(store.rankedAssets(for: cfg.id).ranked.map(\.asset.id) == ["a1"])
        #expect(store.selectedAsset(for: cfg.id)?.id == "a1")

        // Calling again with identical cache key is a no-op; invalid regex reports regexError
        store.updateRankedAssets(for: initialApp, supportedABIs: ["arm64-v8a"], regexDraft: "")
        store.updateRankedAssets(for: initialApp, supportedABIs: ["arm64-v8a"], regexDraft: "[unclosed")
        #expect(store.rankedAssets(for: cfg.id).regexError != nil)
        store.updateRankedAssets(for: initialApp, supportedABIs: ["arm64-v8a"], regexDraft: ".*arm64.*")
        #expect(store.rankedAssets(for: cfg.id).regexError == nil)

        store.updateSettings(id: cfg.id, assetFilterRegex: "   ", includePrereleases: true)
        await PresentationTestFixtures.waitUntil { store.selectedApp?.config.includePrereleases == true }
        #expect(store.selectedApp?.config.assetFilterRegex == nil)
        #expect(store.selectedApp?.config.includePrereleases == true)

        // 3. Refresh single repo -> 304
        modeBox.mode = .notModified
        await store.refreshRepo(id: cfg.id)
        #expect(alerts.statusMessage == "Sample App is unchanged (304).")
        #expect(refreshCallbacks == 1)

        // 4. Refresh all -> updated
        modeBox.mode = .returnRelease
        await store.refreshAll()
        #expect(alerts.statusMessage?.contains("Loaded 1 release(s) for Sample App") == true)
        #expect(refreshCallbacks == 2)

        // 5. Refresh all -> error reported in banner
        modeBox.mode = .fail
        await store.refreshAll()
        #expect(alerts.errorMessage?.contains("Failed to check Sample App") == true)

        // 6. Refresh single repo -> error reported
        await store.refreshRepo(id: cfg.id)
        #expect(alerts.errorMessage?.contains("Failed to check Sample App") == true)

        // 7. Unsupported host reports v1 notice
        let gitlab = GitReleaseAppConfig(
            id: "gl-unsupported",
            provider: .gitlab,
            displayName: "GitLab Repo",
            repoUrl: "https://gitlab.com/o/r",
            owner: "o",
            repo: "r"
        )
        try await container.store.upsertGitReleaseApp(gitlab)
        await store.reload()
        await store.refreshRepo(id: "gl-unsupported")
        #expect(alerts.statusMessage == "Only github.com repositories are supported in v1.")

        // 8. Delete repo clears selection
        store.deleteRepo(id: cfg.id)
        await PresentationTestFixtures.waitUntil { store.selectedAppId == nil && mutationCount == 3 }
        #expect(store.selectedAppId == nil)
        #expect(mutationCount == 3)
    }
}

private final class ModeBox: @unchecked Sendable {
    enum Mode { case returnRelease, notModified, fail }
    private let lock = NSLock()
    private var _mode: Mode = .returnRelease
    var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return _mode }
        set { lock.lock(); _mode = newValue; lock.unlock() }
    }
}
