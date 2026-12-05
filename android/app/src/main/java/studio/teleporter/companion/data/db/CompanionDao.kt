package studio.teleporter.companion.data.db

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Transaction
import kotlinx.coroutines.flow.Flow

@Dao
interface CompanionDao {
    // F-Droid Repositories
    @Query("SELECT * FROM fdroid_repos ORDER BY priority ASC, name ASC")
    fun observeFDroidRepos(): Flow<List<FDroidRepoEntity>>

    @Query("SELECT * FROM fdroid_repos ORDER BY priority ASC, name ASC")
    suspend fun getFDroidRepos(): List<FDroidRepoEntity>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertFDroidRepos(repos: List<FDroidRepoEntity>)

    @Query("DELETE FROM fdroid_repos WHERE id = :id")
    suspend fun deleteFDroidRepo(id: String)

    @Query("UPDATE fdroid_repos SET lastTimestamp = :timestamp, lastSyncedAt = :syncedAt WHERE id = :id")
    suspend fun updateFDroidSyncState(id: String, timestamp: Long, syncedAt: Long)

    // Tracked Git Release Apps
    @Query("SELECT * FROM git_release_apps ORDER BY displayName ASC")
    fun observeGitReleaseApps(): Flow<List<GitReleaseAppEntity>>

    @Query("SELECT * FROM git_release_apps ORDER BY displayName ASC")
    suspend fun getGitReleaseApps(): List<GitReleaseAppEntity>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertGitReleaseApps(apps: List<GitReleaseAppEntity>)

    @Query("DELETE FROM git_release_apps WHERE id = :id")
    suspend fun deleteGitReleaseApp(id: String)

    @Query(
        """
        UPDATE git_release_apps
        SET etag = :etag,
            latestReleaseId = CASE WHEN :clearCachedRelease = 1 THEN NULL ELSE COALESCE(:releaseId, latestReleaseId) END,
            latestReleaseTag = CASE WHEN :clearCachedRelease = 1 THEN NULL ELSE COALESCE(:releaseTag, latestReleaseTag) END,
            latestReleaseNotes = CASE WHEN :clearCachedRelease = 1 THEN NULL ELSE COALESCE(:releaseNotes, latestReleaseNotes) END,
            lastCheckedAt = :checkedAt
        WHERE id = :id
        """
    )
    suspend fun updateGitReleaseCache(
        id: String,
        etag: String?,
        releaseId: String?,
        releaseTag: String?,
        releaseNotes: String?,
        clearCachedRelease: Boolean,
        checkedAt: Long,
    )

    // Available Updates
    @Query("SELECT * FROM available_updates ORDER BY appName ASC")
    fun observeAvailableUpdates(): Flow<List<AvailableUpdateEntity>>

    @Query("SELECT * FROM available_updates ORDER BY appName ASC")
    suspend fun getAvailableUpdates(): List<AvailableUpdateEntity>

    @Query("DELETE FROM available_updates")
    suspend fun clearAvailableUpdates()

    @Query("DELETE FROM available_updates WHERE packageName = :packageName")
    suspend fun deleteAvailableUpdate(packageName: String)

    @Query("DELETE FROM available_updates WHERE sourceId = :sourceId")
    suspend fun deleteAvailableUpdatesBySource(sourceId: String)

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insertAvailableUpdates(updates: List<AvailableUpdateEntity>)

    @Transaction
    suspend fun replaceAvailableUpdates(updates: List<AvailableUpdateEntity>) {
        clearAvailableUpdates()
        if (updates.isNotEmpty()) {
            insertAvailableUpdates(updates)
        }
    }

    // Ignored Packages
    @Query("SELECT packageName FROM ignored_packages ORDER BY packageName ASC")
    fun observeIgnoredPackages(): Flow<List<String>>

    @Query("SELECT packageName FROM ignored_packages ORDER BY packageName ASC")
    suspend fun getIgnoredPackages(): List<String>

    @Insert(onConflict = OnConflictStrategy.IGNORE)
    suspend fun insertIgnoredPackage(entity: IgnoredPackageEntity)

    @Query("DELETE FROM ignored_packages WHERE packageName = :packageName")
    suspend fun deleteIgnoredPackage(packageName: String)

    @Query("DELETE FROM ignored_packages")
    suspend fun clearIgnoredPackages()

    // Pinned Package Sources
    @Query("SELECT * FROM pinned_package_sources")
    suspend fun getPinnedSources(): List<PinnedSourceEntity>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertPinnedSources(entries: List<PinnedSourceEntity>)

    @Query("DELETE FROM pinned_package_sources")
    suspend fun clearPinnedSources()
}
