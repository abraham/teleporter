package studio.teleporter.companion

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.domain.InstalledAppsScanState
import studio.teleporter.companion.domain.PackageReconciliationCoordinator
import studio.teleporter.companion.domain.engine.FDroidSyncUpdate
import studio.teleporter.companion.domain.engine.GitCacheUpdate
import studio.teleporter.companion.domain.engine.PackageChangeAction
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.sync.SyncConfig
import studio.teleporter.companion.sync.SyncProtocolCodec
import studio.teleporter.companion.sync.SyncRequestHandler
import studio.teleporter.companion.sync.SyncSocketRequest

class SyncHandlerAndReconciliationTest {

    @Test
    fun syncRequestHandlerHandlesPingPullPushInstalledAndErrors() = runBlocking {
        val dao = InMemoryCompanionDao()
        var lastUpdatedAt: String? = null
        val repository = CompanionRepository(
            dao = dao,
            readConfigUpdatedAt = { lastUpdatedAt },
            recordConfigUpdatedAt = { lastUpdatedAt = it },
        )

        var macSyncCount = 0
        var reconcileCount = 0
        var matchedRefreshes = 0
        val notifiedBatches = mutableListOf<List<AvailableUpdate>>()
        val scannedApps = listOf(
            InstalledApp(
                packageName = "org.example.app",
                appName = "Sample App",
                versionCode = 20L,
                versionName = "2.0.0",
            ),
        )

        val handler = SyncRequestHandler(
            repository = repository,
            readCompanionVersionCode = { 105L },
            isAdvancedProtectionEnabled = { true },
            reconcileAndRefreshInstalledApps = {
                reconcileCount += 1
                scannedApps
            },
            refreshFDroidMatchedSources = { matchedRefreshes += 1 },
            refreshNotifications = { notifiedBatches.add(it) },
            recordLastMacSync = { macSyncCount += 1 },
        )

        // 1. PING
        val ping = handler.handle(SyncSocketRequest(SyncProtocolCodec.METHOD_PING))
        assertTrue(ping.ok)
        assertEquals(SyncProtocolCodec.PROTOCOL_VERSION, ping.protocolVersion)
        assertEquals(105L, ping.companionVersionCode)
        assertEquals(true, ping.advancedProtectionEnabled)

        // 2. PULL_CONFIG seeds defaults if empty and records sync timestamp.
        val pull = handler.handle(SyncSocketRequest(SyncProtocolCodec.METHOD_PULL_CONFIG))
        assertTrue(pull.ok)
        assertNotNull(pull.configBase64)
        val pulledConfig = SyncProtocolCodec.decodeConfig(pull.configBase64!!)
        assertEquals(listOf(CompanionRepository.OFFICIAL_FDROID_REPO.id), pulledConfig.fdroidRepos.map { it.id })
        assertEquals(1, macSyncCount)

        // 3. PUSH_CONFIG rejects missing or invalid args.
        val missingArg = handler.handle(SyncSocketRequest(SyncProtocolCodec.METHOD_PUSH_CONFIG, arg = null))
        assertFalse(missingArg.ok)
        assertEquals("Missing base64url config argument", missingArg.error)

        val invalidArg = handler.handle(SyncSocketRequest(SyncProtocolCodec.METHOD_PUSH_CONFIG, arg = "%%%invalid%%%"))
        assertFalse(invalidArg.ok)
        assertEquals(1, macSyncCount)

        // 4. PUSH_CONFIG imports config, reconciles, refreshes matched sources & notifications, and records sync.
        val incoming = SyncConfig(
            schemaVersion = 1,
            updatedAt = "2026-12-04T20:00:00Z",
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
        )
        val push = handler.handle(
            SyncSocketRequest(SyncProtocolCodec.METHOD_PUSH_CONFIG, SyncProtocolCodec.encodeConfig(incoming))
        )
        assertTrue(push.ok)
        assertEquals("2026-12-04T20:00:00Z", push.appliedUpdatedAt)
        assertEquals(1, reconcileCount)
        assertEquals(1, matchedRefreshes)
        assertEquals(1, notifiedBatches.size)
        assertEquals(2, macSyncCount)
        assertEquals(listOf("github-o-r"), repository.getGitReleaseApps().map { it.id })

        // 5. GET_INSTALLED_PACKAGES reconciles and encodes installed packages.
        val installedResp = handler.handle(SyncSocketRequest(SyncProtocolCodec.METHOD_GET_INSTALLED_PACKAGES))
        assertTrue(installedResp.ok)
        val decodedApps = SyncProtocolCodec.decodeInstalledPackages(installedResp.packagesBase64!!)
        assertEquals(scannedApps, decodedApps)
        assertEquals(2, reconcileCount)

        // 6. Unknown method returns error.
        val unknown = handler.handle(SyncSocketRequest("unknownMethod"))
        assertFalse(unknown.ok)
        assertTrue(unknown.error!!.contains("unknownMethod"))
    }

