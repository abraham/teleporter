package studio.teleporter.companion

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.domain.InstalledAppsScanState
import studio.teleporter.companion.domain.SourceManagementCoordinator
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.model.TokenStore
import studio.teleporter.companion.domain.validation.FDroidRepoValidationResult
import studio.teleporter.companion.domain.validation.GitRepoValidationResult
import studio.teleporter.companion.domain.validation.SourceInputValidator
import studio.teleporter.companion.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.ui.AsyncState
import studio.teleporter.companion.ui.CompanionUiEvent
import studio.teleporter.companion.ui.CompanionViewModel
import studio.teleporter.companion.ui.DialogSubmitState
import studio.teleporter.companion.ui.UpdateCheckStatus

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
        repository.insertAvailableUpdates(
            listOf(
                sampleUpdate("org.example.one", "fdroid-official"),
                sampleUpdate("org.example.two", "fdroid-official"),
            )
        )

        val notifiedBatches = mutableListOf<List<AvailableUpdate>>()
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
        assertEquals(GitProvider.GITHUB, addedGit.provider)
        assertEquals("Teleporter App", addedGit.displayName)
        assertEquals("arm64", addedGit.assetFilterRegex)
        assertTrue(addedGit.includePrereleases)
        assertTrue(addedGit.enabled)

        coordinator.setGitReleaseAppEnabled(addedGit.id, false)
        assertFalse(dao.getGitReleaseApps().single().enabled)

        val installedWithSigner = InstalledApp(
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
        val repo = FDroidRepo(
            id = "fdroid-custom",
            name = "Custom Repo",
            url = "https://repo.example.org/fdroid/repo",
            fingerprintSha256 = "A".repeat(64),
        )
        val gitApp = GitReleaseApp(
            id = "github-o-r",
            provider = GitProvider.GITHUB,
            displayName = "Demo",
            repoUrl = "https://github.com/o/r",
            owner = "o",
            repo = "r",
        )
        repository.upsertFDroidRepo(repo)
        repository.upsertGitReleaseApp(gitApp)
        repository.insertAvailableUpdates(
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
        val repo = FDroidRepo(
            id = "fdroid-custom",
            name = "IzzyOnDroid",
            url = "https://apt.izzysoft.de/fdroid/repo",
            fingerprintSha256 = "B".repeat(64),
        )
        repository.upsertFDroidRepo(repo)
        repository.insertAvailableUpdates(listOf(sampleUpdate("org.example.app", repo.id)))

        val tokenStore = FakeTokenStore()
        val checkStatusFlow = MutableStateFlow<UpdateCheckStatus>(UpdateCheckStatus.Idle)
        val scanStateFlow = MutableStateFlow<InstalledAppsScanState>(
            InstalledAppsScanState.Success(
                listOf(
                    InstalledApp(
                        packageName = "org.example.app",
                        appName = "Sample",
                        versionCode = 10,
                        versionName = "1.0.0",
                        signerSha256s = listOf("C".repeat(64)),
                    )
                )
            )
        )
        val notified = mutableListOf<List<AvailableUpdate>>()
        var installedRefreshes = 0
        var failNextRefresh = false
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
                updateCheckStatus = checkStatusFlow,
                installedAppsScanState = scanStateFlow,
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
                onRefreshInstalledApps = {
                    installedRefreshes += 1
                    if (failNextRefresh) {
                        failNextRefresh = false
                        throw IllegalStateException("PackageManager busy")
                    }
                },
                onUpdateCheckInterval = {},
                onUpdateWifiOnly = {},
                onUpdateWeeklyReminder = {},
                ioDispatcher = Dispatchers.Unconfined,
                coroutineScope = testScope,
            )

            val collectorJob = testScope.launch { viewModel.uiState.collect {} }
            assertEquals(AsyncState.Success(false), viewModel.uiState.value.githubTokenState)
            assertEquals("v0.1.1 (101)", viewModel.uiState.value.companionVersionLabel)
            assertTrue(viewModel.uiState.value.updatesState is AsyncState.Success)
            assertEquals(1, viewModel.uiState.value.updates.size)

            // UpdateCheckStatus transitions including Queued, Running, Failed, and Dismiss.
            checkStatusFlow.value = UpdateCheckStatus.Queued
            assertTrue(viewModel.uiState.value.isCheckingNow)
            checkStatusFlow.value = UpdateCheckStatus.Running
            assertEquals(UpdateCheckStatus.Running, viewModel.uiState.value.updateCheckStatus)
            checkStatusFlow.value = UpdateCheckStatus.Failed("Worker failed")
            assertEquals(UpdateCheckStatus.Failed("Worker failed"), viewModel.uiState.value.updateCheckStatus)
            viewModel.dismissUpdateCheckError()
            assertEquals(UpdateCheckStatus.Idle, viewModel.uiState.value.updateCheckStatus)

            // Invalid and valid F-Droid repo additions update DialogSubmitState.
            assertNotNull(viewModel.addFDroidRepo("Bad", "http://example.org", "short"))
            assertEquals(DialogSubmitState.Idle, viewModel.uiState.value.dialogSubmitState)
            assertEquals(1, dao.getFDroidRepos().size)

            assertNull(viewModel.addFDroidRepo("Custom", "https://custom.example.org/repo", "D".repeat(64)))
            assertEquals(DialogSubmitState.Succeeded, viewModel.uiState.value.dialogSubmitState)
            viewModel.resetDialogSubmitState()
            assertEquals(DialogSubmitState.Idle, viewModel.uiState.value.dialogSubmitState)
            assertEquals(2, dao.getFDroidRepos().size)

            viewModel.toggleFDroidRepo("fdroid-fixed123", false)
            assertFalse(dao.getFDroidRepos().first { it.id == "fdroid-fixed123" }.enabled)

            assertNotNull(viewModel.addGitRepo("https://gitlab.com/o/r", "", null, false))
            assertNull(viewModel.addGitRepo("owner/tracked", "Tracked", "arm64", true))
            assertEquals(DialogSubmitState.Succeeded, viewModel.uiState.value.dialogSubmitState)
            viewModel.resetDialogSubmitState()
            val trackedGit = repository.getGitReleaseApps().first { it.id == "github-owner-tracked" }

            viewModel.toggleGitApp(trackedGit.id, false)
            assertFalse(dao.getGitReleaseApps().first { it.id == trackedGit.id }.enabled)

            val installed = viewModel.uiState.value.installedApps.single()
            assertNotNull(viewModel.linkGitRepo(installed, "https://codeberg.org/o/r"))
            assertNull(viewModel.linkGitRepo(installed, "teleporter-studio/sample"))
            assertEquals(DialogSubmitState.Succeeded, viewModel.uiState.value.dialogSubmitState)
            viewModel.resetDialogSubmitState()
            assertEquals(
                "org.example.app",
                dao.getGitReleaseApps().first { it.id == "github-teleporter-studio-sample" }.pinnedPackageName,
            )

            viewModel.deleteFDroidRepo(repo)
            val undoFDroidEvent = viewModel.events.first() as CompanionUiEvent.ShowUndoDeleteFDroidRepo
            assertEquals(repo.id, undoFDroidEvent.repo.id)
            assertEquals(1, undoFDroidEvent.removedUpdates.size)
            assertTrue(notified.last().isEmpty())

            viewModel.undoDeleteFDroidRepo(undoFDroidEvent.repo, undoFDroidEvent.removedUpdates)
            assertEquals(2, dao.getFDroidRepos().size)
            assertEquals(1, dao.getAvailableUpdates().size)
            assertEquals(1, notified.last().size)

            repository.insertAvailableUpdates(listOf(sampleUpdate("org.example.gitpkg", trackedGit.id)))
            viewModel.deleteGitApp(trackedGit)
            val undoGitEvent = viewModel.events.first() as CompanionUiEvent.ShowUndoDeleteGitApp
            assertEquals(trackedGit.id, undoGitEvent.app.id)
            assertEquals(listOf("org.example.gitpkg"), undoGitEvent.removedUpdates.map { it.packageName })

            viewModel.undoDeleteGitApp(undoGitEvent.app, undoGitEvent.removedUpdates)
            assertTrue(dao.getGitReleaseApps().any { it.id == trackedGit.id })
            assertTrue(dao.getAvailableUpdates().any { it.packageName == "org.example.gitpkg" })

            val notifiedBeforeIgnore = notified.size
            viewModel.setPackageIgnored("org.example.app", true)
            assertTrue("org.example.app" in viewModel.uiState.value.ignoredPackages)
            assertEquals(notifiedBeforeIgnore + 1, notified.size)
            assertFalse(notified.last().any { it.packageName == "org.example.app" })

            // Refresh installed apps succeeds, and failures surface via snackbar without crashing.
            viewModel.refreshInstalledApps()
            assertEquals(1, installedRefreshes)
            failNextRefresh = true
            viewModel.refreshInstalledApps()
            val refreshErr = viewModel.events.first() as CompanionUiEvent.ShowMessage
            assertTrue(refreshErr.message.contains("PackageManager busy"))

            // Token save emits TokenSaved + confirmation message; failure surfaces error without TokenSaved.
            viewModel.saveGitHubToken("  ghp_saved  ")
            assertEquals(AsyncState.Success(true), viewModel.uiState.value.githubTokenState)
            assertEquals("ghp_saved", tokenStore.readToken(TokenStore.ACCOUNT_GITHUB))
            assertEquals(CompanionUiEvent.TokenSaved, viewModel.events.first())
            assertEquals("GitHub token saved", (viewModel.events.first() as CompanionUiEvent.ShowMessage).message)

            // Token clear failure is caught and surfaces error while keeping previousData=true.
            tokenStore.failNextDelete = true
            viewModel.clearGitHubToken()
            assertTrue(viewModel.uiState.value.githubTokenState is AsyncState.Error)
            assertEquals(true, viewModel.uiState.value.githubTokenState.dataOrNull)
            assertTrue((viewModel.events.first() as CompanionUiEvent.ShowMessage).message.startsWith("Failed to remove token:"))

            viewModel.clearGitHubToken()
            assertEquals(AsyncState.Success(false), viewModel.uiState.value.githubTokenState)
            assertEquals("GitHub token removed", (viewModel.events.first() as CompanionUiEvent.ShowMessage).message)

            tokenStore.failNextSave = true
            viewModel.saveGitHubToken("ghp_new")
            assertTrue(viewModel.uiState.value.githubTokenState is AsyncState.Error)
            assertFalse(viewModel.uiState.value.hasGitHubToken)
            val failEvent = viewModel.events.first() as CompanionUiEvent.ShowMessage
            assertTrue(failEvent.message.startsWith("Failed to save token:"))

            collectorJob.cancel()
        } finally {
            testScope.cancel()
        }
    }

    @Test
    fun viewModelSurfacesUpstreamFlowErrorsAndDialogPersistenceErrors() = runBlocking {
        val dao = InMemoryCompanionDao()
        val failingRepo = CompanionRepository(
            dao = dao,
            inTransaction = { throw IllegalStateException("DB read-only") },
        )
        val coordinator = SourceManagementCoordinator(
            repository = failingRepo,
            refreshFDroidMatchedSources = { throw IllegalStateException("Disk full") },
            refreshNotifications = {},
        )
        val tokenStore = FakeTokenStore().apply { failNextRead = true }
        val testScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val viewModel = CompanionViewModel(
                availableUpdates = flow { throw IllegalStateException("SQLite corrupt") },
                updateCheckStatus = MutableStateFlow(UpdateCheckStatus.Idle),
                installedAppsScanState = MutableStateFlow(InstalledAppsScanState.Initial),
                fdroidMatchedSources = MutableStateFlow(emptyMap()),
                fdroidRepos = flow { throw IllegalStateException("Sources DB error") },
                gitApps = MutableStateFlow(emptyList()),
                ignoredPackages = MutableStateFlow(emptyList()),
                settings = MutableStateFlow(CompanionSettings()),
                advancedProtectionStatus = MutableStateFlow(AdvancedProtectionStatus.UNAVAILABLE),
                sourceCoordinator = coordinator,
                tokenStore = tokenStore,
                companionVersionLabel = "v0.1.1",
                onCheckNow = {},
                onDismissIssues = {},
                onRefreshInstalledApps = {},
                onUpdateCheckInterval = {},
                onUpdateWifiOnly = {},
                onUpdateWeeklyReminder = {},
                ioDispatcher = Dispatchers.Unconfined,
                coroutineScope = testScope,
            )

            val collectorJob = testScope.launch { viewModel.uiState.collect {} }
            assertEquals(AsyncState.Initial, viewModel.uiState.value.installedAppsState)
            assertTrue(viewModel.uiState.value.updatesState is AsyncState.Error)
            assertTrue(viewModel.uiState.value.sourcesState is AsyncState.Error)
            assertTrue(viewModel.uiState.value.githubTokenState is AsyncState.Error)

            // Async failure during dialog save transitions dialogSubmitState to Failed instead of crashing.
            assertNull(viewModel.addFDroidRepo("Repo", "https://repo.example/fdroid/repo", "A".repeat(64)))
            val submitState = viewModel.uiState.value.dialogSubmitState
            assertTrue(submitState is DialogSubmitState.Failed)
            assertTrue((submitState as DialogSubmitState.Failed).message.contains("Disk full"))

            collectorJob.cancel()
        } finally {
            testScope.cancel()
        }
    }

    private fun sampleUpdate(packageName: String, sourceId: String) = AvailableUpdate(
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
    var failNextRead: Boolean = false
    var failNextSave: Boolean = false
    var failNextDelete: Boolean = false

    override fun readToken(account: String): String? {
        if (failNextRead) {
            failNextRead = false
            throw IllegalStateException("Keystore read error")
        }
        return tokens[account]
    }

    override fun saveToken(account: String, token: String) {
        if (failNextSave) {
            failNextSave = false
            throw IllegalStateException("Keystore unavailable")
        }
        tokens[account] = token.trim()
    }

    override fun deleteToken(account: String) {
        if (failNextDelete) {
            failNextDelete = false
            throw IllegalStateException("Keystore delete error")
        }
        tokens.remove(account)
    }
}
