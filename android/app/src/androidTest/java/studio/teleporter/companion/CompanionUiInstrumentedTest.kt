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
import androidx.compose.ui.test.performScrollTo
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.domain.engine.NotificationContent
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.notifications.text
import studio.teleporter.companion.notifications.title
import studio.teleporter.companion.ui.AsyncState
import studio.teleporter.companion.ui.SettingsSheetContent
import studio.teleporter.companion.ui.SyncedSourcesSummary
import studio.teleporter.companion.ui.UpdateCheckStatus
import studio.teleporter.companion.ui.UpdatesScreen
import studio.teleporter.companion.ui.theme.TeleporterTheme

@RunWith(AndroidJUnit4::class)
class CompanionUiInstrumentedTest {
    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun updatesScreenShowsUpdatesSourceBadgeAndDismissibleIssues() {
        var dismissedIssues = false
        var retried = false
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
                    settings = CompanionSettings(
                        lastCheckEpochMillis = 1_700_000_000_000L,
                        lastCheckIssues = listOf("GitHub App: API rate limit exceeded"),
                    ),
                    updateCheckStatus = UpdateCheckStatus.Idle,
                    notificationsGranted = true,
                    onEnableNotifications = {},
                    onCheckNow = { retried = true },
                    onDismissIssues = { dismissedIssues = true },
                )
            }
        }

        composeRule.onNodeWithText("1 update ready").assertIsDisplayed()
        composeRule.onNodeWithContentDescription("Source: F-Droid")
            .assertIsDisplayed()
            .assertHasNoClickAction()

        composeRule.onNodeWithText("Retry").performClick()
        assertTrue(retried)

        composeRule.onNodeWithText("Dismiss").performClick()
        assertTrue(dismissedIssues)
    }

    @Test
    fun releaseNotesAreFormattedAndExpandOnlyWhenCutOff() {
        fun update(name: String, notes: String) = AvailableUpdate(
            packageName = "org.example.$name",
            appName = name,
            sourceId = "github",
            sourceLabel = "GitHub (example-organization/a-long-repository-name)",
            installedVersionName = "1.0.0",
            installedVersionCode = 1,
            availableVersionLabel = "1.1.0",
            releaseNotes = notes,
            detectedAt = 1_700_000_000_000L,
        )

        composeRule.setContent {
            TeleporterTheme {
                UpdatesScreen(
                    updatesState = AsyncState.Success(listOf(update("Short", "**Fix** <b>it</b>"), update("Tall", "* A\n* B\n* C\n* D"))),
                    settings = CompanionSettings(lastCheckEpochMillis = 1_700_000_000_000L),
                    updateCheckStatus = UpdateCheckStatus.Idle,
                    notificationsGranted = true,
                    onEnableNotifications = {},
                    onCheckNow = {},
                    onDismissIssues = {},
                )
            }
        }

        composeRule.onNodeWithText("Fix it").assertIsDisplayed()
        composeRule.onNodeWithContentDescription("Show release notes for Short").assertDoesNotExist()
        composeRule.onNodeWithContentDescription("Show release notes for Tall").performScrollTo().performClick()
        composeRule.onNodeWithContentDescription("Show less release notes for Tall").assertExists()
    }

    @Test
    fun notificationTextNamesASingleAppAndCountsSeveral() {
        val resources = InstrumentationRegistry.getInstrumentation().targetContext.resources
        val update = AvailableUpdate(
            packageName = "org.example.notes",
            appName = "Notes",
            sourceId = "fdroid-official",
            sourceLabel = "F-Droid",
            installedVersionName = "0.3.0",
            installedVersionCode = 1,
            availableVersionLabel = "v0.4.0",
            detectedAt = 1_700_000_000_000L,
        )

        val single = NotificationContent(listOf(update))
        assertEquals("Update available for Notes", single.title(resources))
        assertEquals("0.3.0 → 0.4.0 • Connect to Teleporter Studio on your Mac to update", single.text(resources))

        val several = NotificationContent(listOf(update, update.copy(packageName = "org.example.maps")))
        assertEquals("2 app updates available", several.title(resources))
    }

    @Test
    fun updatesScreenShowsNotificationsPromptWhenDisabledAndTriggersEnable() {
        var enableClicked = false

        composeRule.setContent {
            TeleporterTheme {
                UpdatesScreen(
                    updatesState = AsyncState.Success(emptyList()),
                    settings = CompanionSettings(
                        lastCheckEpochMillis = 1_700_000_000_000L,
                        notificationsEnabled = false,
                    ),
                    updateCheckStatus = UpdateCheckStatus.Idle,
                    notificationsGranted = true,
                    onEnableNotifications = { enableClicked = true },
                    onCheckNow = {},
                    onDismissIssues = {},
                )
            }
        }

        composeRule.onNodeWithText("All apps up to date").assertIsDisplayed()
        composeRule.onNodeWithText("Notifications off").assertIsDisplayed()
        composeRule.onNodeWithText("Enable").performClick()
        assertTrue(enableClicked)
    }

    @Test
    fun settingsSheetTogglesNotificationsDailyChecksAndWifiOnly() {
        var settingsState by mutableStateOf(
            CompanionSettings(
                dailyChecksEnabled = true,
                notificationsEnabled = true,
                wifiOnly = true,
                lastMacSyncEpochMillis = null,
            ),
        )

        composeRule.setContent {
            TeleporterTheme {
                SettingsSheetContent(
                    settings = settingsState,
                    syncedSources = SyncedSourcesSummary(fdroidRepoCount = 1, gitAppCount = 2),
                    notificationsGranted = true,
                    companionVersionLabel = "v0.2.0 (200)",
                    onNotificationsChange = { settingsState = settingsState.copy(notificationsEnabled = it) },
                    onDailyChecksChange = { settingsState = settingsState.copy(dailyChecksEnabled = it) },
                    onWifiOnlyChange = { settingsState = settingsState.copy(wifiOnly = it) },
                )
            }
        }

        composeRule.onNodeWithText("Not synced with Mac yet — connect via USB to Teleporter Studio")
            .assertIsDisplayed()
        composeRule.onNodeWithText("Tracking 1 F-Droid repo • 2 GitHub apps from Mac")
            .assertIsDisplayed()

        composeRule.onNodeWithText("Update notifications").performClick()
        assertFalse(settingsState.notificationsEnabled)

        composeRule.onNodeWithText("Wi-Fi only").performClick()
        assertFalse(settingsState.wifiOnly)

        composeRule.onNodeWithText("Daily update checks").performClick()
        assertFalse(settingsState.dailyChecksEnabled)
    }

    @Test
    fun updatesScreenRendersErrorAndQueuedStates() {
        var retried = false
        composeRule.setContent {
            TeleporterTheme {
                UpdatesScreen(
                    updatesState = AsyncState.Error("Database unavailable"),
                    settings = CompanionSettings(),
                    updateCheckStatus = UpdateCheckStatus.Queued,
                    notificationsGranted = true,
                    onEnableNotifications = {},
                    onCheckNow = { retried = true },
                    onDismissIssues = {},
                )
            }
        }

        composeRule.onNodeWithText("Couldn't load saved updates").assertIsDisplayed()
        composeRule.onNodeWithText("Database unavailable").assertIsDisplayed()
        assertFalse(retried)
    }
}
