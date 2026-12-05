package studio.teleporter.companion.data.db

import java.time.Instant
import kotlinx.coroutines.flow.Flow
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.SyncConfig

data class FDroidSyncStateUpdate(
    val repoId: String,
    val timestamp: Long,
)

data class GitReleaseCacheUpdate(
    val appId: String,
    val etag: String?,
    val releaseId: String?,
    val releaseTag: String?,
    val releaseNotes: String?,
    val clearCachedRelease: Boolean = false,
)

class CompanionRepository(
    private val dao: CompanionDao,
    private val readConfigUpdatedAt: () -> String? = { null },
    private val recordConfigUpdatedAt: (String) -> Unit = {},
    private val inTransaction: suspend (suspend () -> Unit) -> Unit = { it() },
) {
    val fdroidRepos: Flow<List<FDroidRepoEntity>> = dao.observeFDroidRepos()
    val gitReleaseApps: Flow<List<GitReleaseAppEntity>> = dao.observeGitReleaseApps()
    val availableUpdates: Flow<List<AvailableUpdateEntity>> = dao.observeAvailableUpdates()
    val ignoredPackages: Flow<List<String>> = dao.observeIgnoredPackages()

    suspend fun seedDefaultsIfEmpty() {
        if (dao.getFDroidRepos().isEmpty()) {
            dao.upsertFDroidRepos(listOf(FDroidRepoEntity.fromConfig(OFFICIAL_FDROID_REPO)))
        }
    }

    suspend fun setFDroidRepoEnabled(id: String, enabled: Boolean) {
        val existing = dao.getFDroidRepos().firstOrNull { it.id == id } ?: return
        dao.upsertFDroidRepos(listOf(existing.copy(enabled = enabled)))
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun upsertFDroidRepo(repo: FDroidRepoEntity) {
        dao.upsertFDroidRepos(listOf(repo))
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun deleteFDroidRepo(id: String) {
        inTransaction {
            dao.deleteFDroidRepo(id)
            dao.deleteAvailableUpdatesBySource(id)
        }
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun upsertGitReleaseApp(app: GitReleaseAppEntity) {
        dao.upsertGitReleaseApps(listOf(app))
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun setGitReleaseAppEnabled(id: String, enabled: Boolean) {
        val existing = dao.getGitReleaseApps().firstOrNull { it.id == id } ?: return
        dao.upsertGitReleaseApps(listOf(existing.copy(enabled = enabled)))
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun deleteGitReleaseApp(id: String) {
        inTransaction {
            dao.deleteGitReleaseApp(id)
            dao.deleteAvailableUpdatesBySource(id)
        }
        recordConfigUpdatedAt(Instant.now().toString())
    }

    suspend fun getFDroidRepos(): List<FDroidRepoEntity> = dao.getFDroidRepos()

    suspend fun getGitReleaseApps(): List<GitReleaseAppEntity> = dao.getGitReleaseApps()

    suspend fun getAvailableUpdates(): List<AvailableUpdateEntity> = dao.getAvailableUpdates()

    suspend fun getIgnoredPackages(): List<String> = dao.getIgnoredPackages()

    suspend fun getPinnedSources(): Map<String, String> =
        dao.getPinnedSources().associate { it.packageName to it.sourceId }

    suspend fun insertAvailableUpdates(updates: List<AvailableUpdateEntity>) {
        if (updates.isNotEmpty()) {
            dao.insertAvailableUpdates(updates)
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
        fdroidSyncUpdates: List<FDroidSyncStateUpdate>,
        gitCacheUpdates: List<GitReleaseCacheUpdate>,
        availableUpdates: List<AvailableUpdateEntity>,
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
            dao.replaceAvailableUpdates(availableUpdates)
        }
    }

    suspend fun exportSyncConfig(updatedAt: String? = null): SyncConfig {
        val repos = dao.getFDroidRepos().map { it.toConfig() }
        val gitApps = dao.getGitReleaseApps().map { it.toConfig() }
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

    suspend fun importSyncConfig(config: SyncConfig) {
        inTransaction {
            val existingRepos = dao.getFDroidRepos().associateBy { it.id }
            val incomingRepoIds = config.fdroidRepos.map { it.id }.toSet()
            for (oldId in existingRepos.keys) {
                if (oldId !in incomingRepoIds) {
                    dao.deleteFDroidRepo(oldId)
                }
            }
            dao.upsertFDroidRepos(
                config.fdroidRepos.map { FDroidRepoEntity.fromConfig(it, existingRepos[it.id]) }
            )

            val existingGit = dao.getGitReleaseApps().associateBy { it.id }
            val incomingGitIds = config.gitReleaseApps.map { it.id }.toSet()
            for (oldId in existingGit.keys) {
                if (oldId !in incomingGitIds) {
                    dao.deleteGitReleaseApp(oldId)
                }
            }
            dao.upsertGitReleaseApps(
                config.gitReleaseApps.map { GitReleaseAppEntity.fromConfig(it, existingGit[it.id]) }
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
        }

        recordConfigUpdatedAt(config.updatedAt)
    }

    companion object {
        const val EPOCH_TIMESTAMP = "1970-01-01T00:00:00Z"

        val OFFICIAL_FDROID_REPO = FDroidRepoConfig(
            id = "fdroid-official",
            name = "F-Droid",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
            enabled = true,
            priority = 0,
        )
    }
}
