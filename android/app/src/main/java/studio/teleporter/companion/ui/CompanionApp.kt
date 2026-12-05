package studio.teleporter.companion.ui

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.DrawableRes
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import studio.teleporter.companion.R

private enum class CompanionTab(val label: String, @DrawableRes val iconRes: Int) {
    UPDATES("Updates", R.drawable.ic_system_update),
    MONITORED("Monitored", R.drawable.ic_apps),
    SOURCES("Sources", R.drawable.ic_source),
    SETTINGS("Settings", R.drawable.ic_settings),
}

private fun isNotificationPermissionGranted(context: Context): Boolean =
    Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
        ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
        PackageManager.PERMISSION_GRANTED

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CompanionApp(viewModel: CompanionViewModel) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val snackbarHostState = remember { SnackbarHostState() }
    var selectedTab by rememberSaveable { mutableStateOf(CompanionTab.UPDATES) }
    var tokenSavedVersion by remember { mutableIntStateOf(0) }

    var notificationsGranted by remember {
        mutableStateOf(isNotificationPermissionGranted(context))
    }
    DisposableEffect(lifecycleOwner, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                notificationsGranted = isNotificationPermissionGranted(context)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val notificationPermissionLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        notificationsGranted = granted
    }
    val requestNotifications: () -> Unit = {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    LaunchedEffect(viewModel, snackbarHostState) {
        viewModel.events.collect { event ->
            when (event) {
                is CompanionUiEvent.ShowMessage -> {
                    snackbarHostState.showSnackbar(event.message)
                }
                CompanionUiEvent.TokenSaved -> {
                    tokenSavedVersion += 1
                }
                is CompanionUiEvent.ShowUndoDeleteFDroidRepo -> {
                    val result = snackbarHostState.showSnackbar(
                        message = "Removed ${event.repo.name}",
                        actionLabel = "Undo",
                        duration = SnackbarDuration.Short,
                    )
                    if (result == SnackbarResult.ActionPerformed) {
                        viewModel.undoDeleteFDroidRepo(event.repo, event.removedUpdates)
                    }
                }
                is CompanionUiEvent.ShowUndoDeleteGitApp -> {
                    val result = snackbarHostState.showSnackbar(
                        message = "Removed ${event.app.displayName}",
                        actionLabel = "Undo",
                        duration = SnackbarDuration.Short,
                    )
                    if (result == SnackbarResult.ActionPerformed) {
                        viewModel.undoDeleteGitApp(event.app, event.removedUpdates)
                    }
                }
            }
        }
    }

    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val scrollBehavior = TopAppBarDefaults.pinnedScrollBehavior()

    Scaffold(
        modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
        snackbarHost = { SnackbarHost(hostState = snackbarHostState) },
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text("Teleporter Companion") },
                scrollBehavior = scrollBehavior,
                actions = {
                    if (selectedTab == CompanionTab.UPDATES) {
                        val checkStatus = uiState.updateCheckStatus
                        val actionDescription = when (checkStatus) {
                            UpdateCheckStatus.Queued -> "Waiting for network to check updates"
                            UpdateCheckStatus.Running -> "Checking for updates"
                            UpdateCheckStatus.Idle, is UpdateCheckStatus.Failed -> "Check for updates now"
                        }
                        IconButton(
                            onClick = viewModel::checkForUpdatesNow,
                            enabled = !checkStatus.isActive,
                        ) {
                            if (checkStatus.isActive) {
                                CircularProgressIndicator(
                                    modifier = Modifier
                                        .size(20.dp)
                                        .clearAndSetSemantics { contentDescription = actionDescription },
                                    strokeWidth = 2.dp,
                                )
                            } else {
                                Icon(
                                    Icons.Filled.Refresh,
                                    contentDescription = actionDescription,
                                )
                            }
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
                            if (tab == CompanionTab.UPDATES && uiState.updates.isNotEmpty()) {
                                val badgeDescription = if (uiState.updates.size == 1) {
                                    "1 update available"
                                } else {
                                    "${uiState.updates.size} updates available"
                                }
                                BadgedBox(
                                    badge = {
                                        Badge(
                                            modifier = Modifier.clearAndSetSemantics {
                                                contentDescription = badgeDescription
                                            },
                                        ) {
                                            Text("${uiState.updates.size}")
                                        }
                                    },
                                ) {
                                    Icon(painter = painterResource(tab.iconRes), contentDescription = null)
                                }
                            } else {
                                Icon(painter = painterResource(tab.iconRes), contentDescription = null)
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
                CompanionTab.UPDATES -> UpdatesScreen(
                    updatesState = uiState.updatesState,
                    lastCheckEpochMillis = uiState.settings.lastCheckEpochMillis,
                    lastCheckIssues = uiState.settings.lastCheckIssues,
                    updateCheckStatus = uiState.updateCheckStatus,
                    inFlightActions = uiState.inFlightActions,
                    notificationsGranted = notificationsGranted,
                    onRequestNotifications = requestNotifications,
                    onCheckNow = viewModel::checkForUpdatesNow,
                    onDismissIssues = viewModel::dismissLastCheckIssues,
                    onDismissCheckError = viewModel::dismissUpdateCheckError,
                    onIgnorePackage = { pkg -> viewModel.setPackageIgnored(pkg, true) },
                )
                CompanionTab.MONITORED -> MonitoredAppsScreen(
                    installedAppsState = uiState.installedAppsState,
                    gitApps = uiState.gitApps,
                    ignoredPackages = uiState.ignoredPackages,
                    fdroidMatchedSources = uiState.fdroidMatchedSources,
                    inFlightActions = uiState.inFlightActions,
                    dialogSubmitState = uiState.dialogSubmitState,
                    onResetDialogSubmitState = viewModel::resetDialogSubmitState,
                    onRefresh = viewModel::refreshInstalledApps,
                    onToggleIgnored = viewModel::setPackageIgnored,
                    onLinkGitRepo = viewModel::linkGitRepo,
                )
                CompanionTab.SOURCES -> SourcesScreen(
                    sourcesState = uiState.sourcesState,
                    inFlightActions = uiState.inFlightActions,
                    dialogSubmitState = uiState.dialogSubmitState,
                    onResetDialogSubmitState = viewModel::resetDialogSubmitState,
                    onToggleFDroidRepo = viewModel::toggleFDroidRepo,
                    onAddFDroidRepo = viewModel::addFDroidRepo,
                    onDeleteFDroidRepo = viewModel::deleteFDroidRepo,
                    onToggleGitApp = viewModel::toggleGitApp,
                    onDeleteGitApp = viewModel::deleteGitApp,
                    onAddGitRepo = viewModel::addGitRepo,
                )
                CompanionTab.SETTINGS -> SettingsScreen(
                    settings = uiState.settings,
                    advancedProtectionStatus = uiState.advancedProtectionStatus,
                    githubTokenState = uiState.githubTokenState,
                    isTokenActionInFlight = uiState.isTokenActionInFlight,
                    tokenSavedVersion = tokenSavedVersion,
                    notificationsGranted = notificationsGranted,
                    companionVersionLabel = uiState.companionVersionLabel,
                    onIntervalChange = viewModel::setCheckIntervalHours,
                    onWifiOnlyChange = viewModel::setWifiOnly,
                    onWeeklyReminderChange = viewModel::setWeeklyReminderEnabled,
                    onSaveGitHubToken = viewModel::saveGitHubToken,
                    onClearGitHubToken = viewModel::clearGitHubToken,
                    onRequestNotifications = requestNotifications,
                )
            }
        }
    }
}
