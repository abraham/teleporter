import Foundation
import Observation
import TeleporterCore

/// Cached result of ABI + regex ranking for a Git release's `.apk` assets.
public struct RankedAPKAssetsResult: Equatable, Sendable {
    public let ranked: [RankedAPKAsset]
    public let regexError: String?

    public init(ranked: [RankedAPKAsset] = [], regexError: String? = nil) {
        self.ranked = ranked
        self.regexError = regexError
    }

    public static func evaluate(
        assets: [GitReleaseAsset],
        supportedABIs: [String],
        assetFilterRegex: String?
    ) -> RankedAPKAssetsResult {
        do {
            let ranked = try APKAssetResolver.rankedCandidates(
                from: assets,
                supportedABIs: supportedABIs,
                assetFilterRegex: assetFilterRegex
            )
            return RankedAPKAssetsResult(ranked: ranked, regexError: nil)
        } catch let error as GitReleaseError {
            return RankedAPKAssetsResult(ranked: [], regexError: "\(error)")
        } catch {
            return RankedAPKAssetsResult(ranked: [], regexError: error.localizedDescription)
        }
    }
}

/// Owns tracked GitHub/Git release repositories, onboarding preview/commit, release/asset selection,
/// cached ABI/regex asset rankings, and release refresh state.
@MainActor
@Observable
public final class GitReposStore {
    private struct RankingCacheKey: Equatable {
        let releaseId: String?
        let supportedABIs: [String]
        let regex: String
    }

    private enum AppEdit {
        case settings(assetFilterRegex: String?, includePrereleases: Bool)
        case deleted
    }

    public private(set) var apps: [StoredGitReleaseApp] = []
    public private(set) var reposState: AsyncLoadState<[StoredGitReleaseApp]> = .initial
    public private(set) var releaseRefreshStateByAppId: [String: AsyncLoadState<GitRepoRefreshOutcome>] = [:]
    public var selectedAppId: String?
    public var selectedReleaseIdByApp: [String: String] = [:]
    public var selectedAssetIdByApp: [String: String] = [:]
    public private(set) var rankedAssetsByAppId: [String: RankedAPKAssetsResult] = [:]
    public var isRefreshing = false
    public var showingAddSheet = false

    public var onReposMutated: (@MainActor () async -> Void)?
    public var onReleasesRefreshed: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore
    private var rankingCacheKeyByAppId: [String: RankingCacheKey] = [:]
    private var persistedApps: [StoredGitReleaseApp] = []
    private var pendingAppEdits = PendingEdits<AppEdit>()

    public init(container: AppContainer, alerts: InstallAlertsStore) {
        self.container = container
        self.alerts = alerts
    }

    public var selectedApp: StoredGitReleaseApp? {
        guard let id = selectedAppId else { return nil }
        return apps.first(where: { $0.id == id })
    }

    public func displayedRelease(for app: StoredGitReleaseApp) -> GitRelease? {
        if let chosenId = selectedReleaseIdByApp[app.id],
           let match = app.recentReleases.first(where: { $0.id == chosenId }) {
            return match
        }
        return app.recentReleases.first ?? app.latestRelease
    }

    /// Recomputes and caches ranked APK candidates for `app` only when the release, device ABIs,
    /// or regex filter draft actually changed.
    public func updateRankedAssets(
        for app: StoredGitReleaseApp,
        supportedABIs: [String],
        regexDraft: String
    ) {
        let release = displayedRelease(for: app)
        let trimmed = regexDraft.trimmingCharacters(in: .whitespaces)
        let key = RankingCacheKey(releaseId: release?.id, supportedABIs: supportedABIs, regex: trimmed)
        if rankingCacheKeyByAppId[app.id] == key {
            return
        }
        rankingCacheKeyByAppId[app.id] = key
        guard let release else {
            rankedAssetsByAppId[app.id] = RankedAPKAssetsResult()
            return
        }
        rankedAssetsByAppId[app.id] = RankedAPKAssetsResult.evaluate(
            assets: release.assets,
            supportedABIs: supportedABIs,
            assetFilterRegex: trimmed.isEmpty ? nil : trimmed
        )
    }

    public func rankedAssets(for appId: String) -> RankedAPKAssetsResult {
        rankedAssetsByAppId[appId] ?? RankedAPKAssetsResult()
    }

