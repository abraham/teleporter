package studio.teleporter.companion.data.db

import java.time.Instant
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map
import studio.teleporter.companion.domain.engine.FDroidSyncUpdate
import studio.teleporter.companion.domain.engine.GitCacheUpdate
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.sync.SyncConfig
import studio.teleporter.companion.sync.SyncProtocolCodec

class CompanionRepository(
    private val dao: CompanionDao,
    private val readConfigUpdatedAt: () -> String? = { null },
    private val recordConfigUpdatedAt: (String) -> Unit = {},
    private val inTransaction: suspend (suspend () -> Unit) -> Unit = { it() },
) {
    val fdroidRepos: Flow<List<FDroidRepo>> = dao.observeFDroidRepos().map { list -> list.map(FDroidRepoEntity::toDomain) }
    val gitReleaseApps: Flow<List<GitReleaseApp>> = dao.observeGitReleaseApps().map { list -> list.map(GitReleaseAppEntity::toDomain) }
    val availableUpdates: Flow<List<AvailableUpdate>> = dao.observeAvailableUpdates().map { list -> list.map(AvailableUpdateEntity::toDomain) }
    val ignoredPackages: Flow<List<String>> = dao.observeIgnoredPackages()

    suspend fun seedDefaultsIfEmpty() {
        if (dao.getFDroidRepos().isEmpty()) {
            dao.upsertFDroidRepos(listOf(FDroidRepoEntity.fromDomain(FDroidRepo.OFFICIAL_FDROID_REPO)))
        }
    }

    suspend fun setFDroidRepoEnabled(id: String, enabled: Boolean) {
        var changed = false
        inTransaction {
            dao.getFDroidRepos().firstOrNull { it.id == id }?.let { existing ->
                dao.upsertFDroidRepos(listOf(existing.copy(enabled = enabled)))
                changed = true
            }
        }
        if (changed) recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun upsertFDroidRepo(repo: FDroidRepo) {
        dao.upsertFDroidRepos(listOf(FDroidRepoEntity.fromDomain(repo)))
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun deleteFDroidRepo(id: String) {
        inTransaction {
            dao.deleteFDroidRepo(id)
            dao.deleteAvailableUpdatesBySource(id)
        }
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun upsertGitReleaseApp(app: GitReleaseApp) {
        dao.upsertGitReleaseApps(listOf(GitReleaseAppEntity.fromDomain(app)))
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun setGitReleaseAppEnabled(id: String, enabled: Boolean) {
        var changed = false
        inTransaction {
            dao.getGitReleaseApps().firstOrNull { it.id == id }?.let { existing ->
                dao.upsertGitReleaseApps(listOf(existing.copy(enabled = enabled)))
                changed = true
            }
        }
        if (changed) recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun deleteGitReleaseApp(id: String) {
        inTransaction {
            dao.deleteGitReleaseApp(id)
            dao.deleteAvailableUpdatesBySource(id)
        }
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun getFDroidRepos(): List<FDroidRepo> = dao.getFDroidRepos().map(FDroidRepoEntity::toDomain)

    suspend fun getGitReleaseApps(): List<GitReleaseApp> = dao.getGitReleaseApps().map(GitReleaseAppEntity::toDomain)

    suspend fun getAvailableUpdates(): List<AvailableUpdate> = dao.getAvailableUpdates().map(AvailableUpdateEntity::toDomain)

    suspend fun getIgnoredPackages(): List<String> = dao.getIgnoredPackages()

    suspend fun getPinnedSources(): Map<String, String> =
        dao.getPinnedSources().associate { it.packageName to it.sourceId }

    suspend fun insertAvailableUpdates(updates: List<AvailableUpdate>) {
        if (updates.isNotEmpty()) {
            dao.insertAvailableUpdates(updates.map(AvailableUpdateEntity::fromDomain))
        }
    }

    suspend fun setIgnored(packageName: String, ignored: Boolean) {
        inTransaction {
            if (ignored) {
                dao.insertIgnoredPackage(IgnoredPackageEntity(packageName))
                dao.deleteAvailableUpdate(packageName)
            } else {
                dao.deleteIgnoredPackage(packageName)
            }
        }
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun onPackageUpdatedOrRemoved(packageName: String) {
        dao.deleteAvailableUpdate(packageName)
    }

    suspend fun applyUpdateCheckResult(
        fdroidSyncUpdates: List<FDroidSyncUpdate>,
        gitCacheUpdates: List<GitCacheUpdate>,
        availableUpdates: List<AvailableUpdate>,
        checkedAt: Long,
    ) {
        inTransaction {
            for (fdroidUpdate in fdroidSyncUpdates) {
                dao.updateFDroidSyncState(fdroidUpdate.repoId, fdroidUpdate.timestamp, checkedAt)
            }
            for (gitUpdate in gitCacheUpdates) {
                dao.updateGitReleaseCache(
                    id = gitUpdate.appId,
                    etag = gitUpdate.etag,
                    releaseId = gitUpdate.releaseId,
                    releaseTag = gitUpdate.releaseTag,
                    releaseNotes = gitUpdate.releaseNotes,
                    clearCachedRelease = gitUpdate.clearCachedRelease,
                    checkedAt = checkedAt,
                )
            }
            dao.replaceAvailableUpdates(availableUpdates.map(AvailableUpdateEntity::fromDomain))
        }
    }

    suspend fun exportSyncConfig(updatedAt: String? = null): SyncConfig {
        val repos = dao.getFDroidRepos().map { FDroidRepoConfig.fromDomain(it.toDomain()) }
        val gitApps = dao.getGitReleaseApps().map { GitReleaseAppConfig.fromDomain(it.toDomain()) }
        val ignored = dao.getIgnoredPackages()
        val pinned = dao.getPinnedSources().associate { it.packageName to it.sourceId }
        val resolvedUpdatedAt = updatedAt ?: readConfigUpdatedAt() ?: EPOCH_TIMESTAMP
        return SyncConfig(
            schemaVersion = 1,
            updatedAt = resolvedUpdatedAt,
            fdroidRepos = repos,
            gitReleaseApps = gitApps,
            ignoredPackages = ignored,
            pinnedPackageSources = pinned,
        )
    }

    /**
     * Replaces the synced settings with [config]. When [expectedRevision] is given, the settings are first compared
     * with it in the same transaction, and nothing is written if they have changed since that revision was read.
     *
     * @return whether [config] was applied.
     */
    suspend fun importSyncConfig(config: SyncConfig, expectedRevision: String? = null): Boolean {
        var applied = false
        inTransaction {
            if (expectedRevision != null &&
                SyncProtocolCodec.configRevision(exportSyncConfig()) != expectedRevision
            ) {
                return@inTransaction
            }

            val existingRepos = dao.getFDroidRepos().associate { it.id to it.toDomain() }
            val incomingRepoIds = config.fdroidRepos.map { it.id }.toSet()
            for (oldId in existingRepos.keys) {
                if (oldId !in incomingRepoIds) {
                    dao.deleteFDroidRepo(oldId)
                }
            }
            dao.upsertFDroidRepos(
                config.fdroidRepos.map { FDroidRepoEntity.fromDomain(it.toDomain(existingRepos[it.id])) }
            )

            val existingGit = dao.getGitReleaseApps().associate { it.id to it.toDomain() }
            val incomingGitIds = config.gitReleaseApps.map { it.id }.toSet()
            for (oldId in existingGit.keys) {
                if (oldId !in incomingGitIds) {
                    dao.deleteGitReleaseApp(oldId)
                }
            }
            dao.upsertGitReleaseApps(
                config.gitReleaseApps.map { GitReleaseAppEntity.fromDomain(it.toDomain(existingGit[it.id])) }
            )

            dao.clearIgnoredPackages()
            config.ignoredPackages.forEach { pkg ->
                dao.insertIgnoredPackage(IgnoredPackageEntity(pkg))
                dao.deleteAvailableUpdate(pkg)
            }

            dao.clearPinnedSources()
            if (config.pinnedPackageSources.isNotEmpty()) {
                dao.upsertPinnedSources(
                    config.pinnedPackageSources.map { (pkg, src) -> PinnedSourceEntity(pkg, src) }
                )
            }
            applied = true
        }

        if (applied) recordConfigUpdatedAt(config.updatedAt)
        return applied
    }

    companion object {
        const val EPOCH_TIMESTAMP = "1970-01-01T00:00:00Z"
        val OFFICIAL_FDROID_REPO: FDroidRepo = FDroidRepo.OFFICIAL_FDROID_REPO
    }
}
