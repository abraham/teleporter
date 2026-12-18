package studio.teleporter.companion.ui

import android.text.format.DateUtils
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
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
import kotlinx.coroutines.launch
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.ui.theme.TeleporterTheme

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UpdatesScreen(
    updatesState: AsyncState<List<AvailableUpdate>>,
    settings: CompanionSettings,
    updateCheckStatus: UpdateCheckStatus,
    notificationsGranted: Boolean,
    onEnableNotifications: () -> Unit,
    onCheckNow: () -> Unit,
    onDismissIssues: () -> Unit,
    onDismissCheckError: () -> Unit = {},
) {
    val updates = updatesState.dataOrNull.orEmpty()
    val isInitialLoad = updatesState is AsyncState.Initial ||
        (updatesState is AsyncState.Loading && updatesState.previousData == null)
    val notificationsActive = settings.notificationsEnabled && notificationsGranted

    val pullState = rememberPullToRefreshState()
    val scope = rememberCoroutineScope()

    // The app bar action is the only animated progress. The pull indicator is a static refresh icon
    // that follows the gesture and is dismissed on release.
    PullToRefreshBox(
        isRefreshing = false,
        onRefresh = {
            if (!updateCheckStatus.isActive) onCheckNow()
            scope.launch { pullState.animateToHidden() }
        },
        state = pullState,
        modifier = Modifier.fillMaxSize(),
        indicator = {
            PullToRefreshDefaults.IndicatorBox(
                state = pullState,
                isRefreshing = false,
                modifier = Modifier.align(Alignment.TopCenter),
                containerColor = PullToRefreshDefaults.indicatorContainerColor,
            ) {
                Icon(
                    painter = painterResource(R.drawable.ic_refresh),
                    contentDescription = null,
                    tint = PullToRefreshDefaults.indicatorColor,
                    modifier = Modifier
                        .size(18.dp)
                        .graphicsLayer { alpha = pullState.distanceFraction.coerceIn(0f, 1f) },
                )
            }
        },
    ) {
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item {
                UpdatesStatusHeader(
                    updatesCount = updates.size,
                    isInitialLoad = isInitialLoad,
                    hasLoadError = updatesState is AsyncState.Error && updates.isEmpty(),
                    settings = settings,
                    updateCheckStatus = updateCheckStatus,
                    onCheckNow = onCheckNow,
                )
            }

            // Show at most one prioritized alert banner so the screen stays calm and scannable.
            when {
                updatesState is AsyncState.Error -> {
                    item {
                        ErrorBannerCard(
                            message = updatesState.message,
                            onRetry = onCheckNow,
                            retryEnabled = !updateCheckStatus.isActive,
                        )
                    }
                }
                updateCheckStatus is UpdateCheckStatus.Failed -> {
                    item {
                        ErrorBannerCard(
                            message = updateCheckStatus.message,
                            onRetry = onCheckNow,
                            onDismiss = onDismissCheckError,
                        )
                    }
                }
                settings.lastCheckIssues.isNotEmpty() -> {
                    item {
                        SourceIssuesBannerCard(
                            issues = settings.lastCheckIssues,
                            onRetry = onCheckNow,
                            retryEnabled = !updateCheckStatus.isActive,
                            onDismiss = onDismissIssues,
                        )
                    }
                }
                !notificationsActive -> {
                    item {
                        NotificationsPromptCard(onEnable = onEnableNotifications)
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
                        CircularProgressIndicator(
                            modifier = Modifier.semantics {
                                contentDescription = "Loading updates"
                            },
                        )
                    }
                }
            } else {
                items(updates, key = { it.packageName }) { item ->
                    UpdateItemCard(item = item)
                }
            }
        }
    }
}

@Composable
private fun UpdatesStatusHeader(
    updatesCount: Int,
    isInitialLoad: Boolean,
    hasLoadError: Boolean,
    settings: CompanionSettings,
    updateCheckStatus: UpdateCheckStatus,
    onCheckNow: () -> Unit,
) {
    val headline = when {
        isInitialLoad -> "Loading updates…"
        hasLoadError -> "Couldn't load saved updates"
        updatesCount == 1 -> "1 update ready"
        updatesCount > 1 -> "$updatesCount updates ready"
        updateCheckStatus == UpdateCheckStatus.Queued -> "Waiting for network…"
        updateCheckStatus == UpdateCheckStatus.Running -> "Checking for updates…"
        settings.lastCheckEpochMillis == null -> "Ready to check for updates"
        else -> "All apps up to date"
    }

    val subtitle = when {
        updatesCount > 0 -> "Connect to Teleporter Studio on your Mac to install."
        settings.lastMacSyncEpochMillis == null && settings.lastCheckEpochMillis == null ->
            "Connect via USB to Teleporter Studio on your Mac to sync sources."
        else -> null
    }

    val metaLine = buildStatusMetaLine(
        lastCheckEpochMillis = settings.lastCheckEpochMillis,
        lastMacSyncEpochMillis = settings.lastMacSyncEpochMillis,
        dailyChecksEnabled = settings.dailyChecksEnabled,
    )

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 4.dp, vertical = 4.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            text = headline,
            style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics {
                heading()
                liveRegion = LiveRegionMode.Polite
            },
        )
        if (subtitle != null) {
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Text(
            text = metaLine,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (settings.lastCheckEpochMillis == null && updatesCount == 0 && !isInitialLoad) {
            Spacer(modifier = Modifier.height(6.dp))
            Button(
                onClick = onCheckNow,
                enabled = !updateCheckStatus.isActive,
            ) {
                Text(if (updateCheckStatus.isActive) "Checking…" else "Check Now")
            }
        }
    }
}

