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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.foundation.lazy.staggeredgrid.LazyVerticalStaggeredGrid
import androidx.compose.foundation.lazy.staggeredgrid.StaggeredGridCells
import androidx.compose.foundation.lazy.staggeredgrid.StaggeredGridItemSpan
import androidx.compose.foundation.lazy.staggeredgrid.items
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonColors
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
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
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.ui.theme.TeleporterTheme

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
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
    /** Space to leave after the last item, such as the navigation bar the list scrolls behind. */
    bottomInset: Dp = 0.dp,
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
        LazyVerticalStaggeredGrid(
            columns = StaggeredGridCells.Adaptive(minSize = 340.dp),
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(start = 16.dp, top = 12.dp, end = 16.dp, bottom = 12.dp + bottomInset),
            verticalItemSpacing = 12.dp,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item(span = StaggeredGridItemSpan.FullLine) {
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
                    item(span = StaggeredGridItemSpan.FullLine) {
                        ErrorBannerCard(
                            message = updatesState.message.ifBlank { stringResource(R.string.load_updates_failed) },
                            onRetry = onCheckNow,
                            retryEnabled = !updateCheckStatus.isActive,
                        )
                    }
                }
                updateCheckStatus is UpdateCheckStatus.Failed -> {
                    item(span = StaggeredGridItemSpan.FullLine) {
                        ErrorBannerCard(
                            message = stringResource(
                                when (updateCheckStatus.reason) {
                                    UpdateCheckFailure.FAILED -> R.string.update_check_failed
                                    UpdateCheckFailure.CANCELLED -> R.string.update_check_cancelled
                                },
                            ),
                            onRetry = onCheckNow,
                            onDismiss = onDismissCheckError,
                        )
                    }
                }
                settings.lastCheckIssues.isNotEmpty() -> {
                    item(span = StaggeredGridItemSpan.FullLine) {
                        SourceIssuesBannerCard(
                            issues = settings.lastCheckIssues,
                            onRetry = onCheckNow,
                            retryEnabled = !updateCheckStatus.isActive,
                            onDismiss = onDismissIssues,
                        )
                    }
                }
                !notificationsActive -> {
                    item(span = StaggeredGridItemSpan.FullLine) {
                        NotificationsPromptCard(onEnable = onEnableNotifications)
                    }
                }
            }

            if (isInitialLoad) {
                item(span = StaggeredGridItemSpan.FullLine) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = 32.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        val description = stringResource(R.string.loading_updates)
                        LoadingIndicator(modifier = Modifier.semantics { contentDescription = description })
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
        isInitialLoad -> stringResource(R.string.status_loading)
        hasLoadError -> stringResource(R.string.status_load_failed)
        updatesCount > 0 -> pluralStringResource(R.plurals.status_updates_ready, updatesCount, updatesCount)
        updateCheckStatus == UpdateCheckStatus.Queued -> stringResource(R.string.status_waiting_for_network)
        updateCheckStatus == UpdateCheckStatus.Running -> stringResource(R.string.status_checking)
        settings.lastCheckEpochMillis == null -> stringResource(R.string.status_ready_to_check)
        else -> stringResource(R.string.status_up_to_date)
    }

    val subtitle = when {
        updatesCount > 0 -> stringResource(R.string.status_connect_to_install)
        settings.lastMacSyncEpochMillis == null && settings.lastCheckEpochMillis == null ->
            stringResource(R.string.status_connect_to_sync)
        else -> null
    }

    val metaLine = statusMetaLine(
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
                Text(stringResource(if (updateCheckStatus.isActive) R.string.checking else R.string.check_now))
            }
        }
    }
}

@Composable
private fun statusMetaLine(
    lastCheckEpochMillis: Long?,
    lastMacSyncEpochMillis: Long?,
    dailyChecksEnabled: Boolean,
): String = listOfNotNull(
    lastCheckEpochMillis?.let { stringResource(R.string.status_checked, relativeTime(it)) }
        ?: stringResource(R.string.status_not_checked),
    lastMacSyncEpochMillis?.let { stringResource(R.string.status_synced, relativeTime(it)) },
    if (dailyChecksEnabled) null else stringResource(R.string.status_daily_checks_off),
).joinToString(stringResource(R.string.list_separator))

/** A localized time such as "10 min. ago". */
internal fun relativeTime(epochMillis: Long): String = DateUtils.getRelativeTimeSpanString(
    epochMillis,
    System.currentTimeMillis(),
    DateUtils.MINUTE_IN_MILLIS,
    DateUtils.FORMAT_ABBREV_RELATIVE,
).toString()

