package studio.teleporter.companion.ui

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.ui.theme.TeleporterTheme

@Composable
fun SettingsSheetContent(
    settings: CompanionSettings,
    syncedSources: SyncedSourcesSummary,
    notificationsGranted: Boolean,
    companionVersionLabel: String,
    onNotificationsChange: (Boolean) -> Unit,
    onDailyChecksChange: (Boolean) -> Unit,
    onWifiOnlyChange: (Boolean) -> Unit,
) {
    val notificationsActive = settings.notificationsEnabled && notificationsGranted

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 24.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(
            text = "Settings",
            style = MaterialTheme.typography.titleLarge,
            modifier = Modifier.semantics { heading() },
        )

        SettingToggleRow(
            title = "Update notifications",
            subtitle = if (notificationsGranted) {
                "Notify when synced sources have app updates."
            } else {
                "Allow notification permission to be alerted about updates."
            },
            checked = notificationsActive,
            onCheckedChange = onNotificationsChange,
        )

        SettingToggleRow(
            title = "Daily update checks",
            subtitle = "Check for updates automatically once a day.",
            checked = settings.dailyChecksEnabled,
            onCheckedChange = onDailyChecksChange,
        )

        SettingToggleRow(
            title = "Wi-Fi only",
            subtitle = "Run daily background checks only on unmetered networks.",
            checked = settings.wifiOnly,
            enabled = settings.dailyChecksEnabled,
            onCheckedChange = onWifiOnlyChange,
        )

        HorizontalDivider(modifier = Modifier.padding(vertical = 4.dp))

        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val syncText = settings.lastMacSyncEpochMillis?.let { ts ->
                val relative = DateUtils.getRelativeTimeSpanString(
                    ts,
                    System.currentTimeMillis(),
                    DateUtils.MINUTE_IN_MILLIS,
                    DateUtils.FORMAT_ABBREV_RELATIVE,
                )
                "Synced with Mac $relative"
            } ?: "Not synced with Mac yet — connect via USB to Teleporter Studio"

            Text(
                text = syncText,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            val sourcesSummary = buildSourcesSummary(syncedSources)
            if (sourcesSummary != null) {
                Text(
                    text = sourcesSummary,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }

            if (companionVersionLabel.isNotBlank()) {
                Text(
                    text = "Teleporter Companion $companionVersionLabel",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }

        Spacer(modifier = Modifier.height(20.dp))
    }
}

private fun buildSourcesSummary(sources: SyncedSourcesSummary): String? {
    val parts = buildList {
        if (sources.fdroidRepoCount > 0) {
            add(
                if (sources.fdroidRepoCount == 1) "1 F-Droid repo"
                else "${sources.fdroidRepoCount} F-Droid repos",
            )
        }
        if (sources.gitAppCount > 0) {
            add(
                if (sources.gitAppCount == 1) "1 GitHub app"
                else "${sources.gitAppCount} GitHub apps",
            )
        }
    }
    return parts.takeIf { it.isNotEmpty() }?.joinToString(" • ")?.let { "Tracking $it from Mac" }
}

@Composable
private fun SettingToggleRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    enabled: Boolean = true,
    onCheckedChange: (Boolean) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 52.dp)
            .alpha(if (enabled) 1f else 0.5f)
            .toggleable(
                value = checked,
                enabled = enabled,
                role = Role.Switch,
                onValueChange = onCheckedChange,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.weight(1f).padding(end = 16.dp)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Switch(checked = checked, onCheckedChange = null, enabled = enabled)
    }
}

@Preview(showBackground = true)
@Composable
private fun SettingsSheetPreview() {
    TeleporterTheme {
        SettingsSheetContent(
            settings = CompanionSettings(
                dailyChecksEnabled = true,
                notificationsEnabled = true,
                wifiOnly = true,
                lastMacSyncEpochMillis = System.currentTimeMillis() - 3_600_000L,
            ),
            syncedSources = SyncedSourcesSummary(fdroidRepoCount = 2, gitAppCount = 3),
            notificationsGranted = true,
            companionVersionLabel = "v0.2.0 (200)",
            onNotificationsChange = {},
            onDailyChecksChange = {},
            onWifiOnlyChange = {},
        )
    }
}
