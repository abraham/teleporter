import Foundation
import Observation
import os
import TeleporterCore

public enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case updates = "Updates"
    case fdroidCatalog = "F-Droid Catalog"
    case gitRepos = "GitHub / Git Repos"
    case installed = "Installed"
    case sourcesSettings = "Sources & Settings"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .updates: return "arrow.down.circle"
        case .fdroidCatalog: return "square.grid.2x2"
        case .gitRepos: return "shippingbox"
        case .installed: return "iphone"
        case .sourcesSettings: return "gearshape"
        }
    }
}

private final class OneShotContinuation<T: Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<CheckedContinuation<T, Never>?>
    private let fallbackValue: T

    init(_ continuation: CheckedContinuation<T, Never>, fallbackValue: T) {
        self.storage = OSAllocatedUnfairLock(initialState: continuation)
        self.fallbackValue = fallbackValue
    }

    @discardableResult
    func resume(returning value: T) -> Bool {
        let continuation = storage.withLock { stored -> CheckedContinuation<T, Never>? in
            let current = stored
            stored = nil
            return current
        }
        guard let continuation else { return false }
        continuation.resume(returning: value)
        return true
    }

    deinit {
        resume(returning: fallbackValue)
    }
}

@MainActor
final class PendingTOFURequest: Identifiable {
    let id = UUID()
    let displayName: String
    let packageName: String
    let versionName: String
    let versionCode: Int64
    let signerSha256: String
    let signingSchemeVersion: Int

    private let continuationBox: OneShotContinuation<Bool>
    private var onComplete: (@MainActor (UUID) -> Void)?

    init(
        displayName: String,
        packageName: String,
        versionName: String,
        versionCode: Int64,
        signerSha256: String,
        signingSchemeVersion: Int,
        continuation: CheckedContinuation<Bool, Never>,
        onComplete: @escaping @MainActor (UUID) -> Void
    ) {
        self.displayName = displayName
        self.packageName = packageName
        self.versionName = versionName
        self.versionCode = versionCode
        self.signerSha256 = signerSha256
        self.signingSchemeVersion = signingSchemeVersion
        self.continuationBox = OneShotContinuation(continuation, fallbackValue: false)
        self.onComplete = onComplete
    }

    func resolve(_ approved: Bool) {
        guard continuationBox.resume(returning: approved) else { return }
        let complete = onComplete
        onComplete = nil
        complete?(id)
    }
}

@MainActor
@Observable
final class AppState {
    private static let logger = Logger(subsystem: "studio.teleporter.app", category: "AppState")

    static let appVersion: String = TeleporterVersion.current()

    static let officialFDroidRepo = FDroidRepoConfig(
        id: "fdroid-official",
        name: "F-Droid",
        url: "https://f-droid.org/repo",
        fingerprintSha256: "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
        enabled: true,
        priority: 0
    )

    // Navigation
    var selectedSection: SidebarSection = .fdroidCatalog

    // ADB & Connected Device
    var adbOverridePath: String = UserDefaults.standard.string(forKey: "adbOverridePath") ?? "" {
        didSet {
            guard oldValue != adbOverridePath else { return }
            UserDefaults.standard.set(adbOverridePath, forKey: "adbOverridePath")
            scheduleADBPathRefresh()
        }
    }
    var companionRepoSlug: String = UserDefaults.standard.string(forKey: "companionRepoSlug")
        ?? "\(CompanionReleaseSource.defaultOwner)/\(CompanionReleaseSource.defaultRepo)" {
        didSet {
            UserDefaults.standard.set(companionRepoSlug, forKey: "companionRepoSlug")
        }
    }
    var resolvedADBPath: String?
    var connectedDevices: [ADBDevice] = []
    private var suppressDeviceSelectionRefresh = false
    var selectedDeviceSerial: String? {
        didSet {
            if !suppressDeviceSelectionRefresh && oldValue != selectedDeviceSerial {
                scheduleSelectedDeviceRefresh()
            }
        }
    }
    var deviceProperties: AndroidDeviceProperties?
    var companionPing: CompanionPingResult?
    var companionAvailability: CompanionAvailability?
    var isSyncingCompanion = false
    var isInstallingCompanion = false
    var installedPackages: [String: InstalledPackageInfo] = [:]
    var isLoadingDevice = false

    // F-Droid Catalog
    var fdroidRepos: [StoredFDroidRepo] = []
    var searchQuery: String = "" {
        didSet {
            guard oldValue != searchQuery else { return }
            scheduleCatalogSearch(debounced: true, reloadCategories: false)
        }
    }
    var selectedCategory: String? = nil {
        didSet {
            guard oldValue != selectedCategory else { return }
            scheduleCatalogSearch(debounced: false, reloadCategories: false)
        }
    }
    var selectedFDroidRepoId: String? = nil {
        didSet {
            guard oldValue != selectedFDroidRepoId else { return }
            scheduleCatalogSearch(debounced: false, reloadCategories: true)
        }
    }
    var categories: [String] = []
    var catalogApps: [StoredFDroidApp] = []
    var selectedFDroidAppId: String? = nil {
        didSet { reloadSelectedFDroidVersions() }
    }
    var selectedFDroidAppVersions: [FDroidPackageVersion] = []
    var selectedFDroidVersionSha256: String? = nil
    var isSyncingFDroid = false

