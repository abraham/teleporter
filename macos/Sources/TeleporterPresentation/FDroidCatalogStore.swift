import Foundation
import Observation
import TeleporterCore

/// Pre-evaluated F-Droid APK version paired with device compatibility status so `FDroidAppDetailView`
/// avoids evaluating compatibility rules during SwiftUI `body` renders.
public struct FDroidVersionOption: Equatable, Identifiable, Sendable {
    public let version: FDroidPackageVersion
    public let compatibility: FDroidVersionCompatibility

    public var id: String { version.sha256 }
    public var isCompatible: Bool { compatibility.isCompatible }

    public init(version: FDroidPackageVersion, compatibility: FDroidVersionCompatibility) {
        self.version = version
        self.compatibility = compatibility
    }
}

/// Owns F-Droid repositories, debounced async FTS5 catalog search, categories,
/// selected app/version state, and multi-repo index synchronization.
@MainActor
@Observable
public final class FDroidCatalogStore {
    public var repos: [StoredFDroidRepo] = []
    public var searchQuery: String = "" {
        didSet {
            guard oldValue != searchQuery else { return }
            scheduleCatalogSearch(debounced: true, reloadCategories: false)
        }
    }
    public var selectedCategory: String? {
        didSet {
            guard oldValue != selectedCategory else { return }
            scheduleCatalogSearch(debounced: false, reloadCategories: false)
        }
    }
    public var selectedRepoId: String? {
        didSet {
            guard oldValue != selectedRepoId else { return }
            scheduleCatalogSearch(debounced: false, reloadCategories: true)
        }
    }
    public var categories: [String] = []
    public var catalogApps: [StoredFDroidApp] = []
    public var selectedAppId: String? {
        didSet {
            guard oldValue != selectedAppId else { return }
            scheduleSelectedVersionsReload()
        }
    }
    public var selectedAppVersions: [FDroidPackageVersion] = []
    public private(set) var selectedAppVersionOptions: [FDroidVersionOption] = []
    public var selectedVersionSha256: String?
    public var isSyncing = false

    public private(set) var reposState: AsyncLoadState<[StoredFDroidRepo]> = .initial
    public private(set) var catalogState: AsyncLoadState<[StoredFDroidApp]> = .initial
    public private(set) var versionsState: AsyncLoadState<[FDroidVersionOption]> = .initial

    public var deviceContextProvider: (@MainActor () -> (properties: AndroidDeviceProperties?, installed: [String: InstalledPackageInfo]))?
    public var onReposMutated: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore
    private let searchDebounceInterval: Duration
    private var catalogSearchTask: Task<Void, Never>?
    private var versionsReloadTask: Task<Void, Never>?

    public init(
        container: AppContainer,
        alerts: InstallAlertsStore,
        searchDebounceInterval: Duration = .milliseconds(180)
    ) {
        self.container = container
        self.alerts = alerts
        self.searchDebounceInterval = searchDebounceInterval
    }

    public var selectedApp: StoredFDroidApp? {
        guard let id = selectedAppId else { return nil }
        return catalogApps.first(where: { $0.id == id })
    }

    public func iconURL(for app: StoredFDroidApp) -> URL? {
        FDroidRepositoryURLBuilder.iconURL(for: app, in: repos)
    }

    public func screenshotURLs(for app: StoredFDroidApp) -> [URL] {
        FDroidRepositoryURLBuilder.screenshotURLs(for: app, in: repos)
    }

    public func reload() async {
        reposState.beginLoading()
        catalogState.beginLoading()
        do {
            async let fetchedRepos = container.store.listFDroidReposAsync()
            async let fetchedCategories = container.store.listCategoriesAsync(repoId: selectedRepoId)
            async let fetchedApps = container.store.searchFDroidAppsAsync(
                query: searchQuery,
                repoId: selectedRepoId,
                category: selectedCategory,
                limit: 250
            )
            let loadedRepos = try await fetchedRepos
            let loadedCategories = try await fetchedCategories
            let loadedApps = try await fetchedApps
            repos = loadedRepos
            categories = loadedCategories
            catalogApps = loadedApps
            reposState.succeed(loadedRepos)
            catalogState.succeed(loadedApps)
            await reloadSelectedVersions()
        } catch is CancellationError {
            return
        } catch {
            let message = "Database error: \(error.localizedDescription)"
            reposState.fail(message)
            catalogState.fail(message)
            alerts.errorMessage = message
        }
    }

