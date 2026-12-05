package studio.teleporter.companion

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionDao
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.db.IgnoredPackageEntity
import studio.teleporter.companion.data.db.PinnedSourceEntity
import studio.teleporter.companion.data.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.gitreleases.TokenStore
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.domain.FDroidRepoValidationResult
import studio.teleporter.companion.domain.GitRepoValidationResult
import studio.teleporter.companion.domain.SourceInputValidator
import studio.teleporter.companion.domain.SourceManagementCoordinator
import studio.teleporter.companion.ui.CompanionUiEvent
import studio.teleporter.companion.ui.CompanionViewModel

class SourceManagementAndViewModelTest {

    @Test
    fun validatorRejectsInvalidFDroidInputsAndNormalizesValidOnes() {
        val httpError = SourceInputValidator.validateFDroidRepo(
            name = "Insecure",
            url = "http://apt.izzysoft.de/fdroid/repo",
            fingerprint = "a".repeat(64),
        )
        assertTrue(httpError is FDroidRepoValidationResult.Invalid)

        val malformedUri = SourceInputValidator.validateFDroidRepo(
            name = "Malformed",
            url = "https://bad host/repo",
            fingerprint = "a".repeat(64),
        )
        assertTrue(malformedUri is FDroidRepoValidationResult.Invalid)

        val missingHost = SourceInputValidator.validateFDroidRepo(
            name = "No Host",
            url = "https:///fdroid/repo",
            fingerprint = "a".repeat(64),
        )
        assertTrue(missingHost is FDroidRepoValidationResult.Invalid)

        val badFp = SourceInputValidator.validateFDroidRepo(
            name = "Bad FP",
            url = "https://apt.izzysoft.de/fdroid/repo",
            fingerprint = "not-hex",
        )
        assertTrue(badFp is FDroidRepoValidationResult.Invalid)

        val nonHex64 = SourceInputValidator.validateFDroidRepo(
            name = "Non-Hex 64",
            url = "https://apt.izzysoft.de/fdroid/repo",
            fingerprint = "G".repeat(64),
        )
        assertTrue(nonHex64 is FDroidRepoValidationResult.Invalid)

        val colonSeparatedFp = "ab:".repeat(31) + "cd"
        val validFallbackName = SourceInputValidator.validateFDroidRepo(
            name = "   ",
            url = "  https://apt.izzysoft.de/fdroid/repo  ",
            fingerprint = colonSeparatedFp,
        )
        assertTrue(validFallbackName is FDroidRepoValidationResult.Valid)
        val fallbackInput = (validFallbackName as FDroidRepoValidationResult.Valid).input
        assertEquals("apt.izzysoft.de", fallbackInput.name)
        assertEquals("https://apt.izzysoft.de/fdroid/repo", fallbackInput.url)
        assertEquals("AB".repeat(31) + "CD", fallbackInput.fingerprintSha256)

        val validCustomName = SourceInputValidator.validateFDroidRepo(
            name = "  IzzyOnDroid  ",
            url = "https://apt.izzysoft.de/fdroid/repo",
            fingerprint = "a".repeat(64),
        )
        assertEquals("IzzyOnDroid", (validCustomName as FDroidRepoValidationResult.Valid).input.name)
    }

