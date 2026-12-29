package studio.teleporter.companion.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import studio.teleporter.companion.R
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
            .verticalScroll(rememberScrollState())
            .padding(top = 8.dp, bottom = 28.dp),
    ) {
        Text(
            text = stringResource(R.string.settings),
            style = MaterialTheme.typography.titleLarge,
            modifier = Modifier
                .padding(horizontal = 16.dp)
                .padding(bottom = 8.dp)
                .semantics { heading() },
        )

        SettingToggleRow(
            title = stringResource(R.string.setting_notifications_title),
            subtitle = stringResource(
                if (notificationsGranted) {
                    R.string.setting_notifications_text
                } else {
                    R.string.setting_notifications_permission_text
                },
            ),
            checked = notificationsActive,
            onCheckedChange = onNotificationsChange,
        )

        SettingToggleRow(
            title = stringResource(R.string.setting_daily_checks_title),
            subtitle = stringResource(R.string.setting_daily_checks_text),
            checked = settings.dailyChecksEnabled,
            onCheckedChange = onDailyChecksChange,
        )

        SettingToggleRow(
            title = stringResource(R.string.setting_wifi_only_title),
            subtitle = stringResource(R.string.setting_wifi_only_text),
            checked = settings.wifiOnly,
            enabled = settings.dailyChecksEnabled,
            onCheckedChange = onWifiOnlyChange,
        )

        HorizontalDivider(modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp))

        Column(
            modifier = Modifier.padding(horizontal = 16.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            val syncText = settings.lastMacSyncEpochMillis?.let {
                stringResource(R.string.settings_synced, relativeTime(it))
            } ?: stringResource(R.string.settings_not_synced)

            Text(
                text = syncText,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            val sourcesSummary = sourcesSummary(syncedSources)
            if (sourcesSummary != null) {
                Text(
                    text = sourcesSummary,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }

            if (companionVersionLabel.isNotBlank()) {
                Text(
                    text = stringResource(R.string.settings_version, companionVersionLabel),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun sourcesSummary(sources: SyncedSourcesSummary): String? {
    val parts = listOfNotNull(
        sources.fdroidRepoCount.takeIf { it > 0 }?.let { pluralStringResource(R.plurals.fdroid_repos, it, it) },
        sources.gitAppCount.takeIf { it > 0 }?.let { pluralStringResource(R.plurals.github_apps, it, it) },
    )
    if (parts.isEmpty()) return null
    return stringResource(R.string.settings_tracking, parts.joinToString(stringResource(R.string.list_separator)))
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SettingToggleRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    enabled: Boolean = true,
    onCheckedChange: (Boolean) -> Unit,
) {
    ListItem(
        modifier = Modifier.toggleable(
            value = checked,
            enabled = enabled,
            role = Role.Switch,
            onValueChange = onCheckedChange,
        ),
        enabled = enabled,
        supportingContent = { Text(subtitle) },
        trailingContent = { Switch(checked = checked, onCheckedChange = null, enabled = enabled) },
        colors = ListItemDefaults.colors(
            containerColor = Color.Transparent,
            disabledContainerColor = Color.Transparent,
        ),
    ) {
        Text(title)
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
            companionVersionLabel = "v0.5.0 (500)",
            onNotificationsChange = {},
            onDailyChecksChange = {},
            onWifiOnlyChange = {},
        )
    }
}
