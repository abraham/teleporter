package studio.teleporter.companion.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import java.text.DateFormat
import java.util.Date
import studio.teleporter.companion.R
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.ui.theme.TeleporterTheme

@Composable
fun UpdatesScreen(
    updatesState: AsyncState<List<AvailableUpdate>>,
    lastCheckEpochMillis: Long?,
    lastCheckIssues: List<String>,
    updateCheckStatus: UpdateCheckStatus,
    notificationsGranted: Boolean,
    onRequestNotifications: () -> Unit,
    onCheckNow: () -> Unit,
    onDismissIssues: () -> Unit,
    onIgnorePackage: (String) -> Unit,
    onDismissCheckError: () -> Unit = {},
    inFlightActions: Set<String> = emptySet(),
) {
    val dateFormat = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
    val updates = updatesState.dataOrNull.orEmpty()
    val isInitialLoad = updatesState is AsyncState.Initial ||
        (updatesState is AsyncState.Loading && updatesState.previousData == null)

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (!notificationsGranted) {
            item {
                Card(
                    modifier = Modifier.fillMaxWidth(),
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.secondaryContainer,
                    ),
                ) {
                    Row(
                        modifier = Modifier.padding(14.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Icon(
                            painter = painterResource(R.drawable.ic_notifications_off),
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.onSecondaryContainer,
                        )
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = "Notifications Disabled",
                                style = MaterialTheme.typography.titleSmall,
                                color = MaterialTheme.colorScheme.onSecondaryContainer,
                            )
                            Text(
                                text = "Allow notifications so Teleporter Companion can alert you when daily checks find updates.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSecondaryContainer,
                            )
                        }
                        OutlinedButton(onClick = onRequestNotifications) {
                            Text("Enable")
                        }
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    val headline = when {
                        isInitialLoad -> "Loading updates…"
                        updatesState is AsyncState.Error && updates.isEmpty() ->
                            "Couldn't load saved updates"
                        updates.isNotEmpty() ->
                            "${updates.size} update(s) ready — Connect to Teleporter Studio and click Update All"
                        lastCheckEpochMillis == null && !updateCheckStatus.isActive ->
                            "No update check run yet — Tap Check Now to scan your sources"
                        updateCheckStatus == UpdateCheckStatus.Queued ->
                            "Update check queued — waiting for network"
                        updateCheckStatus == UpdateCheckStatus.Running ->
                            "Checking repositories for updates…"
                        else ->
                            "All monitored apps are up to date"
                    }
                    Text(
                        text = headline,
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.semantics {
                            heading()
                            liveRegion = LiveRegionMode.Polite
                        },
                    )
                    val lastCheckText = remember(lastCheckEpochMillis, dateFormat) {
                        lastCheckEpochMillis?.let {
                            "Last checked: ${dateFormat.format(Date(it))}"
                        } ?: "Not checked yet"
                    }
                    Text(
                        text = lastCheckText,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Button(onClick = onCheckNow, enabled = !updateCheckStatus.isActive) {
                        when (updateCheckStatus) {
                            UpdateCheckStatus.Queued -> {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(16.dp),
                                    strokeWidth = 2.dp,
                                )
                                Text("Waiting for network…", modifier = Modifier.padding(start = 8.dp))
                            }
                            UpdateCheckStatus.Running -> {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(16.dp),
                                    strokeWidth = 2.dp,
                                )
                                Text("Checking…", modifier = Modifier.padding(start = 8.dp))
                            }
                            UpdateCheckStatus.Idle, is UpdateCheckStatus.Failed -> {
                                Text("Check Now")
                            }
                        }
                    }
                }
            }
        }

        if (updatesState is AsyncState.Error) {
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
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            modifier = Modifier.weight(1f),
                        ) {
                            Icon(
                                Icons.Filled.Warning,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onErrorContainer,
                            )
                            Text(
                                text = updatesState.message,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onErrorContainer,
                            )
                        }
                        TextButton(onClick = onCheckNow, enabled = !updateCheckStatus.isActive) {
                            Text("Retry", color = MaterialTheme.colorScheme.onErrorContainer)
                        }
                    }
                }
            }
        }

        if (updateCheckStatus is UpdateCheckStatus.Failed) {
            item {
                Card(
                    modifier = Modifier.fillMaxWidth(),
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.errorContainer,
                    ),
                ) {
                    Column(
                        modifier = Modifier
                            .padding(14.dp)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                Icons.Filled.Warning,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onErrorContainer,
                            )
                            Text(
                                text = updateCheckStatus.message,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onErrorContainer,
                                modifier = Modifier.weight(1f),
                            )
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            TextButton(onClick = onCheckNow) {
                                Text("Retry", color = MaterialTheme.colorScheme.onErrorContainer)
                            }
                            TextButton(onClick = onDismissCheckError) {
                                Text("Dismiss", color = MaterialTheme.colorScheme.onErrorContainer)
                            }
                        }
                    }
                }
            }
        }

        if (lastCheckIssues.isNotEmpty()) {
            item {
                Card(
                    modifier = Modifier.fillMaxWidth(),
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.errorContainer,
                    ),
                ) {
                    Column(
                        modifier = Modifier
                            .padding(14.dp)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier.weight(1f),
                            ) {
                                Icon(
                                    Icons.Filled.Warning,
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.onErrorContainer,
                                )
                                Text(
                                    text = if (lastCheckIssues.size == 1) {
                                        "1 source issue during last check"
                                    } else {
                                        "${lastCheckIssues.size} source issues during last check"
                                    },
                                    style = MaterialTheme.typography.titleSmall,
                                    color = MaterialTheme.colorScheme.onErrorContainer,
                                )
                            }
                            Row {
                                TextButton(onClick = onCheckNow, enabled = !updateCheckStatus.isActive) {
                                    Text("Retry", color = MaterialTheme.colorScheme.onErrorContainer)
                                }
                                TextButton(onClick = onDismissIssues) {
                                    Text("Dismiss", color = MaterialTheme.colorScheme.onErrorContainer)
                                }
                            }
                        }
                        lastCheckIssues.forEach { issue ->
                            Text(
                                text = "• $issue",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onErrorContainer,
                            )
                        }
                    }
                }
            }
        }

        if (isInitialLoad) {
            item {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 24.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.semantics {
                            contentDescription = "Loading updates"
                        },
                    )
                }
            }
        } else {
            items(updates, key = { it.packageName }) { item ->
                UpdateItemCard(
                    item = item,
                    isIgnoring = CompanionActionKeys.ignorePackage(item.packageName) in inFlightActions,
                    onIgnore = { onIgnorePackage(item.packageName) },
                )
            }
        }
    }
}

