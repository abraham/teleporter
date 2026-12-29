import Foundation
import Observation
import TeleporterCore

/// Thin top-level coordinator owning the composition root (`AppContainer`), navigation state,
/// and the five focused `@Observable` feature stores.
@MainActor
@Observable
public final class AppState {
    public static let appVersion: String = TeleporterVersion.current()
    public static let officialFDroidRepo: FDroidRepoConfig = FDroidSyncService.officialRepo

    // Navigation & Keychain indicator
    public var selectedSection: SidebarSection = .fdroidCatalog
    /// Whether a GitHub token is saved in the Keychain. Loading while it is being checked, saved, or removed.
    public private(set) var gitHubTokenState: AsyncLoadState<Bool> = .initial
    public var hasGitHubToken: Bool { gitHubTokenState.value == true }

    // Composition root & focused feature stores
    public let container: AppContainer
    public let alerts: InstallAlertsStore
    public let device: DeviceStore
    public let fdroid: FDroidCatalogStore
    public let gitRepos: GitReposStore
    public let updates: UpdatesStore
    public let installedApps: InstalledAppsStore

    private var initialLoadTask: Task<Void, Never>?
    private var seedTask: Task<Void, Never>?
    private var tokenCheckTask: Task<Void, Never>?
    private var tokenSaveTask: Task<Bool, Never>?

    public var iconLoader: ImageLoader { container.iconLoader }
    public var screenshotLoader: ImageLoader { container.screenshotLoader }

    public init(
        container: AppContainer = .live(),
        autoLoad: Bool = true,
        adbDebounceInterval: Duration = .milliseconds(250),
        autoSyncDebounceInterval: Duration = .milliseconds(250),
        searchDebounceInterval: Duration = .milliseconds(180)
    ) {
        self.container = container
        self.alerts = InstallAlertsStore()
        self.device = DeviceStore(
            container: container,
            alerts: alerts,
            adbDebounceInterval: adbDebounceInterval,
            autoSyncDebounceInterval: autoSyncDebounceInterval
        )
        self.fdroid = FDroidCatalogStore(
            container: container,
            alerts: alerts,
            searchDebounceInterval: searchDebounceInterval
        )
        self.gitRepos = GitReposStore(container: container, alerts: alerts)
        self.updates = UpdatesStore(container: container, alerts: alerts)
        self.installedApps = InstalledAppsStore()

        wireStoreCallbacks()
        seedTask = seedDefaultsIfNeeded()
        tokenCheckTask = checkForGitHubToken()

        if let warning = container.databaseFallbackWarning {
            alerts.errorMessage = warning
        }

        if autoLoad {
            initialLoadTask = Task { [weak self] in
                await self?.reloadAllFromStore()
            }
        }
    }

    public func shutdown() {
        initialLoadTask?.cancel()
        initialLoadTask = nil
        device.shutdown()
        fdroid.shutdown()
        updates.shutdown()
        alerts.cancelAllPendingRequests()
    }

    public var hasPendingWrites: Bool {
        !container.mutations.isIdle || tokenSaveTask != nil
    }

    /// Waits for every user edit made so far to reach disk. Call before quitting.
    public func finishPendingWrites() async {
        await container.mutations.waitUntilIdle()
        _ = await tokenSaveTask?.value
    }

    public func reloadAllFromStore() async {
        await seedTask?.value
        async let fdroidReload: Void = fdroid.reload()
        async let gitReload: Void = gitRepos.reload()
        async let ignoredReload: Void = updates.reloadIgnoredPackages()
        async let matchesReload: Void = device.refreshInstalledFDroidMatches()
        _ = await (fdroidReload, gitReload, ignoredReload, matchesReload)
        rebuildInstalledAppsCatalog()
        await updates.recomputeReport(
            installedPackages: device.installedPackages,
            deviceProperties: device.deviceProperties
        )
    }

    public func rebuildInstalledAppsCatalog() {
        installedApps.rebuild(
            installedPackages: device.installedPackages,
            gitApps: gitRepos.apps,
            fdroidMatches: device.installedFDroidMatches
        )
    }

