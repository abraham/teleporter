package studio.teleporter.companion.ui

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
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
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
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import java.net.URI
import java.text.DateFormat
import java.util.Date
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.gitreleases.ApkAssetMatcher
import studio.teleporter.companion.data.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.data.scanner.SigningCertExtractor
import studio.teleporter.companion.ui.theme.TeleporterTheme

@Composable
fun SourcesScreen(
    fdroidRepos: List<FDroidRepoEntity>,
    gitApps: List<GitReleaseAppEntity>,
    onToggleFDroidRepo: (String, Boolean) -> Unit,
    onToggleGitApp: (String, Boolean) -> Unit,
    onDeleteGitApp: (GitReleaseAppEntity) -> Unit,
    onAddGitRepo: (input: String, displayName: String, regex: String?, includePrereleases: Boolean) -> String?,
    onAddFDroidRepo: (name: String, url: String, fingerprintSha256: String) -> String? = { _, _, _ -> null },
    onDeleteFDroidRepo: (FDroidRepoEntity) -> Unit = {},
) {
    val dateFormat = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
    var showingAddDialog by rememberSaveable { mutableStateOf(false) }
    var showingAddFDroidDialog by rememberSaveable { mutableStateOf(false) }
    var pendingDeleteGitAppId by rememberSaveable { mutableStateOf<String?>(null) }
    var pendingDeleteFDroidId by rememberSaveable { mutableStateOf<String?>(null) }
    val pendingDeleteGitApp = remember(gitApps, pendingDeleteGitAppId) {
        pendingDeleteGitAppId?.let { id -> gitApps.firstOrNull { it.id == id } }
    }
    val pendingDeleteFDroid = remember(fdroidRepos, pendingDeleteFDroidId) {
        pendingDeleteFDroidId?.let { id -> fdroidRepos.firstOrNull { it.id == id } }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "F-Droid Repositories (${fdroidRepos.size})",
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.semantics { heading() },
                )
                Button(onClick = { showingAddFDroidDialog = true }) {
                    Icon(Icons.Filled.Add, contentDescription = null)
                    Text("Add F-Droid", modifier = Modifier.padding(start = 4.dp))
                }
            }
        }
        items(fdroidRepos, key = { it.id }) { repo ->
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Row(
                            modifier = Modifier
                                .weight(1f)
                                .heightIn(min = 48.dp)
                                .toggleable(
                                    value = repo.enabled,
                                    role = Role.Switch,
                                    onValueChange = { onToggleFDroidRepo(repo.id, it) },
                                ),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                modifier = Modifier.weight(1f).padding(end = 8.dp),
                            ) {
                                Icon(
                                    painter = painterResource(R.drawable.ic_verified_user),
                                    contentDescription = "Pinned fingerprint",
                                    tint = MaterialTheme.colorScheme.primary,
                                )
                                Text(repo.name, style = MaterialTheme.typography.titleSmall)
                            }
                            Switch(
                                checked = repo.enabled,
                                onCheckedChange = null,
                            )
                        }
                        if (repo.id != CompanionRepository.OFFICIAL_FDROID_REPO.id) {
                            IconButton(onClick = { pendingDeleteFDroidId = repo.id }) {
                                Icon(Icons.Filled.Delete, contentDescription = "Remove ${repo.name}")
                            }
                        }
                    }
                    Text(repo.url, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                    Text(
                        text = "Pinned SHA-256: ${repo.fingerprintSha256.take(20)}…",
                        style = MaterialTheme.typography.labelSmall,
                        fontFamily = FontFamily.Monospace,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    repo.lastSyncedAt?.let { ts ->
                        Text(
                            text = "Last checked: ${dateFormat.format(Date(ts))}",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
        }

        item {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 4.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "Tracked GitHub / Git Repos (${gitApps.size})",
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.semantics { heading() },
                )
                Button(onClick = { showingAddDialog = true }) {
                    Icon(Icons.Filled.Add, contentDescription = null)
                    Text("Add Repo", modifier = Modifier.padding(start = 4.dp))
                }
            }
        }

        if (gitApps.isEmpty()) {
            item {
                Text(
                    text = "Add a github.com repository here or sync tracked repos from Teleporter Studio on your Mac.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            items(gitApps, key = { it.id }) { app ->
                Card(modifier = Modifier.fillMaxWidth()) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Row(
                                modifier = Modifier
                                    .weight(1f)
                                    .heightIn(min = 48.dp)
                                    .toggleable(
                                        value = app.enabled,
                                        role = Role.Switch,
                                        onValueChange = { onToggleGitApp(app.id, it) },
                                    ),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Column(modifier = Modifier.weight(1f).padding(end = 8.dp)) {
                                    Text(app.displayName, style = MaterialTheme.typography.titleSmall)
                                    Text(
                                        text = "${app.owner}/${app.repo} • ${app.provider}",
                                        style = MaterialTheme.typography.bodySmall,
                                        fontFamily = FontFamily.Monospace,
                                    )
                                }
                                Switch(
                                    checked = app.enabled,
                                    onCheckedChange = null,
                                )
                            }
                            IconButton(onClick = { pendingDeleteGitAppId = app.id }) {
                                Icon(Icons.Filled.Delete, contentDescription = "Remove ${app.displayName}")
                            }
                        }
                        app.latestReleaseTag?.let { tag ->
                            Text(
                                text = "Latest cached tag: $tag",
                                style = MaterialTheme.typography.labelSmall,
                                fontFamily = FontFamily.Monospace,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        app.assetFilterRegex?.let { regex ->
                            Text(
                                text = "Asset filter: $regex",
                                style = MaterialTheme.typography.labelSmall,
                                fontFamily = FontFamily.Monospace,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        app.lastCheckedAt?.let { ts ->
                            Text(
                                text = "Last checked: ${dateFormat.format(Date(ts))}",
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        app.etag?.takeIf { it.isNotBlank() }?.let { etag ->
                            Text(
                                text = "ETag: $etag",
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

    if (showingAddDialog) {
        AddGitSourceDialog(
            onDismiss = { showingAddDialog = false },
            onConfirm = { input, name, regex, pre ->
                val error = onAddGitRepo(input, name, regex, pre)
                if (error == null) showingAddDialog = false
                error
            },
        )
    }

    if (showingAddFDroidDialog) {
        AddFDroidRepoDialog(
            onDismiss = { showingAddFDroidDialog = false },
            onConfirm = { name, url, fp ->
                val error = onAddFDroidRepo(name, url, fp)
                if (error == null) showingAddFDroidDialog = false
                error
            },
        )
    }

    pendingDeleteFDroid?.let { target ->
        AlertDialog(
            onDismissRequest = { pendingDeleteFDroidId = null },
            title = { Text("Remove ${target.name}?") },
            text = {
                Text(
                    text = "Stop checking updates from ${target.url}?",
                    style = MaterialTheme.typography.bodyMedium,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingDeleteFDroidId = null
                        onDeleteFDroidRepo(target)
                    },
                ) {
                    Text("Remove")
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingDeleteFDroidId = null }) {
                    Text("Cancel")
                }
            },
        )
    }

    pendingDeleteGitApp?.let { target ->
        AlertDialog(
            onDismissRequest = { pendingDeleteGitAppId = null },
            title = { Text("Remove ${target.displayName}?") },
            text = {
                Text(
                    text = "Stop tracking releases from ${target.owner}/${target.repo}?",
                    style = MaterialTheme.typography.bodyMedium,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingDeleteGitAppId = null
                        onDeleteGitApp(target)
                    },
                ) {
                    Text("Remove")
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingDeleteGitAppId = null }) {
                    Text("Cancel")
                }
            },
        )
    }
}

@Composable
private fun AddGitSourceDialog(
    onDismiss: () -> Unit,
    onConfirm: (String, String, String?, Boolean) -> String?,
) {
    val focusManager = LocalFocusManager.current
    var repoInput by rememberSaveable { mutableStateOf("") }
    var displayName by rememberSaveable { mutableStateOf("") }
    var regex by rememberSaveable { mutableStateOf("") }
    var includePrereleases by rememberSaveable { mutableStateOf(false) }
    var errorText by rememberSaveable { mutableStateOf<String?>(null) }
    var regexError by rememberSaveable { mutableStateOf<String?>(null) }

    val submit: () -> Unit = {
        val trimmedRegex = regex.trim().ifEmpty { null }
        val parsedRepo = GitRepoUrlParser.parse(repoInput)
        val validatedRegexError = ApkAssetMatcher.validateFilterRegex(trimmedRegex)
        regexError = validatedRegexError
        if (parsedRepo == null) {
            errorText = "Enter owner/repo or a valid https://github.com/owner/repo URL."
        } else if (!parsedRepo.isSupportedInV1) {
            errorText = GitRepoUrlParser.UNSUPPORTED_NON_GITHUB_MESSAGE
        } else if (validatedRegexError == null) {
            errorText = onConfirm(repoInput, displayName, trimmedRegex, includePrereleases)
        }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add GitHub Repository") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = repoInput,
                    onValueChange = {
                        repoInput = it
                        errorText = null
                    },
                    label = { Text("owner/repo or https://…") },
                    singleLine = true,
                    isError = errorText != null,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Uri,
                        imeAction = ImeAction.Next,
                    ),
                    keyboardActions = KeyboardActions(
                        onNext = { focusManager.moveFocus(FocusDirection.Down) },
                    ),
                )
                OutlinedTextField(
                    value = displayName,
                    onValueChange = { displayName = it },
                    label = { Text("Display Name (optional)") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.Words,
                        keyboardType = KeyboardType.Text,
                        imeAction = ImeAction.Next,
                    ),
                    keyboardActions = KeyboardActions(
                        onNext = { focusManager.moveFocus(FocusDirection.Down) },
                    ),
                )
                OutlinedTextField(
                    value = regex,
                    onValueChange = {
                        regex = it
                        regexError = null
                    },
                    label = { Text("Asset Filter Regex (optional)") },
                    singleLine = true,
                    isError = regexError != null,
                    supportingText = regexError?.let { err ->
                        {
                            Text(
                                text = err,
                                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                            )
                        }
                    },
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Ascii,
                        imeAction = ImeAction.Done,
                    ),
                    keyboardActions = KeyboardActions(
                        onDone = { submit() },
                    ),
                )
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .toggleable(
                            value = includePrereleases,
                            role = Role.Switch,
                            onValueChange = { includePrereleases = it },
                        ),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text("Include Pre-releases", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = includePrereleases, onCheckedChange = null)
                }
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
                Text("Add")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Composable
private fun AddFDroidRepoDialog(
    onDismiss: () -> Unit,
    onConfirm: (name: String, url: String, fingerprintSha256: String) -> String?,
) {
    val focusManager = LocalFocusManager.current
    var name by rememberSaveable { mutableStateOf("") }
    var repoUrl by rememberSaveable { mutableStateOf("") }
    var fingerprint by rememberSaveable { mutableStateOf("") }
    var errorText by rememberSaveable { mutableStateOf<String?>(null) }

    val submit: () -> Unit = {
        val trimmedUrl = repoUrl.trim()
        val parsedUri = runCatching { URI(trimmedUrl) }.getOrNull()
        val normalizedFp = SigningCertExtractor.normalizeFingerprint(fingerprint)
        val isHexSha256 = normalizedFp.length == 64 && normalizedFp.all { it in '0'..'9' || it in 'A'..'F' }
        when {
            parsedUri == null || !parsedUri.scheme.equals("https", ignoreCase = true) || parsedUri.host.isNullOrBlank() ->
                errorText = "Enter a valid https:// F-Droid repository URL."
            !isHexSha256 ->
                errorText = "Enter a valid 64-character SHA-256 signing certificate fingerprint."
            else ->
                errorText = onConfirm(name.trim(), trimmedUrl, normalizedFp)
        }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add F-Droid Repository") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("Name (e.g. IzzyOnDroid)") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.Words,
                        keyboardType = KeyboardType.Text,
                        imeAction = ImeAction.Next,
                    ),
                    keyboardActions = KeyboardActions(
                        onNext = { focusManager.moveFocus(FocusDirection.Down) },
                    ),
                )
                OutlinedTextField(
                    value = repoUrl,
                    onValueChange = {
                        repoUrl = it
                        errorText = null
                    },
                    label = { Text("HTTPS Repository URL") },
                    singleLine = true,
                    isError = errorText != null,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Uri,
                        imeAction = ImeAction.Next,
                    ),
                    keyboardActions = KeyboardActions(
                        onNext = { focusManager.moveFocus(FocusDirection.Down) },
                    ),
                )
                OutlinedTextField(
                    value = fingerprint,
                    onValueChange = {
                        fingerprint = it
                        errorText = null
                    },
                    label = { Text("Pinned SHA-256 Fingerprint") },
                    singleLine = true,
                    isError = errorText != null,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.Characters,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Ascii,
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
                Text("Add")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Preview(showBackground = true)
@Composable
private fun SourcesScreenPreview() {
    TeleporterTheme {
        SourcesScreen(
            fdroidRepos = listOf(
                FDroidRepoEntity(
                    id = "fdroid-official",
                    name = "F-Droid",
                    url = "https://f-droid.org/repo",
                    fingerprintSha256 = "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
                    lastSyncedAt = 1_700_000_000_000L,
                ),
            ),
            gitApps = listOf(
                GitReleaseAppEntity(
                    id = "github-example-app",
                    provider = "github",
                    displayName = "Example App",
                    repoUrl = "https://github.com/example/app",
                    owner = "example",
                    repo = "app",
                    latestReleaseTag = "v1.2.0",
                ),
            ),
            onToggleFDroidRepo = { _, _ -> },
            onToggleGitApp = { _, _ -> },
            onDeleteGitApp = {},
            onAddGitRepo = { _, _, _, _ -> null },
        )
    }
}
