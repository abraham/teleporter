package studio.teleporter.companion.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Card
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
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
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.domain.GitRepoValidationResult
import studio.teleporter.companion.domain.SourceInputValidator
import studio.teleporter.companion.ui.theme.TeleporterTheme

@Composable
fun MonitoredAppsScreen(
    installedApps: List<InstalledAppInfo>,
    gitApps: List<GitReleaseAppEntity>,
    ignoredPackages: Set<String>,
    onRefresh: () -> Unit,
    onToggleIgnored: (String, Boolean) -> Unit,
    onLinkGitRepo: (InstalledAppInfo, String) -> String?,
    fdroidMatchedSources: Map<String, String> = emptyMap(),
) {
    val focusManager = LocalFocusManager.current
    var filterQuery by rememberSaveable { mutableStateOf("") }
    var showUnmatchedSideloaded by rememberSaveable { mutableStateOf(false) }
    var showOtherApps by rememberSaveable { mutableStateOf(false) }
    var linkingPackageName by rememberSaveable { mutableStateOf<String?>(null) }
    val linkingApp = remember(installedApps, linkingPackageName) {
        linkingPackageName?.let { pkg -> installedApps.firstOrNull { it.packageName == pkg } }
    }

    val gitByPackage = remember(gitApps) {
        gitApps.mapNotNull { g -> g.pinnedPackageName?.let { it to g } }.toMap()
    }

    val filtered = remember(installedApps, filterQuery, gitByPackage, fdroidMatchedSources) {
        val q = filterQuery.trim().lowercase()
        if (q.isEmpty()) installedApps
        else installedApps.filter { app ->
            app.appName.lowercase().contains(q) ||
                app.packageName.lowercase().contains(q) ||
                (fdroidMatchedSources[app.packageName]?.lowercase()?.contains(q) == true) ||
                (gitByPackage[app.packageName]?.let { "${it.owner}/${it.repo}".lowercase().contains(q) } == true)
        }
    }

    val monitoredApps = remember(filtered, gitByPackage, fdroidMatchedSources) {
        filtered.filter { it.packageName in gitByPackage || it.packageName in fdroidMatchedSources }
    }
    val unmatchedSideloaded = remember(filtered, monitoredApps) {
        val monitoredSet = monitoredApps.map { it.packageName }.toSet()
        filtered.filter {
            it.packageName !in monitoredSet &&
                (it.isADBSideloaded || it.installerPackageName != "com.android.vending")
        }
    }
    val playStoreApps = remember(filtered, monitoredApps, unmatchedSideloaded) {
        val taken = (monitoredApps + unmatchedSideloaded).map { it.packageName }.toSet()
        filtered.filter { it.packageName !in taken }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        item {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                OutlinedTextField(
                    value = filterQuery,
                    onValueChange = { filterQuery = it },
                    label = { Text("Filter installed apps") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Text,
                        imeAction = ImeAction.Search,
                    ),
                    keyboardActions = KeyboardActions(
                        onSearch = { focusManager.clearFocus() },
                    ),
                    modifier = Modifier.weight(1f),
                )
                IconButton(onClick = onRefresh) {
                    Icon(Icons.Filled.Refresh, contentDescription = "Rescan installed apps")
                }
            }
        }

        item {
            Text(
                text = "Monitored Apps (${monitoredApps.size})",
                style = MaterialTheme.typography.titleSmall,
                modifier = Modifier.semantics { heading() },
            )
        }

        if (monitoredApps.isEmpty()) {
            item {
                Text(
                    text = "No apps matched to F-Droid or tracked GitHub repositories yet. Run Check Now or link an unmatched sideloaded app below.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            items(monitoredApps, key = { it.packageName }) { app ->
                MonitoredAppCard(
                    app = app,
                    linkedGit = gitByPackage[app.packageName],
                    matchedFDroidRepoName = fdroidMatchedSources[app.packageName],
                    isIgnored = app.packageName in ignoredPackages,
                    onToggleIgnored = { onToggleIgnored(app.packageName, it) },
                    onLinkGitRepo = { linkingPackageName = app.packageName },
                )
            }
        }

        if (unmatchedSideloaded.isNotEmpty()) {
            item {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .semantics {
                            heading()
                            stateDescription = if (showUnmatchedSideloaded) "Expanded" else "Collapsed"
                        }
                        .clickable(
                            role = Role.Button,
                            onClickLabel = if (showUnmatchedSideloaded) {
                                "Collapse unmatched sideloaded apps"
                            } else {
                                "Expand unmatched sideloaded apps"
                            },
                        ) { showUnmatchedSideloaded = !showUnmatchedSideloaded }
                        .padding(vertical = 8.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "Unmatched Sideloaded (${unmatchedSideloaded.size})",
                        style = MaterialTheme.typography.titleSmall,
                    )
                    Icon(
                        painter = painterResource(
                            if (showUnmatchedSideloaded) R.drawable.ic_expand_less else R.drawable.ic_expand_more
                        ),
                        contentDescription = null,
                    )
                }
            }
            if (showUnmatchedSideloaded) {
                items(unmatchedSideloaded, key = { it.packageName }) { app ->
                    MonitoredAppCard(
                        app = app,
                        linkedGit = null,
                        matchedFDroidRepoName = null,
                        isIgnored = app.packageName in ignoredPackages,
                        onToggleIgnored = { onToggleIgnored(app.packageName, it) },
                        onLinkGitRepo = { linkingPackageName = app.packageName },
                    )
                }
            }
        }

        if (playStoreApps.isNotEmpty()) {
            item {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .semantics {
                            heading()
                            stateDescription = if (showOtherApps) "Expanded" else "Collapsed"
                        }
                        .clickable(
                            role = Role.Button,
                            onClickLabel = if (showOtherApps) {
                                "Collapse Google Play apps"
                            } else {
                                "Expand Google Play apps"
                            },
                        ) { showOtherApps = !showOtherApps }
                        .padding(vertical = 8.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "Google Play Apps (${playStoreApps.size})",
                        style = MaterialTheme.typography.titleSmall,
                    )
                    Icon(
                        painter = painterResource(
                            if (showOtherApps) R.drawable.ic_expand_less else R.drawable.ic_expand_more
                        ),
                        contentDescription = null,
                    )
                }
            }
            if (showOtherApps) {
                items(playStoreApps, key = { it.packageName }) { app ->
                    MonitoredAppCard(
                        app = app,
                        linkedGit = gitByPackage[app.packageName],
                        matchedFDroidRepoName = fdroidMatchedSources[app.packageName],
                        isIgnored = app.packageName in ignoredPackages,
                        onToggleIgnored = { onToggleIgnored(app.packageName, it) },
                        onLinkGitRepo = { linkingPackageName = app.packageName },
                    )
                }
            }
        }
    }

    linkingApp?.let { target ->
        LinkGitRepoDialog(
            app = target,
            onDismiss = { linkingPackageName = null },
            onConfirm = { repoInput ->
                val error = onLinkGitRepo(target, repoInput)
                if (error == null) {
                    linkingPackageName = null
                }
                error
            },
        )
    }
}