    public func refreshAllSourcesAndDevice() async {
        await fdroid.syncRepos()
        await gitRepos.refreshAll()
        await device.refreshSelectedDeviceDetails()
    }

    // MARK: - Installed App Attribution & Cross-Tab Navigation

    public func resolvedSource(for pkg: InstalledPackageInfo) -> InstalledAppSource {
        InstalledAppSourceResolver.resolve(
            package: pkg,
            gitApps: gitRepos.apps,
            fdroidMatches: device.installedFDroidMatches
        )
    }

    public func displayName(forPackage packageName: String) -> String {
        InstalledAppSourceResolver.displayName(
            forPackage: packageName,
            gitApps: gitRepos.apps,
            fdroidMatches: device.installedFDroidMatches
        )
    }

    public func openInFDroidCatalog(_ app: StoredFDroidApp) {
        selectedSection = .fdroidCatalog
        Task { await fdroid.openApp(app) }
    }

    public func openInGitRepos(_ app: StoredGitReleaseApp) {
        selectedSection = .gitRepos
        gitRepos.selectedAppId = app.id
    }

    // MARK: - Batch Updates

    public func updateAllEligible() async {
        // The report lags behind an ignore that is still being saved.
        let ignored = updates.ignoredPackages
        await runBatchUpdates(updates.report.eligibleUpdates.filter { !ignored.contains($0.packageName) })
    }

    public func retryFailedBatchUpdates() async {
        guard let failed = updates.batchProgress?.failedUpdates, !failed.isEmpty else { return }
        guard let selectedDevice = device.selectedDevice, selectedDevice.serial == updates.batchDeviceSerial else {
            alerts.errorMessage = "Reconnect the device these updates failed on to retry them."
            return
        }
        await runBatchUpdates(failed)
    }

    public func runBatchUpdates(_ targetUpdates: [AvailableUpdate]) async {
        await updates.runBatchUpdates(
            targetUpdates,
            device: device.selectedDevice,
            deviceProperties: device.deviceProperties,
            installedPackages: device.installedPackages,
            overrideADBPath: device.effectiveADBOverridePath,
            onCompleted: { [weak self] in
                guard let self else { return }
                await self.reloadAllFromStore()
                await self.device.refreshSelectedDeviceDetails()
            }
        )
        updates.discardFinishedBatch(unlessFor: device.selectedDeviceSerial)
    }

    // MARK: - Interactive Single-App Install / Uninstall

    public func performUninstallAndReinstall(packageName: String) async {
        guard let reinstall = alerts.takePendingReinstall() else { return }
        await uninstallPackage(packageName, deviceSerial: reinstall.deviceSerial)
        if alerts.errorMessage == nil {
            await reinstall.action?()
        }
    }

    /// Asks for confirmation before uninstalling an app from the selected device.
    public func requestUninstall(_ packageName: String) {
        guard let selectedDevice = device.selectedDevice, selectedDevice.state.isReady else {
            alerts.showingUSBOnboarding = true
            return
        }
        alerts.pendingUninstall = PendingUninstall(
            packageName: packageName,
            deviceSerial: selectedDevice.serial,
            deviceName: selectedDevice.displayName
        )
    }

    /// The selected device, or `nil` if it is not ready or not the one an action was started for.
    private func installTarget(requiredSerial: String?) -> ADBDevice? {
        guard let selectedDevice = device.selectedDevice, selectedDevice.state.isReady,
              requiredSerial == nil || requiredSerial == selectedDevice.serial else {
            return nil
        }
        return selectedDevice
    }

