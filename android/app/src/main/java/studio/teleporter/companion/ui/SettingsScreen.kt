package studio.teleporter.companion.ui

import android.os.Build
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import java.text.DateFormat
import java.util.Date
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.ui.theme.TeleporterTheme

@Composable
fun SettingsScreen(
    settings: CompanionSettings,
    advancedProtectionStatus: AdvancedProtectionStatus,
    githubTokenState: AsyncState<Boolean>,
    notificationsGranted: Boolean,
    companionVersionLabel: String,
    onIntervalChange: (Long) -> Unit,
    onWifiOnlyChange: (Boolean) -> Unit,
    onWeeklyReminderChange: (Boolean) -> Unit,
    onSaveGitHubToken: (String) -> Unit,
    onClearGitHubToken: () -> Unit,
    onRequestNotifications: () -> Unit,
    isTokenActionInFlight: Boolean = false,
    tokenSavedVersion: Int = 0,
) {
    val focusManager = LocalFocusManager.current
    val dateFormat = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
    var tokenInput by remember { mutableStateOf("") }
    val hasGitHubToken = githubTokenState.dataOrNull ?: false
    val isTokenInitialLoading = githubTokenState is AsyncState.Initial ||
        (githubTokenState is AsyncState.Loading && githubTokenState.previousData == null)
    val tokenControlsEnabled = !isTokenInitialLoading && !isTokenActionInFlight

    LaunchedEffect(tokenSavedVersion) {
        if (tokenSavedVersion > 0) {
            tokenInput = ""
            focusManager.clearFocus()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        // Android 16+ Advanced Protection Mode Status Card
        Card(
            modifier = Modifier.fillMaxWidth(),
            colors = CardDefaults.cardColors(
                containerColor = if (advancedProtectionStatus == AdvancedProtectionStatus.ENABLED) {
                    MaterialTheme.colorScheme.primaryContainer
                } else {
                    MaterialTheme.colorScheme.surfaceVariant
                },
            ),
        ) {
            Row(
                modifier = Modifier.padding(16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Icon(
                    painter = painterResource(
                        if (advancedProtectionStatus == AdvancedProtectionStatus.ENABLED) {
                            R.drawable.ic_shield
                        } else {
                            R.drawable.ic_security
                        }
                    ),
                    contentDescription = null,
                )
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    val title = when (advancedProtectionStatus) {
                        AdvancedProtectionStatus.ENABLED -> "Advanced Protection Active"
                        AdvancedProtectionStatus.DISABLED -> "Advanced Protection Off"
                        AdvancedProtectionStatus.UNAVAILABLE -> "Advanced Protection API Unavailable"
                    }
                    val detail = when (advancedProtectionStatus) {
                        AdvancedProtectionStatus.ENABLED ->
                            "Android 16+ device-level Advanced Protection Mode is enabled. Connect via USB to Teleporter Studio on your Mac to install updates."
                        AdvancedProtectionStatus.DISABLED ->
                            "Device-level Advanced Protection Mode is currently disabled."
                        AdvancedProtectionStatus.UNAVAILABLE ->
                            "Running Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT}). AdvancedProtectionManager requires Android 16+."
                    }
                    Text(
                        text = title,
                        style = MaterialTheme.typography.titleSmall,
                        modifier = Modifier.semantics { heading() },
                    )
                    Text(detail, style = MaterialTheme.typography.bodySmall)
                }
            }
        }

        // Daily check schedule
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(
                    text = "Update Check Schedule",
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.semantics { heading() },
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    CompanionSettings.SUPPORTED_INTERVALS_HOURS.forEach { hours ->
                        FilterChip(
                            selected = settings.checkIntervalHours == hours,
                            onClick = { onIntervalChange(hours) },
                            label = {
                                Text(
                                    text = "${hours}h",
                                    modifier = Modifier.clearAndSetSemantics {},
                                )
                            },
                            modifier = Modifier.semantics {
                                contentDescription = "Check every $hours hours"
                            },
                        )
                    }
                }

                SettingSwitchRow(
                    title = "Wi-Fi / Unmetered Only",
                    subtitle = "Avoid mobile data during daily background repository checks.",
                    checked = settings.wifiOnly,
                    onCheckedChange = onWifiOnlyChange,
                )

                SettingSwitchRow(
                    title = "Weekly Update Reminder",
                    subtitle = "Re-notify after 7 days if updates remain pending.",
                    checked = settings.weeklyReminderEnabled,
                    onCheckedChange = onWeeklyReminderChange,
                )

                if (!notificationsGranted) {
                    OutlinedButton(onClick = onRequestNotifications) {
                        Text("Grant Notification Permission")
                    }
                }
            }
        }

        // Optional Keystore-encrypted GitHub PAT
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = "GitHub Personal Access Token (Optional)",
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.semantics { heading() },
                )
                Text(
                    text = "Encrypted with Android Keystore AES-256-GCM. Increases GitHub API quota from 60 to 5,000 requests/hour.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                if (settings.githubRateLimitRemaining != null && settings.githubRateLimitTotal != null) {
                    Text(
                        text = "GitHub API quota remaining: ${settings.githubRateLimitRemaining} / ${settings.githubRateLimitTotal}",
                        style = MaterialTheme.typography.labelSmall,
                        fontFamily = FontFamily.Monospace,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                val saveToken: () -> Unit = {
                    if (tokenControlsEnabled && tokenInput.trim().isNotEmpty()) {
                        onSaveGitHubToken(tokenInput)
                    }
                }
                if (isTokenInitialLoading) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.padding(vertical = 8.dp),
                    ) {
                        CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                        Text(
                            text = "Checking saved token…",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                } else {
                    OutlinedTextField(
                        value = tokenInput,
                        onValueChange = { tokenInput = it },
                        enabled = tokenControlsEnabled,
                        label = {
                            Text(if (hasGitHubToken) "Token saved (enter new to replace)" else "ghp_…")
                        },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(
                            capitalization = KeyboardCapitalization.None,
                            autoCorrectEnabled = false,
                            keyboardType = KeyboardType.Password,
                            imeAction = ImeAction.Done,
                        ),
                        keyboardActions = KeyboardActions(
                            onDone = { saveToken() },
                        ),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (githubTokenState is AsyncState.Error) {
                        Text(
                            text = githubTokenState.message,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        )
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            onClick = saveToken,
                            enabled = tokenControlsEnabled && tokenInput.trim().isNotEmpty(),
                        ) {
                            if (isTokenActionInFlight) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(16.dp),
                                    strokeWidth = 2.dp,
                                )
                                Text("Saving…", modifier = Modifier.padding(start = 8.dp))
                            } else {
                                Text("Save Token")
                            }
                        }
                        if (hasGitHubToken) {
                            OutlinedButton(
                                onClick = onClearGitHubToken,
                                enabled = tokenControlsEnabled,
                            ) {
                                Text("Remove")
                            }
                        }
                    }
                }
            }
        }

        // Device & App Info
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    text = "Teleporter Companion $companionVersionLabel",
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.semantics { heading() },
                )
                Text(
                    text = "Package: studio.teleporter.companion",
                    style = MaterialTheme.typography.bodySmall,
                    fontFamily = FontFamily.Monospace,
                )
                val syncStatusText = remember(settings.lastMacSyncEpochMillis, dateFormat) {
                    settings.lastMacSyncEpochMillis?.let {
                        "Last synced with Mac: ${dateFormat.format(Date(it))}"
                    } ?: "Mac sync: Not synced yet (connect via USB to Teleporter Studio)"
                }
                Text(
                    text = syncStatusText,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    text = "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT}) • ABIs: ${Build.SUPPORTED_ABIS.joinToString(", ")}",
                    style = MaterialTheme.typography.bodySmall,
                    fontFamily = FontFamily.Monospace,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }

        Spacer(modifier = Modifier.height(16.dp))
    }
}

@Composable
private fun SettingSwitchRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .toggleable(
                value = checked,
                role = Role.Switch,
                onValueChange = onCheckedChange,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.weight(1f).padding(end = 12.dp)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Switch(checked = checked, onCheckedChange = null)
    }
}

@Preview(showBackground = true)
@Composable
private fun SettingsScreenPreview() {
    TeleporterTheme {
        SettingsScreen(
            settings = CompanionSettings(
                githubRateLimitRemaining = 4980,
                githubRateLimitTotal = 5000,
            ),
            advancedProtectionStatus = AdvancedProtectionStatus.ENABLED,
            githubTokenState = AsyncState.Success(true),
            notificationsGranted = true,
            companionVersionLabel = "v0.2.0 (200)",
            onIntervalChange = {},
            onWifiOnlyChange = {},
            onWeeklyReminderChange = {},
            onSaveGitHubToken = {},
            onClearGitHubToken = {},
            onRequestNotifications = {},
        )
    }
}
