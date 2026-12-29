import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("AddGitRepoViewModel")
struct AddGitRepoViewModelTests {
    @Test("AddGitRepoViewModel inspects multi-APK releases, caches regex/ABI rankings, suggests regex, and commits validated config")
    func inspectFilterSuggestAndSaveLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-addgitvm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let arm64Asset = GitReleaseAsset(
            id: "a-arm64",
            name: "myapp-v1.2.0-foss-arm64-v8a.apk",
            size: 2048,
            downloadURL: URL(string: "https://github.com/octo/myapp/releases/download/v1.2.0/myapp-v1.2.0-foss-arm64-v8a.apk")!,
            sha256Digest: String(repeating: "a", count: 64)
        )
        let universalAsset = GitReleaseAsset(
            id: "a-univ",
            name: "myapp-v1.2.0-universal.apk",
            size: 4096,
            downloadURL: URL(string: "https://github.com/octo/myapp/releases/download/v1.2.0/myapp-v1.2.0-universal.apk")!
        )
        let release = GitRelease(
            id: "rel-1",
            tagName: "v1.2.0",
            name: "v1.2.0",
            body: "Release notes",
            isDraft: false,
            isPrerelease: false,
            publishedAt: "2026-12-04T00:00:00Z",
            htmlURL: nil,
            assets: [arm64Asset, universalAsset]
        )

        let provider = MockPresentationGitProvider { owner, repo, _, _, _ in
            if owner == "octo" && repo == "myapp" {
                return .releases([release], etag: "\"e-1\"", rateLimit: nil)
            }
            throw GitReleaseError.repositoryNotFound(owner: owner, repo: repo)
        }

        let container = try PresentationTestFixtures.makeContainer(tempDir: tempDir, gitProvider: provider)
        let alerts = InstallAlertsStore()
        let gitRepos = GitReposStore(container: container, alerts: alerts)
        let vm = AddGitRepoViewModel(gitRepos: gitRepos, supportedABIs: ["arm64-v8a"])

        #expect(!vm.canInspect)
        #expect(!vm.canSave)
        #expect(await vm.save() == nil)

        // 1. Inspect valid multi-APK GitHub repo
        vm.repoInput = "octo/myapp"
        #expect(vm.canInspect)
        await vm.inspect()

        #expect(vm.preview?.latestRelease?.tagName == "v1.2.0")
        #expect(vm.displayName == "myapp")
        #expect(vm.selectedAsset?.id == "a-arm64")
        #expect(vm.rankedAssetsResult.ranked.count == 2)
        #expect(vm.rankedAssetsResult.regexError == nil)
        #expect(vm.suggestedRegex != nil)
        #expect(vm.canSave)

        // 2. Selecting universal asset updates suggestedRegex
        vm.selectedAssetId = "a-univ"
        #expect(vm.selectedAsset?.id == "a-univ")
        #expect(vm.suggestedRegex?.contains("universal") == true)

        // 3. Invalid regex records regexError and blocks save
        vm.assetFilterRegex = "[invalid("
        #expect(vm.rankedAssetsResult.regexError != nil)
        #expect(!vm.canSave)

        // 4. Valid regex filters down to matching candidate
        vm.assetFilterRegex = ".*arm64-v8a\\.apk$"
        #expect(vm.rankedAssetsResult.regexError == nil)
        #expect(vm.rankedAssetsResult.ranked.map(\.asset.id) == ["a-arm64"])
        #expect(vm.canSave)

        // 5. Changing device ABIs recomputes rankings
        vm.assetFilterRegex = ""
        vm.updateSupportedABIs(["x86_64"])
        #expect(vm.rankedAssetsResult.ranked.map(\.asset.id) == ["a-univ"])
        vm.updateSupportedABIs(["arm64-v8a"])
        #expect(vm.rankedAssetsResult.ranked.count == 2)

        // 6. Invalid expected fingerprint fails save with user-friendly message
        vm.expectedFingerprint = "not-a-valid-sha256"
        #expect(await vm.save() == nil)
        #expect(vm.errorText?.contains("64-character SHA-256") == true)

        // 7. Valid save commits config into GitReposStore
        vm.expectedFingerprint = ""
        vm.displayName = "My App"
        let saved = await vm.save()
        #expect(saved?.displayName == "My App")
        #expect(saved?.owner == "octo")
        #expect(saved?.repo == "myapp")

        // 8. Unsupported host clears preview and reports GitRepoOnboardingError
        vm.repoInput = "https://gitlab.com/octo/myapp"
        await vm.inspect()
        #expect(vm.preview == nil)
        #expect(vm.rankedAssetsResult.ranked.isEmpty)
        #expect(vm.errorText?.contains("github.com") == true)

        // 9. Non-onboarding error (404) clears preview and reports error
        vm.repoInput = "octo/missing"
        await vm.inspect()
        #expect(vm.preview == nil)
        #expect(vm.errorText != nil)
    }
}