    // GitHub / Git Releases
    var gitApps: [StoredGitReleaseApp] = []
    var selectedGitAppId: String? = nil
    var selectedGitReleaseIdByApp: [String: String] = [:]
    var selectedGitAssetIdByApp: [String: String] = [:]
    var isRefreshingGitRepos = false
    var showingAddGitRepoSheet = false

    // Updates diff report & Update All batch queue
    var updateReport: UpdateDiffReport = UpdateDiffReport()
    var selectedUpdateId: String? = nil
    var batchProgress: BatchUpdateProgress? = nil
    private var batchCancellation: BatchUpdateCancellation?

    // Installed apps source resolution & ignores
    var ignoredPackages: Set<String> = []
    var installedFDroidMatches: [String: InstalledFDroidMatch] = [:]
    var selectedInstalledPackageName: String? = nil

    enum InstalledAppSource: Equatable {
        case gitHub(StoredGitReleaseApp)
        case fdroid(InstalledFDroidMatch)
        case adbSideloaded
        case googlePlay
        case sideloaded

        var isManaged: Bool {
            switch self {
            case .gitHub, .fdroid: return true
            case .adbSideloaded, .googlePlay, .sideloaded: return false
            }
        }

        var badgeLabel: String {
            switch self {
            case let .gitHub(app): return "GitHub (\(app.config.owner)/\(app.config.repo))"
            case let .fdroid(match): return match.repo.name
            case .adbSideloaded: return "ADB Sideloaded"
            case .googlePlay: return "Google Play"
            case .sideloaded: return "Sideloaded"
            }
        }
    }

    var selectedInstalledPackage: InstalledPackageInfo? {
        guard let pkg = selectedInstalledPackageName else { return nil }
        return installedPackages[pkg]
    }

    func resolvedSource(for pkg: InstalledPackageInfo) -> InstalledAppSource {
        if let git = gitApps.first(where: { $0.config.pinnedPackageName == pkg.packageName }) {
            return .gitHub(git)
        }
        if let match = installedFDroidMatches[pkg.packageName] {
            let signerCompatible = pkg.signerSha256s.isEmpty
                || match.signerSha256s.isEmpty
                || match.signerSha256s.contains(where: { pkg.matchesSigner($0) })
            if signerCompatible {
                return .fdroid(match)
            }
        }
        if pkg.isADBSideloaded {
            return .adbSideloaded
        }
        if pkg.installerPackageName == "com.android.vending" {
            return .googlePlay
        }
        return .sideloaded
    }

    func displayName(forPackage packageName: String) -> String {
        if let git = gitApps.first(where: { $0.config.pinnedPackageName == packageName }) {
            return git.config.displayName
        }
        if let match = installedFDroidMatches[packageName] {
            return match.app.name
        }
        return packageName
    }

    func openInFDroidCatalog(_ app: StoredFDroidApp) {
        selectedSection = .fdroidCatalog
        selectedFDroidRepoId = nil
        selectedCategory = nil
        searchQuery = app.packageName
        reloadCatalogApps()
        selectedFDroidAppId = app.id
    }

    func openInGitRepos(_ app: StoredGitReleaseApp) {
        selectedSection = .gitRepos
        selectedGitAppId = app.id
    }

    var selectedUpdate: AvailableUpdate? {
        guard let id = selectedUpdateId else { return nil }
        if let match = updateReport.eligibleUpdates.first(where: { $0.id == id }) {
            return match
        }
        if let match = updateReport.disabledAppUpdates.first(where: { $0.id == id }) {
            return match
        }
        return batchProgress?.items.first(where: { $0.update.id == id })?.update
    }

    // Status / Feedback
    var statusMessage: String?
    var errorMessage: String?
    var activeDiagnostic: ErrorDiagnostic?
    var showingUSBOnboarding = false
    var pendingUninstallPackage: String?
    var activeInstallStages: [String: APKInstallStage] = [:]
    var pendingTOFURequest: PendingTOFURequest? {
        didSet {
            if let previous = oldValue, previous.id != pendingTOFURequest?.id {
                previous.resolve(false)
            }
        }
    }
    private var tofuRequestQueue: [PendingTOFURequest] = []
    private var pendingReinstallAction: (() async -> Void)?

    var usbReadiness: USBReadinessState {
        USBReadinessEvaluator.evaluate(
            adbPath: resolvedADBPath,
            devices: connectedDevices,
            selectedSerial: selectedDeviceSerial,
            properties: deviceProperties
        )
    }

    // Keychain PAT state (never holds token longer than needed)
    var hasGitHubToken = false

    // Core services
    let store: CatalogStore
    let iconCache: IconCache
    let screenshotCache: IconCache
    let downloadManager: APKDownloadManager
    private let fdroidClient = FDroidRepoClient()
    private let tokenStore = KeychainTokenStore()
    private var deviceTrackingTask: Task<Void, Never>?
    private var deviceRefreshTask: Task<Void, Never>?
    private var catalogSearchTask: Task<Void, Never>?
    private var adbPathDebounceTask: Task<Void, Never>?
    private var autoSyncTask: Task<Void, Never>?
    private var needsFollowUpAutoSync = false

    var selectedDevice: ADBDevice? {
        guard let serial = selectedDeviceSerial else { return connectedDevices.first }
        return connectedDevices.first(where: { $0.serial == serial }) ?? connectedDevices.first
    }

