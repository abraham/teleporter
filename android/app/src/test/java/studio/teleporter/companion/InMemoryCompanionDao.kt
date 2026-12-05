package studio.teleporter.companion

import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.map
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionDao
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.db.IgnoredPackageEntity
import studio.teleporter.companion.data.db.PinnedSourceEntity

internal class InMemoryCompanionDao : CompanionDao {
    private val fdroidRepos = MutableStateFlow<List<FDroidRepoEntity>>(emptyList())
    private val gitApps = MutableStateFlow<List<GitReleaseAppEntity>>(emptyList())
    private val updates = MutableStateFlow<List<AvailableUpdateEntity>>(emptyList())
    private val ignored = MutableStateFlow<Set<String>>(emptySet())
    private val pinned = MutableStateFlow<Map<String, String>>(emptyMap())

    override fun observeFDroidRepos(): Flow<List<FDroidRepoEntity>> = fdroidRepos
    override suspend fun getFDroidRepos(): List<FDroidRepoEntity> = fdroidRepos.value
    override suspend fun upsertFDroidRepos(repos: List<FDroidRepoEntity>) {
        val map = fdroidRepos.value.associateBy { it.id }.toMutableMap()
        repos.forEach { map[it.id] = it }
        fdroidRepos.value = map.values.sortedWith(compareBy<FDroidRepoEntity> { it.priority }.thenBy { it.name })
    }
    override suspend fun deleteFDroidRepo(id: String) {
        fdroidRepos.value = fdroidRepos.value.filterNot { it.id == id }
    }
    override suspend fun updateFDroidSyncState(id: String, timestamp: Long, syncedAt: Long) {
        fdroidRepos.value = fdroidRepos.value.map {
            if (it.id == id) it.copy(lastTimestamp = timestamp, lastSyncedAt = syncedAt) else it
        }
    }

    override fun observeGitReleaseApps(): Flow<List<GitReleaseAppEntity>> = gitApps
    override suspend fun getGitReleaseApps(): List<GitReleaseAppEntity> = gitApps.value
    override suspend fun upsertGitReleaseApps(apps: List<GitReleaseAppEntity>) {
        val map = gitApps.value.associateBy { it.id }.toMutableMap()
        apps.forEach { map[it.id] = it }
        gitApps.value = map.values.sortedBy { it.displayName }
    }
    override suspend fun deleteGitReleaseApp(id: String) {
        gitApps.value = gitApps.value.filterNot { it.id == id }
    }
    override suspend fun updateGitReleaseCache(
        id: String,
        etag: String?,
        releaseId: String?,
        releaseTag: String?,
        releaseNotes: String?,
        clearCachedRelease: Boolean,
        checkedAt: Long,
    ) {
        gitApps.value = gitApps.value.map { existing ->
            if (existing.id != id) existing else existing.copy(
                etag = etag,
                latestReleaseId = if (clearCachedRelease) null else releaseId ?: existing.latestReleaseId,
                latestReleaseTag = if (clearCachedRelease) null else releaseTag ?: existing.latestReleaseTag,
                latestReleaseNotes = if (clearCachedRelease) null else releaseNotes ?: existing.latestReleaseNotes,
                lastCheckedAt = checkedAt,
            )
        }
    }

    override fun observeAvailableUpdates(): Flow<List<AvailableUpdateEntity>> = updates
    override suspend fun getAvailableUpdates(): List<AvailableUpdateEntity> = updates.value
    override suspend fun clearAvailableUpdates() {
        updates.value = emptyList()
    }
    override suspend fun deleteAvailableUpdate(packageName: String) {
        updates.value = updates.value.filterNot { it.packageName == packageName }
    }
    override suspend fun deleteAvailableUpdatesBySource(sourceId: String) {
        updates.value = updates.value.filterNot { it.sourceId == sourceId }
    }
    override suspend fun insertAvailableUpdates(updates: List<AvailableUpdateEntity>) {
        val map = this.updates.value.associateBy { it.packageName }.toMutableMap()
        updates.forEach { map[it.packageName] = it }
        this.updates.value = map.values.sortedBy { it.appName }
    }

    override fun observeIgnoredPackages(): Flow<List<String>> = ignored.map { it.sorted() }
    override suspend fun getIgnoredPackages(): List<String> = ignored.value.sorted()
    override suspend fun insertIgnoredPackage(entity: IgnoredPackageEntity) {
        ignored.value = ignored.value + entity.packageName
    }
    override suspend fun deleteIgnoredPackage(packageName: String) {
        ignored.value = ignored.value - packageName
    }
    override suspend fun clearIgnoredPackages() {
        ignored.value = emptySet()
    }

    override suspend fun getPinnedSources(): List<PinnedSourceEntity> =
        pinned.value.map { (pkg, src) -> PinnedSourceEntity(pkg, src) }
    override suspend fun upsertPinnedSources(entries: List<PinnedSourceEntity>) {
        val map = pinned.value.toMutableMap()
        entries.forEach { map[it.packageName] = it.sourceId }
        pinned.value = map
    }
    override suspend fun clearPinnedSources() {
        pinned.value = emptyMap()
    }
}
