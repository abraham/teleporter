package studio.teleporter.companion.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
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
import java.text.DateFormat
import java.util.Date
import studio.teleporter.companion.R
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.validation.FDroidRepoValidationResult
import studio.teleporter.companion.domain.validation.GitRepoValidationResult
import studio.teleporter.companion.domain.validation.SourceInputValidator
import studio.teleporter.companion.ui.theme.TeleporterTheme

@Composable
fun SourcesScreen(
    sourcesState: AsyncState<SourcesData>,
    onToggleFDroidRepo: (String, Boolean) -> Unit,
    onToggleGitApp: (String, Boolean) -> Unit,
    onDeleteGitApp: (GitReleaseApp) -> Unit,
    onAddGitRepo: (input: String, displayName: String, regex: String?, includePrereleases: Boolean) -> String?,
    onAddFDroidRepo: (name: String, url: String, fingerprintSha256: String) -> String? = { _, _, _ -> null },
    onDeleteFDroidRepo: (FDroidRepo) -> Unit = {},
    inFlightActions: Set<String> = emptySet(),
    dialogSubmitState: DialogSubmitState? = null,
    onResetDialogSubmitState: () -> Unit = {},
) {
    val dateFormat = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
    val data = sourcesState.dataOrNull ?: SourcesData()
    val fdroidRepos = data.fdroidRepos
    val gitApps = data.gitApps
    val isInitialLoad = sourcesState is AsyncState.Initial ||
        (sourcesState is AsyncState.Loading && sourcesState.previousData == null)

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

    LaunchedEffect(dialogSubmitState) {
        if (dialogSubmitState is DialogSubmitState.Succeeded && (showingAddDialog || showingAddFDroidDialog)) {
            showingAddDialog = false
            showingAddFDroidDialog = false
            onResetDialogSubmitState()
        }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (sourcesState is AsyncState.Error) {
            item {
                Card(
                    modifier = Modifier.fillMaxWidth(),
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.errorContainer,
                    ),
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(14.dp)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            Icons.Filled.Warning,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.onErrorContainer,
                        )
                        Text(
                            text = sourcesState.message,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onErrorContainer,
                        )
                    }
                }
            }
        }

        if (isInitialLoad) {
            item {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 32.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        CircularProgressIndicator()
                        Text(
                            text = "Loading sources…",
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
        } else {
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
                    Button(
                        onClick = {
                            onResetDialogSubmitState()
                            showingAddFDroidDialog = true
                        },
                    ) {
                        Icon(Icons.Filled.Add, contentDescription = null)
                        Text("Add F-Droid", modifier = Modifier.padding(start = 4.dp))
                    }
                }
            }
            items(fdroidRepos, key = { it.id }) { repo ->
                val isToggleBusy = CompanionActionKeys.toggleFDroidRepo(repo.id) in inFlightActions
                val isDeleteBusy = CompanionActionKeys.deleteFDroidRepo(repo.id) in inFlightActions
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
                                        enabled = !isToggleBusy && !isDeleteBusy,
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
                                    enabled = !isToggleBusy && !isDeleteBusy,
                                )
                            }
                            if (repo.id != FDroidRepo.OFFICIAL_FDROID_REPO.id) {
                                IconButton(
                                    onClick = { pendingDeleteFDroidId = repo.id },
                                    enabled = !isDeleteBusy,
                                ) {
                                    if (isDeleteBusy) {
                                        CircularProgressIndicator(
                                            modifier = Modifier.size(18.dp),
                                            strokeWidth = 2.dp,
                                        )
                                    } else {
                                        Icon(Icons.Filled.Delete, contentDescription = "Remove ${repo.name}")
                                    }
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
                    Button(
                        onClick = {
                            onResetDialogSubmitState()
                            showingAddDialog = true
                        },
                    ) {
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
                    val isToggleBusy = CompanionActionKeys.toggleGitApp(app.id) in inFlightActions
                    val isDeleteBusy = CompanionActionKeys.deleteGitApp(app.id) in inFlightActions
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
                                            enabled = !isToggleBusy && !isDeleteBusy,
                                            role = Role.Switch,
                                            onValueChange = { onToggleGitApp(app.id, it) },
                                        ),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Column(modifier = Modifier.weight(1f).padding(end = 8.dp)) {
                                        Text(app.displayName, style = MaterialTheme.typography.titleSmall)
                                        Text(
                                            text = "${app.owner}/${app.repo} • ${app.provider.name.lowercase()}",
                                            style = MaterialTheme.typography.bodySmall,
                                            fontFamily = FontFamily.Monospace,
                                        )
                                    }
                                    Switch(
                                        checked = app.enabled,
                                        onCheckedChange = null,
                                        enabled = !isToggleBusy && !isDeleteBusy,
                                    )
                                }
                                IconButton(
                                    onClick = { pendingDeleteGitAppId = app.id },
                                    enabled = !isDeleteBusy,
                                ) {
                                    if (isDeleteBusy) {
                                        CircularProgressIndicator(
                                            modifier = Modifier.size(18.dp),
                                            strokeWidth = 2.dp,
                                        )
                                    } else {
                                        Icon(Icons.Filled.Delete, contentDescription = "Remove ${app.displayName}")
                                    }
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
    }

    if (showingAddDialog) {
        AddGitSourceDialog(
            submitState = dialogSubmitState,
            onDismiss = {
                if (dialogSubmitState !is DialogSubmitState.Submitting) {
                    showingAddDialog = false
                    onResetDialogSubmitState()
                }
            },
            onConfirm = { input, name, regex, pre ->
                val error = onAddGitRepo(input, name, regex, pre)
                if (error == null && dialogSubmitState == null) showingAddDialog = false
                error
            },
        )
    }

    if (showingAddFDroidDialog) {
        AddFDroidRepoDialog(
            submitState = dialogSubmitState,
            onDismiss = {
                if (dialogSubmitState !is DialogSubmitState.Submitting) {
                    showingAddFDroidDialog = false
                    onResetDialogSubmitState()
                }
            },
            onConfirm = { name, url, fp ->
                val error = onAddFDroidRepo(name, url, fp)
                if (error == null && dialogSubmitState == null) showingAddFDroidDialog = false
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
    submitState: DialogSubmitState?,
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
    val isSubmitting = submitState is DialogSubmitState.Submitting
    val displayError = errorText ?: (submitState as? DialogSubmitState.Failed)?.message

    val submit: () -> Unit = {
        if (!isSubmitting) {
            when (
                val result = SourceInputValidator.validateGitRepo(
                    repoInput = repoInput,
                    displayName = displayName,
                    assetFilterRegex = regex,
                    includePrereleases = includePrereleases,
                )
            ) {
                is GitRepoValidationResult.Invalid -> {
                    errorText = result.repoError
                    regexError = result.regexError
                }
                is GitRepoValidationResult.Valid -> {
                    regexError = null
                    errorText = onConfirm(
                        result.input.parsed.canonicalUrl,
                        result.input.displayName,
                        result.input.assetFilterRegex,
                        result.input.includePrereleases,
                    )
                }
            }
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
                    enabled = !isSubmitting,
                    label = { Text("owner/repo or https://…") },
                    singleLine = true,
                    isError = displayError != null,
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
                    enabled = !isSubmitting,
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
                    enabled = !isSubmitting,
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
                            enabled = !isSubmitting,
                            role = Role.Switch,
                            onValueChange = { includePrereleases = it },
                        ),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text("Include Pre-releases", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = includePrereleases, onCheckedChange = null, enabled = !isSubmitting)
                }
                displayError?.let {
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
            TextButton(onClick = submit, enabled = !isSubmitting) {
                if (isSubmitting) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                    Text("Adding…", modifier = Modifier.padding(start = 6.dp))
                } else {
                    Text("Add")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, enabled = !isSubmitting) { Text("Cancel") }
        },
    )
}

@Composable
private fun AddFDroidRepoDialog(
    submitState: DialogSubmitState?,
    onDismiss: () -> Unit,
    onConfirm: (name: String, url: String, fingerprintSha256: String) -> String?,
) {
    val focusManager = LocalFocusManager.current
    var name by rememberSaveable { mutableStateOf("") }
    var repoUrl by rememberSaveable { mutableStateOf("") }
    var fingerprint by rememberSaveable { mutableStateOf("") }
    var errorText by rememberSaveable { mutableStateOf<String?>(null) }
    val isSubmitting = submitState is DialogSubmitState.Submitting
    val displayError = errorText ?: (submitState as? DialogSubmitState.Failed)?.message

    val submit: () -> Unit = {
        if (!isSubmitting) {
            when (val result = SourceInputValidator.validateFDroidRepo(name, repoUrl, fingerprint)) {
                is FDroidRepoValidationResult.Invalid -> {
                    errorText = result.errorMessage
                }
                is FDroidRepoValidationResult.Valid -> {
                    errorText = onConfirm(
                        result.input.name,
                        result.input.url,
                        result.input.fingerprintSha256,
                    )
                }
            }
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
                    enabled = !isSubmitting,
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
                    enabled = !isSubmitting,
                    label = { Text("HTTPS Repository URL") },
                    singleLine = true,
                    isError = displayError != null,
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
                    enabled = !isSubmitting,
                    label = { Text("Pinned SHA-256 Fingerprint") },
                    singleLine = true,
                    isError = displayError != null,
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
                displayError?.let {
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
            TextButton(onClick = submit, enabled = !isSubmitting) {
                if (isSubmitting) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                    Text("Adding…", modifier = Modifier.padding(start = 6.dp))
                } else {
                    Text("Add")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, enabled = !isSubmitting) { Text("Cancel") }
        },
    )
}

@Preview(showBackground = true)
@Composable
private fun SourcesScreenPreview() {
    TeleporterTheme {
        SourcesScreen(
            sourcesState = AsyncState.Success(
                SourcesData(
                    fdroidRepos = listOf(
                        FDroidRepo(
                            id = "fdroid-official",
                            name = "F-Droid",
                            url = "https://f-droid.org/repo",
                            fingerprintSha256 = "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
                            lastSyncedAt = 1_700_000_000_000L,
                        ),
                    ),
                    gitApps = listOf(
                        GitReleaseApp(
                            id = "github-example-app",
                            provider = GitProvider.GITHUB,
                            displayName = "Example App",
                            repoUrl = "https://github.com/example/app",
                            owner = "example",
                            repo = "app",
                            latestReleaseTag = "v1.2.0",
                        ),
                    ),
                ),
            ),
            onToggleFDroidRepo = { _, _ -> },
            onToggleGitApp = { _, _ -> },
            onDeleteGitApp = {},
            onAddGitRepo = { _, _, _, _ -> null },
        )
    }
}