    var activeSupportedABIs: [String] {
        if let abis = deviceProperties?.supportedABIs, !abis.isEmpty {
            return abis
        }
        return ["arm64-v8a"]
    }

    var selectedFDroidApp: StoredFDroidApp? {
        guard let id = selectedFDroidAppId else { return nil }
        return catalogApps.first(where: { $0.id == id })
    }

    var selectedGitApp: StoredGitReleaseApp? {
        guard let id = selectedGitAppId else { return nil }
        return gitApps.first(where: { $0.id == id })
    }

    init() {
        let baseAppSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let appSupport = baseAppSupport.appendingPathComponent("studio.teleporter.app", isDirectory: true)
        let dbURL = appSupport.appendingPathComponent("catalog.sqlite")

        let baseCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let caches = baseCaches.appendingPathComponent("studio.teleporter.app", isDirectory: true)

        let database: AppDatabase
        var dbFallbackWarning: String?
        do {
            database = try AppDatabase.open(at: dbURL)
        } catch {
            Self.logger.error("Failed to open on-disk catalog database: \(error.localizedDescription, privacy: .public)")
            dbFallbackWarning = "Could not open catalog database on disk (\(error.localizedDescription)). Running in temporary in-memory mode; changes will not persist across relaunch."
            database = try! AppDatabase.inMemory()
        }

        self.store = CatalogStore(database: database)
        self.iconCache = IconCache(cacheDirectory: caches.appendingPathComponent("icons", isDirectory: true))
        self.screenshotCache = IconCache(
            cacheDirectory: caches.appendingPathComponent("screenshots", isDirectory: true),
            maxIconBytes: 8 * 1024 * 1024,
            maxMemoryEntries: 64,
            maxDiskBytes: 128 * 1024 * 1024
        )
        self.downloadManager = APKDownloadManager(cacheDirectory: caches.appendingPathComponent("apks", isDirectory: true))

        refreshADBPath()
        seedDefaultsIfNeeded()
        reloadAllFromStore()
        refreshTokenStatus()
        if let dbFallbackWarning {
            errorMessage = dbFallbackWarning
        }
    }

    func shutdown() {
        deviceTrackingTask?.cancel()
        deviceTrackingTask = nil
        deviceRefreshTask?.cancel()
        deviceRefreshTask = nil
        catalogSearchTask?.cancel()
        catalogSearchTask = nil
        adbPathDebounceTask?.cancel()
        adbPathDebounceTask = nil
        autoSyncTask?.cancel()
        autoSyncTask = nil
        needsFollowUpAutoSync = false
        batchCancellation?.cancel()

        pendingTOFURequest?.resolve(false)
        let queued = tofuRequestQueue
        tofuRequestQueue.removeAll()
        for request in queued {
            request.resolve(false)
        }
    }

