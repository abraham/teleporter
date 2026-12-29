import Foundation
import Observation
import os
import TeleporterCore

/// Owns ADB path resolution and live USB device monitoring, and keeps a `DeviceSession` per phone inspected and
/// synced with its Teleporter Companion. Device properties on the store describe the selected phone, and are empty
/// while it is not ready.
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
    public var connectedDevices: [ADBDevice] = [] {
        didSet {
            guard oldValue != connectedDevices else { return }
            updateSessions()
            onConnectedDevicesChanged?()
            notifyIfActiveSessionChanged()
        }
    }
    public var selectedDeviceSerial: String? {
        didSet {
            guard oldValue != selectedDeviceSerial else { return }
            notifyIfActiveSessionChanged()
            if !suppressDeviceSelectionRefresh, let activeSession {
                scheduleRefresh(of: activeSession)
            }
        }
    }
    public var selectedInstalledPackageName: String?

    /// A session for every phone seen since launch, by serial number.
    public private(set) var sessions: [String: DeviceSession] = [:]

    /// Called when a phone connects, disconnects, or changes state.
    public var onConnectedDevicesChanged: (@MainActor () -> Void)?
    /// Called as soon as another phone becomes the selected one, or it stops being ready.
    public var onActiveSessionChanged: (@MainActor () -> Void)?
    /// Called when a phone's apps have been read.
    public var onSessionInspected: (@MainActor (DeviceSession) async -> Void)?
    public var onLocalConfigChangedFromCompanion: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore
    private let adbDebounceInterval: Duration
    private let autoSyncDebounceInterval: Duration

    private var suppressDeviceSelectionRefresh = false
    private var deviceTrackingTask: Task<Void, Never>?
    private var adbPathDebounceTask: Task<Void, Never>?
    @ObservationIgnored private weak var lastActiveSession: DeviceSession?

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

    // MARK: - Sessions

    public var selectedDevice: ADBDevice? {
        guard let serial = selectedDeviceSerial else { return connectedDevices.first }
        return connectedDevices.first(where: { $0.serial == serial }) ?? connectedDevices.first
    }

    /// The selected phone's session, if the phone is ready.
    public var activeSession: DeviceSession? {
        selectedDevice.flatMap { readySession(serial: $0.serial) }
    }

    public var readySessions: [DeviceSession] {
        connectedDevices.compactMap { readySession(serial: $0.serial) }
    }

    public func readySession(serial: String) -> DeviceSession? {
        sessions[serial].flatMap { $0.isReady ? $0 : nil }
    }

    private func updateSessions() {
        let nameCounts = Dictionary(connectedDevices.map { ($0.displayName, 1) }, uniquingKeysWith: +)
        for device in connectedDevices {
            let session: DeviceSession
            if let known = sessions[device.serial], known.canDescribe(device) {
                session = known
                session.device = device
                session.isConnected = true
            } else {
                sessions[device.serial]?.suspend()
                session = DeviceSession(device: device)
                sessions[device.serial] = session
            }
            session.displayName = nameCounts[device.displayName, default: 0] > 1
                ? "\(device.displayName) (\(device.serial.suffix(4)))"
                : device.displayName
            if !device.state.isReady {
                session.suspend()
            }
        }
        let connectedSerials = Set(connectedDevices.map(\.serial))
        for session in sessions.values where session.isConnected && !connectedSerials.contains(session.serial) {
            session.isConnected = false
            session.suspend()
        }
    }

    private func notifyIfActiveSessionChanged() {
        let current = activeSession
        guard current !== lastActiveSession else { return }
        lastActiveSession = current
        onActiveSessionChanged?()
    }

    // MARK: - Selected Phone

    public var deviceProperties: AndroidDeviceProperties? { activeSession?.deviceProperties }
    public var installedPackages: [String: InstalledPackageInfo] { activeSession?.installedPackages ?? [:] }
    public var installedFDroidMatches: [String: InstalledFDroidMatch] { activeSession?.installedFDroidMatches ?? [:] }
    public var activeInstallStages: [String: APKInstallStage] { activeSession?.installStages ?? [:] }
    public var activeSupportedABIs: [String] { activeSession?.supportedABIs ?? ["arm64-v8a"] }
    public var isLoadingDevice: Bool { activeSession?.isLoading == true }
    public var isSyncingCompanion: Bool { activeSession?.isSyncingCompanion == true }
    public var isInstallingCompanion: Bool { activeSession?.isInstallingCompanion == true }
    public var companionPing: CompanionPingResult? { activeSession?.companionPing }
    public var companionAvailability: CompanionAvailability? { companionAvailabilityState.value }

    public var deviceInspectionState: AsyncLoadState<AndroidDeviceProperties> {
        activeSession?.inspectionState ?? .initial
    }

    public var companionAvailabilityState: AsyncLoadState<CompanionAvailability> {
        activeSession?.companionAvailabilityState ?? .initial
    }

    public var companionSyncState: AsyncLoadState<SyncReconcileResult> {
        activeSession?.companionSyncState ?? .initial
    }

    public var selectedInstalledPackage: InstalledPackageInfo? {
        selectedInstalledPackageName.flatMap { installedPackages[$0] }
    }

    public var usbReadiness: USBReadinessState {
        USBReadinessEvaluator.evaluate(
            adbPath: resolvedADBPath,
            devices: connectedDevices,
            selectedSerial: selectedDeviceSerial,
            properties: deviceProperties
        )
    }

    /// The selected phone's name, or what is keeping it from being used.
    public var statusHeadline: String {
        let readiness = usbReadiness
        return readiness.isReady ? activeSession?.displayName ?? readiness.headline : readiness.headline
    }

    // MARK: - Monitoring

    public func refreshADBPath() {
        resolvedADBPath = container.locateADB(effectiveADBOverridePath)
    }

    public func startMonitoringDevices() {
        deviceTrackingTask?.cancel()
        guard resolvedADBPath != nil else { return }

        let client = container.makeADBClient(effectiveADBOverridePath)
        deviceTrackingTask = Task { [weak self] in
            var isFirstSnapshot = true
            do {
                for try await devices in client.trackDevices() {
                    guard !Task.isCancelled, let self else { break }
                    self.applyTrackedDevices(devices, refreshingAll: isFirstSnapshot)
                    isFirstSnapshot = false
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                Self.logger.warning("ADB device tracking stopped: \(error.localizedDescription, privacy: .public)")
                self.connectedDevices = []
            }
        }
    }

    private func applyTrackedDevices(_ devices: [ADBDevice], refreshingAll: Bool) {
        let previouslyReady = refreshingAll ? [] : readySessions
        connectedDevices = devices
        if selectedDeviceSerial == nil || !devices.contains(where: { $0.serial == selectedDeviceSerial }) {
            suppressDeviceSelectionRefresh = true
            selectedDeviceSerial = (devices.first(where: \.state.isReady) ?? devices.first)?.serial
            suppressDeviceSelectionRefresh = false
        }
        for session in readySessions where !previouslyReady.contains(where: { $0 === session }) {
            scheduleRefresh(of: session)
        }
    }

    // MARK: - Inspection

    public func refreshSelectedDeviceDetails() async {
        guard let activeSession else { return }
        await refresh(activeSession)
    }

    /// Inspects every connected phone at the same time.
    public func refreshAllDevices() async {
        let refreshes = readySessions.map { session in Task { await refresh(session) } }
        for refresh in refreshes {
            await refresh.value
        }
    }

    public func refresh(_ session: DeviceSession) async {
        session.refreshTask?.cancel()
        session.refreshTask = nil
        await inspect(session)
    }

    private func scheduleRefresh(of session: DeviceSession) {
        session.refreshTask?.cancel()
        session.refreshTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            await self.inspect(session)
        }
    }

    private func inspect(_ session: DeviceSession) async {
        guard !Task.isCancelled, session.isReady else { return }
        session.refreshGeneration += 1
        let generation = session.refreshGeneration
        func isCurrent() -> Bool { !Task.isCancelled && session.refreshGeneration == generation }

        session.isLoading = true
        session.inspectionState.beginLoading()
        defer {
            if session.refreshGeneration == generation {
                session.isLoading = false
            }
        }

        let serial = session.serial
        let client = container.makeADBClient(effectiveADBOverridePath)
        let syncClient = container.makeCompanionSyncClient(effectiveADBOverridePath)

        do {
            async let propsTask = client.readDeviceProperties(serial: serial)
            async let companionPkgTask = client.inspectPackage(
                serial: serial,
                packageName: CompanionSyncClient.companionPackageName
            )
            let resolvedProps = try await propsTask
            let installedCompanion = (try? await companionPkgTask) ?? nil
            guard isCurrent() else { return }
            session.deviceProperties = resolvedProps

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
                resolvedPing = (try? await syncClient.ping(serial: serial)) ?? nil
            } else {
                resolvedPing = nil
            }
            guard isCurrent() else { return }
            session.companionPing = resolvedPing

            // Prefer fast Companion getInstalledPackages (<100 ms); fall back to ADB dumpsys package if unavailable.
            let resolvedPkgs: [InstalledPackageInfo]
            if resolvedPing != nil,
               let companionPkgs = try? await syncClient.getInstalledPackages(serial: serial),
               !companionPkgs.isEmpty {
                resolvedPkgs = companionPkgs
            } else {
                resolvedPkgs = try await client.listInstalledThirdPartyPackages(serial: serial)
            }
            guard isCurrent() else { return }
            session.installedPackages = Dictionary(
                resolvedPkgs.map { ($0.packageName, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            await refreshInstalledFDroidMatches(for: session)

            if resolvedPing != nil {
                await sync(session, silent: true)
            }
            guard isCurrent() else { return }
            session.inspectionState.succeed(resolvedProps)
            await onSessionInspected?(session)
            await refreshCompanionAvailability(for: session)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            Self.logger.error("Failed to inspect device: \(error.localizedDescription, privacy: .public)")
            let message = "Failed to inspect device: \(error.localizedDescription)"
            session.inspectionState.fail(message)
            if session === activeSession {
                alerts.errorMessage = message
            }
        }
    }

    public func refreshInstalledFDroidMatches() async {
        for session in readySessions {
            await refreshInstalledFDroidMatches(for: session)
        }
    }

    private func refreshInstalledFDroidMatches(for session: DeviceSession) async {
        let packageNames = Array(session.installedPackages.keys)
        guard !packageNames.isEmpty else {
            session.installedFDroidMatches = [:]
            return
        }
        session.installedFDroidMatches = (try? await container.store.fdroidMatches(forPackages: packageNames)) ?? [:]
    }

    // MARK: - Companion

    public func refreshCompanionAvailability(for session: DeviceSession) async {
        guard session.isReady else { return }
        session.companionAvailabilityState.beginLoading()
        let service = container.makeCompanionInstallerService(
            repoSlug: companionRepoSlug,
            overrideADBPath: effectiveADBOverridePath
        )
        do {
            let availability = try await service.checkAvailability(
                installed: session.installedPackages[CompanionSyncClient.companionPackageName],
                supportedABIs: session.supportedABIs
            )
            session.companionAvailabilityState.succeed(availability)
        } catch {
            session.companionAvailabilityState = .error(
                "Could not check Companion updates: \(error.localizedDescription)"
            )
        }
    }

    public func installOrUpdateCompanionApp() async {
        guard let session = activeSession else {
            alerts.showingUSBOnboarding = true
            return
        }
        guard !session.isInstallingCompanion else { return }
        session.isInstallingCompanion = true
        alerts.errorMessage = nil
        alerts.activeDiagnostic = nil
        alerts.statusMessage = "Installing Teleporter Companion on \(session.displayName) from GitHub Releases…"
        defer {
            session.isInstallingCompanion = false
            session.installStages.removeValue(forKey: CompanionInstallerService.trackedAppId)
        }

        let service = container.makeCompanionInstallerService(
            repoSlug: companionRepoSlug,
            overrideADBPath: effectiveADBOverridePath
        )
        do {
            let inspection = try await service.installOrUpdate(
                serial: session.serial,
                deviceProperties: session.deviceProperties,
                installed: session.installedPackages[CompanionSyncClient.companionPackageName],
                onStage: { [weak session] stage in
                    Task { @MainActor [weak session] in
                        session?.installStages[CompanionInstallerService.trackedAppId] = stage
                    }
                },
                confirmTOFU: { [weak alerts] decision in
                    guard let alerts else { return false }
                    return await alerts.requestTOFUApproval(displayName: "Teleporter Companion", decision: decision)
                }
            )
            alerts.statusMessage = "Installed Teleporter Companion v\(inspection.manifest.versionName ?? ""). Syncing repos…"
            await refresh(session)
            if session.companionPing != nil {
                await sync(session, silent: false)
            }
        } catch let err as APKInstallError where err == .tofuRejected {
            alerts.statusMessage = nil
        } catch {
            alerts.presentError(
                error,
                packageName: CompanionSyncClient.companionPackageName,
                on: session
            )
        }
    }

    /// Syncs settings with the selected phone, reporting the outcome.
    public func syncWithCompanion() async {
        guard let activeSession else {
            alerts.showingUSBOnboarding = true
            return
        }
        await sync(activeSession, silent: false)
    }

    private func sync(_ session: DeviceSession, silent: Bool) async {
        guard session.isReady, !silent || session.companionPing != nil else { return }
        if session.isSyncingCompanion {
            if silent {
                session.needsFollowUpSync = true
            }
            return
        }

        session.isSyncingCompanion = true
        session.companionSyncState.beginLoading()
        if !silent {
            alerts.errorMessage = nil
        }
        defer {
            session.isSyncingCompanion = false
            if session.needsFollowUpSync {
                session.needsFollowUpSync = false
                scheduleAutomaticSync(of: session)
            }
        }

        let syncClient = container.makeCompanionSyncClient(effectiveADBOverridePath)
        do {
            let result = try await syncClient.reconcileAndSync(serial: session.serial, store: container.store)
            session.companionSyncState.succeed(result)
            if result.didChangeLocal {
                // Pass on what this phone changed to the others.
                scheduleAutomaticCompanionSync(except: session)
            }
            if result.didChangeLocal || !silent {
                await onLocalConfigChangedFromCompanion?()
            }
            if !silent {
                alerts.statusMessage = "Synced \(result.mergedConfig.fdroidRepos.count) F-Droid repo(s) & \(result.mergedConfig.gitReleaseApps.count) Git repo(s) with \(session.displayName)."
            }
        } catch {
            let message = "Companion sync failed: \(error)"
            session.companionSyncState.fail(message)
            if silent {
                Self.logger.warning("Automatic Companion sync failed: \(String(describing: error), privacy: .public)")
            } else {
                alerts.errorMessage = message
            }
        }
    }

    /// Sends settings changes to every connected phone, apart from the one they came from.
    public func scheduleAutomaticCompanionSync(except source: DeviceSession? = nil) {
        for session in readySessions where session !== source {
            scheduleAutomaticSync(of: session)
        }
    }

    private func scheduleAutomaticSync(of session: DeviceSession) {
        guard session.isReady, session.companionPing != nil else { return }
        session.autoSyncTask?.cancel()
        let delay = autoSyncDebounceInterval
        session.autoSyncTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.sync(session, silent: true)
        }
    }

    // MARK: - ADB Server & Lifecycle

    public func restartADBServer() async {
        let client = container.makeADBClient(effectiveADBOverridePath)
        try? await client.restartServer()
        startMonitoringDevices()
    }

    public func shutdown() {
        deviceTrackingTask?.cancel()
        deviceTrackingTask = nil
        adbPathDebounceTask?.cancel()
        adbPathDebounceTask = nil
        for session in sessions.values {
            session.cancelTasks()
        }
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
}
