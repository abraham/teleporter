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
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.validation.FDroidRepoValidationResult
import studio.teleporter.companion.domain.validation.GitRepoValidationResult
import studio.teleporter.companion.domain.validation.SourceInputValidator
import studio.teleporter.companion.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.ui.AsyncState
import studio.teleporter.companion.ui.CompanionUiEvent
import studio.teleporter.companion.ui.CompanionViewModel
import studio.teleporter.companion.ui.SyncedSourcesSummary
import studio.teleporter.companion.ui.UpdateCheckFailure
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
    fun viewModelCombinesUpdatesSyncedSourceCountsAndSettingsToggles() = runBlocking {
        val vmScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val updatesFlow = MutableStateFlow(
                listOf(
                    AvailableUpdate(
                        packageName = "org.example.notes",
                        appName = "Notes",
                        sourceId = "fdroid-official",
                        sourceLabel = "F-Droid",
                        installedVersionName = "1.0.0",
                        installedVersionCode = 1L,
                        availableVersionLabel = "1.1.0",
                        availableVersionCode = 2L,
                        detectedAt = 1_700_000_000_000L,
                    ),
                ),
            )
            val statusFlow = MutableStateFlow<UpdateCheckStatus>(UpdateCheckStatus.Idle)
            val reposFlow = MutableStateFlow(
                listOf(
                    FDroidRepo(
                        id = "fdroid-official",
                        name = "F-Droid",
                        url = "https://f-droid.org/repo",
                        fingerprintSha256 = "A".repeat(64),
                        enabled = true,
                    ),
                    FDroidRepo(
                        id = "izzy",
                        name = "IzzyOnDroid",
                        url = "https://apt.izzysoft.de/fdroid/repo",
                        fingerprintSha256 = "B".repeat(64),
                        enabled = false,
                    ),
                ),
            )
            val gitAppsFlow = MutableStateFlow(
                listOf(
                    GitReleaseApp(
                        id = "github-o-r",
                        provider = GitProvider.GITHUB,
                        displayName = "Demo",
                        repoUrl = "https://github.com/o/r",
                        owner = "o",
                        repo = "r",
                        enabled = true,
                    ),
                ),
            )
            val settingsFlow = MutableStateFlow(CompanionSettings())

            var checkTriggered = 0
            var issuesDismissed = 0
            var lastDailyChecks: Boolean? = null
            var lastNotifications: Boolean? = null
            var lastWifiOnly: Boolean? = null

            val viewModel = CompanionViewModel(
                availableUpdates = updatesFlow,
                updateCheckStatus = statusFlow,
                fdroidRepos = reposFlow,
                gitApps = gitAppsFlow,
                settings = settingsFlow,
                companionVersionLabel = "v0.2.0 (200)",
                onCheckNow = { checkTriggered += 1 },
                onDismissIssues = { issuesDismissed += 1 },
                onUpdateDailyChecksEnabled = { enabled ->
                    lastDailyChecks = enabled
                    settingsFlow.value = settingsFlow.value.copy(dailyChecksEnabled = enabled)
                },
                onUpdateNotificationsEnabled = { enabled ->
                    lastNotifications = enabled
                    settingsFlow.value = settingsFlow.value.copy(notificationsEnabled = enabled)
                },
                onUpdateWifiOnly = { wifiOnly ->
                    lastWifiOnly = wifiOnly
                    settingsFlow.value = settingsFlow.value.copy(wifiOnly = wifiOnly)
                },
                coroutineScope = vmScope,
            )

            val collector = launch { viewModel.uiState.collect {} }
            val loaded = viewModel.uiState.first { it.updatesState is AsyncState.Success }

            assertEquals(1, loaded.updates.size)
            assertEquals(SyncedSourcesSummary(fdroidRepoCount = 1, gitAppCount = 1), loaded.syncedSources)
            assertEquals("v0.2.0 (200)", loaded.companionVersionLabel)

            viewModel.checkForUpdatesNow()
            assertEquals(1, checkTriggered)

            viewModel.dismissLastCheckIssues()
            assertEquals(1, issuesDismissed)

            viewModel.setDailyChecksEnabled(false)
            assertEquals(false, lastDailyChecks)

            viewModel.setNotificationsEnabled(false)
            assertEquals(false, lastNotifications)

            viewModel.setWifiOnly(false)
            assertEquals(false, lastWifiOnly)

            val updated = viewModel.uiState.first {
                !it.settings.dailyChecksEnabled &&
                    !it.settings.notificationsEnabled &&
                    !it.settings.wifiOnly
            }
            assertFalse(updated.settings.dailyChecksEnabled)
            assertFalse(updated.settings.notificationsEnabled)
            assertFalse(updated.settings.wifiOnly)

            collector.cancel()
        } finally {
            vmScope.cancel()
        }
    }

    @Test
    fun viewModelSurfacesUpdateLoadErrorsAndDismissesFailedCheckStatus() = runBlocking {
        val vmScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val statusFlow = MutableStateFlow<UpdateCheckStatus>(
                UpdateCheckStatus.Failed(UpdateCheckFailure.FAILED),
            )
            val viewModel = CompanionViewModel(
                availableUpdates = flow { throw IllegalStateException("DB corrupt") },
                updateCheckStatus = statusFlow,
                fdroidRepos = MutableStateFlow(emptyList()),
                gitApps = MutableStateFlow(emptyList()),
                settings = MutableStateFlow(CompanionSettings()),
                companionVersionLabel = "v0.2.0 (200)",
                onCheckNow = { throw IllegalStateException("WorkManager offline") },
                onDismissIssues = {},
                onUpdateDailyChecksEnabled = {},
                onUpdateNotificationsEnabled = {},
                onUpdateWifiOnly = {},
                coroutineScope = vmScope,
            )

            val collector = launch { viewModel.uiState.collect {} }
            val errorState = viewModel.uiState.first {
                it.updatesState is AsyncState.Error && it.updateCheckStatus is UpdateCheckStatus.Failed
            }
            assertEquals("DB corrupt", (errorState.updatesState as AsyncState.Error).message)

            viewModel.dismissUpdateCheckError()
            val afterDismiss = viewModel.uiState.first { it.updateCheckStatus == UpdateCheckStatus.Idle }
            assertEquals(UpdateCheckStatus.Idle, afterDismiss.updateCheckStatus)

            viewModel.checkForUpdatesNow()
            val event = viewModel.events.first()
            assertEquals(CompanionUiEvent.ShowError(R.string.error_start_check, "WorkManager offline"), event)

            collector.cancel()
        } finally {
            vmScope.cancel()
        }
    }
}