@Composable
private fun MonitoredAppCard(
    app: InstalledAppInfo,
    linkedGit: GitReleaseAppEntity?,
    matchedFDroidRepoName: String?,
    isIgnored: Boolean,
    onToggleIgnored: (Boolean) -> Unit,
    onLinkGitRepo: () -> Unit,
) {
    var expanded by rememberSaveable(app.packageName) { mutableStateOf(false) }

    Card(
        modifier = Modifier
            .fillMaxWidth()
            .semantics {
                stateDescription = if (expanded) "Expanded" else "Collapsed"
            }
            .clickable(
                onClickLabel = if (expanded) {
                    "Collapse details for ${app.appName}"
                } else {
                    "Expand details for ${app.appName}"
                },
            ) { expanded = !expanded },
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(app.appName, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
                val badge = when {
                    linkedGit != null -> "GitHub (${linkedGit.owner}/${linkedGit.repo})"
                    matchedFDroidRepoName != null -> matchedFDroidRepoName
                    app.isADBSideloaded -> "ADB Sideloaded"
                    app.installerPackageName == "com.android.vending" -> "Google Play"
                    else -> "Sideloaded"
                }
                Text(
                    text = badge,
                    style = MaterialTheme.typography.labelSmall,
                    color = if (linkedGit != null || matchedFDroidRepoName != null || app.isADBSideloaded) {
                        MaterialTheme.colorScheme.primary
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                )
            }
            Text(
                text = buildString {
                    append("${app.packageName} • v${app.versionName} (${app.versionCode})")
                    if (app.isDisabled) append(" • Disabled")
                },
                style = MaterialTheme.typography.bodySmall,
                fontFamily = FontFamily.Monospace,
            )

            if (expanded) {
                app.signerSha256s.firstOrNull()?.let { sha ->
                    Text(
                        text = "Signer SHA-256: ${sha.chunked(2).joinToString(":")}",
                        style = MaterialTheme.typography.labelSmall,
                        fontFamily = FontFamily.Monospace,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .toggleable(
                            value = isIgnored,
                            role = Role.Switch,
                            onValueChange = onToggleIgnored,
                        )
                        .semantics {
                            contentDescription = "Ignore updates for ${app.appName}"
                        },
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "Ignore updates",
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.clearAndSetSemantics {},
                    )
                    Switch(checked = isIgnored, onCheckedChange = null)
                }
                if (linkedGit == null) {
                    OutlinedButton(onClick = onLinkGitRepo) {
                        Icon(painter = painterResource(R.drawable.ic_link), contentDescription = null)
                        Text("Link to GitHub / Git Repo", modifier = Modifier.padding(start = 6.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun LinkGitRepoDialog(
    app: InstalledAppInfo,
    onDismiss: () -> Unit,
    onConfirm: (String) -> String?,
) {
    var input by rememberSaveable(app.packageName) { mutableStateOf("") }
    var errorText by rememberSaveable(app.packageName) { mutableStateOf<String?>(null) }

    val submit: () -> Unit = {
        when (val result = SourceInputValidator.validateGitRepo(repoInput = input, displayName = app.appName)) {
            is GitRepoValidationResult.Invalid -> {
                errorText = result.primaryError
            }
            is GitRepoValidationResult.Valid -> {
                errorText = onConfirm(result.input.parsed.canonicalUrl)
            }
        }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Link ${app.appName}") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = "Enter a github.com repo (owner/repo or https://github.com/…) to track updates for ${app.packageName}.",
                    style = MaterialTheme.typography.bodySmall,
                )
                OutlinedTextField(
                    value = input,
                    onValueChange = {
                        input = it
                        errorText = null
                    },
                    label = { Text("owner/repo or HTTPS URL") },
                    singleLine = true,
                    isError = errorText != null,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Uri,
                        imeAction = ImeAction.Done,
                    ),
                    keyboardActions = KeyboardActions(
                        onDone = { submit() },
                    ),
                )
                errorText?.let {
                    Text(
                        text = it,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = submit) {
                Text("Link")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Preview(showBackground = true)
@Composable
private fun MonitoredAppsScreenPreview() {
    TeleporterTheme {
        MonitoredAppsScreen(
            installedApps = listOf(
                InstalledAppInfo(
                    packageName = "org.example.notes",
                    appName = "Notes",
                    versionCode = 140,
                    versionName = "1.4.0",
                    initiatingPackageName = InstalledAppInfo.SHELL_PACKAGE,
                ),
            ),
            gitApps = emptyList(),
            ignoredPackages = emptySet(),
            onRefresh = {},
            onToggleIgnored = { _, _ -> },
            onLinkGitRepo = { _, _ -> null },
        )
    }
}