    @Test
    fun pushIsRejectedWithoutChangesWhenPhoneSettingsChangedSincePull() = runBlocking {
        var lastUpdatedAt: String? = null
        val repository = CompanionRepository(
            dao = InMemoryCompanionDao(),
            readConfigUpdatedAt = { lastUpdatedAt },
            recordConfigUpdatedAt = { lastUpdatedAt = it },
        )
        var macSyncCount = 0
        val handler = SyncRequestHandler(
            repository = repository,
            readCompanionVersionCode = { 1L },
            isAdvancedProtectionEnabled = { false },
            reconcileAndRefreshInstalledApps = { emptyList() },
            refreshNotifications = {},
            recordLastMacSync = { macSyncCount += 1 },
        )
        suspend fun pull() = handler.handle(SyncSocketRequest(SyncProtocolCodec.METHOD_PULL_CONFIG))
        suspend fun push(config: SyncConfig, expectedRevision: String?) = handler.handle(
            SyncSocketRequest(
                method = SyncProtocolCodec.METHOD_PUSH_CONFIG,
                arg = SyncProtocolCodec.encodeConfig(config),
                expectedRevision = expectedRevision,
            ),
        )

        val firstPull = pull()
        val merged = SyncProtocolCodec.decodeConfig(firstPull.configBase64!!)
            .copy(updatedAt = "2026-12-28T10:00:00Z", ignoredPackages = listOf("org.from.mac"))
        repository.setIgnored("org.from.phone", true)
        val editedAt = lastUpdatedAt

        val rejected = push(merged, firstPull.configRevision)
        assertFalse(rejected.ok)
        assertEquals(SyncProtocolCodec.ERROR_CONFIG_CHANGED, rejected.errorCode)
        assertEquals(listOf("org.from.phone"), repository.getIgnoredPackages())
        assertEquals(editedAt, lastUpdatedAt)
        assertEquals(1, macSyncCount)

        // Pulling again yields a revision that is accepted, even if only updatedAt moved since.
        val secondPull = pull()
        lastUpdatedAt = "2026-12-28T11:00:00Z"
        assertTrue(push(merged, secondPull.configRevision).ok)
        assertEquals(listOf("org.from.mac"), repository.getIgnoredPackages())

        // An older Teleporter Studio sends no revision and keeps its unconditional push.
        repository.setIgnored("org.from.phone", true)
        assertTrue(push(merged, null).ok)
        assertEquals(listOf("org.from.mac"), repository.getIgnoredPackages())
    }

    @Test
    fun reconciliationCoordinatorDeduplicatesColdStartAndRescansAfterWindow() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        repository.seedDefaultsIfEmpty()

        var nowMillis = 10_000L
        var scanCount = 0
        var resolveCount = 0
        val currentApps = listOf(
            InstalledApp(
                packageName = "org.example.notes",
                appName = "Notes",
                versionCode = 2L,
                versionName = "2.0.0",
            ),
        )

        val coordinator = PackageReconciliationCoordinator(
            repository = repository,
            scanInstalledApps = {
                scanCount += 1
                currentApps
            },
            inspectPackage = { pkg -> currentApps.firstOrNull { it.packageName == pkg } },
            resolveFDroidMatchedRepos = { repos, apps, _ ->
                resolveCount += 1
                apps.associate { it.packageName to repos.first().name }
            },
            hasActiveNotificationHistory = { false },
            refreshNotifications = {},
            cancelNotification = {},
            clockMillis = { nowMillis },
            minRescanIntervalMillis = 2_000L,
        )

