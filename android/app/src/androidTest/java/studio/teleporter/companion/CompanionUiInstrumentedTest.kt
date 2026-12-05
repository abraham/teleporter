package studio.teleporter.companion

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertHasNoClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.ui.AsyncState
import studio.teleporter.companion.ui.MonitoredAppsScreen
import studio.teleporter.companion.ui.SettingsScreen
import studio.teleporter.companion.ui.SourcesData
import studio.teleporter.companion.ui.SourcesScreen
import studio.teleporter.companion.ui.UpdateCheckStatus
import studio.teleporter.companion.ui.UpdatesScreen
import studio.teleporter.companion.ui.theme.TeleporterTheme

@RunWith(AndroidJUnit4::class)
class CompanionUiInstrumentedTest {
    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun updatesScreenShowsNonClickableSourceBadgeAndDismissibleIssues() {
        var dismissedIssues = false
        var checkClicked = false
        val update = AvailableUpdate(
            packageName = "org.example.notes",
            appName = "Notes",
            sourceId = "fdroid-official",
            sourceLabel = "F-Droid",
            installedVersionName = "1.0.0",
            installedVersionCode = 1,
            availableVersionLabel = "1.1.0",
            availableVersionCode = 2,
            detectedAt = 1_700_000_000_000L,
        )

        composeRule.setContent {
            TeleporterTheme {
                UpdatesScreen(
                    updatesState = AsyncState.Success(listOf(update)),
                    lastCheckEpochMillis = 1_700_000_000_000L,
                    lastCheckIssues = listOf("GitHub App: API rate limit exceeded"),
                    updateCheckStatus = UpdateCheckStatus.Idle,
                    notificationsGranted = true,
                    onRequestNotifications = {},
                    onCheckNow = { checkClicked = true },
                    onDismissIssues = { dismissedIssues = true },
                    onIgnorePackage = {},
                )
            }
        }

        composeRule.onNodeWithContentDescription("Source: F-Droid")
            .assertIsDisplayed()
            .assertHasNoClickAction()

        composeRule.onNodeWithText("Check Now").performClick()
        assertTrue(checkClicked)

        composeRule.onNodeWithText("Dismiss").performClick()
        assertTrue(dismissedIssues)
    }

    @Test
    fun sourcesScreenValidatesRegexAndConfirmsDelete() {
        var addedCalled = false
        var addedFDroidUrl: String? = null
        var deletedId: String? = null
        val trackedApp = GitReleaseApp(
            id = "github-o-r",
            provider = GitProvider.GITHUB,
            displayName = "Demo App",
            repoUrl = "https://github.com/o/r",
            owner = "o",
            repo = "r",
            etag = "\"etag-demo\"",
            lastCheckedAt = 1_700_000_000_000L,
        )

        composeRule.setContent {
            TeleporterTheme {
                SourcesScreen(
                    sourcesState = AsyncState.Success(
                        SourcesData(
                            fdroidRepos = emptyList(),
                            gitApps = listOf(trackedApp),
                        ),
                    ),
                    onToggleFDroidRepo = { _, _ -> },
                    onToggleGitApp = { _, _ -> },
                    onDeleteGitApp = { deletedId = it.id },
                    onAddGitRepo = { _, _, _, _ ->
                        addedCalled = true
                        null
                    },
                    onAddFDroidRepo = { _, url, _ ->
                        addedFDroidUrl = url
                        null
                    },
                )
            }
        }

        // Git repo card displays cached ETag metadata.
        composeRule.onNodeWithText("ETag: \"etag-demo\"").assertIsDisplayed()

        // Custom F-Droid repo dialog validates HTTPS URL and 64-char SHA-256 fingerprint.
        composeRule.onNodeWithText("Add F-Droid").performClick()
        composeRule.onNodeWithText("HTTPS Repository URL").performTextInput("https://apt.izzysoft.de/fdroid/repo")
        composeRule.onNodeWithText("Pinned SHA-256 Fingerprint").performTextInput("A".repeat(64))
        composeRule.onNodeWithText("Add").performClick()
        assertEquals("https://apt.izzysoft.de/fdroid/repo", addedFDroidUrl)

        // Invalid regex blocks submission and shows inline error.
        composeRule.onNodeWithText("Add Repo").performClick()
        composeRule.onNodeWithText("owner/repo or https://…").performTextInput("owner/repo")
        composeRule.onNodeWithText("Asset Filter Regex (optional)").performTextInput("[unclosed")
        composeRule.onNodeWithText("Add").performClick()
        assertFalse(addedCalled)
        composeRule.onNodeWithText("Cancel").performClick()

        // Non-github.com URLs are blocked in v1 and show a clear message.
        composeRule.onNodeWithText("Add Repo").performClick()
        composeRule.onNodeWithText("owner/repo or https://…").performTextInput("https://gitlab.com/org/app")
        composeRule.onNodeWithText("Add").performClick()
        assertFalse(addedCalled)
        composeRule.onNodeWithText("Cancel").performClick()

        // Delete prompts for confirmation before invoking callback.
        composeRule.onNodeWithContentDescription("Remove Demo App").performClick()
        assertEquals(null, deletedId)
        composeRule.onNodeWithText("Remove Demo App?").assertIsDisplayed()
        composeRule.onNodeWithText("Remove").performClick()
        assertEquals("github-o-r", deletedId)
    }

