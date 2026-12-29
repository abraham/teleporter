import Foundation
import Observation
import os
import TeleporterCore

/// Owns ADB path resolution, live USB device monitoring, selected device properties,
/// installed third-party packages, and Teleporter Companion availability/install/sync.
@MainActor
@Observable
public final class DeviceStore {
    private static let logger = Logger(subsystem: "studio.teleporter.app", category: "DeviceStore")

    public var adbOverridePath: String {
        didSet {
            guard oldValue != adbOverridePath else { return }
            container.preferences.adbOverridePath = adbOverridePath
            scheduleADBPathRefresh()
        }
    }

    public var companionRepoSlug: String {
        didSet {
            guard oldValue != companionRepoSlug else { return }
            container.preferences.companionRepoSlug = companionRepoSlug
        }
    }

    public var resolvedADBPath: String?
    public var connectedDevices: [ADBDevice] = []
    public var selectedDeviceSerial: String? {
        didSet {
            guard oldValue != selectedDeviceSerial else { return }
            clearDeviceDetails()
            onSelectedDeviceChanged?()
            if !suppressDeviceSelectionRefresh {
                scheduleSelectedDeviceRefresh()
            }
        }
    }

    public var deviceProperties: AndroidDeviceProperties?
    public var companionPing: CompanionPingResult?
    public var companionAvailability: CompanionAvailability?
    public var isSyncingCompanion = false
    public var isInstallingCompanion = false
    public var installedPackages: [String: InstalledPackageInfo] = [:]
    public var installedFDroidMatches: [String: InstalledFDroidMatch] = [:]
    public var selectedInstalledPackageName: String?
    public var isLoadingDevice = false

    public private(set) var deviceInspectionState: AsyncLoadState<AndroidDeviceProperties> = .initial
    public private(set) var companionAvailabilityState: AsyncLoadState<CompanionAvailability> = .initial
    public private(set) var companionSyncState: AsyncLoadState<SyncReconcileResult> = .initial

    /// Called as soon as another device is selected or the selected one disconnects, before its details are loaded.
    public var onSelectedDeviceChanged: (@MainActor () -> Void)?
    public var onDeviceContextChanged: (@MainActor () async -> Void)?
    public var onLocalConfigChangedFromCompanion: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore
    private let adbDebounceInterval: Duration
    private let autoSyncDebounceInterval: Duration

    private var suppressDeviceSelectionRefresh = false
    private var deviceTrackingTask: Task<Void, Never>?
    private var deviceRefreshTask: Task<Void, Never>?
    private var activeRefreshGeneration = 0
    private var adbPathDebounceTask: Task<Void, Never>?
    private var autoSyncTask: Task<Void, Never>?
    private var needsFollowUpAutoSync = false

    public init(
        container: AppContainer,
        alerts: InstallAlertsStore,
        adbDebounceInterval: Duration = .milliseconds(250),
        autoSyncDebounceInterval: Duration = .milliseconds(250)
    ) {
        self.container = container
        self.alerts = alerts
        self.adbDebounceInterval = adbDebounceInterval
        self.autoSyncDebounceInterval = autoSyncDebounceInterval
        self.adbOverridePath = container.preferences.adbOverridePath
        self.companionRepoSlug = container.preferences.companionRepoSlug
        refreshADBPath()
    }

    public var effectiveADBOverridePath: String? {
        adbOverridePath.isEmpty ? nil : adbOverridePath
    }

    public var selectedDevice: ADBDevice? {
        guard let serial = selectedDeviceSerial else { return connectedDevices.first }
        return connectedDevices.first(where: { $0.serial == serial }) ?? connectedDevices.first
    }

    public var activeSupportedABIs: [String] {
        if let abis = deviceProperties?.supportedABIs, !abis.isEmpty {
            return abis
        }
        return ["arm64-v8a"]
    }