    /// Installs on the selected device. With `deviceSerial`, only if that is still the selected device.
    public func installFDroidApp(
        app: StoredFDroidApp,
        version: FDroidPackageVersion,
        deviceSerial: String? = nil
    ) async {
        guard let selectedDevice = installTarget(requiredSerial: deviceSerial) else {
            alerts.showingUSBOnboarding = true
            return
        }
        guard let repo = fdroid.repos.first(where: { $0.id == app.repoId })?.config else {
            alerts.errorMessage = "Repository metadata not found for \(app.name)."
            return
        }

        let key = app.id
        alerts.errorMessage = nil
        alerts.activeDiagnostic = nil
        alerts.statusMessage = "Installing \(app.name)…"
        let coordinator = container.makeInstallCoordinator(overrideADBPath: device.effectiveADBOverridePath)
        defer { alerts.activeInstallStages.removeValue(forKey: key) }

        do {
            let inspection = try await coordinator.installFDroidVersion(
                repo: repo,
                version: version,
                serial: selectedDevice.serial,
                deviceProperties: device.deviceProperties,
                installedPackage: device.installedPackages[app.packageName],
                onStage: { [weak alerts] stage in
                    Task { @MainActor [weak alerts] in
                        alerts?.activeInstallStages[key] = stage
                    }
                }
            )
            alerts.statusMessage = "Installed \(app.name) v\(inspection.manifest.versionName ?? version.versionName)."
            await device.refreshSelectedDeviceDetails()
        } catch {
            alerts.presentError(
                error,
                packageName: app.packageName,
                deviceSerial: selectedDevice.serial,
                reinstallAction: { [weak self] in
                    await self?.installFDroidApp(app: app, version: version, deviceSerial: selectedDevice.serial)
                }
            )
        }
    }

    /// Installs on the selected device. With `deviceSerial`, only if that is still the selected device.
    public func installGitReleaseApp(
        app: StoredGitReleaseApp,
        release: GitRelease,
        asset: GitReleaseAsset,
        deviceSerial: String? = nil
    ) async {
        guard let selectedDevice = installTarget(requiredSerial: deviceSerial) else {
            alerts.showingUSBOnboarding = true
            return
        }

        let key = app.id
        alerts.errorMessage = nil
        alerts.activeDiagnostic = nil
        alerts.statusMessage = "Installing \(app.config.displayName)…"
        let coordinator = container.makeInstallCoordinator(overrideADBPath: device.effectiveADBOverridePath)
        let installedSnapshot = device.installedPackages
        defer { alerts.activeInstallStages.removeValue(forKey: key) }

        do {
            let inspection = try await coordinator.installGitReleaseAsset(
                app: app.config,
                release: release,
                asset: asset,
                serial: selectedDevice.serial,
                deviceProperties: device.deviceProperties,
                installedPackage: app.config.pinnedPackageName.flatMap { installedSnapshot[$0] },
                installedPackageLookup: { pkg in installedSnapshot[pkg] },
                onStage: { [weak alerts] stage in
                    Task { @MainActor [weak alerts] in
                        alerts?.activeInstallStages[key] = stage
                    }
                },
                confirmTOFU: { [weak alerts] decision in
                    guard let alerts else { return false }
                    return await alerts.requestTOFUApproval(displayName: app.config.displayName, decision: decision)
                }
            )
            await reloadAllFromStore()
            alerts.statusMessage = "Installed \(app.config.displayName) v\(inspection.manifest.versionName ?? release.tagName)."
            await device.refreshSelectedDeviceDetails()
        } catch let err as APKInstallError where err == .tofuRejected {
            alerts.statusMessage = nil
        } catch {
            alerts.presentError(
                error,
                packageName: app.config.pinnedPackageName,
                deviceSerial: selectedDevice.serial,
                reinstallAction: { [weak self] in
                    await self?.installGitReleaseApp(
                        app: app,
                        release: release,
                        asset: asset,
                        deviceSerial: selectedDevice.serial
                    )
                }
            )
        }
    }

    public func uninstallPackage(_ packageName: String, deviceSerial: String) async {
        guard let target = device.readyDevice(serial: deviceSerial) else {
            alerts.errorMessage = "Nothing was uninstalled because the device was disconnected."
            return
        }
        alerts.errorMessage = nil
        alerts.statusMessage = "Uninstalling \(packageName)…"
        let coordinator = container.makeInstallCoordinator(overrideADBPath: device.effectiveADBOverridePath)
        do {
            try await coordinator.uninstallPackage(serial: target.serial, packageName: packageName)
            alerts.statusMessage = "Uninstalled \(packageName)."
            await device.refreshSelectedDeviceDetails()
        } catch let err as APKInstallError {
            alerts.errorMessage = err.userFriendlyMessage
            alerts.statusMessage = nil
        } catch {
            alerts.errorMessage = "Uninstall failed: \(error.localizedDescription)"
            alerts.statusMessage = nil
        }
    }

