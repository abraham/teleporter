import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("UpdatesStore & AppState Coordinator")
struct UpdatesStoreAndAppStateTests {
    @Test("UpdatesStore manages ignored packages, recomputes diff report, and runs batch updates")
    func updatesStoreLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-updatesstore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (v2Data, v2Info) = try PresentationTestFixtures.loadAPK("sample-app-v2.apk")
        let signerA = try #require(v2Info.primarySignerSha256)
        let apkURL = URL(string: "https://fixtures.teleporter.studio/repo/v2.apk")!

        let adbExec = MockPresentationADBExecutor { _ in
            ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
        }
        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            apkDownloader: MockPresentationAPKDownloader(files: [apkURL: v2Data]),
            adbExecutor: adbExec
        )
        let repo = FDroidRepoConfig(id: "fd", name: "F-Droid", url: "https://fixtures.teleporter.studio/repo", fingerprintSha256: signerA)
        try await container.store.upsertFDroidRepo(repo)
        let v2 = FDroidPackageVersion(
            packageName: "studio.teleporter.fixtureapp", versionCode: 2, versionName: "1.1.0",
            apkPath: "/v2.apk", sha256: v2Info.fileSha256, size: v2Info.fileSize,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerA], nativeCode: [], added: nil, whatsNew: "Bug fixes"
        )
        try await container.store.saveFDroidIndex(
            FDroidRepositoryIndex(
                format: .v2,
                name: "F-Droid",
                description: "",
                address: repo.url,
                timestamp: 2000,
                apps: [
                    "studio.teleporter.fixtureapp": FDroidApp(
                        packageName: "studio.teleporter.fixtureapp",
                        name: "Fixture App",
                        summary: "",
                        description: "",
                        versions: [v2]
                    ),
                ]
            ),
            for: "fd",
            rawIndexV2Data: nil
        )

        let alerts = InstallAlertsStore()
        let updatesStore = UpdatesStore(container: container, alerts: alerts)
        let installed = [
            "studio.teleporter.fixtureapp": InstalledPackageInfo(
                packageName: "studio.teleporter.fixtureapp",
                versionCode: 1,
                versionName: "1.0.0",
                signerSha256s: [signerA]
            ),
        ]

        // 1. Recompute report finds eligible update & selectedUpdate resolves it
        await updatesStore.recomputeReport(installedPackages: installed, deviceProperties: nil)
        #expect(updatesStore.report.eligibleUpdates.count == 1)
        let available = try #require(updatesStore.report.eligibleUpdates.first)
        updatesStore.selectedUpdateId = available.id
        #expect(updatesStore.selectedUpdate == available)

        // 2. Ignoring removes it from eligible updates, resuming restores it
        await updatesStore.ignoreUpdates(for: "studio.teleporter.fixtureapp").value
        await updatesStore.reloadIgnoredPackages()
        #expect(updatesStore.ignoredPackages.contains("studio.teleporter.fixtureapp"))
        await updatesStore.recomputeReport(installedPackages: installed, deviceProperties: nil)
        #expect(updatesStore.report.eligibleUpdates.isEmpty)

        await updatesStore.setIgnored(false, for: "studio.teleporter.fixtureapp").value
        await updatesStore.recomputeReport(installedPackages: installed, deviceProperties: nil)
        #expect(updatesStore.report.eligibleUpdates.count == 1)

        // 3. Running batch updates without device opens USB onboarding
        await updatesStore.runBatchUpdates(
            [available],
            device: nil,
            deviceProperties: nil,
            installedPackages: installed,
            overrideADBPath: nil
        )
        #expect(alerts.showingUSBOnboarding)
        alerts.showingUSBOnboarding = false

        // 4. Running batch updates with ready device succeeds
        var completionCalled = false
        await updatesStore.runBatchUpdates(
            [available],
            device: ADBDevice(serial: "PIX01", state: .device),
            deviceProperties: nil,
            installedPackages: installed,
            overrideADBPath: nil,
            onCompleted: { completionCalled = true }
        )
        #expect(completionCalled)
        #expect(alerts.statusMessage == "Updated 1 app(s) successfully.")
        #expect(updatesStore.batchProgress?.succeededCount == 1)

        updatesStore.cancelBatchUpdate()
        #expect(updatesStore.batchProgress?.isCancelling == true)
        updatesStore.shutdown()
    }

    @Test("AppState wires composition root, installs F-Droid & Git APKs with TOFU, uninstalls/reinstalls, and manages Keychain tokens")
    func appStateCoordinationFlows() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-appstate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (v1Data, v1Info) = try PresentationTestFixtures.loadAPK("sample-app-v1.apk")
        let (v3Data, v3Info) = try PresentationTestFixtures.loadAPK("sample-app-v3-wrong-signer.apk")
        let signerA = try #require(v1Info.primarySignerSha256)
        let signerB = try #require(v3Info.primarySignerSha256)

        let fdroidURL = URL(string: "https://f-droid.org/repo/sample-v1.apk")!
        let gitURL = URL(string: "https://github.com/o/r/releases/download/v1.0.0/sample-v1.apk")!
        let wrongSignerURL = URL(string: "https://f-droid.org/repo/sample-v3.apk")!

        let tokenStore = MockTokenStore()
        let adbExec = MockPresentationADBExecutor { args in
            if args.suffix(2) == ["shell", "getprop"] {
                return ADBProcessResult(exitCode: 0, stdout: "[ro.build.version.sdk]: [37]\n[ro.product.cpu.abilist]: [arm64-v8a]\n")
            }
            if args.contains("ping") {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "Could not find provider")
            }
            if args.suffix(4) == ["list", "packages", "-3", "-i"] {
                return ADBProcessResult(exitCode: 0, stdout: "")
            }
            return ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
        }

        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            tokenStore: tokenStore,
            apkDownloader: MockPresentationAPKDownloader(files: [
                fdroidURL: v1Data,
                gitURL: v1Data,
                wrongSignerURL: v3Data,
            ]),
            adbExecutor: adbExec,
            databaseFallbackWarning: "In-memory warning"
        )

        let state = AppState(
            container: container,
            autoLoad: false,
            adbDebounceInterval: .milliseconds(5),
            autoSyncDebounceInterval: .milliseconds(5),
            searchDebounceInterval: .milliseconds(5)
        )
        await state.reloadAllFromStore()

        // Default official F-Droid repo seeded & fallback warning surfaced
        #expect(state.fdroid.repos.contains(where: { $0.id == AppState.officialFDroidRepo.id }))
        #expect(state.alerts.errorMessage == "In-memory warning")
        state.alerts.dismissBanner()

        // Keychain token save / delete / error handling
        #expect(!state.hasGitHubToken)
        #expect(await state.saveGitHubToken("  ghp_secret123  "))
        #expect(state.hasGitHubToken)
        #expect(await state.saveGitHubToken("   "))
        #expect(!state.hasGitHubToken)

        tokenStore.setShouldThrowOnSave(true)
        #expect(await !state.saveGitHubToken("ghp_fail"))
        #expect(state.alerts.errorMessage?.contains("Keychain error") == true)
        tokenStore.setShouldThrowOnSave(false)

        // Attach ready device
        state.device.connectedDevices = [ADBDevice(serial: "PIX99", state: .device, model: "Pixel")]
        state.device.selectedDeviceSerial = "PIX99"

        // 1. Install F-Droid app (happy path)
        let fdApp = StoredFDroidApp(repoId: AppState.officialFDroidRepo.id, packageName: "studio.teleporter.fixtureapp", name: "Fixture App", summary: "", description: "")
        let fdVer = FDroidPackageVersion(
            packageName: "studio.teleporter.fixtureapp", versionCode: 1, versionName: "1.0.0",
            apkPath: "/sample-v1.apk", sha256: v1Info.fileSha256, size: v1Info.fileSize,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerA], nativeCode: [], added: nil, whatsNew: nil
        )
        await state.installFDroidApp(app: fdApp, version: fdVer)
        #expect(state.alerts.statusMessage?.contains("Installed Fixture App") == true)

        // 2. Installed signer mismatch surfaces Uninstall & Reinstall diagnostic, then performUninstallAndReinstall recovers!
        state.device.installedPackages = [
            "studio.teleporter.fixtureapp": InstalledPackageInfo(
                packageName: "studio.teleporter.fixtureapp",
                versionCode: 1,
                versionName: "1.0.0",
                signerSha256s: [signerA]
            ),
        ]
        let fdVerWrong = FDroidPackageVersion(
            packageName: "studio.teleporter.fixtureapp", versionCode: 3, versionName: "2.0.0",
            apkPath: "/sample-v3.apk", sha256: v3Info.fileSha256, size: v3Info.fileSize,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerB], nativeCode: [], added: nil, whatsNew: nil
        )
        await state.installFDroidApp(app: fdApp, version: fdVerWrong)
        #expect(state.alerts.activeDiagnostic?.recoveryAction == .uninstallAndReinstall(packageName: "studio.teleporter.fixtureapp"))

        await state.performUninstallAndReinstall(packageName: "studio.teleporter.fixtureapp")
        #expect(state.alerts.errorMessage == nil)
        #expect(adbExec.commands.contains(["-s", "PIX99", "uninstall", "studio.teleporter.fixtureapp"]))

        // 3. Install Git release app with TOFU confirmation approved
        let gitCfg = GitReleaseAppConfig(
            id: "gh-test", provider: .github, displayName: "Git Fixture",
            repoUrl: "https://github.com/o/r", owner: "o", repo: "r"
        )
        try await container.store.upsertGitReleaseApp(gitCfg)
        await state.reloadAllFromStore()
        let storedGit = try #require(state.gitRepos.apps.first(where: { $0.id == "gh-test" }))
        let rel = GitRelease(id: "1", tagName: "v1.0.0", name: "v1.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let asset = GitReleaseAsset(id: "a1", name: "sample-v1.apk", size: v1Info.fileSize, downloadURL: gitURL, sha256Digest: v1Info.fileSha256)

        let installTask = Task {
            await state.installGitReleaseApp(app: storedGit, release: rel, asset: asset)
        }
        // Wait for TOFU prompt to appear, then approve it
        for _ in 0..<20 where state.alerts.pendingTOFURequest == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.alerts.pendingTOFURequest?.packageName == "studio.teleporter.fixtureapp")
        state.alerts.pendingTOFURequest?.resolve(true)
        await installTask.value
        #expect(state.alerts.statusMessage?.contains("Installed Git Fixture") == true)
        #expect(state.gitRepos.apps.first(where: { $0.id == "gh-test" })?.config.pinnedPackageName == "studio.teleporter.fixtureapp")

        // 4. Cross-tab navigation & attribution helpers
        let installedPkg = InstalledPackageInfo(packageName: "studio.teleporter.fixtureapp", versionCode: 1, versionName: "1.0.0", signerSha256s: [signerA])
        #expect(state.resolvedSource(for: installedPkg).isManaged)
        #expect(state.displayName(forPackage: "studio.teleporter.fixtureapp") == "Git Fixture")

        state.openInGitRepos(storedGit)
        #expect(state.selectedSection == .gitRepos)
        #expect(state.gitRepos.selectedAppId == "gh-test")

        state.openInFDroidCatalog(fdApp)
        #expect(state.selectedSection == .fdroidCatalog)

        // 5. Git TOFU rejection clears status cleanly without error diagnostic
        let unpinnedCfg = GitReleaseAppConfig(
            id: "gh-reject", provider: .github, displayName: "Reject Me",
            repoUrl: "https://github.com/o/reject", owner: "o", repo: "reject"
        )
        try await container.store.upsertGitReleaseApp(unpinnedCfg)
        await state.reloadAllFromStore()
        let storedReject = try #require(state.gitRepos.apps.first(where: { $0.id == "gh-reject" }))
        let rejectTask = Task {
            await state.installGitReleaseApp(app: storedReject, release: rel, asset: asset)
        }
        for _ in 0..<20 where state.alerts.pendingTOFURequest == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        state.alerts.pendingTOFURequest?.resolve(false)
        await rejectTask.value
        #expect(state.alerts.statusMessage == nil)
        #expect(state.alerts.activeDiagnostic == nil)

        // 6. Missing F-Droid repo metadata surfaces clear error
        let orphanApp = StoredFDroidApp(repoId: "missing-repo", packageName: "com.orphan", name: "Orphan", summary: "", description: "")
        await state.installFDroidApp(app: orphanApp, version: fdVer)
        #expect(state.alerts.errorMessage?.contains("Repository metadata not found") == true)

        // 7. Batch updates via AppState (updateAllEligible + retryFailedBatchUpdates + refreshAllSourcesAndDevice)
        await state.refreshAllSourcesAndDevice()
        await state.updateAllEligible()
        await state.retryFailedBatchUpdates()

        // 8. Disconnected guards open USB onboarding / report error
        state.device.connectedDevices = []
        state.device.selectedDeviceSerial = nil
        state.alerts.showingUSBOnboarding = false
        await state.installFDroidApp(app: fdApp, version: fdVer)
        #expect(state.alerts.showingUSBOnboarding)
        state.alerts.showingUSBOnboarding = false
        await state.installGitReleaseApp(app: storedGit, release: rel, asset: asset)
        #expect(state.alerts.showingUSBOnboarding)
        await state.uninstallPackage("studio.teleporter.fixtureapp", deviceSerial: "PIX99")
        #expect(state.alerts.errorMessage?.contains("Nothing was uninstalled") == true)

        state.shutdown()
    }

    /// Connects `serial` as the only device, as when one phone is unplugged and another plugged in.
    private func plugIn(_ serial: String?, to state: AppState) {
        state.device.connectedDevices = serial.map { [ADBDevice(serial: $0, state: .device, model: "Pixel_9")] } ?? []
        state.device.selectedDeviceSerial = serial
    }

    private func makeSwapState(executor: MockPresentationADBExecutor) throws -> AppState {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-swap-\(UUID().uuidString)")
        return AppState(
            container: try PresentationTestFixtures.makeContainer(tempDir: tempDir, adbExecutor: executor),
            autoLoad: false
        )
    }

    @Test("Swapping phones withdraws uninstall prompts, so they cannot remove an app from the other phone")
    func uninstallStaysWithItsDevice() async throws {
        let adbExec = MockPresentationADBExecutor()
        let state = try makeSwapState(executor: adbExec)
        plugIn("PHONE_A", to: state)
        state.requestUninstall("org.example.app")
        let confirmed = try #require(state.alerts.pendingUninstall)
        #expect(confirmed.deviceSerial == "PHONE_A")
        let mismatch = APKInstallError.installedSignerMismatch(packageName: "org.example.app", installed: ["A"], actual: "B")
        var reinstalled = false
        state.alerts.presentError(mismatch, packageName: "org.example.app", deviceSerial: "PHONE_A") { reinstalled = true }

        plugIn("PHONE_B", to: state)
        #expect(state.alerts.pendingUninstall == nil)
        #expect(state.alerts.activeDiagnostic == nil)
        await state.performUninstallAndReinstall(packageName: "org.example.app")

        // Even a confirmation that was already on its way must not reach the other phone.
        await state.uninstallPackage(confirmed.packageName, deviceSerial: confirmed.deviceSerial)
        #expect(!adbExec.commands.contains { $0.contains("uninstall") })
        #expect(!reinstalled)

        plugIn("PHONE_A", to: state)
        await state.uninstallPackage(confirmed.packageName, deviceSerial: confirmed.deviceSerial)
        #expect(adbExec.commands.contains(["-s", "PHONE_A", "uninstall", "org.example.app"]))
        state.shutdown()
    }

    @Test("Swapping phones forgets the first phone's apps and updates, and only it can retry its failed updates")
    func deviceDetailsStayWithTheirDevice() async throws {
        let adbExec = MockPresentationADBExecutor()
        let state = try makeSwapState(executor: adbExec)
        let installed = ["org.example.app": InstalledPackageInfo(packageName: "org.example.app", versionCode: 1, versionName: "1.0")]
        let release = GitRelease(id: "2", tagName: "v2.0", name: "v2.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let update = AvailableUpdate(
            packageName: "org.example.app", displayName: "App", installedVersionName: "1.0", installedVersionCode: 1,
            availableVersionLabel: "v2.0", availableVersionCode: nil, releaseNotes: nil,
            source: .gitRelease(
                app: GitReleaseAppConfig(id: "gh", provider: .github, displayName: "App", repoUrl: "https://github.com/o/r", owner: "o", repo: "r"),
                release: release,
                asset: GitReleaseAsset(id: "a", name: "a.apk", size: 1, downloadURL: URL(string: "https://example.com/missing.apk")!)
            )
        )
        plugIn("PHONE_A", to: state)
        await state.runBatchUpdates([update])
        await PresentationTestFixtures.waitUntil { state.updates.batchProgress?.failedCount == 1 }
        #expect(state.updates.batchProgress?.failedCount == 1)
        state.device.installedPackages = installed
        state.rebuildInstalledAppsCatalog()
        state.updates.report = UpdateDiffReport(eligibleUpdates: [update])

        // Unplugging alone keeps the failed batch for a retry, but it needs the phone back.
        plugIn(nil, to: state)
        #expect(state.device.installedPackages.isEmpty)
        #expect(state.installedApps.allItems.isEmpty)
        #expect(state.updates.report.eligibleUpdates.isEmpty)
        #expect(state.updates.batchProgress?.failedCount == 1)
        await state.retryFailedBatchUpdates()
        #expect(state.alerts.errorMessage?.contains("Reconnect the device") == true)

        plugIn("PHONE_A", to: state)
        #expect(state.updates.batchProgress?.failedCount == 1)
        plugIn("PHONE_B", to: state)
        #expect(state.updates.batchProgress == nil)
        state.shutdown()
    }
}