private fun buildStatusMetaLine(
    lastCheckEpochMillis: Long?,
    lastMacSyncEpochMillis: Long?,
    dailyChecksEnabled: Boolean,
): String {
    val now = System.currentTimeMillis()
    val parts = buildList {
        add(
            lastCheckEpochMillis?.let {
                val rel = DateUtils.getRelativeTimeSpanString(
                    it,
                    now,
                    DateUtils.MINUTE_IN_MILLIS,
                    DateUtils.FORMAT_ABBREV_RELATIVE,
                )
                "Checked $rel"
            } ?: "Not checked yet",
        )
        if (lastMacSyncEpochMillis != null) {
            val rel = DateUtils.getRelativeTimeSpanString(
                lastMacSyncEpochMillis,
                now,
                DateUtils.MINUTE_IN_MILLIS,
                DateUtils.FORMAT_ABBREV_RELATIVE,
            )
            add("Synced $rel")
        }
        if (!dailyChecksEnabled) {
            add("Daily checks off")
        }
    }
    return parts.joinToString(" • ")
}

@Composable
private fun NotificationsPromptCard(onEnable: () -> Unit) {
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
                    text = "Notifications off",
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                )
                Text(
                    text = "Get notified when daily checks find updates.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                )
            }
            OutlinedButton(onClick = onEnable) {
                Text("Enable")
            }
        }
    }
}

@Composable
private fun ErrorBannerCard(
    message: String,
    onRetry: () -> Unit,
    retryEnabled: Boolean = true,
    onDismiss: (() -> Unit)? = null,
) {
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
                    painter = painterResource(R.drawable.ic_warning),
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onErrorContainer,
                )
                Text(
                    text = message,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                    modifier = Modifier.weight(1f),
                )
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TextButton(onClick = onRetry, enabled = retryEnabled) {
                    Text("Retry", color = MaterialTheme.colorScheme.onErrorContainer)
                }
                if (onDismiss != null) {
                    TextButton(onClick = onDismiss) {
                        Text("Dismiss", color = MaterialTheme.colorScheme.onErrorContainer)
                    }
                }
            }
        }
    }
}

@Composable
private fun SourceIssuesBannerCard(
    issues: List<String>,
    onRetry: () -> Unit,
    retryEnabled: Boolean,
    onDismiss: () -> Unit,
) {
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
                        painter = painterResource(R.drawable.ic_warning),
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onErrorContainer,
                    )
                    Text(
                        text = if (issues.size == 1) {
                            "1 source issue"
                        } else {
                            "${issues.size} source issues"
                        },
                        style = MaterialTheme.typography.titleSmall,
                        color = MaterialTheme.colorScheme.onErrorContainer,
                    )
                }
                Row {
                    TextButton(onClick = onRetry, enabled = retryEnabled) {
                        Text("Retry", color = MaterialTheme.colorScheme.onErrorContainer)
                    }
                    TextButton(onClick = onDismiss) {
                        Text("Dismiss", color = MaterialTheme.colorScheme.onErrorContainer)
                    }
                }
            }
            issues.forEach { issue ->
                Text(
                    text = "• $issue",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            }
        }
    }
}

@Composable
private fun UpdateItemCard(item: AvailableUpdate) {
    var expanded by rememberSaveable(item.packageName) { mutableStateOf(false) }

    Card(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                InstalledAppLauncherIcon(packageName = item.packageName)

                Column(modifier = Modifier.weight(1f)) {
                    Text(item.appName, style = MaterialTheme.typography.titleMedium)
                    Text(
                        text = item.versionChangeLabel,
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = "Update from ${item.displayInstalledVersion} to ${item.displayAvailableVersion}"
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
            settings = CompanionSettings(
                lastCheckEpochMillis = System.currentTimeMillis() - 600_000L,
                lastMacSyncEpochMillis = System.currentTimeMillis() - 3_600_000L,
            ),
            updateCheckStatus = UpdateCheckStatus.Idle,
            notificationsGranted = true,
            onEnableNotifications = {},
            onCheckNow = {},
            onDismissIssues = {},
        )
    }
}