    public var selectedInstalledPackage: InstalledPackageInfo? {
        guard let pkg = selectedInstalledPackageName else { return nil }
        return installedPackages[pkg]
    }

    public var usbReadiness: USBReadinessState {
        USBReadinessEvaluator.evaluate(
            adbPath: resolvedADBPath,
            devices: connectedDevices,
            selectedSerial: selectedDeviceSerial,
            properties: deviceProperties
        )
    }

    public func refreshADBPath() {
        resolvedADBPath = container.locateADB(effectiveADBOverridePath)
    }

    public func startMonitoringDevices() {
        deviceTrackingTask?.cancel()
        guard resolvedADBPath != nil else { return }

        let client = container.makeADBClient(effectiveADBOverridePath)
        deviceTrackingTask = Task { [weak self] in
            do {
                for try await devices in client.trackDevices() {
                    guard !Task.isCancelled, let self else { break }
                    self.connectedDevices = devices
                    if self.selectedDeviceSerial == nil || !devices.contains(where: { $0.serial == self.selectedDeviceSerial }) {
                        self.suppressDeviceSelectionRefresh = true
                        self.selectedDeviceSerial = devices.first?.serial
                        self.suppressDeviceSelectionRefresh = false
                    }
                    self.scheduleSelectedDeviceRefresh()
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                Self.logger.warning("ADB device tracking stopped: \(error.localizedDescription, privacy: .public)")
                self.connectedDevices = []
                self.clearDeviceDetails()
            }
        }
    }

    public func refreshSelectedDeviceDetails() async {
        deviceRefreshTask?.cancel()
        deviceRefreshTask = nil
        await performRefreshSelectedDeviceDetails()
    }

    private func performRefreshSelectedDeviceDetails() async {
        guard !Task.isCancelled else { return }
        activeRefreshGeneration += 1
        let generation = activeRefreshGeneration

        guard let device = selectedDevice, device.state.isReady else {
            clearDeviceDetails()
            await onDeviceContextChanged?()
            return
        }

        isLoadingDevice = true
        deviceInspectionState.beginLoading()
        defer {
            if activeRefreshGeneration == generation {
                isLoadingDevice = false
            }
        }

        let client = container.makeADBClient(effectiveADBOverridePath)
        let syncClient = container.makeCompanionSyncClient(effectiveADBOverridePath)

        do {
            async let propsTask = client.readDeviceProperties(serial: device.serial)
            async let companionPkgTask = client.inspectPackage(
                serial: device.serial,
                packageName: CompanionSyncClient.companionPackageName
            )
            let resolvedProps = try await propsTask
            let installedCompanion = (try? await companionPkgTask) ?? nil
            guard !Task.isCancelled, activeRefreshGeneration == generation else { return }
            deviceProperties = resolvedProps

            // Verify Companion's package exists and, if a pinned Companion signer is stored locally,
            // that its signing certificate matches before trusting the ContentProvider.
            let pinnedCompanionSigner = (try? await container.store.gitReleaseApp(
                id: CompanionInstallerService.trackedAppId
            ))?.config.pinnedSignerSha256
            let companionTrusted: Bool = {
                guard let installedCompanion else { return false }
                if let pinnedCompanionSigner, !pinnedCompanionSigner.isEmpty {
                    return installedCompanion.matchesSigner(pinnedCompanionSigner)
                }
                return true
            }()

            let resolvedPing: CompanionPingResult?
            if companionTrusted {
                resolvedPing = (try? await syncClient.ping(serial: device.serial)) ?? nil
            } else {
                resolvedPing = nil
            }
            guard !Task.isCancelled, activeRefreshGeneration == generation else { return }
            companionPing = resolvedPing

            // Prefer fast Companion getInstalledPackages (<100 ms); fall back to ADB dumpsys package if unavailable.
            let resolvedPkgs: [InstalledPackageInfo]
            if resolvedPing != nil,
               let companionPkgs = try? await syncClient.getInstalledPackages(serial: device.serial),
               !companionPkgs.isEmpty {
                resolvedPkgs = companionPkgs
            } else {
                resolvedPkgs = try await client.listInstalledThirdPartyPackages(serial: device.serial)
            }
            guard !Task.isCancelled, activeRefreshGeneration == generation else { return }
            installedPackages = Dictionary(
                resolvedPkgs.map { ($0.packageName, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            await refreshInstalledFDroidMatches()

            if resolvedPing != nil {
                await syncWithCompanion(silent: true)
            }
            guard !Task.isCancelled, activeRefreshGeneration == generation else { return }
            deviceInspectionState.succeed(resolvedProps)
            await onDeviceContextChanged?()
            await refreshCompanionAvailability()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, activeRefreshGeneration == generation else { return }
            Self.logger.error("Failed to inspect device: \(error.localizedDescription, privacy: .public)")
            let message = "Failed to inspect device: \(error.localizedDescription)"
            deviceInspectionState.fail(message)
            alerts.errorMessage = message
        }
    }

    /// Forgets everything about the previous device, so none of it can be mistaken for the current one.
    private func clearDeviceDetails() {
        activeRefreshGeneration += 1
        isLoadingDevice = false
        deviceProperties = nil
        companionPing = nil
        companionAvailability = nil
        installedPackages = [:]
        installedFDroidMatches = [:]
        deviceInspectionState.reset()
        companionAvailabilityState.reset()
        companionSyncState.reset()
    }

    /// Returns the device with this serial if it is still connected and ready.
    public func readyDevice(serial: String) -> ADBDevice? {
        connectedDevices.first { $0.serial == serial && $0.state.isReady }
    }

    public func refreshInstalledFDroidMatches() async {
        let packageNames = Array(installedPackages.keys)
        guard !packageNames.isEmpty else {
            installedFDroidMatches = [:]
            return
        }
        installedFDroidMatches = (try? await container.store.fdroidMatches(forPackages: packageNames)) ?? [:]
    }

    public func refreshCompanionAvailability() async {
        guard let device = selectedDevice, device.state.isReady else {
            companionAvailability = nil
            companionAvailabilityState.reset()
            return
        }
        companionAvailabilityState.beginLoading()
        let service = container.makeCompanionInstallerService(
            repoSlug: companionRepoSlug,
            overrideADBPath: effectiveADBOverridePath
        )
        let installedCompanion = installedPackages[CompanionSyncClient.companionPackageName]
        do {
            let availability = try await service.checkAvailability(
                installed: installedCompanion,
                supportedABIs: activeSupportedABIs
            )
            guard selectedDevice?.serial == device.serial else { return }
            companionAvailability = availability
            companionAvailabilityState.succeed(availability)
        } catch {
            guard selectedDevice?.serial == device.serial else { return }
            companionAvailability = nil
            companionAvailabilityState.fail("Could not check Companion updates: \(error.localizedDescription)")
        }
    }

    public func installOrUpdateCompanionApp() async {
        guard let device = selectedDevice, device.state.isReady else {
            alerts.showingUSBOnboarding = true
            return
        }
        guard !isInstallingCompanion else { return }
        isInstallingCompanion = true
        alerts.errorMessage = nil
        alerts.activeDiagnostic = nil
        alerts.statusMessage = "Installing Teleporter Companion from GitHub Releases…"
        defer {
            isInstallingCompanion = false
            alerts.activeInstallStages.removeValue(forKey: CompanionInstallerService.trackedAppId)
        }

        let service = container.makeCompanionInstallerService(
            repoSlug: companionRepoSlug,
            overrideADBPath: effectiveADBOverridePath
        )
        let installedCompanion = installedPackages[CompanionSyncClient.companionPackageName]
        do {
            let inspection = try await service.installOrUpdate(
                serial: device.serial,
                deviceProperties: deviceProperties,
                installed: installedCompanion,
                onStage: { [weak alerts] stage in
                    Task { @MainActor [weak alerts] in
                        alerts?.activeInstallStages[CompanionInstallerService.trackedAppId] = stage
                    }
                },
                confirmTOFU: { [weak alerts] decision in
                    guard let alerts else { return false }
                    return await alerts.requestTOFUApproval(displayName: "Teleporter Companion", decision: decision)
                }
            )
            alerts.statusMessage = "Installed Teleporter Companion v\(inspection.manifest.versionName ?? ""). Syncing repos…"
            await refreshSelectedDeviceDetails()
            if companionPing != nil {
                await syncWithCompanion()
            }
        } catch let err as APKInstallError where err == .tofuRejected {
            alerts.statusMessage = nil
        } catch {
            alerts.presentError(
                error,
                packageName: CompanionSyncClient.companionPackageName,
                deviceSerial: device.serial
            )
        }
    }

    public func syncWithCompanion(silent: Bool = false) async {
        guard let device = selectedDevice, device.state.isReady else {
            if !silent {
                alerts.showingUSBOnboarding = true
            }
            return
        }
        if silent && companionPing == nil {
            return
        }
        if isSyncingCompanion {
            if silent {
                needsFollowUpAutoSync = true
            }
            return
        }

        isSyncingCompanion = true
        companionSyncState.beginLoading()
        if !silent {
            alerts.errorMessage = nil
        }
        defer {
            isSyncingCompanion = false
            if needsFollowUpAutoSync {
                needsFollowUpAutoSync = false
                scheduleAutomaticCompanionSync()
            }
        }

        let syncClient = container.makeCompanionSyncClient(effectiveADBOverridePath)
        do {
            let result = try await syncClient.reconcileAndSync(serial: device.serial, store: container.store)
            if selectedDevice?.serial == device.serial {
                companionSyncState.succeed(result)
            }
            if result.didChangeLocal || !silent {
                await onLocalConfigChangedFromCompanion?()
            }
            if !silent {
                alerts.statusMessage = "Synced \(result.mergedConfig.fdroidRepos.count) F-Droid repo(s) & \(result.mergedConfig.gitReleaseApps.count) Git repo(s) with Teleporter Companion."
            }
        } catch {
            let message = "Companion sync failed: \(error)"
            if selectedDevice?.serial == device.serial {
                companionSyncState.fail(message)
            }
            if silent {
                Self.logger.warning("Automatic Companion sync failed: \(String(describing: error), privacy: .public)")
            } else {
                alerts.errorMessage = message
            }
        }
    }

    public func scheduleAutomaticCompanionSync() {
        guard selectedDevice?.state.isReady == true, companionPing != nil else { return }
        autoSyncTask?.cancel()
        let delay = autoSyncDebounceInterval
        autoSyncTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.syncWithCompanion(silent: true)
        }
    }

    public func restartADBServer() async {
        let client = container.makeADBClient(effectiveADBOverridePath)
        try? await client.restartServer()
        startMonitoringDevices()
    }

    public func shutdown() {
        deviceTrackingTask?.cancel()
        deviceTrackingTask = nil
        deviceRefreshTask?.cancel()
        deviceRefreshTask = nil
        adbPathDebounceTask?.cancel()
        adbPathDebounceTask = nil
        autoSyncTask?.cancel()
        autoSyncTask = nil
        needsFollowUpAutoSync = false
    }

    private func scheduleADBPathRefresh() {
        adbPathDebounceTask?.cancel()
        let delay = adbDebounceInterval
        adbPathDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            let previous = self.resolvedADBPath
            self.refreshADBPath()
            if self.resolvedADBPath != previous {
                self.startMonitoringDevices()
            }
        }
    }

    private func scheduleSelectedDeviceRefresh() {
        deviceRefreshTask?.cancel()
        deviceRefreshTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            await self.performRefreshSelectedDeviceDetails()
        }
    }
}