    public func selectedAsset(for appId: String) -> GitReleaseAsset? {
        let ranked = rankedAssets(for: appId).ranked
        if let chosenId = selectedAssetIdByApp[appId],
           let match = ranked.first(where: { $0.asset.id == chosenId }) {
            return match.asset
        }
        return ranked.first?.asset
    }

    public func releaseState(for app: StoredGitReleaseApp) -> AsyncLoadState<GitRelease?> {
        let currentRelease = displayedRelease(for: app)
        if let refreshState = releaseRefreshStateByAppId[app.id] {
            switch refreshState {
            case .initial:
                break
            case .loading:
                return .loading(previous: currentRelease)
            case let .error(message, _):
                return .error(message, previous: currentRelease)
            case .success:
                return .success(currentRelease)
            }
        }
        if currentRelease != nil || app.lastCheckedAt != nil {
            return .success(currentRelease)
        }
        return .initial
    }

    public func reload() async {
        reposState.beginLoading()
        do {
            var revision: Int
            repeat {
                revision = container.mutations.revision
                persistedApps = try await container.store.listGitReleaseApps()
            } while revision != container.mutations.revision
            publishApps()
            reposState.succeed(apps)
        } catch is CancellationError {
            return
        } catch {
            let message = "Database error: \(error.localizedDescription)"
            reposState.fail(message)
            alerts.errorMessage = message
        }
    }

    public func previewRepo(
        input: String,
        includePrereleases: Bool,
        supportedABIs: [String],
        assetFilterRegex: String?
    ) async throws -> GitRepoPreview {
        try await container.gitOnboardingService.preview(
            input: input,
            includePrereleases: includePrereleases,
            supportedABIs: supportedABIs,
            assetFilterRegex: assetFilterRegex
        )
    }

    @discardableResult
    public func commitRepo(
        from preview: GitRepoPreview,
        displayName: String,
        selectedAssetId: String?,
        assetFilterRegex: String,
        includePrereleases: Bool,
        expectedCertFingerprint: String
    ) async throws -> GitReleaseAppConfig {
        let config = try container.gitOnboardingService.buildConfig(
            from: preview,
            displayName: displayName,
            assetFilterRegex: assetFilterRegex,
            includePrereleases: includePrereleases,
            expectedCertFingerprint: expectedCertFingerprint
        )
        let seededReleases = preview.recentReleases.isEmpty
            ? preview.latestRelease.map { [$0] }
            : preview.recentReleases
        let store = container.store
        try await container.mutations.enqueue {
            try await store.upsertGitReleaseApp(config)
            try await store.updateGitReleaseCache(id: config.id, etag: preview.etag, releases: seededReleases)
        }.value
        if let selectedAssetId {
            selectedAssetIdByApp[config.id] = selectedAssetId
        }
        selectedAppId = config.id
        if let tag = preview.latestRelease?.tagName {
            alerts.statusMessage = "Added \(config.displayName) (\(tag))."
        } else {
            alerts.statusMessage = "Added \(config.displayName)."
        }
        Task { await onReposMutated?() }
        return config
    }

    /// Hides the repository immediately, then deletes it off the main actor and restores it if the write fails.
    @discardableResult
    public func deleteRepo(id: String) -> Task<Void, Never> {
        let store = container.store
        return persist(.deleted, id: id, failureMessage: "Failed to delete repository") {
            try await store.deleteGitReleaseApp(id: id)
        }
    }

    /// Shows the change immediately, then persists it off the main actor and reverts it if the write fails.
    @discardableResult
    public func updateSettings(id: String, assetFilterRegex: String?, includePrereleases: Bool) -> Task<Void, Never> {
        let trimmed = assetFilterRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        let regex = (trimmed?.isEmpty == false) ? trimmed : nil
        let store = container.store
        return persist(
            .settings(assetFilterRegex: regex, includePrereleases: includePrereleases),
            id: id,
            failureMessage: "Failed to update repo settings"
        ) {
            try await store.updateGitReleaseSettings(
                id: id,
                assetFilterRegex: regex,
                includePrereleases: includePrereleases
            )
        }
    }