/** Fills the width up to a limit, to keep banner text and buttons close together on wide screens. */
private fun Modifier.bannerWidth(): Modifier =
    // The grid gives full-width items a fixed width, which has to be relaxed before it can be limited.
    wrapContentWidth(Alignment.Start).widthIn(max = 840.dp).fillMaxWidth()

@Composable
private fun NotificationsPromptCard(onEnable: () -> Unit) {
    Card(
        modifier = Modifier.bannerWidth(),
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
                    text = stringResource(R.string.notifications_off_title),
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                )
                Text(
                    text = stringResource(R.string.notifications_off_text),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                )
            }
            OutlinedButton(onClick = onEnable) {
                Text(stringResource(R.string.enable))
            }
        }
    }
}

@Composable
private fun errorBannerButtonColors(): ButtonColors {
    val color = MaterialTheme.colorScheme.onErrorContainer
    return ButtonDefaults.textButtonColors(contentColor = color, disabledContentColor = color.copy(alpha = 0.38f))
}

@Composable
private fun ErrorBannerCard(
    message: String,
    onRetry: () -> Unit,
    retryEnabled: Boolean = true,
    onDismiss: (() -> Unit)? = null,
) {
    Card(
        modifier = Modifier.bannerWidth(),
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
                TextButton(onClick = onRetry, enabled = retryEnabled, colors = errorBannerButtonColors()) {
                    Text(stringResource(R.string.retry))
                }
                if (onDismiss != null) {
                    TextButton(onClick = onDismiss, colors = errorBannerButtonColors()) {
                        Text(stringResource(R.string.dismiss))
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
        modifier = Modifier.bannerWidth(),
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
                        text = pluralStringResource(R.plurals.source_issues, issues.size, issues.size),
                        style = MaterialTheme.typography.titleSmall,
                        color = MaterialTheme.colorScheme.onErrorContainer,
                    )
                }
                Row {
                    TextButton(onClick = onRetry, enabled = retryEnabled, colors = errorBannerButtonColors()) {
                        Text(stringResource(R.string.retry))
                    }
                    TextButton(onClick = onDismiss, colors = errorBannerButtonColors()) {
                        Text(stringResource(R.string.dismiss))
                    }
                }
            }
            issues.forEach { issue ->
                Text(
                    text = stringResource(R.string.source_issue_item, issue),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            }
        }
    }
}

@Composable
private fun UpdateItemCard(item: AvailableUpdate) {
    val versionsDescription = stringResource(
        R.string.update_versions_description,
        item.displayInstalledVersion,
        item.displayAvailableVersion,
    )
    val sourceDescription = stringResource(R.string.update_source_description, item.sourceLabel)

    Card(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                InstalledAppLauncherIcon(packageName = item.packageName)

                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = item.appName,
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = item.versionChangeLabel,
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = versionsDescription
                        },
                    )
                    Text(
                        text = item.sourceLabel,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = sourceDescription
                        },
                    )
                }
            }

            item.releaseNotes?.takeIf { it.isNotBlank() }?.let { notes ->
                ReleaseNotes(notes = notes, appName = item.appName)
            }
        }
    }
}

@Composable
private fun ReleaseNotes(notes: String, appName: String) {
    var expanded by rememberSaveable(notes) { mutableStateOf(false) }
    var isTruncated by remember(notes) { mutableStateOf(false) }
    val text = rememberReleaseNotesText(notes)
    if (text.isEmpty()) return

    Text(
        text = text,
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        maxLines = if (expanded) Int.MAX_VALUE else COLLAPSED_NOTES_LINES,
        overflow = TextOverflow.Ellipsis,
        onTextLayout = { if (!expanded) isTruncated = it.hasVisualOverflow },
    )
    if (expanded || isTruncated) {
        val description = stringResource(
            if (expanded) R.string.hide_notes_description else R.string.show_notes_description,
            appName,
        )
        TextButton(
            onClick = { expanded = !expanded },
            modifier = Modifier.semantics { contentDescription = description },
        ) {
            Text(
                text = stringResource(if (expanded) R.string.show_less else R.string.whats_new),
                modifier = Modifier.clearAndSetSemantics {},
            )
        }
    }
}

private const val COLLAPSED_NOTES_LINES = 3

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
                    .clip(MaterialTheme.shapes.small),
            )
        }
        // Icons load too quickly for a progress indicator to be useful.
        IconLoadState.Loading -> {
            Surface(
                modifier = modifier.size(40.dp),
                shape = MaterialTheme.shapes.small,
                color = MaterialTheme.colorScheme.surfaceVariant,
                content = {},
            )
        }
        IconLoadState.Initial, IconLoadState.Error -> {
            Surface(
                modifier = modifier.size(40.dp),
                shape = MaterialTheme.shapes.small,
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