    @Test
    fun settingsScreenTogglesWholeSwitchRowAndUpdatesIntervalChip() {
        var settingsState by mutableStateOf(
            CompanionSettings(
                wifiOnly = true,
                checkIntervalHours = 24L,
                lastMacSyncEpochMillis = null,
            ),
        )

        composeRule.setContent {
            TeleporterTheme {
                SettingsScreen(
                    settings = settingsState,
                    advancedProtectionStatus = AdvancedProtectionStatus.ENABLED,
                    githubTokenState = AsyncState.Success(false),
                    notificationsGranted = true,
                    companionVersionLabel = "v0.1.1 (101)",
                    onIntervalChange = { settingsState = settingsState.copy(checkIntervalHours = it) },
                    onWifiOnlyChange = { settingsState = settingsState.copy(wifiOnly = it) },
                    onWeeklyReminderChange = {},
                    onSaveGitHubToken = {},
                    onClearGitHubToken = {},
                    onRequestNotifications = {},
                )
            }
        }

        composeRule.onNodeWithText("Mac sync: Not synced yet (connect via USB to Teleporter Studio)").assertIsDisplayed()

        composeRule.onNodeWithText("Wi-Fi / Unmetered Only").performClick()
        assertFalse(settingsState.wifiOnly)

        composeRule.onNodeWithContentDescription("Check every 12 hours").performClick()
        assertEquals(12L, settingsState.checkIntervalHours)
    }

    @Test
    fun monitoredAppsScreenShowsFDroidBadgeAndCollapsibleUnmatchedSideloaded() {
        val fdroidApp = InstalledApp(
            packageName = "org.fdroid.calc",
            appName = "OpenCalc",
            versionCode = 53L,
            versionName = "3.2.0",
            initiatingPackageName = InstalledApp.SHELL_PACKAGE,
        )
        val unmatchedApp = InstalledApp(
            packageName = "org.custom.unmatched",
            appName = "Unmatched Tool",
            versionCode = 1L,
            versionName = "1.0.0",
            initiatingPackageName = InstalledApp.SHELL_PACKAGE,
        )

        composeRule.setContent {
            TeleporterTheme {
                MonitoredAppsScreen(
                    installedAppsState = AsyncState.Success(listOf(fdroidApp, unmatchedApp)),
                    gitApps = emptyList(),
                    ignoredPackages = emptySet(),
                    fdroidMatchedSources = mapOf("org.fdroid.calc" to "F-Droid"),
                    onRefresh = {},
                    onToggleIgnored = { _, _ -> },
                    onLinkGitRepo = { _, _ -> null },
                )
            }
        }

        composeRule.onNodeWithText("OpenCalc").assertIsDisplayed()
        composeRule.onNodeWithText("F-Droid").assertIsDisplayed()
        composeRule.onNodeWithText("Unmatched Sideloaded (1)").performClick()
        composeRule.onNodeWithText("Unmatched Tool").assertIsDisplayed()
    }

    @Test
    fun screensRenderLoadingQueuedAndErrorRetryStates() {
        var retried = false
        composeRule.setContent {
            TeleporterTheme {
                UpdatesScreen(
                    updatesState = AsyncState.Error("Database unavailable"),
                    lastCheckEpochMillis = null,
                    lastCheckIssues = emptyList(),
                    updateCheckStatus = UpdateCheckStatus.Queued,
                    notificationsGranted = true,
                    onRequestNotifications = {},
                    onCheckNow = { retried = true },
                    onDismissIssues = {},
                    onIgnorePackage = {},
                )
            }
        }

        composeRule.onNodeWithText("Couldn't load saved updates").assertIsDisplayed()
        composeRule.onNodeWithText("Database unavailable").assertIsDisplayed()
        composeRule.onNodeWithText("Waiting for network…").assertIsDisplayed()
        assertFalse(retried)
    }
}
