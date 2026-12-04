import Foundation
import Observation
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

@MainActor
@Observable
final class AppState {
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
            UserDefaults.standard.set(adbOverridePath, forKey: "adbOverridePath")
            refreshADBPath()
        }
    }
    var resolvedADBPath: String?
    var connectedDevices: [ADBDevice] = []
    var selectedDeviceSerial: String?
    var deviceProperties: AndroidDeviceProperties?
    var installedPackages: [String: InstalledPackageInfo] = [:]
    var isLoadingDevice = false

    // F-Droid Catalog
    var fdroidRepos: [StoredFDroidRepo] = []
    var searchQuery: String = "" {
        didSet { reloadCatalogApps() }
    }
    var selectedCategory: String? = nil {
        didSet { reloadCatalogApps() }
    }
    var selectedFDroidRepoId: String? = nil {
        didSet { reloadCatalogApps() }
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
    var selectedGitAssetIdByApp: [String: String] = [:]
    var isRefreshingGitRepos = false
    var showingAddGitRepoSheet = false

    // Status / Feedback
    var statusMessage: String?
    var errorMessage: String?

    // Keychain PAT state (never holds token longer than needed)
    var hasGitHubToken = false

    // Core services
    let store: CatalogStore
    let iconCache: IconCache
    private let fdroidClient = FDroidRepoClient()
    private let tokenStore = KeychainTokenStore()
    private var deviceTrackingTask: Task<Void, Never>?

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
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("studio.teleporter.app", isDirectory: true)
        let dbURL = appSupport.appendingPathComponent("catalog.sqlite")

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("studio.teleporter.app/icons", isDirectory: true)

        let database: AppDatabase
        if let diskDB = try? AppDatabase.open(at: dbURL) {
            database = diskDB
        } else {
            database = try! AppDatabase.inMemory()
        }

        self.store = CatalogStore(database: database)
        self.iconCache = IconCache(cacheDirectory: caches)

        refreshADBPath()
        seedDefaultsIfNeeded()
        reloadAllFromStore()
        refreshTokenStatus()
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
                        self.selectedDeviceSerial = devices.first?.serial
                    }
                    await self.refreshSelectedDeviceDetails()
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.connectedDevices = []
                self.deviceProperties = nil
                self.installedPackages = [:]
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
            installedPackages = [:]
            return
        }

        isLoadingDevice = true
        defer { isLoadingDevice = false }

        let overridePath = adbOverridePath.isEmpty ? nil : adbOverridePath
        let client = ADBClient(executor: ADBProcessRunner(overrideADBPath: overridePath), overrideADBPath: overridePath)

        do {
            async let props = client.readDeviceProperties(serial: device.serial)
            async let pkgs = client.listInstalledThirdPartyPackages(serial: device.serial)
            let (resolvedProps, resolvedPkgs) = try await (props, pkgs)
            self.deviceProperties = resolvedProps
            self.installedPackages = Dictionary(uniqueKeysWithValues: resolvedPkgs.map { ($0.packageName, $0) })
        } catch {
            self.errorMessage = "Failed to inspect device: \(error.localizedDescription)"
        }
    }

    func reloadAllFromStore() {
        do {
            fdroidRepos = try store.listFDroidRepos()
            categories = try store.listCategories(repoId: selectedFDroidRepoId)
            gitApps = try store.listGitReleaseApps()
            reloadCatalogApps()
        } catch {
            errorMessage = "Database error: \(error.localizedDescription)"
        }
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
            selectedFDroidVersionSha256 = versions.first?.sha256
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
                    try store.saveFDroidIndex(index, for: repo.id, rawIndexV2Data: rawV2)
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
        // Seed the already-fetched release + ETag so we don't make a duplicate GitHub API call.
        try store.updateGitReleaseCache(id: config.id, etag: preview.etag, release: preview.latestRelease)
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
        guard stored.config.provider == .github else {
            statusMessage = "Only GitHub Releases is active in v1."
            return
        }

        errorMessage = nil
        let provider = GitHubReleaseProvider(tokenStore: tokenStore)
        do {
            let fetched = try await provider.fetchReleases(
                owner: stored.config.owner,
                repo: stored.config.repo,
                includePrereleases: stored.config.includePrereleases,
                etag: stored.etag
            )
            switch fetched {
            case let .notModified(etag, _):
                try store.updateGitReleaseCache(id: id, etag: etag, release: nil)
                statusMessage = "\(stored.config.displayName) is unchanged (304)."
            case let .releases(releases, etag, _):
                try store.updateGitReleaseCache(id: id, etag: etag, release: releases.first)
                if let latest = releases.first {
                    statusMessage = "Updated \(stored.config.displayName) to \(latest.tagName)."
                }
            }
            reloadAllFromStore()
        } catch {
            errorMessage = "Failed to check \(stored.config.displayName): \(error)"
        }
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
        hasGitHubToken = ((try? tokenStore.readToken(for: GitHubReleaseProvider.tokenAccount)) ?? nil)?.isEmpty == false
    }

    private func seedDefaultsIfNeeded() {
        do {
            if try store.listFDroidRepos().isEmpty {
                try store.upsertFDroidRepo(Self.officialFDroidRepo)
            }
        } catch {
            errorMessage = "Failed to seed official F-Droid repo: \(error.localizedDescription)"
        }
    }
}
