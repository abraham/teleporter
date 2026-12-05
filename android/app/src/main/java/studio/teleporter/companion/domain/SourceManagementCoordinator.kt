package studio.teleporter.companion.domain

import java.util.UUID
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.scanner.InstalledAppInfo

/**
 * Coordinates user-initiated mutations to tracked sources and ignored packages so persistence,
 * F-Droid match caches, and active update notifications stay consistent across all entry points.
 */
class SourceManagementCoordinator(
    private val repository: CompanionRepository,
    private val refreshFDroidMatchedSources: suspend () -> Unit,
    private val refreshNotifications: (List<AvailableUpdateEntity>) -> Unit,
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
    ): FDroidRepoEntity {
        val resolvedPriority = priority ?: repository.getFDroidRepos().size
        val entity = FDroidRepoEntity(
            id = "fdroid-${idGenerator()}",
            name = input.name,
            url = input.url,
            fingerprintSha256 = input.fingerprintSha256,
            enabled = true,
            priority = resolvedPriority,
        )
        repository.upsertFDroidRepo(entity)
        refreshFDroidMatchedSources()
        return entity
    }

    suspend fun deleteFDroidRepo(repo: FDroidRepoEntity): List<AvailableUpdateEntity> {
        val removedUpdates = repository.getAvailableUpdates().filter { it.sourceId == repo.id }
        repository.deleteFDroidRepo(repo.id)
        refreshFDroidMatchedSources()
        refreshNotifications(repository.getAvailableUpdates())
        return removedUpdates
    }

    suspend fun restoreFDroidRepo(
        repo: FDroidRepoEntity,
        removedUpdates: List<AvailableUpdateEntity> = emptyList(),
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

    suspend fun addGitRepo(input: ValidatedGitRepoInput): GitReleaseAppEntity {
        val parsed = input.parsed
        val entity = GitReleaseAppEntity(
            id = parsed.id,
            provider = parsed.provider.name.lowercase(),
            displayName = input.displayName,
            repoUrl = parsed.canonicalUrl,
            owner = parsed.owner,
            repo = parsed.repo,
            assetFilterRegex = input.assetFilterRegex,
            includePrereleases = input.includePrereleases,
            enabled = true,
        )
        repository.upsertGitReleaseApp(entity)
        return entity
    }

    suspend fun linkInstalledAppToGitRepo(
        installed: InstalledAppInfo,
        input: ValidatedGitRepoInput,
    ): GitReleaseAppEntity {
        val parsed = input.parsed
        val entity = GitReleaseAppEntity(
            id = parsed.id,
            provider = parsed.provider.name.lowercase(),
            displayName = installed.appName,
            repoUrl = parsed.canonicalUrl,
            owner = parsed.owner,
            repo = parsed.repo,
            pinnedPackageName = installed.packageName,
            pinnedSignerSha256 = installed.signerSha256s.firstOrNull(),
            lastInstalledVersionCode = installed.versionCode.toInt(),
            enabled = true,
        )
        repository.upsertGitReleaseApp(entity)
        return entity
    }

    suspend fun deleteGitReleaseApp(app: GitReleaseAppEntity): List<AvailableUpdateEntity> {
        val removedUpdates = repository.getAvailableUpdates().filter { it.sourceId == app.id }
        repository.deleteGitReleaseApp(app.id)
        refreshNotifications(repository.getAvailableUpdates())
        return removedUpdates
    }

    suspend fun restoreGitReleaseApp(
        app: GitReleaseAppEntity,
        removedUpdates: List<AvailableUpdateEntity> = emptyList(),
    ) {
        repository.upsertGitReleaseApp(app)
        if (removedUpdates.isNotEmpty()) {
            repository.insertAvailableUpdates(removedUpdates)
        }
        refreshNotifications(repository.getAvailableUpdates())
    }
}
