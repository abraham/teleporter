import Foundation

public enum GitRepoRefreshOutcome: Equatable, Sendable {
    case notFound
    case unsupportedHost
    case notModified(displayName: String)
    case updated(displayName: String, releaseCount: Int, latestTag: String?)
}

public struct GitRepoRefreshFailure: Sendable {
    public let appId: String
    public let displayName: String
    public let error: any Error

    public init(appId: String, displayName: String, error: any Error) {
        self.appId = appId
        self.displayName = displayName
        self.error = error
    }
}

public struct GitRepoBatchRefreshResult: Sendable {
    public let outcomes: [GitRepoRefreshOutcome]
    public let failures: [GitRepoRefreshFailure]

    public init(outcomes: [GitRepoRefreshOutcome], failures: [GitRepoRefreshFailure]) {
        self.outcomes = outcomes
        self.failures = failures
    }
}

/// Core application service refreshing cached Git releases for one or all enabled tracked repositories.
public struct GitReleaseRefreshService: Sendable {
    private let store: CatalogStore
    private let provider: any GitReleaseProvider
    private let recentLimit: Int

    public init(
        store: CatalogStore,
        provider: any GitReleaseProvider = GitHubReleaseProvider(),
        recentLimit: Int = 10
    ) {
        self.store = store
        self.provider = provider
        self.recentLimit = max(1, recentLimit)
    }

    public func refreshRepo(id: String) async throws -> GitRepoRefreshOutcome {
        guard let stored = try await store.gitReleaseAppAsync(id: id) else {
            return .notFound
        }
        return try await refresh(stored: stored)
    }

    public func refreshEnabledRepos() async throws -> GitRepoBatchRefreshResult {
        let apps = try await store.listGitReleaseAppsAsync().filter(\.config.enabled)
        var outcomes: [GitRepoRefreshOutcome] = []
        var failures: [GitRepoRefreshFailure] = []

        for app in apps {
            do {
                let outcome = try await refresh(stored: app)
                outcomes.append(outcome)
            } catch {
                failures.append(GitRepoRefreshFailure(
                    appId: app.id,
                    displayName: app.config.displayName,
                    error: error
                ))
            }
        }
        return GitRepoBatchRefreshResult(outcomes: outcomes, failures: failures)
    }

    private func refresh(stored: StoredGitReleaseApp) async throws -> GitRepoRefreshOutcome {
        let host = URL(string: stored.config.repoUrl)?.host?.lowercased()
        guard stored.config.provider == .github, host == "github.com" else {
            return .unsupportedHost
        }

        let fetched = try await provider.fetchRecentReleases(
            owner: stored.config.owner,
            repo: stored.config.repo,
            includePrereleases: stored.config.includePrereleases,
            limit: recentLimit,
            etag: stored.etag
        )

        switch fetched {
        case let .notModified(etag, _):
            try await store.updateGitReleaseCacheAsync(id: stored.id, etag: etag, releases: nil)
            return .notModified(displayName: stored.config.displayName)
        case let .releases(releases, etag, _):
            try await store.updateGitReleaseCacheAsync(id: stored.id, etag: etag, releases: releases)
            return .updated(
                displayName: stored.config.displayName,
                releaseCount: releases.count,
                latestTag: releases.first?.tagName
            )
        }
    }
}
