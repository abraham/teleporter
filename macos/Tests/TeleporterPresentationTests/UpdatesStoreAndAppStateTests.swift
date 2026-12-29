import Foundation
import Synchronization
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

        let session = DeviceSession(device: ADBDevice(serial: "PIX01", state: .device, model: "Pixel_9"))
        session.installedPackages = installed
        updatesStore.activeSessionProvider = { session }

        // 1. Recompute report finds eligible update & selectedUpdate resolves it
        await updatesStore.recomputeReport(for: session)
        #expect(updatesStore.report.eligibleUpdates.count == 1)
        let available = try #require(updatesStore.report.eligibleUpdates.first)
        updatesStore.selectedUpdateId = available.id
        #expect(updatesStore.selectedUpdate == available)

        // 2. Ignoring removes it from eligible updates, resuming restores it
        await updatesStore.ignoreUpdates(for: "studio.teleporter.fixtureapp").value
        await updatesStore.reloadIgnoredPackages()
        #expect(updatesStore.ignoredPackages.contains("studio.teleporter.fixtureapp"))
        await updatesStore.recomputeReport(for: session)
        #expect(updatesStore.report.eligibleUpdates.isEmpty)

        await updatesStore.setIgnored(false, for: "studio.teleporter.fixtureapp").value
        await updatesStore.recomputeReport(for: session)
        #expect(updatesStore.report.eligibleUpdates.count == 1)

        // 3. Running batch updates without device opens USB onboarding
        await updatesStore.runBatchUpdates(
            [available],
            on: nil,
            overrideADBPath: nil
        )
        #expect(alerts.showingUSBOnboarding)
        alerts.showingUSBOnboarding = false

        // 4. Running batch updates with ready device succeeds
        var completionCalled = false
        await updatesStore.runBatchUpdates(
            [available],
            on: session,
            overrideADBPath: nil,
            onCompleted: { completionCalled = true }
        )
        #expect(completionCalled)
        #expect(alerts.statusMessage == "Updated 1 app(s) on Pixel 9.")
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
        state.device.activeSession?.installedPackages = [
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
        state.alerts.presentError(mismatch, packageName: "org.example.app", on: try #require(state.device.activeSession)) { reinstalled = true }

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

    private func makeUpdate(_ packageName: String) -> AvailableUpdate {
        AvailableUpdate(
            packageName: packageName, displayName: packageName, installedVersionName: "1.0", installedVersionCode: 1,
            availableVersionLabel: "v2.0", availableVersionCode: nil, releaseNotes: nil,
            source: .gitRelease(
                app: GitReleaseAppConfig(id: packageName, provider: .github, displayName: packageName, repoUrl: "https://github.com/o/r", owner: "o", repo: "r"),
                release: GitRelease(id: "2", tagName: "v2.0", name: "v2.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: []),
                asset: GitReleaseAsset(id: "a", name: "a.apk", size: 1, downloadURL: URL(string: "https://example.com/missing.apk")!)
            )
        )
    }

    @Test("Each phone keeps its own apps, updates, and failed batch while another one is used")
    func sessionsStayWithTheirDevice() async throws {
        let state = try makeSwapState(executor: MockPresentationADBExecutor())
        let update = makeUpdate("org.example.app")
        plugIn("PHONE_A", to: state)
        await state.runBatchUpdates([update])
        await PresentationTestFixtures.waitUntil { state.updates.batchProgress?.failedCount == 1 }
        let sessionA = try #require(state.device.activeSession)
        sessionA.installedPackages = ["org.example.app": InstalledPackageInfo(packageName: "org.example.app", versionCode: 1, versionName: "1.0")]
        sessionA.report = UpdateDiffReport(eligibleUpdates: [update])
        state.rebuildInstalledAppsCatalog()
        #expect(state.updates.report.eligibleUpdates == [update])

        for serial in [nil, "PHONE_B"] {
            plugIn(serial, to: state)
            #expect(state.device.installedPackages.isEmpty)
            #expect(state.installedApps.allItems.isEmpty)
            #expect(state.updates.report.eligibleUpdates.isEmpty)
            #expect(state.updates.batchProgress == nil)
        }

        plugIn("PHONE_A", to: state)
        #expect(state.device.activeSession === sessionA)
        #expect(state.installedApps.allItems.map(\.id) == ["org.example.app"])
        #expect(state.updates.report.eligibleUpdates == [update])
        #expect(state.updates.batchProgress?.failedUpdates == [update])
        state.shutdown()
    }

    @Test("The section and menu bar icon setting are remembered between launches")
    func remembersWindowState() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-remember-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let saved = InMemoryPreferencesStore()
        func launch() throws -> AppState {
            AppState(
                container: try PresentationTestFixtures.makeContainer(tempDir: tempDir, preferences: AppPreferences(store: saved)),
                autoLoad: false
            )
        }
        let first = try launch()
        #expect(first.selectedSection == .fdroidCatalog)
        #expect(first.showsMenuBarIcon)
        first.selectedSection = .installed
        first.showsMenuBarIcon = false

        let second = try launch()
        #expect(second.selectedSection == .installed)
        #expect(!second.showsMenuBarIcon)

        saved.set("Renamed Section", forKey: AppPreferences.Keys.selectedSection)
        #expect(try launch().selectedSection == .fdroidCatalog)
    }

    @Test("Menu actions follow the selection in the section being shown")
    func selectionActions() async throws {
        let state = try makeSwapState(executor: MockPresentationADBExecutor())
        plugIn("PHONE_A", to: state)
        let session = try #require(state.device.activeSession)
        for name in ["org.example.current", "org.example.outdated"] {
            session.installedPackages[name] = InstalledPackageInfo(packageName: name, versionCode: 1, versionName: "1.0")
        }
        let update = makeUpdate("org.example.outdated")
        session.report = UpdateDiffReport(eligibleUpdates: [update])
        state.device.selectedInstalledPackageName = "org.example.current"
        state.updates.selectedUpdateId = update.id

        state.selectedSection = .installed
        #expect(state.selectedInstalledPackage?.packageName == "org.example.current")
        #expect(state.selectedInstallAction == nil)
        #expect(state.canUninstallSelected)

        state.selectedSection = .updates
        #expect(state.selectedInstalledPackage?.packageName == "org.example.outdated")
        #expect(state.selectedInstallAction == .update)
        state.requestUninstallSelected()
        #expect(state.alerts.pendingUninstall?.packageName == "org.example.outdated")

        // Nothing selected here, so the selections in the other sections must not be acted on.
        state.selectedSection = .gitRepos
        #expect(state.selectedInstallAction == nil)
        #expect(!state.canUninstallSelected)

        state.selectedSection = .updates
        plugIn(nil, to: state)
        #expect(state.selectedInstallAction == nil)
        #expect(!state.canUninstallSelected)
        state.shutdown()
    }

    @Test("Only added F-Droid repositories can be removed, and removing one selects the official one")
    func removableSources() async throws {
        let state = try makeSwapState(executor: MockPresentationADBExecutor())
        let custom = FDroidRepoConfig(
            id: "custom", name: "Custom", url: "https://example.com/repo", fingerprintSha256: String(repeating: "A", count: 64)
        )
        try await state.container.store.upsertFDroidRepo(AppState.officialFDroidRepo)
        try await state.container.store.upsertFDroidRepo(custom)
        await state.reloadAllFromStore()
        state.selectedSection = .sourcesSettings

        #expect(state.fdroid.repos.count == 2)
        #expect(state.selectedRemovableSource == nil)
        state.selectedSource = .ignoredApps
        #expect(state.selectedRemovableSource == nil)

        state.selectedSource = .fdroidRepo("custom")
        state.requestRemoveSelectedSource()
        let pending = try #require(state.alerts.pendingSourceRemoval)
        #expect(pending == .fdroidRepo(id: "custom", name: "Custom"))
        #expect(state.fdroid.repos.count == 2)

        await state.removeSource(pending).value
        #expect(state.selectedSource == .fdroidRepo(AppState.officialFDroidRepo.id))
        #expect(state.fdroid.repos.map(\.id) == [AppState.officialFDroidRepo.id])
        state.shutdown()
    }

    @Test("Updates are blocked while the selected phone runs a batch, but not on another phone")
    func updateAvailabilityDuringBatch() async throws {
        let gate = Gate()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-blocked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let state = AppState(
            container: try PresentationTestFixtures.makeContainer(tempDir: tempDir, apkDownloader: GatedDownloader(gate: gate)),
            autoLoad: false
        )
        #expect(!state.canUpdate)

        state.device.connectedDevices = ["PHONE_A", "PHONE_B"].map { ADBDevice(serial: $0, state: .device, model: "Pixel_9") }
        state.device.selectedDeviceSerial = "PHONE_A"
        #expect(state.canUpdate)
        #expect(!state.canUpdateAll)

        let batch = Task { await state.runBatchUpdates([makeUpdate("org.example.app")]) }
        await PresentationTestFixtures.waitUntil { state.updates.isBatchRunning }
        #expect(!state.canUpdate)
        #expect(state.updateBlockedReason != nil)

        state.device.selectedDeviceSerial = "PHONE_B"
        #expect(state.canUpdate)

        state.device.selectedDeviceSerial = "PHONE_A"
        #expect(!state.canUpdate)
        gate.open()
        await batch.value
        #expect(state.canUpdate)
        state.shutdown()
    }

    @Test("Apps are reported up to date only after a check succeeds")
    func updateCheckStatus() async throws {
        let gate = Gate()
        let adbExec = GatedADBExecutor(gate: gate)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-status-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let state = AppState(
            container: try PresentationTestFixtures.makeContainer(tempDir: tempDir, adbExecutor: adbExec),
            autoLoad: false
        )
        #expect(state.updates.checkStatus == nil)

        state.device.connectedDevices = [ADBDevice(serial: "PHONE_A", state: .device, model: "Pixel_9")]
        #expect(state.updates.checkStatus == .notChecked)

        let firstCheck = Task { await state.device.refreshSelectedDeviceDetails() }
        await PresentationTestFixtures.waitUntil { state.updates.checkStatus == .checking }
        #expect(state.updates.checkStatus == .checking)
        adbExec.setFailing(true)
        gate.open()
        await firstCheck.value
        #expect(state.updates.checkStatus == .failed)

        adbExec.setFailing(false)
        await state.device.refreshSelectedDeviceDetails()
        #expect(state.updates.checkStatus == .upToDate)

        let session = try #require(state.device.activeSession)
        session.report = UpdateDiffReport(eligibleUpdates: [makeUpdate("org.example.app")])
        #expect(state.updates.checkStatus == .available(1))
        state.shutdown()
    }

    @Test("Phones can run batches at the same time, each on its own device")
    func parallelBatches() async throws {
        let (apk, info) = try PresentationTestFixtures.loadAPK("sample-app-v2.apk")
        let signer = try #require(info.primarySignerSha256)
        let url = URL(string: "https://example.com/v2.apk")!
        let adbExec = MockPresentationADBExecutor()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-parallel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let state = AppState(
            container: try PresentationTestFixtures.makeContainer(
                tempDir: tempDir,
                apkDownloader: MockPresentationAPKDownloader(files: [url: apk]),
                adbExecutor: adbExec
            ),
            autoLoad: false
        )
        let app = GitReleaseAppConfig(
            id: "gh", provider: .github, displayName: "App", repoUrl: "https://github.com/o/r", owner: "o", repo: "r",
            pinnedPackageName: "studio.teleporter.fixtureapp", pinnedSignerSha256: signer
        )
        let update = AvailableUpdate(
            packageName: "studio.teleporter.fixtureapp", displayName: "App", installedVersionName: "1.0", installedVersionCode: 1,
            availableVersionLabel: "v2", availableVersionCode: nil, releaseNotes: nil,
            source: .gitRelease(
                app: app,
                release: GitRelease(id: "2", tagName: "v2", name: "v2", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: []),
                asset: GitReleaseAsset(id: "a", name: "a.apk", size: info.fileSize, downloadURL: url, sha256Digest: info.fileSha256)
            )
        )
        state.device.connectedDevices = ["PHONE_A", "PHONE_B"].map { ADBDevice(serial: $0, state: .device, model: "Pixel_9") }
        let sessions = state.device.readySessions
        #expect(sessions.map(\.displayName) == ["Pixel 9 (NE_A)", "Pixel 9 (NE_B)"])

        let batches = sessions.map { session in
            Task { await state.updates.runBatchUpdates([update], on: session, overrideADBPath: nil) }
        }
        for batch in batches { await batch.value }
        await PresentationTestFixtures.waitUntil { sessions.allSatisfy { $0.batchProgress?.succeededCount == 1 } }
        #expect(sessions.map { $0.batchProgress?.succeededCount } == [1, 1])
        for serial in ["PHONE_A", "PHONE_B"] {
            #expect(adbExec.commands.filter { $0.starts(with: ["-s", serial, "install"]) }.count == 1)
        }
        state.shutdown()
    }
}

/// Holds mocked work until the test opens it.
private final class Gate: Sendable {
    private let isOpen = Mutex(false)

    func open() { isOpen.withLock { $0 = true } }

    func wait() async throws {
        while !isOpen.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private struct GatedDownloader: APKStreamingDownloader {
    let gate: Gate

    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        try await gate.wait()
        throw APKDownloadError.httpError(url: url.absoluteString, statusCode: 404)
    }
}

private final class GatedADBExecutor: ADBExecuting, Sendable {
    private let gate: Gate
    private let isFailing = Mutex(false)

    init(gate: Gate) { self.gate = gate }

    func setFailing(_ failing: Bool) { isFailing.withLock { $0 = failing } }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        try await gate.wait()
        if isFailing.withLock({ $0 }) { throw URLError(.cannotConnectToHost) }
        if arguments.suffix(2) == ["shell", "getprop"] {
            return ADBProcessResult(exitCode: 0, stdout: "[ro.build.version.sdk]: [36]\n[ro.product.cpu.abilist]: [arm64-v8a]\n")
        }
        if arguments.contains("ping") {
            return ADBProcessResult(exitCode: 1, stdout: "", stderr: "Could not find provider")
        }
        return ADBProcessResult(exitCode: 0, stdout: "")
    }
}
