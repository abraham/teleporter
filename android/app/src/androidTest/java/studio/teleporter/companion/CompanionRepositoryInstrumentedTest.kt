package studio.teleporter.companion

import androidx.room.withTransaction
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionDao
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.domain.engine.FDroidSyncUpdate
import studio.teleporter.companion.domain.engine.GitCacheUpdate
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.sync.SyncConfig

@RunWith(AndroidJUnit4::class)
class CompanionRepositoryInstrumentedTest {
    private lateinit var database: CompanionDatabase
    private lateinit var dao: CompanionDao
    private lateinit var repository: CompanionRepository
    private var trackedUpdatedAt: String? = null

    @Before
    fun setUp() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        database = CompanionDatabase.inMemory(context)
        dao = database.dao()
        trackedUpdatedAt = null
        repository = CompanionRepository(
            dao = dao,
            readConfigUpdatedAt = { trackedUpdatedAt },
            recordConfigUpdatedAt = { trackedUpdatedAt = it },
            inTransaction = { block -> database.withTransaction { block() } },
        )
    }

    @After
    fun tearDown() {
        database.close()
    }

    @Test
    fun seedDefaultsIsIdempotentAndImportExportPreservesSyncCacheState() = runBlocking {
        repository.seedDefaultsIfEmpty()
        repository.seedDefaultsIfEmpty()

        val seeded = dao.getFDroidRepos()
        assertEquals(1, seeded.size)
        assertEquals(CompanionRepository.OFFICIAL_FDROID_REPO.id, seeded.first().id)
        assertEquals(CompanionRepository.EPOCH_TIMESTAMP, repository.exportSyncConfig().updatedAt)

        dao.updateFDroidSyncState(seeded.first().id, timestamp = 1_700_000_000_000L, syncedAt = 1_700_000_100_000L)
        dao.replaceAvailableUpdates(
            listOf(
                AvailableUpdateEntity(
                    packageName = "org.example.ignored",
                    appName = "Ignored App",
                    sourceId = seeded.first().id,
                    sourceLabel = "F-Droid",
                    installedVersionName = "1.0",
                    installedVersionCode = 1,
                    availableVersionLabel = "2.0",
                    availableVersionCode = 2,
                    detectedAt = 1_700_000_100_000L,
                ),
                AvailableUpdateEntity(
                    packageName = "org.example.kept",
                    appName = "Kept App",
                    sourceId = seeded.first().id,
                    sourceLabel = "F-Droid",
                    installedVersionName = "1.0",
                    installedVersionCode = 1,
                    availableVersionLabel = "2.0",
                    availableVersionCode = 2,
                    detectedAt = 1_700_000_100_000L,
                ),
            ),
        )

        val incoming = SyncConfig(
            schemaVersion = 1,
            updatedAt = "2026-12-04T12:00:00Z",
            fdroidRepos = listOf(
                FDroidRepoConfig(
                    id = seeded.first().id,
                    name = "F-Droid Updated",
                    url = "https://f-droid.org/repo",
                    fingerprintSha256 = CompanionRepository.OFFICIAL_FDROID_REPO.fingerprintSha256.lowercase(),
                    enabled = true,
                    priority = 0,
                ),
            ),
            gitReleaseApps = listOf(
                GitReleaseAppConfig(
                    id = "github-o-r",
                    provider = GitProviderKind.GITHUB,
                    displayName = "Demo",
                    repoUrl = "https://github.com/o/r",
                    owner = "o",
                    repo = "r",
                    pinnedPackageName = "org.example.kept",
                ),
            ),
            ignoredPackages = listOf("org.example.ignored"),
            pinnedPackageSources = mapOf("org.example.kept" to "github-o-r"),
        )

        repository.importSyncConfig(incoming)

        val reposAfter = dao.getFDroidRepos()
        assertEquals(1, reposAfter.size)
        assertEquals("F-Droid Updated", reposAfter.first().name)
        assertEquals(1_700_000_000_000L, reposAfter.first().lastTimestamp)
        assertEquals(1_700_000_100_000L, reposAfter.first().lastSyncedAt)

        // Importing ignoredPackages clears matching pending updates while retaining others.
        val updatesAfter = dao.getAvailableUpdates()
        assertEquals(listOf("org.example.kept"), updatesAfter.map { it.packageName })

        val exported = repository.exportSyncConfig()
        assertEquals(incoming.copy(
            fdroidRepos = incoming.fdroidRepos.map { it.copy(fingerprintSha256 = it.fingerprintSha256.uppercase()) }
        ), exported)
    }

    @Test
    fun updateGitReleaseCachePreservesOnNotModifiedAndClearsWhenRequested() = runBlocking {
        repository.importSyncConfig(
            SyncConfig(
                schemaVersion = 1,
                updatedAt = "2026-12-04T12:00:00Z",
                gitReleaseApps = listOf(
                    GitReleaseAppConfig(
                        id = "github-o-app",
                        provider = GitProviderKind.GITHUB,
                        displayName = "App",
                        repoUrl = "https://github.com/o/app",
                        owner = "o",
                        repo = "app",
                    ),
                ),
            ),
        )

        dao.updateGitReleaseCache(
            id = "github-o-app",
            etag = "\"etag-1\"",
            releaseId = "101",
            releaseTag = "v1.2.0",
            releaseNotes = "Bug fixes",
            clearCachedRelease = false,
            checkedAt = 1000L,
        )
        // Simulate 304 NotModified (null release fields, clearCachedRelease = false)
        dao.updateGitReleaseCache(
            id = "github-o-app",
            etag = "\"etag-1\"",
            releaseId = null,
            releaseTag = null,
            releaseNotes = null,
            clearCachedRelease = false,
            checkedAt = 2000L,
        )
        val preserved = dao.getGitReleaseApps().single()
        assertEquals("101", preserved.latestReleaseId)
        assertEquals("v1.2.0", preserved.latestReleaseTag)
        assertEquals(2000L, preserved.lastCheckedAt)

        // Simulate incompatible asset or signature mismatch (clearCachedRelease = true)
        dao.updateGitReleaseCache(
            id = "github-o-app",
            etag = "\"etag-2\"",
            releaseId = null,
            releaseTag = null,
            releaseNotes = null,
            clearCachedRelease = true,
            checkedAt = 3000L,
        )
        val cleared = dao.getGitReleaseApps().single()
        assertEquals("\"etag-2\"", cleared.etag)
        assertNull(cleared.latestReleaseId)
        assertNull(cleared.latestReleaseTag)
        assertNull(cleared.latestReleaseNotes)
        assertTrue(cleared.lastCheckedAt == 3000L)
    }

    @Test
    fun deletingSourcesPrunesOnlyMatchingAvailableUpdatesAndAllowsRestore() = runBlocking {
        repository.importSyncConfig(
            SyncConfig(
                schemaVersion = 1,
                updatedAt = "2026-12-04T12:00:00Z",
                fdroidRepos = listOf(
                    FDroidRepoConfig(
                        id = "fdroid-a",
                        name = "Repo A",
                        url = "https://a.example.org/repo",
                        fingerprintSha256 = "A".repeat(64),
                    ),
                ),
                gitReleaseApps = listOf(
                    GitReleaseAppConfig(
                        id = "github-o-b",
                        provider = GitProviderKind.GITHUB,
                        displayName = "App B",
                        repoUrl = "https://github.com/o/b",
                        owner = "o",
                        repo = "b",
                    ),
                ),
            ),
        )
        val updateA = AvailableUpdate(
            packageName = "org.example.a",
            appName = "App A",
            sourceId = "fdroid-a",
            sourceLabel = "Repo A",
            installedVersionName = "1.0",
            installedVersionCode = 1,
            availableVersionLabel = "2.0",
            availableVersionCode = 2,
            detectedAt = 1_700_000_000_000L,
        )
        val updateB = AvailableUpdate(
            packageName = "org.example.b",
            appName = "App B",
            sourceId = "github-o-b",
            sourceLabel = "GitHub (o/b)",
            installedVersionName = "1.0",
            installedVersionCode = 1,
            availableVersionLabel = "v2.0",
            availableVersionCode = null,
            detectedAt = 1_700_000_000_000L,
        )
        repository.insertAvailableUpdates(listOf(updateA, updateB))
        assertEquals(2, repository.getAvailableUpdates().size)

        repository.deleteFDroidRepo("fdroid-a")
        assertTrue(repository.getFDroidRepos().isEmpty())
        assertEquals(listOf("org.example.b"), repository.getAvailableUpdates().map { it.packageName })
        assertTrue(trackedUpdatedAt != "2026-12-04T12:00:00Z")

        repository.deleteGitReleaseApp("github-o-b")
        assertTrue(dao.getGitReleaseApps().isEmpty())
        assertTrue(repository.getAvailableUpdates().isEmpty())

        repository.insertAvailableUpdates(emptyList())
        assertTrue(repository.getAvailableUpdates().isEmpty())

        repository.insertAvailableUpdates(listOf(updateA))
        assertEquals(listOf("org.example.a"), repository.getAvailableUpdates().map { it.packageName })
    }

    @Test
    fun applyUpdateCheckResultPersistsSyncStateCachesAndUpdatesAtomically() = runBlocking {
        repository.importSyncConfig(
            SyncConfig(
                schemaVersion = 1,
                updatedAt = "2026-12-04T12:00:00Z",
                fdroidRepos = listOf(FDroidRepoConfig.fromDomain(FDroidRepo.OFFICIAL_FDROID_REPO)),
                gitReleaseApps = listOf(
                    GitReleaseAppConfig(
                        id = "github-o-r",
                        provider = GitProviderKind.GITHUB,
                        displayName = "Demo",
                        repoUrl = "https://github.com/o/r",
                        owner = "o",
                        repo = "r",
                    ),
                ),
            ),
        )

        val update = AvailableUpdate(
            packageName = "org.example.app",
            appName = "App",
            sourceId = CompanionRepository.OFFICIAL_FDROID_REPO.id,
            sourceLabel = "F-Droid",
            installedVersionName = "1.0",
            installedVersionCode = 1,
            availableVersionLabel = "2.0",
            availableVersionCode = 2,
            detectedAt = 1_700_000_500_000L,
        )
        repository.applyUpdateCheckResult(
            fdroidSyncUpdates = listOf(
                FDroidSyncUpdate(CompanionRepository.OFFICIAL_FDROID_REPO.id, 1_700_000_000_000L),
            ),
            gitCacheUpdates = listOf(
                GitCacheUpdate(
                    appId = "github-o-r",
                    etag = "\"etag-9\"",
                    releaseId = "99",
                    releaseTag = "v2.0.0",
                    releaseNotes = "Release notes",
                ),
            ),
            availableUpdates = listOf(update),
            checkedAt = 1_700_000_500_000L,
        )

        assertEquals(1_700_000_000_000L, repository.getFDroidRepos().single().lastTimestamp)
        assertEquals(1_700_000_500_000L, repository.getFDroidRepos().single().lastSyncedAt)
        assertEquals("v2.0.0", repository.getGitReleaseApps().single().latestReleaseTag)
        assertEquals("\"etag-9\"", repository.getGitReleaseApps().single().etag)
        assertEquals(listOf("org.example.app"), repository.getAvailableUpdates().map { it.packageName })
    }
}