@Composable
private fun UpdateItemCard(
    item: AvailableUpdate,
    isIgnoring: Boolean,
    onIgnore: () -> Unit,
) {
    var expanded by rememberSaveable(item.packageName) { mutableStateOf(false) }

    Card(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                InstalledAppLauncherIcon(packageName = item.packageName)

                Column(modifier = Modifier.weight(1f)) {
                    Text(item.appName, style = MaterialTheme.typography.titleSmall)
                    Text(
                        text = "${item.installedVersionName} → ${item.availableVersionLabel}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = "Update from ${item.installedVersionName} to ${item.availableVersionLabel}"
                        },
                    )
                }
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = MaterialTheme.colorScheme.secondaryContainer,
                    contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
                    modifier = Modifier.clearAndSetSemantics {
                        contentDescription = "Source: ${item.sourceLabel}"
                    },
                ) {
                    Text(
                        text = item.sourceLabel,
                        style = MaterialTheme.typography.labelSmall,
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    )
                }
                IconButton(onClick = onIgnore, enabled = !isIgnoring) {
                    if (isIgnoring) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(18.dp),
                            strokeWidth = 2.dp,
                        )
                    } else {
                        Icon(
                            painter = painterResource(R.drawable.ic_visibility_off),
                            contentDescription = "Ignore updates for ${item.appName}",
                        )
                    }
                }
            }

            item.releaseNotes?.takeIf { it.isNotBlank() }?.let { notes ->
                Text(
                    text = notes,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = if (expanded) Int.MAX_VALUE else 3,
                )
                if (notes.length > 140) {
                    TextButton(
                        onClick = { expanded = !expanded },
                        modifier = Modifier.semantics {
                            contentDescription = if (expanded) {
                                "Show less release notes for ${item.appName}"
                            } else {
                                "Show release notes for ${item.appName}"
                            }
                        },
                    ) {
                        Text(
                            text = if (expanded) "Show less" else "What's New",
                            modifier = Modifier.clearAndSetSemantics {},
                        )
                    }
                }
            }
        }
    }
}