    public func reloadSelectedVersions() async {
        guard let app = selectedApp else {
            selectedAppVersions = []
            selectedAppVersionOptions = []
            selectedVersionSha256 = nil
            versionsState.reset()
            return
        }
        let targetAppId = app.id
        versionsState.beginLoading()
        do {
            let versions = try await container.store.versionsAsync(forPackage: app.packageName, repoId: app.repoId)
            guard !Task.isCancelled, selectedAppId == targetAppId else { return }
            let context = deviceContextProvider?()
            let deviceProps = context?.properties
            let installed = context?.installed[app.packageName]
            let options = versions.map { version in
                FDroidVersionOption(
                    version: version,
                    compatibility: FDroidVersionSelector.evaluate(version, for: deviceProps)
                )
            }
            selectedAppVersions = versions
            selectedAppVersionOptions = options
            versionsState.succeed(options)
            if let current = selectedVersionSha256, versions.contains(where: { $0.sha256 == current }) {
                return
            }
            let best = FDroidVersionSelector.bestCompatible(
                from: versions,
                for: deviceProps,
                matchingInstalled: installed
            ) ?? FDroidVersionSelector.bestCompatible(from: versions, for: deviceProps)
            selectedVersionSha256 = (best ?? versions.first)?.sha256
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, selectedAppId == targetAppId else { return }
            selectedAppVersions = []
            selectedAppVersionOptions = []
            versionsState.fail("Failed to load APK versions: \(error.localizedDescription)")
        }
    }

    public func toggleRepo(id: String, enabled: Bool) {
        guard var config = repos.first(where: { $0.id == id })?.config else { return }
        config.enabled = enabled
        do {
            try container.store.upsertFDroidRepo(config)
            Task { await onReposMutated?() }
        } catch {
            alerts.errorMessage = "Failed to update F-Droid repository: \(error.localizedDescription)"
        }
    }

    public func addRepo(name: String, url: String, fingerprint: String) throws {
        let config = try FDroidSyncService.buildConfig(
            name: name,
            url: url,
            fingerprint: fingerprint,
            priority: repos.count
        )
        try container.store.upsertFDroidRepo(config)
        Task { await onReposMutated?() }
    }

    public func deleteRepo(id: String) {
        do {
            try container.store.deleteFDroidRepo(id: id)
            if selectedRepoId == id {
                selectedRepoId = nil
            }
            Task { await onReposMutated?() }
        } catch {
            alerts.errorMessage = "Failed to remove F-Droid repository: \(error.localizedDescription)"
        }
    }

    public func syncRepos() async {
        guard !isSyncing else { return }
        isSyncing = true
        catalogState.beginLoading()
        alerts.errorMessage = nil
        alerts.statusMessage = "Syncing F-Droid repositories…"
        defer { isSyncing = false }

        do {
            let summary = try await container.fdroidSyncService.syncEnabledRepositories()
            await reload()
            alerts.statusMessage = summary.updatedCount > 0
                ? "Synced \(summary.updatedCount) F-Droid repository index(es)."
                : "F-Droid repositories are up to date."
        } catch {
            let message = "F-Droid sync failed: \(error)"
            catalogState.fail(message)
            alerts.errorMessage = message
            alerts.statusMessage = nil
        }
    }

    public func openApp(_ app: StoredFDroidApp) async {
        selectedRepoId = nil
        selectedCategory = nil
        searchQuery = app.packageName
        catalogSearchTask?.cancel()
        await reload()
        selectedAppId = app.id
        await reloadSelectedVersions()
    }

    public func shutdown() {
        catalogSearchTask?.cancel()
        catalogSearchTask = nil
        versionsReloadTask?.cancel()
        versionsReloadTask = nil
    }

    private func scheduleCatalogSearch(debounced: Bool, reloadCategories: Bool) {
        catalogSearchTask?.cancel()
        let query = searchQuery
        let repoId = selectedRepoId
        let category = selectedCategory
        let delay = searchDebounceInterval

        catalogSearchTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }

            self.catalogState.beginLoading()
            do {
                async let appsTask = self.container.store.searchFDroidAppsAsync(
                    query: query,
                    repoId: repoId,
                    category: category,
                    limit: 250
                )
                let fetchedApps = try await appsTask
                let fetchedCategories: [String]? = reloadCategories
                    ? try await self.container.store.listCategoriesAsync(repoId: repoId)
                    : nil

                guard !Task.isCancelled else { return }
                self.catalogApps = fetchedApps
                self.catalogState.succeed(fetchedApps)
                if let fetchedCategories {
                    self.categories = fetchedCategories
                }
                await self.reloadSelectedVersions()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let message = "Catalog search error: \(error.localizedDescription)"
                self.catalogState.fail(message)
                self.alerts.errorMessage = message
            }
        }
    }

    private func scheduleSelectedVersionsReload() {
        versionsReloadTask?.cancel()
        versionsReloadTask = Task { [weak self] in
            await self?.reloadSelectedVersions()
        }
    }
}
