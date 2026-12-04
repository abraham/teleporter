package studio.teleporter.companion.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Apps
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Source
import androidx.compose.material.icons.filled.SystemUpdate
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.text.DateFormat
import java.util.Date
import studio.teleporter.companion.AppContainer
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.scanner.InstalledAppInfo

private enum class CompanionTab(val label: String, val icon: ImageVector) {
    UPDATES("Updates", Icons.Filled.SystemUpdate),
    MONITORED("Monitored", Icons.Filled.Apps),
    SOURCES("Sources", Icons.Filled.Source),
    SETTINGS("Settings", Icons.Filled.Settings),
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CompanionApp(container: AppContainer) {
    var selectedTab by rememberSaveable { mutableStateOf(CompanionTab.UPDATES) }

    val updates by container.repository.availableUpdates.collectAsStateWithLifecycle(initialValue = emptyList())
    val installedApps by container.installedApps.collectAsStateWithLifecycle()
    val fdroidRepos by container.repository.fdroidRepos.collectAsStateWithLifecycle(initialValue = emptyList())
    val gitApps by container.repository.gitReleaseApps.collectAsStateWithLifecycle(initialValue = emptyList())
    val settings by container.preferences.settings.collectAsStateWithLifecycle()

    Scaffold(
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text("Teleporter Companion") },
                actions = {
                    if (selectedTab == CompanionTab.UPDATES) {
                        IconButton(onClick = { container.workScheduler.enqueueImmediateCheck(wifiOnly = false) }) {
                            Icon(Icons.Filled.Refresh, contentDescription = "Check Now")
                        }
                    }
                },
            )
        },
        bottomBar = {
            NavigationBar {
                CompanionTab.entries.forEach { tab ->
                    NavigationBarItem(
                        selected = selectedTab == tab,
                        onClick = { selectedTab = tab },
                        label = { Text(tab.label) },
                        icon = {
                            if (tab == CompanionTab.UPDATES && updates.isNotEmpty()) {
                                BadgedBox(badge = { Badge { Text("${updates.size}") } }) {
                                    Icon(tab.icon, contentDescription = tab.label)
                                }
                            } else {
                                Icon(tab.icon, contentDescription = tab.label)
                            }
                        },
                    )
                }
            }
        },
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            when (selectedTab) {
                CompanionTab.UPDATES -> UpdatesTab(
                    updates = updates,
                    lastCheckEpochMillis = settings.lastCheckEpochMillis,
                    onCheckNow = { container.workScheduler.enqueueImmediateCheck(wifiOnly = false) },
                )
                CompanionTab.MONITORED -> MonitoredAppsTab(
                    installedApps = installedApps,
                    onRefresh = { container.refreshInstalledApps() },
                )
                CompanionTab.SOURCES -> SourcesTab(fdroidRepos = fdroidRepos, gitApps = gitApps)
                CompanionTab.SETTINGS -> SettingsTab(
                    settings = settings,
                    onIntervalChange = { hours ->
                        container.preferences.setCheckIntervalHours(hours)
                        container.workScheduler.schedulePeriodicCheck(
                            settings = container.preferences.settings.value,
                            replaceExisting = true,
                        )
                    },
                    onWifiOnlyChange = { wifiOnly ->
                        container.preferences.setWifiOnly(wifiOnly)
                        container.workScheduler.schedulePeriodicCheck(
                            settings = container.preferences.settings.value,
                            replaceExisting = true,
                        )
                    },
                )
            }
        }
    }
}

