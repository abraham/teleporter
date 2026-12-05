import Foundation
import Observation
import TeleporterCore

/// Owns tracked GitHub/Git release repositories, onboarding preview/commit, release/asset selection,
/// and release refresh state.
@MainActor
@Observable
public final class GitReposStore {
    public var apps: [StoredGitReleaseApp] = []
    public var selectedAppId: String?
    public var selectedReleaseIdByApp: [String: String] = [:]
    public var selectedAssetIdByApp: [String: String] = [:]
    public var isRefreshing = false
    public var showingAddSheet = false

    public var onReposMutated: (@MainActor () async -> Void)?
    public var onReleasesRefreshed: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore

    public init(container: AppContainer, alerts: InstallAlertsStore) {
        self.container = container
        self.alerts = alerts
    }

    public var selectedApp: StoredGitReleaseApp? {
        guard let id = selectedAppId else { return nil }
        return apps.first(where: { $0.id == id })
    }

    public func reload() async {
        do {
            apps = try await container.store.listGitReleaseAppsAsync()
        } catch is CancellationError {
            return
        } catch {
            alerts.errorMessage = "Database error: \(error.localizedDescription)"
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
    ) throws -> GitReleaseAppConfig {
        let config = try container.gitOnboardingService.buildConfig(
            from: preview,
            displayName: displayName,
            assetFilterRegex: assetFilterRegex,
            includePrereleases: includePrereleases,
            expectedCertFingerprint: expectedCertFingerprint
        )
        try container.store.upsertGitReleaseApp(config)
        let seededReleases = preview.recentReleases.isEmpty
            ? preview.latestRelease.map { [$0] }
            : preview.recentReleases
        try container.store.updateGitReleaseCache(id: config.id, etag: preview.etag, releases: seededReleases)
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

    public func deleteRepo(id: String) {
        do {
            try container.store.deleteGitReleaseApp(id: id)
            if selectedAppId == id {
                selectedAppId = nil
            }
            Task { await onReposMutated?() }
        } catch {
            alerts.errorMessage = "Failed to delete repository: \(error.localizedDescription)"
        }
    }

    public func updateSettings(id: String, assetFilterRegex: String?, includePrereleases: Bool) {
        guard var existing = apps.first(where: { $0.id == id })?.config else { return }
        let trimmed = assetFilterRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        existing.assetFilterRegex = (trimmed?.isEmpty == false) ? trimmed : nil
        existing.includePrereleases = includePrereleases
        do {
            try container.store.upsertGitReleaseApp(existing)
            Task { await onReposMutated?() }
        } catch {
            alerts.errorMessage = "Failed to update repo settings: \(error.localizedDescription)"
        }
    }

    public func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        alerts.errorMessage = nil
        do {
            let result = try await container.gitRefreshService.refreshEnabledRepos()
            await reload()
            await onReleasesRefreshed?()

            if let firstFailure = result.failures.first {
                alerts.errorMessage = "Failed to check \(firstFailure.displayName): \(firstFailure.error)"
            } else if let lastOutcome = result.outcomes.last {
                applyStatusMessage(for: lastOutcome)
            }
        } catch {
            alerts.errorMessage = "Failed to refresh Git repositories: \(error)"
        }
    }

    public func refreshRepo(id: String) async {
        let displayName = apps.first(where: { $0.id == id })?.config.displayName ?? id
        alerts.errorMessage = nil
        do {
            let outcome = try await container.gitRefreshService.refreshRepo(id: id)
            applyStatusMessage(for: outcome)
            await reload()
            await onReleasesRefreshed?()
        } catch {
            alerts.errorMessage = "Failed to check \(displayName): \(error)"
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