    func startMonitoringDevices() {
        deviceTrackingTask?.cancel()
        guard resolvedADBPath != nil else { return }

        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let client = ADBClient(executor: ADBProcessRunner(overrideADBPath: overridePath), overrideADBPath: overridePath)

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
                self.deviceProperties = nil
                self.installedPackages = [:]
            }
        }
    }

    private func scheduleADBPathRefresh() {
        adbPathDebounceTask?.cancel()
        adbPathDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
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
            guard let self else { return }
            await self.refreshSelectedDeviceDetails()
        }
    }

    private func scheduleCatalogSearch(debounced: Bool, reloadCategories: Bool) {
        catalogSearchTask?.cancel()
        let query = searchQuery
        let repoId = selectedFDroidRepoId
        let category = selectedCategory

        catalogSearchTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(for: .milliseconds(180))
            }
            guard !Task.isCancelled, let self else { return }

            do {
                async let appsTask = self.store.searchFDroidAppsAsync(
                    query: query,
                    repoId: repoId,
                    category: category,
                    limit: 250
                )
                let fetchedApps = try await appsTask
                let fetchedCategories: [String]? = reloadCategories
                    ? try await self.store.listCategoriesAsync(repoId: repoId)
                    : nil

                guard !Task.isCancelled else { return }
                self.catalogApps = fetchedApps
                if let fetchedCategories {
                    self.categories = fetchedCategories
                }
                self.reloadSelectedFDroidVersions()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = "Catalog search error: \(error.localizedDescription)"
            }
        }
    }

    func refreshADBPath() {
        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        resolvedADBPath = ADBLocator.locate(overridePath: overridePath)
    }

    func refreshSelectedDeviceDetails() async {
        guard let device = selectedDevice, device.state.isReady else {
            deviceProperties = nil
            companionPing = nil
            installedPackages = [:]
            return
        }

        isLoadingDevice = true
        defer { isLoadingDevice = false }

        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let runner = ADBProcessRunner(overrideADBPath: overridePath)
        let client = ADBClient(executor: runner, overrideADBPath: overridePath)
        let syncClient = CompanionSyncClient(executor: runner)

        do {
            async let propsTask = client.readDeviceProperties(serial: device.serial)
            async let pingTask = syncClient.ping(serial: device.serial)
            let resolvedProps = try await propsTask
            let resolvedPing = (try? await pingTask) ?? nil
            guard !Task.isCancelled else { return }
            self.deviceProperties = resolvedProps
            self.companionPing = resolvedPing

            // Prefer fast Companion getInstalledPackages (<100 ms), which also reconciles Companion's
            // pending updates and notifications; fall back to ADB dumpsys package if unavailable.
            let resolvedPkgs: [InstalledPackageInfo]
            if resolvedPing != nil,
               let companionPkgs = try? await syncClient.getInstalledPackages(serial: device.serial),
               !companionPkgs.isEmpty {
                resolvedPkgs = companionPkgs
            } else {
                resolvedPkgs = try await client.listInstalledThirdPartyPackages(serial: device.serial)
            }
            guard !Task.isCancelled else { return }
            self.installedPackages = Dictionary(uniqueKeysWithValues: resolvedPkgs.map { ($0.packageName, $0) })
            refreshInstalledFDroidMatches()

            if resolvedPing != nil {
                await syncWithCompanion(silent: true)
            }
            guard !Task.isCancelled else { return }
            recomputeUpdateReport()
            await refreshCompanionAvailability()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            Self.logger.error("Failed to inspect device: \(error.localizedDescription, privacy: .public)")
            self.errorMessage = "Failed to inspect device: \(error.localizedDescription)"
        }
    }

    private func makeCompanionInstallerService() -> CompanionInstallerService {
        let parts = companionRepoSlug
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
        let source = CompanionReleaseSource(
            owner: parts.count == 2 ? parts[0] : CompanionReleaseSource.defaultOwner,
            repo: parts.count == 2 ? parts[1] : CompanionReleaseSource.defaultRepo
        )
        return CompanionInstallerService(
            source: source,
            releaseProvider: GitHubReleaseProvider(tokenStore: tokenStore),
            installCoordinator: makeInstallCoordinator(),
            catalogStore: store
        )
    }

    func refreshCompanionAvailability() async {
        guard selectedDevice?.state.isReady == true else {
            companionAvailability = nil
            return
        }
        let service = makeCompanionInstallerService()
        let installedCompanion = installedPackages[CompanionSyncClient.companionPackageName]
        companionAvailability = try? await service.checkAvailability(
            installed: installedCompanion,
            supportedABIs: activeSupportedABIs
        )
    }

    func installOrUpdateCompanionApp() async {
        guard let device = selectedDevice, device.state.isReady else {
            showingUSBOnboarding = true
            return
        }
        guard !isInstallingCompanion else { return }
        isInstallingCompanion = true
        errorMessage = nil
        activeDiagnostic = nil
        statusMessage = "Installing Teleporter Companion from GitHub Releases…"
        defer {
            isInstallingCompanion = false
            activeInstallStages.removeValue(forKey: CompanionInstallerService.trackedAppId)
        }

        let service = makeCompanionInstallerService()
        let installedCompanion = installedPackages[CompanionSyncClient.companionPackageName]
        do {
            let inspection = try await service.installOrUpdate(
                serial: device.serial,
                deviceProperties: deviceProperties,
                installed: installedCompanion,
                onStage: { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.activeInstallStages[CompanionInstallerService.trackedAppId] = stage
                    }
                },
                confirmTOFU: { [weak self] decision in
                    guard let self else { return false }
                    return await self.requestTOFUApproval(displayName: "Teleporter Companion", decision: decision)
                }
            )
            statusMessage = "Installed Teleporter Companion v\(inspection.manifest.versionName ?? ""). Syncing repos…"
            await refreshSelectedDeviceDetails()
            if companionPing != nil {
                await syncWithCompanion()
            }
        } catch let err as APKInstallError where err == .tofuRejected {
            statusMessage = nil
        } catch {
            let diagnostic = ErrorDiagnosticMapper.map(error, packageName: CompanionSyncClient.companionPackageName)
            activeDiagnostic = diagnostic
            errorMessage = diagnostic.message
            statusMessage = nil
        }
    }

    func syncWithCompanion(silent: Bool = false) async {
        guard let device = selectedDevice, device.state.isReady else {
            if !silent {
                showingUSBOnboarding = true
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
        if !silent {
            errorMessage = nil
        }
        defer {
            isSyncingCompanion = false
            if needsFollowUpAutoSync {
                needsFollowUpAutoSync = false
                scheduleAutomaticCompanionSync()
            }
        }

        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let syncClient = CompanionSyncClient(executor: ADBProcessRunner(overrideADBPath: overridePath))
        do {
            let result = try await syncClient.reconcileAndSync(serial: device.serial, store: store)
            if result.didChangeLocal || !silent {
                reloadAllFromStore()
            }
            if !silent {
                statusMessage = "Synced \(result.mergedConfig.fdroidRepos.count) F-Droid repo(s) & \(result.mergedConfig.gitReleaseApps.count) Git repo(s) with Teleporter Companion."
            }
        } catch {
            if silent {
                Self.logger.warning("Automatic Companion sync failed: \(String(describing: error), privacy: .public)")
            } else {
                errorMessage = "Companion sync failed: \(error)"
            }
        }
    }

    private func scheduleAutomaticCompanionSync() {
        guard selectedDevice?.state.isReady == true, companionPing != nil else { return }
        autoSyncTask?.cancel()
        autoSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            await self.syncWithCompanion(silent: true)
        }
    }

    func recomputeUpdateReport() {
        guard !installedPackages.isEmpty else {
            updateReport = UpdateDiffReport()
            return
        }
        let engine = UpdateDiffEngine(catalogStore: store)
        updateReport = (try? engine.computeReport(
            installedPackages: installedPackages,
            deviceProperties: deviceProperties
        )) ?? UpdateDiffReport()
    }

    func reloadAllFromStore() {
        do {
            fdroidRepos = try store.listFDroidRepos()
            categories = try store.listCategories(repoId: selectedFDroidRepoId)
            gitApps = try store.listGitReleaseApps()
            ignoredPackages = Set(try store.listIgnoredPackages())
            refreshInstalledFDroidMatches()
            reloadCatalogApps()
            recomputeUpdateReport()
        } catch {
            errorMessage = "Database error: \(error.localizedDescription)"
        }
    }

    func refreshInstalledFDroidMatches() {
        guard !installedPackages.isEmpty else {
            installedFDroidMatches = [:]
            return
        }
        installedFDroidMatches = (try? store.fdroidMatches(forPackages: Array(installedPackages.keys))) ?? [:]
    }

    func reloadCatalogApps() {
        do {
            catalogApps = try store.searchFDroidApps(
                query: searchQuery,
                repoId: selectedFDroidRepoId,
                category: selectedCategory,
                limit: 250
            )
            categories = try store.listCategories(repoId: selectedFDroidRepoId)
            reloadSelectedFDroidVersions()
        } catch {
            errorMessage = "Catalog search error: \(error.localizedDescription)"
        }
    }

    func reloadSelectedFDroidVersions() {
        guard let app = selectedFDroidApp else {
            selectedFDroidAppVersions = []
            selectedFDroidVersionSha256 = nil
            return
        }
        do {
            let versions = try store.versions(forPackage: app.packageName, repoId: app.repoId)
            selectedFDroidAppVersions = versions
            if let current = selectedFDroidVersionSha256, versions.contains(where: { $0.sha256 == current }) {
                return
            }
            let best = FDroidVersionSelector.bestCompatible(
                from: versions,
                for: deviceProperties,
                matchingInstalled: installedPackages[app.packageName]
            ) ?? FDroidVersionSelector.bestCompatible(from: versions, for: deviceProperties)
            selectedFDroidVersionSha256 = (best ?? versions.first)?.sha256
        } catch {
            selectedFDroidAppVersions = []
        }
    }

    func iconURL(for app: StoredFDroidApp) -> URL? {
        guard let iconPath = app.iconPath, !iconPath.isEmpty,
              let repo = fdroidRepos.first(where: { $0.id == app.repoId }) else {
            return nil
        }
        let cleanBase = repo.config.url.hasSuffix("/") ? String(repo.config.url.dropLast()) : repo.config.url
        let cleanPath = iconPath.hasPrefix("/") ? iconPath : "/\(iconPath)"
        return URL(string: cleanBase + cleanPath)
    }

    func screenshotURLs(for app: StoredFDroidApp) -> [URL] {
        guard !app.screenshots.isEmpty,
              let repo = fdroidRepos.first(where: { $0.id == app.repoId }) else {
            return []
        }
        let cleanBase = repo.config.url.hasSuffix("/") ? String(repo.config.url.dropLast()) : repo.config.url
        return app.screenshots.compactMap { path in
            guard !path.isEmpty else { return nil }
            let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
            return URL(string: cleanBase + cleanPath)
        }
    }

    func toggleFDroidRepo(id: String, enabled: Bool) {
        guard var config = fdroidRepos.first(where: { $0.id == id })?.config else { return }
        config.enabled = enabled
        do {
            try store.upsertFDroidRepo(config)
            reloadAllFromStore()
            scheduleAutomaticCompanionSync()
        } catch {
            errorMessage = "Failed to update F-Droid repository: \(error.localizedDescription)"
        }
    }

    func addFDroidRepo(name: String, url: String, fingerprint: String) throws {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedURL.hasPrefix("https://"), URL(string: trimmedURL) != nil else {
            throw FDroidError.invalidRepositoryURL(trimmedURL)
        }
        guard let normalizedFP = try FingerprintValidator.validateOptional(fingerprint) else {
            throw GitRepoOnboardingError.invalidExpectedFingerprint(fingerprint)
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "fdroid-\(UUID().uuidString.prefix(8).lowercased())"
        let config = FDroidRepoConfig(
            id: id,
            name: cleanName.isEmpty ? (URL(string: trimmedURL)?.host ?? "Custom F-Droid Repo") : cleanName,
            url: trimmedURL,
            fingerprintSha256: normalizedFP,
            enabled: true,
            priority: fdroidRepos.count
        )
        try store.upsertFDroidRepo(config)
        reloadAllFromStore()
        scheduleAutomaticCompanionSync()
    }

    func deleteFDroidRepo(id: String) {
        do {
            try store.deleteFDroidRepo(id: id)
            if selectedFDroidRepoId == id {
                selectedFDroidRepoId = nil
            }
            reloadAllFromStore()
            scheduleAutomaticCompanionSync()
        } catch {
            errorMessage = "Failed to remove F-Droid repository: \(error.localizedDescription)"
        }
    }

    func syncFDroidRepos() async {
        guard !isSyncingFDroid else { return }
        isSyncingFDroid = true
        errorMessage = nil
        statusMessage = "Syncing F-Droid repositories…"
        defer { isSyncingFDroid = false }

        do {
            let repos = try store.listFDroidRepos().filter(\.config.enabled)
            var updatedCount = 0
            for repo in repos {
                let prevState = try store.fdroidSyncState(for: repo.id)
                let result = try await fdroidClient.sync(repo: repo.config, previousState: prevState)
                if case let .updated(index, rawV2, _) = result {
                    try await store.saveFDroidIndexAsync(index, for: repo.id, rawIndexV2Data: rawV2)
                    updatedCount += 1
                }
            }
            reloadAllFromStore()
            statusMessage = updatedCount > 0 ? "Synced \(updatedCount) F-Droid repository index(es)." : "F-Droid repositories are up to date."
        } catch {
            errorMessage = "F-Droid sync failed: \(error)"
            statusMessage = nil
        }
    }

    func previewGitRepo(
        input: String,
        includePrereleases: Bool,
        assetFilterRegex: String?
    ) async throws -> GitRepoPreview {
        let provider = GitHubReleaseProvider(tokenStore: tokenStore)
        let service = GitRepoOnboardingService(githubProvider: provider)
        return try await service.preview(
            input: input,
            includePrereleases: includePrereleases,
            supportedABIs: activeSupportedABIs,
            assetFilterRegex: assetFilterRegex
        )
    }

    func commitGitRepo(
        from preview: GitRepoPreview,
        displayName: String,
        selectedAssetId: String?,
        assetFilterRegex: String,
        includePrereleases: Bool,
        expectedCertFingerprint: String
    ) throws {
        let provider = GitHubReleaseProvider(tokenStore: tokenStore)
        let service = GitRepoOnboardingService(githubProvider: provider)
        let config = try service.buildConfig(
            from: preview,
            displayName: displayName,
            assetFilterRegex: assetFilterRegex,
            includePrereleases: includePrereleases,
            expectedCertFingerprint: expectedCertFingerprint
        )
        try store.upsertGitReleaseApp(config)
        // Seed the already-fetched releases + ETag so we don't make a duplicate GitHub API call.
        let seededReleases = preview.recentReleases.isEmpty
            ? preview.latestRelease.map { [$0] }
            : preview.recentReleases
        try store.updateGitReleaseCache(id: config.id, etag: preview.etag, releases: seededReleases)
        if let selectedAssetId {
            selectedGitAssetIdByApp[config.id] = selectedAssetId
        }
        reloadAllFromStore()
        selectedSection = .gitRepos
        selectedGitAppId = config.id
        if let tag = preview.latestRelease?.tagName {
            statusMessage = "Added \(config.displayName) (\(tag))."
        } else {
            statusMessage = "Added \(config.displayName)."
        }
        scheduleAutomaticCompanionSync()
    }

    func recordGitInstallPin(
        appId: String,
        apk: APKInspectionResult,
        release: GitRelease
    ) {
        guard let signer = apk.primarySignerSha256 else { return }
        do {
            try store.updateGitInstallPin(
                id: appId,
                packageName: apk.manifest.packageName,
                signerSha256: signer,
                tag: release.tagName,
                releaseId: release.id,
                versionCode: Int(apk.manifest.versionCode)
            )
            reloadAllFromStore()
            scheduleAutomaticCompanionSync()
        } catch {
            errorMessage = "Failed to save TOFU pin: \(error.localizedDescription)"
        }
    }

    func deleteGitRepo(id: String) {
        do {
            try store.deleteGitReleaseApp(id: id)
            if selectedGitAppId == id {
                selectedGitAppId = nil
            }
            reloadAllFromStore()
            scheduleAutomaticCompanionSync()
        } catch {
            errorMessage = "Failed to delete repository: \(error.localizedDescription)"
        }
    }

    func updateGitRepoSettings(id: String, assetFilterRegex: String?, includePrereleases: Bool) {
        guard var existing = gitApps.first(where: { $0.id == id })?.config else { return }
        let trimmed = assetFilterRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        existing.assetFilterRegex = (trimmed?.isEmpty == false) ? trimmed : nil
        existing.includePrereleases = includePrereleases
        do {
            try store.upsertGitReleaseApp(existing)
            reloadAllFromStore()
            scheduleAutomaticCompanionSync()
        } catch {
            errorMessage = "Failed to update repo settings: \(error.localizedDescription)"
        }
    }

    func refreshGitRepos() async {
        guard !isRefreshingGitRepos else { return }
        isRefreshingGitRepos = true
        defer { isRefreshingGitRepos = false }

        for app in gitApps where app.config.enabled {
            await refreshGitRepo(id: app.id)
        }
    }

    func refreshGitRepo(id: String) async {
        guard let stored = gitApps.first(where: { $0.id == id }) else { return }
        let host = URL(string: stored.config.repoUrl)?.host?.lowercased()
        guard stored.config.provider == .github, host == "github.com" else {
            statusMessage = "Only github.com repositories are supported in v1."
            return
        }

        errorMessage = nil
        let provider = GitHubReleaseProvider(tokenStore: tokenStore)
        do {
            let fetched = try await provider.fetchRecentReleases(
                owner: stored.config.owner,
                repo: stored.config.repo,
                includePrereleases: stored.config.includePrereleases,
                limit: 10,
                etag: stored.etag
            )
            switch fetched {
            case let .notModified(etag, _):
                try store.updateGitReleaseCache(id: id, etag: etag, releases: nil)
                statusMessage = "\(stored.config.displayName) is unchanged (304)."
            case let .releases(releases, etag, _):
                try store.updateGitReleaseCache(id: id, etag: etag, releases: releases)
                if let latest = releases.first {
                    statusMessage = "Loaded \(releases.count) release(s) for \(stored.config.displayName) (latest \(latest.tagName))."
                }
            }
            reloadAllFromStore()
        } catch {
            errorMessage = "Failed to check \(stored.config.displayName): \(error)"
        }
    }

    private func makeInstallCoordinator() -> APKInstallCoordinator {
        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let client = ADBClient(executor: ADBProcessRunner(overrideADBPath: overridePath), overrideADBPath: overridePath)
        return APKInstallCoordinator(
            downloadManager: downloadManager,
            adbClient: client,
            catalogStore: store
        )
    }

    func restartADBServer() async {
        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let runner = ADBProcessRunner(overrideADBPath: overridePath)
        _ = try? await runner.run(arguments: ["kill-server"])
        _ = try? await runner.run(arguments: ["start-server"])
        startMonitoringDevices()
    }

    func refreshAllSourcesAndDevice() async {
        await syncFDroidRepos()
        await refreshGitRepos()
        await refreshSelectedDeviceDetails()
    }

    func setIgnored(_ ignored: Bool, for packageName: String) {
        do {
            try store.setIgnored(ignored, packageName: packageName)
            if ignored {
                ignoredPackages.insert(packageName)
                statusMessage = "Ignored updates for \(packageName)."
            } else {
                ignoredPackages.remove(packageName)
                statusMessage = "Resumed updates for \(packageName)."
            }
            recomputeUpdateReport()
            scheduleAutomaticCompanionSync()
        } catch {
            errorMessage = "Failed to update ignore state for \(packageName): \(error.localizedDescription)"
        }
    }

    func ignoreUpdates(for packageName: String) {
        setIgnored(true, for: packageName)
    }

    func updateAllEligible() async {
        await runBatchUpdates(updateReport.eligibleUpdates)
    }

    func retryFailedBatchUpdates() async {
        guard let failed = batchProgress?.failedUpdates, !failed.isEmpty else { return }
        await runBatchUpdates(failed)
    }

    func cancelBatchUpdate() {
        batchCancellation?.cancel()
        if let current = batchProgress {
            batchProgress = BatchUpdateProgress(
                items: current.items,
                isRunning: current.isRunning,
                isCancelling: true
            )
        }
    }

    func runBatchUpdates(_ updates: [AvailableUpdate]) async {
        guard !updates.isEmpty else { return }
        guard let device = selectedDevice, device.state.isReady else {
            showingUSBOnboarding = true
            return
        }
        guard batchProgress?.isRunning != true else { return }

        errorMessage = nil
        statusMessage = "Updating \(updates.count) app(s)…"

        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let client = ADBClient(executor: ADBProcessRunner(overrideADBPath: overridePath), overrideADBPath: overridePath)
        let queue = BatchUpdateQueue(
            downloadManager: downloadManager,
            adbClient: client,
            catalogStore: store
        )

        let cancellation = BatchUpdateCancellation()
        batchCancellation = cancellation
        let installedSnapshot = installedPackages
        let propsSnapshot = deviceProperties

        let summary = await queue.run(
            updates: updates,
            serial: device.serial,
            deviceProperties: propsSnapshot,
            installedPackages: installedSnapshot,
            cancellation: cancellation,
            onProgress: { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.batchProgress = progress
                }
            }
        )

        batchCancellation = nil
        reloadAllFromStore()
        await refreshSelectedDeviceDetails()

        if summary.failedCount > 0 {
            errorMessage = "Batch update finished: \(summary.succeededCount) succeeded, \(summary.failedCount) failed."
            statusMessage = nil
        } else if summary.cancelledCount > 0 {
            statusMessage = "Batch update cancelled: \(summary.succeededCount) updated, \(summary.cancelledCount) cancelled."
        } else {
            statusMessage = "Updated \(summary.succeededCount) app(s) successfully."
        }
    }

    func performUninstallAndReinstall(packageName: String) async {
        let reinstall = pendingReinstallAction
        pendingReinstallAction = nil
        await uninstallPackage(packageName)
        if errorMessage == nil, let reinstall {
            await reinstall()
        }
    }

    func installFDroidApp(app: StoredFDroidApp, version: FDroidPackageVersion) async {
        guard let device = selectedDevice, device.state.isReady else {
            showingUSBOnboarding = true
            return
        }
        guard let repo = fdroidRepos.first(where: { $0.id == app.repoId })?.config else {
            errorMessage = "Repository metadata not found for \(app.name)."
            return
        }

        let key = app.id
        errorMessage = nil
        activeDiagnostic = nil
        statusMessage = "Installing \(app.name)…"
        let coordinator = makeInstallCoordinator()

        do {
            let inspection = try await coordinator.installFDroidVersion(
                repo: repo,
                version: version,
                serial: device.serial,
                deviceProperties: deviceProperties,
                installedPackage: installedPackages[app.packageName],
                onStage: { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.activeInstallStages[key] = stage
                    }
                }
            )
            statusMessage = "Installed \(app.name) v\(inspection.manifest.versionName ?? version.versionName)."
            await refreshSelectedDeviceDetails()
        } catch {
            let diagnostic = ErrorDiagnosticMapper.map(error, packageName: app.packageName)
            activeDiagnostic = diagnostic
            errorMessage = diagnostic.message
            if case .uninstallAndReinstall = diagnostic.recoveryAction {
                pendingReinstallAction = { [weak self] in
                    await self?.installFDroidApp(app: app, version: version)
                }
            }
            statusMessage = nil
        }
        activeInstallStages.removeValue(forKey: key)
    }

    func installGitReleaseApp(app: StoredGitReleaseApp, release: GitRelease, asset: GitReleaseAsset) async {
        guard let device = selectedDevice, device.state.isReady else {
            showingUSBOnboarding = true
            return
        }

        let key = app.id
        errorMessage = nil
        activeDiagnostic = nil
        statusMessage = "Installing \(app.config.displayName)…"
        let coordinator = makeInstallCoordinator()
        let installedSnapshot = installedPackages

        do {
            let inspection = try await coordinator.installGitReleaseAsset(
                app: app.config,
                release: release,
                asset: asset,
                serial: device.serial,
                deviceProperties: deviceProperties,
                installedPackage: app.config.pinnedPackageName.flatMap { installedSnapshot[$0] },
                installedPackageLookup: { pkg in installedSnapshot[pkg] },
                onStage: { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.activeInstallStages[key] = stage
                    }
                },
                confirmTOFU: { [weak self] decision in
                    guard let self else { return false }
                    return await self.requestTOFUApproval(displayName: app.config.displayName, decision: decision)
                }
            )
            reloadAllFromStore()
            statusMessage = "Installed \(app.config.displayName) v\(inspection.manifest.versionName ?? release.tagName)."
            await refreshSelectedDeviceDetails()
        } catch let err as APKInstallError where err == .tofuRejected {
            statusMessage = nil
        } catch {
            let diagnostic = ErrorDiagnosticMapper.map(error, packageName: app.config.pinnedPackageName)
            activeDiagnostic = diagnostic
            errorMessage = diagnostic.message
            if case .uninstallAndReinstall = diagnostic.recoveryAction {
                pendingReinstallAction = { [weak self] in
                    await self?.installGitReleaseApp(app: app, release: release, asset: asset)
                }
            }
            statusMessage = nil
        }
        activeInstallStages.removeValue(forKey: key)
    }

    func uninstallPackage(_ packageName: String) async {
        guard let device = selectedDevice, device.state.isReady else {
            errorMessage = "Connect an authorized Android device via USB first."
            return
        }
        errorMessage = nil
        statusMessage = "Uninstalling \(packageName)…"
        let coordinator = makeInstallCoordinator()
        do {
            try await coordinator.uninstallPackage(serial: device.serial, packageName: packageName)
            statusMessage = "Uninstalled \(packageName)."
            await refreshSelectedDeviceDetails()
        } catch let err as APKInstallError {
            errorMessage = err.userFriendlyMessage
            statusMessage = nil
        } catch {
            errorMessage = "Uninstall failed: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    private func requestTOFUApproval(displayName: String, decision: TOFUPinDecision) async -> Bool {
        guard case let .requiresTOFUConfirmation(pkg, vName, vCode, signer, scheme) = decision else {
            return true
        }
        guard !Task.isCancelled else { return false }

        let requestIDBox = OSAllocatedUnfairLock<UUID?>(initialState: nil)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let request = PendingTOFURequest(
                    displayName: displayName,
                    packageName: pkg,
                    versionName: vName,
                    versionCode: vCode,
                    signerSha256: signer,
                    signingSchemeVersion: scheme,
                    continuation: continuation,
                    onComplete: { [weak self] completedID in
                        self?.completeTOFURequest(id: completedID)
                    }
                )
                requestIDBox.withLock { $0 = request.id }

                if Task.isCancelled {
                    request.resolve(false)
                    return
                }

                if pendingTOFURequest == nil {
                    pendingTOFURequest = request
                } else {
                    tofuRequestQueue.append(request)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let id = requestIDBox.withLock({ $0 }) else { return }
                self.cancelTOFURequest(id: id)
            }
        }
    }

    private func completeTOFURequest(id: UUID) {
        tofuRequestQueue.removeAll { $0.id == id }
        if pendingTOFURequest?.id == id {
            pendingTOFURequest = nil
        }
    }

    private func cancelTOFURequest(id: UUID) {
        if let active = pendingTOFURequest, active.id == id {
            active.resolve(false)
            return
        }
        if let index = tofuRequestQueue.firstIndex(where: { $0.id == id }) {
            let queued = tofuRequestQueue.remove(at: index)
            queued.resolve(false)
        }
    }

    func promoteNextTOFURequestIfNeeded() {
        guard pendingTOFURequest == nil, !tofuRequestQueue.isEmpty else { return }
        pendingTOFURequest = tofuRequestQueue.removeFirst()
    }

    func saveGitHubToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try tokenStore.deleteToken(for: GitHubReleaseProvider.tokenAccount)
            } else {
                try tokenStore.saveToken(trimmed, for: GitHubReleaseProvider.tokenAccount)
            }
            refreshTokenStatus()
        } catch {
            errorMessage = "Keychain error: \(error)"
        }
    }

    func refreshTokenStatus() {
        hasGitHubToken = tokenStore.hasToken(for: GitHubReleaseProvider.tokenAccount)
    }

    private func seedDefaultsIfNeeded() {
        do {
            try store.seedFDroidRepoIfEmpty(Self.officialFDroidRepo)
        } catch {
            errorMessage = "Failed to seed official F-Droid repo: \(error.localizedDescription)"
        }
    }
}
