import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@Suite("AsyncLoadState & Store Async Transitions")
struct AsyncLoadStateTests {
    @Test("AsyncLoadState transitions cleanly across initial, loading, success, error, and reset while preserving previous values")
    func asyncLoadStateMachine() {
        var state = AsyncLoadState<[String]>.initial
        #expect(state.isInitial)
        #expect(!state.isLoading)
        #expect(!state.isSuccess)
        #expect(!state.isError)
        #expect(state.value == nil)
        #expect(state.errorMessage == nil)

        // Initial -> loading (no previous value)
        state.beginLoading()
        #expect(state.isLoading)
        #expect(!state.isInitial)
        #expect(state.value == nil)
        #expect(state == .loading(previous: nil))

        // Loading -> error (no previous value)
        state.fail("Network timeout")
        #expect(state.isError)
        #expect(state.errorMessage == "Network timeout")
        #expect(state.value == nil)

        // Error -> loading -> success
        state.beginLoading()
        #expect(state == .loading(previous: nil))
        state.succeed(["a", "b"])
        #expect(state.isSuccess)
        #expect(state.value == ["a", "b"])
        #expect(state.errorMessage == nil)

        // Refreshing preserves last good value across loading and error
        state.beginLoading()
        #expect(state == .loading(previous: ["a", "b"]))
        #expect(state.value == ["a", "b"])

        state.fail("503 Service Unavailable")
        #expect(state == .error("503 Service Unavailable", previous: ["a", "b"]))
        #expect(state.value == ["a", "b"])
        #expect(state.errorMessage == "503 Service Unavailable")

        // Reset returns cleanly to initial
        state.reset()
        #expect(state == .initial)
        #expect(state.value == nil)
    }

    @MainActor
    @Test("Stores expose explicit initial, loading, success, and error states across F-Droid, Git, Device, and Updates")
    func storeAsyncStateTransitions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-async-states-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let failingADB = MockPresentationADBExecutor { _ in
            ADBProcessResult(exitCode: 1, stdout: "", stderr: "device offline")
        }
        let failingGitProvider = MockPresentationGitProvider { _, _, _, _, _ in
            throw GitReleaseError.rateLimited(resetAt: nil, message: "rate limited")
        }
        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            gitProvider: failingGitProvider,
            adbExecutor: failingADB
        )
        let alerts = InstallAlertsStore()

        // 1. FDroidCatalogStore starts in .initial, transitions to .success on reload, and .error on failed sync
        let fdroidStore = FDroidCatalogStore(container: container, alerts: alerts)
        #expect(fdroidStore.reposState.isInitial)
        #expect(fdroidStore.catalogState.isInitial)
        #expect(fdroidStore.versionsState.isInitial)

        try await container.store.upsertFDroidRepo(
            FDroidRepoConfig(id: "bad", name: "Bad", url: "https://broken.example/repo", fingerprintSha256: String(repeating: "A", count: 64))
        )
        await fdroidStore.reload()
        #expect(fdroidStore.reposState.isSuccess)
        #expect(fdroidStore.catalogState.isSuccess)
        #expect(fdroidStore.versionsState.isInitial)

        await fdroidStore.syncRepos()
        #expect(fdroidStore.catalogState.isError)
        #expect(fdroidStore.catalogState.errorMessage?.contains("F-Droid sync failed") == true)

        // 2. GitReposStore starts in .initial, transitions to .success on reload, and tracks per-repo release error/initial states
        let gitStore = GitReposStore(container: container, alerts: alerts)
        #expect(gitStore.reposState.isInitial)

        let cfg = GitReleaseAppConfig(id: "gh-1", provider: .github, displayName: "One", repoUrl: "https://github.com/o/one", owner: "o", repo: "one")
        try await container.store.upsertGitReleaseApp(cfg)
        await gitStore.reload()
        #expect(gitStore.reposState.isSuccess)

        let storedApp = try #require(gitStore.apps.first)
        #expect(gitStore.releaseState(for: storedApp).isInitial)

        await gitStore.refreshRepo(id: "gh-1")
        #expect(gitStore.releaseState(for: storedApp).isError)

        // 3. AddGitRepoViewModel starts in .initial and transitions to .error on failed inspect
        let addVM = AddGitRepoViewModel(gitRepos: gitStore, supportedABIs: ["arm64-v8a"])
        #expect(addVM.previewState.isInitial)
        addVM.repoInput = "o/one"
        await addVM.inspect()
        #expect(addVM.previewState.isError)

        // 4. DeviceStore starts in .initial, fails cleanly on ADB error, and resets when disconnected
        let deviceStore = DeviceStore(container: container, alerts: alerts)
        #expect(deviceStore.deviceInspectionState.isInitial)
        #expect(deviceStore.companionAvailabilityState.isInitial)
        #expect(deviceStore.companionSyncState.isInitial)

        deviceStore.connectedDevices = [ADBDevice(serial: "PIX1", state: .device)]
        deviceStore.selectedDeviceSerial = "PIX1"
        await deviceStore.refreshSelectedDeviceDetails()
        #expect(deviceStore.deviceInspectionState.isError)

        await deviceStore.refreshCompanionAvailability(for: try #require(deviceStore.activeSession))
        #expect(deviceStore.companionAvailabilityState.isError)

        deviceStore.connectedDevices = []
        deviceStore.selectedDeviceSerial = nil
        await deviceStore.refreshSelectedDeviceDetails()
        #expect(deviceStore.deviceInspectionState.isInitial)
        #expect(deviceStore.companionAvailabilityState.isInitial)

        // 5. UpdatesStore starts in .initial, succeeds on reloadIgnoredPackages & ready-device recompute, resets when disconnected
        let updatesStore = UpdatesStore(container: container, alerts: alerts)
        #expect(updatesStore.reportState.isInitial)
        #expect(updatesStore.ignoredPackagesState.isInitial)

        await updatesStore.reloadIgnoredPackages()
        #expect(updatesStore.ignoredPackagesState.isSuccess)

        let readyProps = AndroidDeviceProperties(
            manufacturer: "Google", model: "Pixel", device: "kodiak",
            androidRelease: "17", sdkInt: 37,
            supportedABIs: ["arm64-v8a"], supported32BitABIs: []
        )
        let session = DeviceSession(device: ADBDevice(serial: "PIX1", state: .device))
        updatesStore.activeSessionProvider = { session }
        session.deviceProperties = readyProps
        await updatesStore.recomputeReport(for: session)
        #expect(updatesStore.reportState.isSuccess)

        session.deviceProperties = nil
        await updatesStore.recomputeReport(for: session)
        #expect(updatesStore.reportState.isInitial)
    }
}