private sealed interface IconLoadState {
    data object Initial : IconLoadState
    data object Loading : IconLoadState
    data class Success(val bitmap: ImageBitmap) : IconLoadState
    data object Error : IconLoadState
}

@Composable
private fun InstalledAppLauncherIcon(
    packageName: String,
    modifier: Modifier = Modifier,
) {
    val iconLoader = LocalAppIconLoader.current
    val iconPx = with(LocalDensity.current) { 40.dp.roundToPx() }
    val initialState = remember(iconLoader, packageName, iconPx) {
        val cached = iconLoader?.getCached(packageName, iconPx)
        when {
            cached != null -> IconLoadState.Success(cached)
            iconLoader == null -> IconLoadState.Initial
            else -> IconLoadState.Loading
        }
    }
    val loadState by produceState(initialValue = initialState, iconLoader, packageName, iconPx) {
        if (value is IconLoadState.Loading && iconLoader != null) {
            val loaded = iconLoader.loadIcon(packageName, iconPx)
            value = if (loaded != null) IconLoadState.Success(loaded) else IconLoadState.Error
        }
    }

    when (val state = loadState) {
        is IconLoadState.Success -> {
            Image(
                bitmap = state.bitmap,
                contentDescription = null,
                modifier = modifier
                    .size(40.dp)
                    .clip(RoundedCornerShape(10.dp)),
            )
        }
        IconLoadState.Loading -> {
            Surface(
                modifier = modifier.size(40.dp),
                shape = RoundedCornerShape(10.dp),
                color = MaterialTheme.colorScheme.surfaceVariant,
            ) {
                Box(contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 1.5.dp,
                    )
                }
            }
        }
        IconLoadState.Initial, IconLoadState.Error -> {
            Surface(
                modifier = modifier.size(40.dp),
                shape = RoundedCornerShape(10.dp),
                color = MaterialTheme.colorScheme.surfaceVariant,
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        painter = painterResource(R.drawable.ic_apps),
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.size(22.dp),
                    )
                }
            }
        }
    }
}

@Preview(showBackground = true)
@Composable
private fun UpdatesScreenPreview() {
    TeleporterTheme {
        UpdatesScreen(
            updatesState = AsyncState.Success(
                listOf(
                    AvailableUpdate(
                        packageName = "org.example.notes",
                        appName = "Notes",
                        sourceId = "fdroid-official",
                        sourceLabel = "F-Droid",
                        installedVersionName = "1.4.0",
                        installedVersionCode = 140,
                        availableVersionLabel = "1.5.0",
                        availableVersionCode = 150,
                        releaseNotes = "Improved sync reliability and dark theme contrast.",
                        detectedAt = 1_700_000_000_000L,
                    ),
                ),
            ),
            lastCheckEpochMillis = 1_700_000_000_000L,
            lastCheckIssues = emptyList(),
            updateCheckStatus = UpdateCheckStatus.Idle,
            notificationsGranted = true,
            onRequestNotifications = {},
            onCheckNow = {},
            onDismissIssues = {},
            onIgnorePackage = {},
        )
    }
}
