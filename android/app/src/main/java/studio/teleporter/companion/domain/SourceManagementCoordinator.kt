package studio.teleporter.companion.domain

import java.util.UUID
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.validation.ValidatedFDroidRepoInput
import studio.teleporter.companion.domain.validation.ValidatedGitRepoInput

/**
 * Coordinates user-initiated mutations to tracked sources and ignored packages so persistence,
 * F-Droid match caches, and active update notifications stay consistent across all entry points.
 */
class SourceManagementCoordinator(
    private val repository: CompanionRepository,
    private val refreshFDroidMatchedSources: suspend () -> Unit,
    private val refreshNotifications: (List<AvailableUpdate>) -> Unit,
    private val idGenerator: () -> String = { UUID.randomUUID().toString().take(8).lowercase() },
) {
    suspend fun setPackageIgnored(packageName: String, ignored: Boolean) {
        repository.setIgnored(packageName, ignored)
        refreshNotifications(repository.getAvailableUpdates())
    }

    suspend fun setFDroidRepoEnabled(id: String, enabled: Boolean) {
        repository.setFDroidRepoEnabled(id, enabled)
        refreshFDroidMatchedSources()
    }

    suspend fun addFDroidRepo(
        input: ValidatedFDroidRepoInput,
        priority: Int? = null,
    ): FDroidRepo {
        val resolvedPriority = priority ?: repository.getFDroidRepos().size
        val repo = FDroidRepo(
            id = "fdroid-${idGenerator()}",
            name = input.name,
            url = input.url,
            fingerprintSha256 = input.fingerprintSha256,
            enabled = true,
            priority = resolvedPriority,
        )
        repository.upsertFDroidRepo(repo)
        refreshFDroidMatchedSources()
        return repo
    }

    suspend fun deleteFDroidRepo(repo: FDroidRepo): List<AvailableUpdate> {
        val removedUpdates = repository.getAvailableUpdates().filter { it.sourceId == repo.id }
        repository.deleteFDroidRepo(repo.id)
        refreshFDroidMatchedSources()
        refreshNotifications(repository.getAvailableUpdates())
        return removedUpdates
    }

    suspend fun restoreFDroidRepo(
        repo: FDroidRepo,
        removedUpdates: List<AvailableUpdate> = emptyList(),
    ) {
        repository.upsertFDroidRepo(repo)
        if (removedUpdates.isNotEmpty()) {
            repository.insertAvailableUpdates(removedUpdates)
        }
        refreshFDroidMatchedSources()
        refreshNotifications(repository.getAvailableUpdates())
    }

    suspend fun setGitReleaseAppEnabled(id: String, enabled: Boolean) {
        repository.setGitReleaseAppEnabled(id, enabled)
    }

    suspend fun addGitRepo(input: ValidatedGitRepoInput): GitReleaseApp {
        val parsed = input.parsed
        val app = GitReleaseApp(
            id = parsed.id,
            provider = parsed.provider,
            displayName = input.displayName,
            repoUrl = parsed.canonicalUrl,
            owner = parsed.owner,
            repo = parsed.repo,
            assetFilterRegex = input.assetFilterRegex,
            includePrereleases = input.includePrereleases,
            enabled = true,
        )
        repository.upsertGitReleaseApp(app)
        return app
    }

    suspend fun linkInstalledAppToGitRepo(
        installed: InstalledApp,
        input: ValidatedGitRepoInput,
    ): GitReleaseApp {
        val parsed = input.parsed
        val app = GitReleaseApp(
            id = parsed.id,
            provider = parsed.provider,
            displayName = installed.appName,
            repoUrl = parsed.canonicalUrl,
            owner = parsed.owner,
            repo = parsed.repo,
            pinnedPackageName = installed.packageName,
            pinnedSignerSha256 = installed.signerSha256s.firstOrNull(),
            lastInstalledVersionCode = installed.versionCode.toInt(),
            enabled = true,
        )
        repository.upsertGitReleaseApp(app)
        return app
    }

    suspend fun deleteGitReleaseApp(app: GitReleaseApp): List<AvailableUpdate> {
        val removedUpdates = repository.getAvailableUpdates().filter { it.sourceId == app.id }
        repository.deleteGitReleaseApp(app.id)
        refreshNotifications(repository.getAvailableUpdates())
        return removedUpdates
    }

    suspend fun restoreGitReleaseApp(
        app: GitReleaseApp,
        removedUpdates: List<AvailableUpdate> = emptyList(),
    ) {
        repository.upsertGitReleaseApp(app)
        if (removedUpdates.isNotEmpty()) {
            repository.insertAvailableUpdates(removedUpdates)
        }
        refreshNotifications(repository.getAvailableUpdates())
    }
}