    @Test
    fun validatorHandlesGitShorthandNonGitHubAndRegexErrors() {
        val unparseable = SourceInputValidator.validateGitRepo("not-a-repo")
        assertTrue(unparseable is GitRepoValidationResult.Invalid)
        assertNotNull((unparseable as GitRepoValidationResult.Invalid).repoError)
        assertNull(unparseable.regexError)

        val bothInvalid = SourceInputValidator.validateGitRepo(
            repoInput = "",
            assetFilterRegex = "[unclosed",
        )
        assertTrue(bothInvalid is GitRepoValidationResult.Invalid)
        val bothErr = bothInvalid as GitRepoValidationResult.Invalid
        assertNotNull(bothErr.repoError)
        assertNotNull(bothErr.regexError)
        assertEquals(bothErr.repoError, bothErr.primaryError)

        val nonGitHub = SourceInputValidator.validateGitRepo("https://gitlab.com/org/app")
        assertTrue(nonGitHub is GitRepoValidationResult.Invalid)
        assertEquals(
            GitRepoUrlParser.UNSUPPORTED_NON_GITHUB_MESSAGE,
            (nonGitHub as GitRepoValidationResult.Invalid).repoError,
        )

        val badRegex = SourceInputValidator.validateGitRepo(
            repoInput = "owner/repo",
            assetFilterRegex = "[unclosed",
        )
        assertTrue(badRegex is GitRepoValidationResult.Invalid)
        assertNull((badRegex as GitRepoValidationResult.Invalid).repoError)
        assertNotNull(badRegex.regexError)
        assertEquals(badRegex.regexError, badRegex.primaryError)

        val valid = SourceInputValidator.validateGitRepo(
            repoInput = "teleporter-studio/sample",
            displayName = "",
            assetFilterRegex = "  arm64  ",
            includePrereleases = true,
        )
        assertTrue(valid is GitRepoValidationResult.Valid)
        val input = (valid as GitRepoValidationResult.Valid).input
        assertEquals("https://github.com/teleporter-studio/sample", input.parsed.canonicalUrl)
        assertEquals("sample", input.displayName)
        assertEquals("arm64", input.assetFilterRegex)
        assertTrue(input.includePrereleases)

        val customNameBlankRegex = SourceInputValidator.validateGitRepo(
            repoInput = "https://github.com/teleporter-studio/sample",
            displayName = "  Custom Name  ",
            assetFilterRegex = "   ",
        )
        val customInput = (customNameBlankRegex as GitRepoValidationResult.Valid).input
        assertEquals("Custom Name", customInput.displayName)
        assertNull(customInput.assetFilterRegex)
    }

    @Test
    fun coordinatorIgnoringAndUnignoringPackageAlwaysRefreshesNotifications() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        dao.insertAvailableUpdates(
            listOf(
                sampleUpdate("org.example.one", "fdroid-official"),
                sampleUpdate("org.example.two", "fdroid-official"),
            )
        )

        val notifiedBatches = mutableListOf<List<AvailableUpdateEntity>>()
        val coordinator = SourceManagementCoordinator(
            repository = repository,
            refreshFDroidMatchedSources = {},
            refreshNotifications = { notifiedBatches.add(it) },
        )

        coordinator.setPackageIgnored("org.example.one", true)
        assertEquals(listOf("org.example.one"), dao.getIgnoredPackages())
        assertEquals(listOf("org.example.two"), dao.getAvailableUpdates().map { it.packageName })
        assertEquals(1, notifiedBatches.size)
        assertEquals(listOf("org.example.two"), notifiedBatches.last().map { it.packageName })

