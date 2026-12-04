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
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.ui.SettingsScreen
import studio.teleporter.companion.ui.SourcesScreen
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
        val update = AvailableUpdateEntity(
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
                    updates = listOf(update),
                    lastCheckEpochMillis = 1_700_000_000_000L,
                    lastCheckIssues = listOf("GitHub App: API rate limit exceeded"),
                    isCheckingNow = false,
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
        var deletedId: String? = null
        val trackedApp = GitReleaseAppEntity(
            id = "github-o-r",
            provider = "github",
            displayName = "Demo App",
            repoUrl = "https://github.com/o/r",
            owner = "o",
            repo = "r",
        )

        composeRule.setContent {
            TeleporterTheme {
                SourcesScreen(
                    fdroidRepos = emptyList(),
                    gitApps = listOf(trackedApp),
                    onToggleFDroidRepo = { _, _ -> },
                    onToggleGitApp = { _, _ -> },
                    onDeleteGitApp = { deletedId = it.id },
                    onAddGitRepo = { _, _, _, _ ->
                        addedCalled = true
                        null
                    },
                )
            }
        }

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
                    hasGitHubToken = false,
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
}
