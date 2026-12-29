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
    private enum RepoEdit {
        case enabled(Bool)
        case deleted
    }

    public private(set) var repos: [StoredFDroidRepo] = []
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
    private var persistedRepos: [StoredFDroidRepo] = []
    private var pendingRepoEdits = PendingEdits<RepoEdit>()

    public init(
        container: AppContainer,
        alerts: InstallAlertsStore,
        searchDebounceInterval: Duration = .milliseconds(180)
    ) {
        self.container = container
        self.alerts = alerts
        self.searchDebounceInterval = searchDebounceInterval
    }

    /// The version chosen for the selected app. Nil until its versions load: the list still holds the previous app's.
    public var selectedVersion: FDroidPackageVersion? {
        guard let app = selectedApp else { return nil }
        let versions = selectedAppVersions.filter { $0.packageName == app.packageName }
        return versions.first { $0.sha256 == selectedVersionSha256 } ?? versions.first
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
            var revision: Int
            repeat {
                revision = container.mutations.revision
                async let fetchedRepos = container.store.listFDroidRepos()
                async let fetchedCategories = container.store.listCategories(repoId: selectedRepoId)
                async let fetchedApps = container.store.searchFDroidApps(
                    query: searchQuery,
                    repoId: selectedRepoId,
                    category: selectedCategory,
                    limit: 250
                )
                let loaded = try await (repos: fetchedRepos, categories: fetchedCategories, apps: fetchedApps)
                persistedRepos = loaded.repos
                categories = loaded.categories
                catalogApps = loaded.apps
            } while revision != container.mutations.revision
            publishRepos()
            reposState.succeed(repos)
            catalogState.succeed(catalogApps)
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
            let versions = try await container.store.versions(forPackage: app.packageName, repoId: app.repoId)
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

    /// Shows the change immediately, then persists it off the main actor and reverts it if the write fails.
    @discardableResult
    public func toggleRepo(id: String, enabled: Bool) -> Task<Void, Never> {
        let store = container.store
        return persist(.enabled(enabled), id: id, failureMessage: "Failed to update F-Droid repository") {
            try await store.setFDroidRepoEnabled(enabled, id: id)
        }
    }

    public func addRepo(name: String, url: String, fingerprint: String) async throws {
        let config = try FDroidSyncService.buildConfig(
            name: name,
            url: url,
            fingerprint: fingerprint,
            priority: repos.count
        )
        let store = container.store
        try await container.mutations.enqueue { try await store.upsertFDroidRepo(config) }.value
        Task { await onReposMutated?() }
    }

    /// Hides the repository immediately, then deletes it off the main actor and restores it if the write fails.
    @discardableResult
    public func deleteRepo(id: String) -> Task<Void, Never> {
        if selectedRepoId == id {
            selectedRepoId = nil
        }
        let store = container.store
        return persist(.deleted, id: id, failureMessage: "Failed to remove F-Droid repository") {
            try await store.deleteFDroidRepo(id: id)
        }
    }

    private func persist(
        _ edit: RepoEdit,
        id: String,
        failureMessage: String,
        write: @escaping @Sendable () async throws -> Void
    ) -> Task<Void, Never> {
        let token = pendingRepoEdits.begin(edit, for: id)
        publishRepos()
        let write = container.mutations.enqueue(write)
        return Task {
            let result = await write.result
            pendingRepoEdits.finish(token, for: id)
            switch result {
            case .success:
                persistedRepos = persistedRepos.compactMap { $0.id == id ? Self.applying(edit, to: $0) : $0 }
                publishRepos()
                await onReposMutated?()
            case let .failure(error):
                publishRepos()
                alerts.errorMessage = "\(failureMessage): \(error.localizedDescription)"
            }
        }
    }

    private func publishRepos() {
        let updated = persistedRepos.compactMap { repo in
            pendingRepoEdits[repo.id].map { Self.applying($0, to: repo) } ?? repo
        }
        if updated != repos {
            repos = updated
        }
    }

    private static func applying(_ edit: RepoEdit, to repo: StoredFDroidRepo) -> StoredFDroidRepo? {
        switch edit {
        case .deleted:
            return nil
        case let .enabled(enabled):
            var config = repo.config
            config.enabled = enabled
            return StoredFDroidRepo(config: config, lastTimestamp: repo.lastTimestamp, lastSyncedAt: repo.lastSyncedAt)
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
                async let appsTask = self.container.store.searchFDroidApps(
                    query: query,
                    repoId: repoId,
                    category: category,
                    limit: 250
                )
                let fetchedApps = try await appsTask
                let fetchedCategories: [String]? = reloadCategories
                    ? try await self.container.store.listCategories(repoId: repoId)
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