        coordinator.setPackageIgnored("org.example.one", false)
        assertTrue(dao.getIgnoredPackages().isEmpty())
        assertEquals(2, notifiedBatches.size)
    }

    @Test
    fun coordinatorAddsTogglesAndLinksSourcesWithExpectedSideEffects() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        var matchedRefreshes = 0
        var idCounter = 0
        val coordinator = SourceManagementCoordinator(
            repository = repository,
            refreshFDroidMatchedSources = { matchedRefreshes += 1 },
            refreshNotifications = {},
            idGenerator = { "id${++idCounter}" },
        )

        val firstRepoInput = (SourceInputValidator.validateFDroidRepo("Repo One", "https://one.example.org/repo", "A".repeat(64))
            as FDroidRepoValidationResult.Valid).input
        val secondRepoInput = (SourceInputValidator.validateFDroidRepo("Repo Two", "https://two.example.org/repo", "B".repeat(64))
            as FDroidRepoValidationResult.Valid).input

        val firstRepo = coordinator.addFDroidRepo(firstRepoInput)
        val secondRepo = coordinator.addFDroidRepo(secondRepoInput)
        assertEquals("fdroid-id1", firstRepo.id)
        assertEquals(0, firstRepo.priority)
        assertEquals("fdroid-id2", secondRepo.id)
        assertEquals(1, secondRepo.priority)
        assertEquals(2, matchedRefreshes)

        coordinator.setFDroidRepoEnabled(firstRepo.id, false)
        assertFalse(dao.getFDroidRepos().first { it.id == firstRepo.id }.enabled)
        assertEquals(3, matchedRefreshes)

        val gitInput = (SourceInputValidator.validateGitRepo(
            repoInput = "teleporter-studio/app",
            displayName = "Teleporter App",
            assetFilterRegex = "arm64",
            includePrereleases = true,
        ) as GitRepoValidationResult.Valid).input
        val addedGit = coordinator.addGitRepo(gitInput)
        assertEquals("github-teleporter-studio-app", addedGit.id)
        assertEquals("github", addedGit.provider)
        assertEquals("Teleporter App", addedGit.displayName)
        assertEquals("arm64", addedGit.assetFilterRegex)
        assertTrue(addedGit.includePrereleases)
        assertTrue(addedGit.enabled)

        coordinator.setGitReleaseAppEnabled(addedGit.id, false)
        assertFalse(dao.getGitReleaseApps().single().enabled)

        val installedWithSigner = InstalledAppInfo(
            packageName = "org.example.signed",
            appName = "Signed App",
            versionCode = 42L,
            versionName = "4.2.0",
            signerSha256s = listOf("C".repeat(64)),
        )
        val linkInput = (SourceInputValidator.validateGitRepo("owner/signed-app") as GitRepoValidationResult.Valid).input
        val linkedSigned = coordinator.linkInstalledAppToGitRepo(installedWithSigner, linkInput)
        assertEquals("Signed App", linkedSigned.displayName)
        assertEquals("org.example.signed", linkedSigned.pinnedPackageName)
        assertEquals("C".repeat(64), linkedSigned.pinnedSignerSha256)
        assertEquals(42, linkedSigned.lastInstalledVersionCode)

        val installedUnsigned = installedWithSigner.copy(packageName = "org.example.nosigner", signerSha256s = emptyList())
        val linkedUnsigned = coordinator.linkInstalledAppToGitRepo(installedUnsigned, linkInput)
        assertNull(linkedUnsigned.pinnedSignerSha256)
    }

    @Test
    fun coordinatorDeleteAndRestoreSourcePrunesAndRestoresUpdatesAndNotifications() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        val repo = FDroidRepoEntity(
            id = "fdroid-custom",
            name = "Custom Repo",
            url = "https://repo.example.org/fdroid/repo",
            fingerprintSha256 = "A".repeat(64),
        )
        val gitApp = GitReleaseAppEntity(
            id = "github-o-r",
            provider = "github",
            displayName = "Demo",
            repoUrl = "https://github.com/o/r",
            owner = "o",
            repo = "r",
        )
        dao.upsertFDroidRepos(listOf(repo))
        dao.upsertGitReleaseApps(listOf(gitApp))
        dao.insertAvailableUpdates(
            listOf(
                sampleUpdate("org.example.fdroid", repo.id),
                sampleUpdate("org.example.git", gitApp.id),
            )
        )

        var matchedRefreshes = 0
        val notifiedSnapshots = mutableListOf<List<String>>()
        val coordinator = SourceManagementCoordinator(
            repository = repository,
            refreshFDroidMatchedSources = { matchedRefreshes += 1 },
            refreshNotifications = { list -> notifiedSnapshots.add(list.map { it.packageName }) },
        )

        val removedFDroidUpdates = coordinator.deleteFDroidRepo(repo)
        assertEquals(listOf("org.example.fdroid"), removedFDroidUpdates.map { it.packageName })
        assertTrue(dao.getFDroidRepos().isEmpty())
        assertEquals(listOf("org.example.git"), dao.getAvailableUpdates().map { it.packageName })
        assertEquals(1, matchedRefreshes)
        assertEquals(listOf("org.example.git"), notifiedSnapshots.last())

        coordinator.restoreFDroidRepo(repo, removedFDroidUpdates)
        assertEquals(listOf(repo.id), dao.getFDroidRepos().map { it.id })
        assertEquals(setOf("org.example.fdroid", "org.example.git"), dao.getAvailableUpdates().map { it.packageName }.toSet())
        assertEquals(2, matchedRefreshes)
        assertEquals(setOf("org.example.fdroid", "org.example.git"), notifiedSnapshots.last().toSet())

        val removedGitUpdates = coordinator.deleteGitReleaseApp(gitApp)
        assertEquals(listOf("org.example.git"), removedGitUpdates.map { it.packageName })
        assertTrue(dao.getGitReleaseApps().isEmpty())
        assertEquals(listOf("org.example.fdroid"), dao.getAvailableUpdates().map { it.packageName })
        assertEquals(listOf("org.example.fdroid"), notifiedSnapshots.last())

        coordinator.restoreGitReleaseApp(gitApp, removedGitUpdates)
        assertEquals(listOf(gitApp.id), dao.getGitReleaseApps().map { it.id })
        assertEquals(setOf("org.example.fdroid", "org.example.git"), dao.getAvailableUpdates().map { it.packageName }.toSet())
        assertEquals(setOf("org.example.fdroid", "org.example.git"), notifiedSnapshots.last().toSet())
    }

    @Test
    fun viewModelCoordinatesStateValidationTokenAndUndoEvents() = runBlocking {
        val dao = InMemoryCompanionDao()
        val repository = CompanionRepository(dao)
        val repo = FDroidRepoEntity(
            id = "fdroid-custom",
            name = "IzzyOnDroid",
            url = "https://apt.izzysoft.de/fdroid/repo",
            fingerprintSha256 = "B".repeat(64),
        )
        dao.upsertFDroidRepos(listOf(repo))
        dao.insertAvailableUpdates(listOf(sampleUpdate("org.example.app", repo.id)))

        val tokenStore = FakeTokenStore()
        val isCheckingFlow = MutableStateFlow(false)
        val notified = mutableListOf<List<AvailableUpdateEntity>>()
        var installedRefreshes = 0
        val coordinator = SourceManagementCoordinator(
            repository = repository,
            refreshFDroidMatchedSources = {},
            refreshNotifications = { notified.add(it) },
            idGenerator = { "fixed123" },
        )

        val testScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val viewModel = CompanionViewModel(
                availableUpdates = repository.availableUpdates,
                isCheckingNow = isCheckingFlow,
                installedApps = MutableStateFlow(
                    listOf(
                        InstalledAppInfo(
                            packageName = "org.example.app",
                            appName = "Sample",
                            versionCode = 10,
                            versionName = "1.0.0",
                            signerSha256s = listOf("C".repeat(64)),
                        )
                    )
                ),
                fdroidMatchedSources = MutableStateFlow(emptyMap()),
                fdroidRepos = repository.fdroidRepos,
                gitApps = repository.gitReleaseApps,
                ignoredPackages = repository.ignoredPackages,
                settings = MutableStateFlow(CompanionSettings()),
                advancedProtectionStatus = MutableStateFlow(AdvancedProtectionStatus.DISABLED),
                sourceCoordinator = coordinator,
                tokenStore = tokenStore,
                companionVersionLabel = "v0.1.1 (101)",
                onCheckNow = {},
                onDismissIssues = {},
                onRefreshInstalledApps = { installedRefreshes += 1 },
                onUpdateCheckInterval = {},
                onUpdateWifiOnly = {},
                onUpdateWeeklyReminder = {},
                ioDispatcher = Dispatchers.Unconfined,
                coroutineScope = testScope,
            )

            val collectorJob = testScope.launch { viewModel.uiState.collect {} }
            assertFalse(viewModel.uiState.value.hasGitHubToken)
            assertEquals("v0.1.1 (101)", viewModel.uiState.value.companionVersionLabel)
            assertEquals(1, viewModel.uiState.value.updates.size)

            // Reactive combined flow updates reflect in uiState.
            isCheckingFlow.value = true
            assertTrue(viewModel.uiState.value.isCheckingNow)

            // Invalid and valid F-Droid repo additions.
            assertNotNull(viewModel.addFDroidRepo("Bad", "http://example.org", "short"))
            assertEquals(1, dao.getFDroidRepos().size)
            assertNull(viewModel.addFDroidRepo("Custom", "https://custom.example.org/repo", "D".repeat(64)))
            assertEquals(2, dao.getFDroidRepos().size)

            // Toggle F-Droid repo enabled state.
            viewModel.toggleFDroidRepo("fdroid-fixed123", false)
            assertFalse(dao.getFDroidRepos().first { it.id == "fdroid-fixed123" }.enabled)

            // Invalid and valid Git repo add & link.
            assertNotNull(viewModel.addGitRepo("https://gitlab.com/o/r", "", null, false))
            assertNull(viewModel.addGitRepo("owner/tracked", "Tracked", "arm64", true))
            val trackedGit = dao.getGitReleaseApps().first { it.id == "github-owner-tracked" }

            viewModel.toggleGitApp(trackedGit.id, false)
            assertFalse(dao.getGitReleaseApps().first { it.id == trackedGit.id }.enabled)

            val installed = viewModel.uiState.value.installedApps.single()
            assertNotNull(viewModel.linkGitRepo(installed, "https://codeberg.org/o/r"))
            assertNull(viewModel.linkGitRepo(installed, "teleporter-studio/sample"))
            assertEquals(
                "org.example.app",
                dao.getGitReleaseApps().first { it.id == "github-teleporter-studio-sample" }.pinnedPackageName,
            )

            // Delete F-Droid repo emits Undo event, refreshes notifications, and Undo restores both repo and update.
            viewModel.deleteFDroidRepo(repo)
            val undoFDroidEvent = viewModel.events.first() as CompanionUiEvent.ShowUndoDeleteFDroidRepo
            assertEquals(repo.id, undoFDroidEvent.repo.id)
            assertEquals(1, undoFDroidEvent.removedUpdates.size)
            assertTrue(notified.last().isEmpty())

            viewModel.undoDeleteFDroidRepo(undoFDroidEvent.repo, undoFDroidEvent.removedUpdates)
            assertEquals(2, dao.getFDroidRepos().size)
            assertEquals(1, dao.getAvailableUpdates().size)
            assertEquals(1, notified.last().size)

            // Delete Git app emits Undo event and Undo restores it + its updates.
            dao.insertAvailableUpdates(listOf(sampleUpdate("org.example.gitpkg", trackedGit.id)))
            viewModel.deleteGitApp(trackedGit)
            val undoGitEvent = viewModel.events.first() as CompanionUiEvent.ShowUndoDeleteGitApp
            assertEquals(trackedGit.id, undoGitEvent.app.id)
            assertEquals(listOf("org.example.gitpkg"), undoGitEvent.removedUpdates.map { it.packageName })

            viewModel.undoDeleteGitApp(undoGitEvent.app, undoGitEvent.removedUpdates)
            assertTrue(dao.getGitReleaseApps().any { it.id == trackedGit.id })
            assertTrue(dao.getAvailableUpdates().any { it.packageName == "org.example.gitpkg" })

            // Ignoring a package updates ignoredPackages set and refreshes notifications.
            val notifiedBeforeIgnore = notified.size
            viewModel.setPackageIgnored("org.example.app", true)
            assertTrue("org.example.app" in viewModel.uiState.value.ignoredPackages)
            assertEquals(notifiedBeforeIgnore + 1, notified.size)
            assertFalse(notified.last().any { it.packageName == "org.example.app" })

            // Refresh installed apps invokes callback.
            viewModel.refreshInstalledApps()
            assertEquals(1, installedRefreshes)

            // Token save success, blank save, clear, and save failure.
            viewModel.saveGitHubToken("  ghp_saved  ")
            assertTrue(viewModel.uiState.value.hasGitHubToken)
            assertEquals("ghp_saved", tokenStore.readToken(KeystoreTokenStore.ACCOUNT_GITHUB))
            assertEquals("GitHub token saved", (viewModel.events.first() as CompanionUiEvent.ShowMessage).message)

            viewModel.clearGitHubToken()
            assertFalse(viewModel.uiState.value.hasGitHubToken)
            assertEquals("GitHub token removed", (viewModel.events.first() as CompanionUiEvent.ShowMessage).message)

            tokenStore.failNextSave = true
            viewModel.saveGitHubToken("ghp_new")
            assertFalse(viewModel.uiState.value.hasGitHubToken)
            val failEvent = viewModel.events.first() as CompanionUiEvent.ShowMessage
            assertTrue(failEvent.message.startsWith("Failed to save token:"))

            collectorJob.cancel()
        } finally {
            testScope.cancel()
        }
    }

    private fun sampleUpdate(packageName: String, sourceId: String) = AvailableUpdateEntity(
        packageName = packageName,
        appName = packageName,
        sourceId = sourceId,
        sourceLabel = "Source",
        installedVersionName = "1.0.0",
        installedVersionCode = 1,
        availableVersionLabel = "2.0.0",
        availableVersionCode = 2,
        detectedAt = 1_700_000_000_000L,
    )
}

private class FakeTokenStore(
    private val tokens: MutableMap<String, String> = mutableMapOf(),
) : TokenStore {
    var failNextSave: Boolean = false

    override fun readToken(account: String): String? = tokens[account]

    override fun saveToken(account: String, token: String) {
        if (failNextSave) {
            failNextSave = false
            throw IllegalStateException("Keystore unavailable")
        }
        tokens[account] = token.trim()
    }

    override fun deleteToken(account: String) {
        tokens.remove(account)
    }
}

private class InMemoryCompanionDao : CompanionDao {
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