@Composable
private fun UpdatesTab(
    updates: List<AvailableUpdateEntity>,
    lastCheckEpochMillis: Long?,
    onCheckNow: () -> Unit,
) {
    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Spacer(modifier = Modifier.height(4.dp))
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        text = if (updates.isEmpty()) {
                            "All monitored apps are up to date"
                        } else {
                            "${updates.size} update(s) ready — Connect to Teleporter Studio on your Mac and click Update All"
                        },
                        style = MaterialTheme.typography.titleMedium,
                    )
                    val lastCheckText = lastCheckEpochMillis?.let {
                        "Last checked: ${DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(it))}"
                    } ?: "Not checked yet"
                    Text(
                        text = lastCheckText,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Button(onClick = onCheckNow) {
                        Text("Check Now")
                    }
                }
            }
        }

        items(updates, key = { it.packageName }) { item ->
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(item.appName, style = MaterialTheme.typography.titleSmall)
                    Text(
                        text = "${item.installedVersionName} → ${item.availableVersionLabel} • ${item.sourceLabel}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                    )
                    item.releaseNotes?.takeIf { it.isNotBlank() }?.let { notes ->
                        Text(
                            text = notes,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 3,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun MonitoredAppsTab(
    installedApps: List<InstalledAppInfo>,
    onRefresh: () -> Unit,
) {
    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        item {
            Spacer(modifier = Modifier.height(4.dp))
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "Installed Apps (${installedApps.size})",
                    style = MaterialTheme.typography.titleSmall,
                )
                IconButton(onClick = onRefresh) {
                    Icon(Icons.Filled.Refresh, contentDescription = "Rescan installed apps")
                }
            }
        }
        items(installedApps, key = { it.packageName }) { app ->
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(app.appName, style = MaterialTheme.typography.titleSmall)
                        val badge = when {
                            app.isADBSideloaded -> "ADB Sideloaded"
                            app.installerPackageName == "com.android.vending" -> "Google Play"
                            else -> "Sideloaded"
                        }
                        Text(
                            text = badge,
                            style = MaterialTheme.typography.labelSmall,
                            color = if (app.isADBSideloaded) {
                                MaterialTheme.colorScheme.primary
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            },
                        )
                    }
                    Text(
                        text = "${app.packageName} • v${app.versionName} (${app.versionCode})",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                    )
                    app.signerSha256s.firstOrNull()?.let { sha ->
                        Text(
                            text = "Signer: ${sha.take(16)}…",
                            style = MaterialTheme.typography.labelSmall,
                            fontFamily = FontFamily.Monospace,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SourcesTab(
    fdroidRepos: List<FDroidRepoEntity>,
    gitApps: List<GitReleaseAppEntity>,
) {
    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Spacer(modifier = Modifier.height(4.dp))
            Text("F-Droid Repositories", style = MaterialTheme.typography.titleSmall)
        }
        items(fdroidRepos, key = { it.id }) { repo ->
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(repo.name, style = MaterialTheme.typography.titleSmall)
                    Text(repo.url, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                    Text(
                        text = "SHA-256: ${repo.fingerprintSha256.take(16)}…",
                        style = MaterialTheme.typography.labelSmall,
                        fontFamily = FontFamily.Monospace,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }

        item {
            Spacer(modifier = Modifier.height(4.dp))
            Text("Tracked GitHub / Git Repositories (${gitApps.size})", style = MaterialTheme.typography.titleSmall)
        }
        if (gitApps.isEmpty()) {
            item {
                Text(
                    text = "Connect to Teleporter Studio on your Mac to sync tracked GitHub repositories.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            items(gitApps, key = { it.id }) { app ->
                Card(modifier = Modifier.fillMaxWidth()) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(app.displayName, style = MaterialTheme.typography.titleSmall)
                        Text("${app.owner}/${app.repo}", style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsTab(
    settings: CompanionSettings,
    onIntervalChange: (Long) -> Unit,
    onWifiOnlyChange: (Boolean) -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("Daily Update Check Schedule", style = MaterialTheme.typography.titleSmall)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            CompanionSettings.SUPPORTED_INTERVALS_HOURS.forEach { hours ->
                FilterChip(
                    selected = settings.checkIntervalHours == hours,
                    onClick = { onIntervalChange(hours) },
                    label = { Text("${hours}h") },
                )
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text("Wi-Fi / Unmetered Only", style = MaterialTheme.typography.bodyLarge)
                Text(
                    text = "Avoid mobile data during daily background repository checks.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Switch(checked = settings.wifiOnly, onCheckedChange = onWifiOnlyChange)
        }
    }
}