    // MARK: - Keychain Token Management

    /// Saves `token`, or removes the saved one when it is blank. Returns whether that succeeded.
    /// Ignored while another save is running.
    @discardableResult
    public func saveGitHubToken(_ token: String) async -> Bool {
        await tokenCheckTask?.value
        guard tokenSaveTask == nil else { return false }
        gitHubTokenState.beginLoading()

        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let store = container.tokenStore
        let task = Task {
            defer { tokenSaveTask = nil }
            do {
                if trimmed.isEmpty {
                    try await store.deleteToken(for: GitHubReleaseProvider.tokenAccount)
                } else {
                    try await store.saveToken(trimmed, for: GitHubReleaseProvider.tokenAccount)
                }
                gitHubTokenState.succeed(!trimmed.isEmpty)
                return true
            } catch {
                let message = "Keychain error: \(error)"
                gitHubTokenState.fail(message)
                alerts.errorMessage = message
                return false
            }
        }
        tokenSaveTask = task
        return await task.value
    }

    private func checkForGitHubToken() -> Task<Void, Never> {
        gitHubTokenState.beginLoading()
        let store = container.tokenStore
        return Task {
            gitHubTokenState.succeed(await store.hasToken(for: GitHubReleaseProvider.tokenAccount))
        }
    }

    // MARK: - Private Wiring

    private func wireStoreCallbacks() {
        fdroid.deviceContextProvider = { [weak self] in
            guard let self else { return (nil, [:]) }
            return (self.device.deviceProperties, self.device.installedPackages)
        }
        fdroid.onReposMutated = { [weak self] in
            guard let self else { return }
            await self.reloadAllFromStore()
            self.device.scheduleAutomaticCompanionSync()
        }
        gitRepos.onReposMutated = { [weak self] in
            guard let self else { return }
            await self.reloadAllFromStore()
            self.device.scheduleAutomaticCompanionSync()
        }
        gitRepos.onReleasesRefreshed = { [weak self] in
            guard let self else { return }
            await self.updates.recomputeReport(
                installedPackages: self.device.installedPackages,
                deviceProperties: self.device.deviceProperties
            )
        }
        updates.onIgnoredPackagesChanged = { [weak self] in
            guard let self else { return }
            await self.updates.recomputeReport(
                installedPackages: self.device.installedPackages,
                deviceProperties: self.device.deviceProperties
            )
            self.device.scheduleAutomaticCompanionSync()
        }
        device.onSelectedDeviceChanged = { [weak self] in
            guard let self else { return }
            self.alerts.cancelUninstallPrompts()
            self.updates.selectedDeviceChanged(to: self.device.selectedDeviceSerial)
            self.rebuildInstalledAppsCatalog()
            // Picked for the previous device's Android version and processor.
            self.fdroid.selectedVersionSha256 = nil
        }
        device.onDeviceContextChanged = { [weak self] in
            guard let self else { return }
            self.rebuildInstalledAppsCatalog()
            await self.updates.recomputeReport(
                installedPackages: self.device.installedPackages,
                deviceProperties: self.device.deviceProperties
            )
            await self.fdroid.reloadSelectedVersions()
        }
        device.onLocalConfigChangedFromCompanion = { [weak self] in
            await self?.reloadAllFromStore()
        }
    }

    private func seedDefaultsIfNeeded() -> Task<Void, Never> {
        let store = container.store
        let repo = Self.officialFDroidRepo
        let write = container.mutations.enqueue { try await store.seedFDroidRepoIfEmpty(repo) }
        return Task { [alerts] in
            if case let .failure(error) = await write.result {
                alerts.errorMessage = "Failed to seed official F-Droid repo: \(error.localizedDescription)"
            }
        }
    }
}