    private func persist(
        _ edit: AppEdit,
        id: String,
        failureMessage: String,
        write: @escaping @Sendable () async throws -> Void
    ) -> Task<Void, Never> {
        let token = pendingAppEdits.begin(edit, for: id)
        publishApps()
        let write = container.mutations.enqueue(write)
        return Task {
            let result = await write.result
            pendingAppEdits.finish(token, for: id)
            switch result {
            case .success:
                persistedApps = persistedApps.compactMap { $0.id == id ? Self.applying(edit, to: $0) : $0 }
                publishApps()
                if case .deleted = edit {
                    forgetDeletedApp(id: id)
                }
                await onReposMutated?()
            case let .failure(error):
                publishApps()
                alerts.errorMessage = "\(failureMessage): \(error.localizedDescription)"
            }
        }
    }

    private func publishApps() {
        let updated = persistedApps.compactMap { app in
            pendingAppEdits[app.id].map { Self.applying($0, to: app) } ?? app
        }
        if updated != apps {
            apps = updated
        }
    }

    private func forgetDeletedApp(id: String) {
        if selectedAppId == id {
            selectedAppId = nil
        }
        rankedAssetsByAppId.removeValue(forKey: id)
        rankingCacheKeyByAppId.removeValue(forKey: id)
        releaseRefreshStateByAppId.removeValue(forKey: id)
    }

    private static func applying(_ edit: AppEdit, to app: StoredGitReleaseApp) -> StoredGitReleaseApp? {
        switch edit {
        case .deleted:
            return nil
        case let .settings(assetFilterRegex, includePrereleases):
            var config = app.config
            config.assetFilterRegex = assetFilterRegex
            config.includePrereleases = includePrereleases
            return StoredGitReleaseApp(
                config: config,
                etag: app.etag,
                latestRelease: app.latestRelease,
                recentReleases: app.recentReleases,
                lastCheckedAt: app.lastCheckedAt
            )
        }
    }

    public func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        let enabledIds = apps.filter(\.config.enabled).map(\.id)
        for id in enabledIds {
            releaseRefreshStateByAppId[id] = .loading(previous: releaseRefreshStateByAppId[id]?.value)
        }
        defer { isRefreshing = false }

        alerts.errorMessage = nil
        do {
            let result = try await container.gitRefreshService.refreshEnabledRepos()
            let failedById = Dictionary(uniqueKeysWithValues: result.failures.map { ($0.appId, $0) })
            for id in enabledIds {
                if let failure = failedById[id] {
                    releaseRefreshStateByAppId[id] = .error(
                        "Failed to check \(failure.displayName): \(failure.error)",
                        previous: releaseRefreshStateByAppId[id]?.value
                    )
                } else {
                    releaseRefreshStateByAppId[id] = .success(.notModified(displayName: id))
                }
            }
            await reload()
            await onReleasesRefreshed?()

            if let firstFailure = result.failures.first {
                alerts.errorMessage = "Failed to check \(firstFailure.displayName): \(firstFailure.error)"
            } else if let lastOutcome = result.outcomes.last {
                applyStatusMessage(for: lastOutcome)
            }
        } catch {
            let message = "Failed to refresh Git repositories: \(error)"
            for id in enabledIds {
                releaseRefreshStateByAppId[id] = .error(message, previous: releaseRefreshStateByAppId[id]?.value)
            }
            alerts.errorMessage = message
        }
    }

    public func refreshRepo(id: String) async {
        let displayName = apps.first(where: { $0.id == id })?.config.displayName ?? id
        alerts.errorMessage = nil
        releaseRefreshStateByAppId[id] = .loading(previous: releaseRefreshStateByAppId[id]?.value)
        do {
            let outcome = try await container.gitRefreshService.refreshRepo(id: id)
            releaseRefreshStateByAppId[id] = .success(outcome)
            applyStatusMessage(for: outcome)
            await reload()
            await onReleasesRefreshed?()
        } catch {
            let message = "Failed to check \(displayName): \(error)"
            releaseRefreshStateByAppId[id] = .error(message, previous: releaseRefreshStateByAppId[id]?.value)
            alerts.errorMessage = message
        }
    }

    private func applyStatusMessage(for outcome: GitRepoRefreshOutcome) {
        switch outcome {
        case .notFound:
            break
        case .unsupportedHost:
            alerts.statusMessage = "Only github.com repositories are supported in v1."
        case let .notModified(displayName):
            alerts.statusMessage = "\(displayName) is unchanged (304)."
        case let .updated(displayName, releaseCount, latestTag):
            if let latestTag {
                alerts.statusMessage = "Loaded \(releaseCount) release(s) for \(displayName) (latest \(latestTag))."
            }
        }
    }
}