        // Simulate cold-start race: Application.onCreate and MainActivity.onResume call concurrently.
        val (first, second) = listOf(
            async { coordinator.reconcileAndRefreshIfStale() },
            async { coordinator.reconcileAndRefreshIfStale() },
        ).awaitAll()
        assertEquals(currentApps, first)
        assertEquals(currentApps, second)
        assertEquals(1, scanCount)
        assertEquals(1, resolveCount)
        assertEquals(mapOf("org.example.notes" to "F-Droid"), coordinator.fdroidMatchedSources.value)

        // Still within 2s freshness window -> skipped.
        nowMillis += 1_500L
        coordinator.reconcileAndRefreshIfStale()
        assertEquals(1, scanCount)

        // After freshness window expires -> rescans cleanly.
        nowMillis += 1_000L
        coordinator.reconcileAndRefreshIfStale()
        assertEquals(2, scanCount)
        assertEquals(2, resolveCount)
        assertEquals(InstalledAppsScanState.Success(currentApps), coordinator.scanState.value)
    }

    @Test
    fun reconciliationCoordinatorTracksInitialErrorAndPreservesPreviousAppsOnFailure() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        var shouldFail = true
        val apps = listOf(
            InstalledApp(packageName = "org.example.a", appName = "A", versionCode = 1L, versionName = "1.0")
        )
        val coordinator = PackageReconciliationCoordinator(
            repository = repository,
            scanInstalledApps = {
                if (shouldFail) throw IllegalStateException("Binder failure")
                apps
            },
            inspectPackage = { null },
            resolveFDroidMatchedRepos = { _, _, _ -> emptyMap() },
            hasActiveNotificationHistory = { false },
            refreshNotifications = {},
            cancelNotification = {},
        )

        assertEquals(InstalledAppsScanState.Initial, coordinator.scanState.value)

        // Initial scan failure transitions to Error without throwing out of startup reconciliation.
        coordinator.reconcileAndRefreshIfStale()
        val initialErr = coordinator.scanState.value as InstalledAppsScanState.Error
        assertEquals("Binder failure", initialErr.message)
        assertNull(initialErr.previousApps)

        // Retry immediately succeeds (failed run did not set freshness timestamp).
        shouldFail = false
        coordinator.reconcileAndRefreshIfStale()
        assertEquals(InstalledAppsScanState.Success(apps), coordinator.scanState.value)

        // Subsequent manual refresh failure preserves previously loaded apps in Error state.
        shouldFail = true
        val thrown = runCatching { coordinator.refreshInstalledAppsAndSources() }.exceptionOrNull()
        assertNotNull(thrown)
        val refreshErr = coordinator.scanState.value as InstalledAppsScanState.Error
        assertEquals(apps, refreshErr.previousApps)
    }

    @Test
    fun reconciliationCoordinatorClearsUpdatedOrRemovedPackagesAndCancelsStaleNotification() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        repository.insertAvailableUpdates(
            listOf(
                AvailableUpdate(
                    packageName = "org.example.updated",
                    appName = "Updated",
                    sourceId = "fdroid-official",
                    sourceLabel = "F-Droid",
                    installedVersionName = "1.0",
                    installedVersionCode = 1,
                    availableVersionLabel = "2.0",
                    availableVersionCode = 2,
                    detectedAt = 1000L,
                ),
            ),
        )

        var installedApps = listOf(
            InstalledApp(
                packageName = "org.example.updated",
                appName = "Updated",
                versionCode = 2L,
                versionName = "2.0",
            ),
        )
        var hasHistory = true
        var cancelCalls = 0
        val notifiedBatches = mutableListOf<List<AvailableUpdate>>()

        val coordinator = PackageReconciliationCoordinator(
            repository = repository,
            scanInstalledApps = { installedApps },
            inspectPackage = { pkg -> installedApps.firstOrNull { it.packageName == pkg } },
            resolveFDroidMatchedRepos = { _, _, _ -> emptyMap() },
            hasActiveNotificationHistory = { hasHistory },
            refreshNotifications = { remaining ->
                notifiedBatches.add(remaining)
                if (remaining.isEmpty()) hasHistory = false
            },
            cancelNotification = {
                cancelCalls += 1
                hasHistory = false
            },
        )

        coordinator.reconcilePendingUpdates()
        assertTrue(repository.getAvailableUpdates().isEmpty())
        assertEquals(1, notifiedBatches.size)
        assertTrue(notifiedBatches.single().isEmpty())

        // If pending updates are already empty but stale notification history remains, cancelNotification is invoked.
        hasHistory = true
        coordinator.reconcilePendingUpdates()
        assertEquals(1, cancelCalls)

        // Package change broadcast clears matching pending update and updates installedApps + matched sources.
        repository.insertAvailableUpdates(
            listOf(
                AvailableUpdate(
                    packageName = "org.example.removed",
                    appName = "Removed",
                    sourceId = "fdroid-official",
                    sourceLabel = "F-Droid",
                    installedVersionName = "1.0",
                    installedVersionCode = 1,
                    availableVersionLabel = "2.0",
                    availableVersionCode = 2,
                    detectedAt = 1000L,
                ),
            ),
        )
        installedApps = emptyList()
        coordinator.handlePackageChange("org.example.removed", PackageChangeAction.REMOVED)
        assertTrue(repository.getAvailableUpdates().isEmpty())
        assertTrue(coordinator.installedApps.value.isEmpty())
        assertEquals(2, notifiedBatches.size)
    }

    @Test
    fun repositoryWrapsMultiStepMutationsInTransactionsAndSkipsTimestampOnFailure() = runBlocking {
        val dao = InMemoryCompanionDao()
        var transactionCount = 0
        var failNextTransaction = false
        var lastUpdatedAt: String? = null

        val repository = CompanionRepository(
            dao = dao,
            readConfigUpdatedAt = { lastUpdatedAt },
            recordConfigUpdatedAt = { lastUpdatedAt = it },
            inTransaction = { block ->
                transactionCount += 1
                if (failNextTransaction) {
                    failNextTransaction = false
                    throw IllegalStateException("Simulated transaction rollback")
                }
                block()
            },
        )

        repository.importSyncConfig(
            SyncConfig(
                schemaVersion = 1,
                updatedAt = "2026-12-04T10:00:00Z",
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
        assertEquals(1, transactionCount)
        assertEquals("2026-12-04T10:00:00Z", lastUpdatedAt)

        repository.applyUpdateCheckResult(
            fdroidSyncUpdates = listOf(FDroidSyncUpdate("fdroid-a", 1_700_000_000_000L)),
            gitCacheUpdates = listOf(
                GitCacheUpdate(
                    appId = "github-o-r",
                    etag = "\"etag-1\"",
                    releaseId = "42",
                    releaseTag = "v1.2.0",
                    releaseNotes = "Notes",
                ),
            ),
            availableUpdates = listOf(
                AvailableUpdate(
                    packageName = "org.example.app",
                    appName = "App",
                    sourceId = "fdroid-a",
                    sourceLabel = "Repo A",
                    installedVersionName = "1.0",
                    installedVersionCode = 1,
                    availableVersionLabel = "2.0",
                    availableVersionCode = 2,
                    detectedAt = 1_700_000_001_000L,
                ),
            ),
            checkedAt = 1_700_000_001_000L,
        )
        assertEquals(2, transactionCount)
        assertEquals(1_700_000_000_000L, repository.getFDroidRepos().single().lastTimestamp)
        assertEquals("v1.2.0", repository.getGitReleaseApps().single().latestReleaseTag)
        assertEquals(1, repository.getAvailableUpdates().size)

        // When transaction fails, recordConfigUpdatedAt must NOT be updated.
        val previousUpdatedAt = lastUpdatedAt
        failNextTransaction = true
        val thrown = runCatching { repository.setIgnored("org.example.app", true) }.exceptionOrNull()
        assertNotNull(thrown)
        assertEquals(3, transactionCount)
        assertEquals(previousUpdatedAt, lastUpdatedAt)
        assertNull(repository.getIgnoredPackages().firstOrNull())
    }
}
